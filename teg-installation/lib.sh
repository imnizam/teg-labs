# Shared helpers for teg-gitops-install.sh and teg-helm-install.sh.
# Sourced, not executed.

# shellcheck shell=bash

log()  { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33mWARN: %s\033[0m\n' "$*" >&2; }
die()  { printf '\033[1;31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }

# The TEG chart hard-codes the Redis URL as teg-redis.envoy-gateway-system..., so the
# controller namespace is fixed.
TEG_NAMESPACE="envoy-gateway-system"

TEG_EDITION="${TEG_EDITION:-community}"
TEG_USER="${TEG_USER:-}"
TEG_PASS="${TEG_PASS:-}"
# Namespaces where Gateways (and so, with deploy.type=GatewayNamespace, the Envoy
# proxy pods) run. Enterprise editions need the image pull secret in each of them.
TEG_GATEWAY_NAMESPACES="${TEG_GATEWAY_NAMESPACES:-platform}"

# Sets EDITION_VALUES (path relative to teg-installation/, empty for community),
# PULL_SECRET and REGISTRY_SERVER from TEG_EDITION.
resolve_edition() {
  case "${TEG_EDITION}" in
    community)
      EDITION_VALUES=""; PULL_SECRET=""; REGISTRY_SERVER="" ;;
    enterprise)
      EDITION_VALUES="values/enterprise.yaml"
      PULL_SECRET="teg-enterprise-creds"
      REGISTRY_SERVER="tetrate-envoy-gateway.containers.dl.tetrate.io" ;;
    fips)
      EDITION_VALUES="values/fips.yaml"
      PULL_SECRET="tetrate-fips-creds"
      REGISTRY_SERVER="fips-containers.teg.tetratelabs.com" ;;
    *) die "TEG_EDITION must be community, enterprise or fips (got '${TEG_EDITION}')" ;;
  esac
}

# Creates or updates the registry pull secret in the controller namespace and in
# every Gateway namespace. Without TEG_USER/TEG_PASS it reuses an existing secret.
ensure_pull_secrets() {
  [[ -n "${PULL_SECRET}" ]] || return 0
  local ns
  for ns in "${TEG_NAMESPACE}" ${TEG_GATEWAY_NAMESPACES}; do
    kubectl create namespace "${ns}" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
    if [[ -n "${TEG_USER}" && -n "${TEG_PASS}" ]]; then
      kubectl -n "${ns}" create secret docker-registry "${PULL_SECRET}" \
        --docker-server="${REGISTRY_SERVER}" \
        --docker-username="${TEG_USER}" \
        --docker-password="${TEG_PASS}" \
        --dry-run=client -o yaml | kubectl apply -f -
    elif kubectl -n "${ns}" get secret "${PULL_SECRET}" >/dev/null 2>&1; then
      echo "secret/${PULL_SECRET} already exists in ${ns}; reusing it"
    else
      die "TEG_EDITION=${TEG_EDITION} needs registry credentials: set TEG_USER and TEG_PASS (from your Tetrate representative)"
    fi
  done
}

# Refuses to run on a cluster that already has open-source Envoy Gateway from
# ../installation: both use envoy-gateway-system and the same CRDs and controller name.
check_no_oss_envoy_gateway() {
  if kubectl get application.argoproj.io -A 2>/dev/null | grep -q 'envoy-gateway-gitops'; then
    die "Argo CD Application 'envoy-gateway-gitops' (open-source Envoy Gateway) exists; remove it before installing TEG"
  fi
  if command -v helm >/dev/null && helm -n "${TEG_NAMESPACE}" status envoy-gateway >/dev/null 2>&1; then
    die "Helm release 'envoy-gateway' (open-source Envoy Gateway) exists in ${TEG_NAMESPACE}; uninstall it before installing TEG"
  fi
}
