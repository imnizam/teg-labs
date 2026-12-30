#!/usr/bin/env bash
# Remove everything the scenarios deployed, in a safe order:
#   1. scenario apps       every namespace declared in NN-*/app.yaml and 00-quickstart/backend.yaml
#                          plus what scenarios put in namespace platform: TEG auto-mount
#                          ConfigMaps/Secrets (17, 19, 22, 24) and EnvoyPatchPolicies (21, 23)
#   2. side installs       Keycloak (03 + 23: keycloak, 11: oidc-idp), OpenFGA (21: openfga),
#                          observability add-ons (16: Helm release eg-addons in monitoring)
#   3. shared platform     Gateways platform/eg, eg-l4 and eg-waf, then 'kubectl delete -k 00-quickstart'
#                          (EnvoyProxies, policies, the WAF policy, namespace platform). The GatewayClass
#                          "teg" belongs to the TEG chart and stays.
#   4. TEG                 only with UNINSTALL_TEG=1: deletes Argo CD app teg-gitops (with its
#                          resources) or the Helm release teg, then namespace envoy-gateway-system
#
# TEG must still be running during step 3. It deletes each Gateway's Envoy Deployment and
# LoadBalancer Service, and the AWS Load Balancer Controller then deletes the NLBs. If you
# remove TEG first, those resources and the NLBs are left behind.
#
# Usage (from the repo root or anywhere):
#   scenarios/cleanup.sh                      # steps 1-3: cluster keeps TEG, no scenarios
#   UNINSTALL_TEG=1 scenarios/cleanup.sh      # steps 1-4: no TEG left on the cluster
#   KEEP_PLATFORM=1 scenarios/cleanup.sh      # steps 1-2 only: keep the shared Gateway
#
# Overridable settings (environment variables):
#   KEEP_PLATFORM   1 = keep the shared platform (step 3)                (default 0)
#   UNINSTALL_TEG   1 = also uninstall TEG (step 4)                      (default 0)
#   ASSUME_YES      1 = don't ask for confirmation                       (default 0)
#   TIMEOUT         wait per step, e.g. 300s                             (default 300s)
#
# Not touched: local files (certs/ folders), Argo CD itself, the AWS Load Balancer
# Controller, cluster-autoscaler.
# Safe to re-run: everything already gone is skipped.

set -euo pipefail

SCENARIOS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCENARIOS_DIR}/.." && pwd)"
KEEP_PLATFORM="${KEEP_PLATFORM:-0}"
UNINSTALL_TEG="${UNINSTALL_TEG:-0}"
ASSUME_YES="${ASSUME_YES:-0}"
TIMEOUT="${TIMEOUT:-300s}"

log()  { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33mWARN: %s\033[0m\n' "$*" >&2; }
die()  { printf '\033[1;31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }

# Namespace names declared in the given manifests (kind: Namespace -> metadata.name).
declared_namespaces() {
  awk '/^kind: Namespace/{f=1; next} f && /^  name:/{print $2; f=0} /^---/{f=0}' "$@"
}

# Delete namespaces that exist, then wait for them to disappear.
delete_namespaces() {
  local existing=() ns
  for ns in "$@"; do
    kubectl get namespace "${ns}" >/dev/null 2>&1 && existing+=("${ns}")
  done
  if [[ ${#existing[@]} -eq 0 ]]; then echo "nothing to delete"; return 0; fi
  kubectl delete namespace "${existing[@]}" --wait=false
  kubectl wait --for=delete "${existing[@]/#/namespace/}" --timeout="${TIMEOUT}" \
    || warn "some namespaces are still terminating; check: kubectl get ns ${existing[*]} -o yaml (status.conditions)"
}

# --- 0. Prerequisites and plan ------------------------------------------------
command -v kubectl >/dev/null || die "kubectl not found"
kubectl cluster-info >/dev/null 2>&1 || die "cannot reach the cluster; check your kubeconfig"

APP_NAMESPACES=()
while IFS= read -r ns; do
  [[ "${ns}" == "platform" ]] || APP_NAMESPACES+=("${ns}")
done < <(declared_namespaces "${SCENARIOS_DIR}"/[0-9][0-9]-*/app.yaml "${SCENARIOS_DIR}/00-quickstart/backend.yaml" | sort -u)
SIDE_NAMESPACES=(keycloak oidc-idp openfga monitoring)

CONTEXT="$(kubectl config current-context)"
echo "Cluster context : ${CONTEXT}"
echo "Scenario apps   : ${APP_NAMESPACES[*]}"
echo "Side installs   : ${SIDE_NAMESPACES[*]} (Helm release eg-addons in monitoring)"
if [[ "${KEEP_PLATFORM}" == 1 ]]; then
  echo "Shared platform : kept (KEEP_PLATFORM=1)"
else
  echo "Shared platform : deleted (Gateways eg, eg-l4, eg-waf and their NLBs, namespace platform)"
fi
echo "TEG             : $([[ "${UNINSTALL_TEG}" == 1 ]] && echo "uninstalled (UNINSTALL_TEG=1)" || echo "kept")"
if [[ -t 0 && "${ASSUME_YES}" != 1 ]]; then
  read -r -p "Delete all of the above from '${CONTEXT}'? [y/N] " ans
  [[ "${ans}" =~ ^[Yy]$ ]] || die "aborted"
fi

# --- 1. Scenario apps ---------------------------------------------------------
# Deleting the namespace removes everything in it: Deployments, Services, routes,
# SecurityPolicies, BackendTrafficPolicies, EnvoyExtensionPolicies, etc.
log "Deleting scenario app namespaces"
delete_namespaces "${APP_NAMESPACES[@]}"

# Scenario pieces that live in namespace platform (they would survive KEEP_PLATFORM=1).
log "Deleting scenario resources in namespace platform (auto-mounts, Envoy patches)"
kubectl -n platform delete configmap,secret -l teg.tetrate.io/auto-mount=true --ignore-not-found 2>/dev/null || true
kubectl -n platform delete envoypatchpolicy openfga-cluster keycloak-cluster --ignore-not-found 2>/dev/null || true

# --- 2. Side installs ---------------------------------------------------------
log "Uninstalling observability add-ons (scenario 16)"
if command -v helm >/dev/null && helm -n monitoring status eg-addons >/dev/null 2>&1; then
  helm uninstall eg-addons -n monitoring --wait --timeout "${TIMEOUT}"
else
  echo "Helm release eg-addons not found"
fi

log "Deleting Keycloak, OpenFGA and monitoring namespaces"
delete_namespaces "${SIDE_NAMESPACES[@]}"

# --- 3. Shared platform -------------------------------------------------------
if [[ "${KEEP_PLATFORM}" != 1 ]]; then
  if ! kubectl get crd gateways.gateway.networking.k8s.io >/dev/null 2>&1; then
    echo "Gateway API CRDs are gone; deleting namespace platform only"
    delete_namespaces platform
  else
    if ! kubectl -n envoy-gateway-system get deployment envoy-gateway >/dev/null 2>&1; then
      warn "TEG is not running: the Gateways' Envoy Deployments, Services and NLBs may be left behind"
    fi

    log "Deleting the shared Gateways (TEG removes their proxies and NLBs)"
    kubectl -n platform delete gateways.gateway.networking.k8s.io --all --ignore-not-found --wait=true --timeout="${TIMEOUT}"

    # Wait until the AWS Load Balancer Controller has removed the NLBs: it holds a
    # finalizer on each LoadBalancer Service until the NLB is deleted.
    log "Waiting for the LoadBalancer Services in platform to be deleted (NLB teardown)"
    end=$(( $(date +%s) + ${TIMEOUT%s} ))
    while kubectl -n platform get svc --field-selector spec.type=LoadBalancer -o name 2>/dev/null | grep -q .; do
      if (( $(date +%s) > end )); then
        warn "LoadBalancer Services still present; check: kubectl -n platform get svc"
        break
      fi
      sleep 5
    done

    log "Deleting the platform build (kubectl delete -k scenarios/00-quickstart)"
    kubectl delete -k "${SCENARIOS_DIR}/00-quickstart" --ignore-not-found --wait=true --timeout="${TIMEOUT}" \
      || warn "kubectl delete -k reported errors; continuing"
    # Secrets created by 00-quickstart/certs.sh and 12-mtls/certs.sh live in platform too.
    delete_namespaces platform
  fi
fi

# --- 4. TEG ------------------------------------------------------------------
if [[ "${UNINSTALL_TEG}" == 1 ]]; then
  log "Uninstalling TEG"
  if kubectl -n argocd get application teg-gitops >/dev/null 2>&1; then
    # The resources finalizer makes Argo CD delete what the app deployed (a plain
    # delete would orphan TEG); see teg-installation/README.md, Uninstall (Argo CD).
    kubectl -n argocd patch application teg-gitops --type merge \
      -p '{"metadata":{"finalizers":["resources-finalizer.argocd.argoproj.io"]}}'
    kubectl -n argocd delete application teg-gitops --wait=true --timeout="${TIMEOUT}"
    delete_namespaces envoy-gateway-system
  elif command -v helm >/dev/null && helm -n envoy-gateway-system status teg >/dev/null 2>&1; then
    helm uninstall teg -n envoy-gateway-system --wait --timeout "${TIMEOUT}"
    delete_namespaces envoy-gateway-system
    echo "CRDs were left in place (helm uninstall never removes them); see teg-installation/README.md"
  else
    echo "No Argo CD Application teg-gitops or Helm release teg found"
  fi
fi

# --- 5. Summary ---------------------------------------------------------------
log "Cleanup finished"
left="$(kubectl get ns -o name | sed 's|namespace/||' \
  | grep -xF -f <(printf '%s\n' "${APP_NAMESPACES[@]}" "${SIDE_NAMESPACES[@]}" platform) || true)"
[[ -z "${left}" ]] && echo "All scenario namespaces are gone." || warn "Still present: $(echo ${left})"
if kubectl get crd gateways.gateway.networking.k8s.io >/dev/null 2>&1; then
  kubectl get gatewayclass,gateway -A 2>/dev/null || true
fi
cat <<EOF

Not removed (outside the cluster):
  - Local certificates and keys in scenarios/00-quickstart/certs, scenarios/12-mtls/certs and scenarios/24-jwe-decrypt/certs
  - The '127.0.0.1 login.api-gateway.demo' line in /etc/hosts, if you added it for scenario 11
EOF
if [[ "${UNINSTALL_TEG}" != 1 ]]; then
  echo
  echo "TEG is still installed. To remove it too: UNINSTALL_TEG=1 scenarios/cleanup.sh"
fi
