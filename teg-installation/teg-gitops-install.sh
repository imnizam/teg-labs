#!/usr/bin/env bash
# GitOps install of Tetrate Enterprise Gateway (TEG): Argo CD renders the TEG Helm
# chart vendored in github.com/imnizam/envoy-gateway (teg-installation/charts/teg-envoy-gateway-helm).
# Upgrades and config changes = commit to that repo, not kubectl/helm.
#
# Run ./argocd-install.sh first (or use an existing Argo CD).
#
# Usage:
#   ./teg-gitops-install.sh                                              # community edition
#   TEG_EDITION=enterprise TEG_USER=<user> TEG_PASS=<pass> ./teg-gitops-install.sh
#   TEG_EDITION=fips       TEG_USER=<user> TEG_PASS=<pass> ./teg-gitops-install.sh
#
# Overridable settings (environment variables):
#   TEG_EDITION             community | enterprise | fips             (default community)
#   TEG_USER / TEG_PASS     Tetrate registry credentials; enterprise and fips only
#   TEG_GATEWAY_NAMESPACES  space-separated Gateway namespaces that get the pull secret (default platform)
#   ARGOCD_NAMESPACE        namespace where Argo CD runs              (default argocd)
#   REPO_URL                Git repo Argo CD reads from               (default the envoy-gateway repo)
#   TARGET_REVISION         branch, tag or commit                     (default main)
#
# The pull secret is created with kubectl, never committed to Git.
# Safe to re-run: it updates the Application and the pull secrets in place.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "${SCRIPT_DIR}/lib.sh"

ARGOCD_NAMESPACE="${ARGOCD_NAMESPACE:-argocd}"
REPO_URL="${REPO_URL:-https://github.com/imnizam/envoy-gateway.git}"
TARGET_REVISION="${TARGET_REVISION:-main}"
APP_NAME="teg-gitops"
CHART_PATH="teg-installation/charts/teg-envoy-gateway-helm"

# --- 1. Prerequisites -------------------------------------------------------
log "Checking prerequisites"
command -v kubectl >/dev/null || die "kubectl not found"
kubectl cluster-info >/dev/null 2>&1 || die "cannot reach the cluster; check your kubeconfig"
kubectl get crd applications.argoproj.io >/dev/null 2>&1 \
  || die "Argo CD is not installed; run ./argocd-install.sh first"
resolve_edition
check_no_oss_envoy_gateway
if helm -n "${TEG_NAMESPACE}" status teg >/dev/null 2>&1; then
  die "Helm release 'teg' exists (installed by teg-helm-install.sh); use one install method per cluster"
fi

CONTEXT="$(kubectl config current-context)"
CHART_VERSION="$(awk '/^version:/{print $2}' "${SCRIPT_DIR}/charts/teg-envoy-gateway-helm/Chart.yaml")"
echo "Cluster context : ${CONTEXT}"
echo "Edition         : ${TEG_EDITION}"
echo "Chart           : ${REPO_URL} ${TARGET_REVISION}:${CHART_PATH} (${CHART_VERSION} in your working copy)"
echo "Application     : ${ARGOCD_NAMESPACE}/${APP_NAME} -> ${TEG_NAMESPACE}"
if [[ -t 0 ]]; then
  read -r -p "Create the TEG Argo CD Application in '${CONTEXT}'? [y/N] " ans
  [[ "${ans}" =~ ^[Yy]$ ]] || die "aborted"
fi

# --- 2. Registry pull secret (enterprise / fips) ----------------------------
if [[ -n "${PULL_SECRET}" ]]; then
  log "Creating pull secret ${PULL_SECRET} in: ${TEG_NAMESPACE} ${TEG_GATEWAY_NAMESPACES}"
  ensure_pull_secrets
fi

# --- 3. Argo CD Application -------------------------------------------------
# valueFiles paths are relative to the chart path; Argo CD allows files elsewhere
# in the same repo, so the edition values stay outside the vendored chart and
# survive ./upgrade-chart.sh.
VALUE_FILES=""
if [[ -n "${EDITION_VALUES}" ]]; then
  VALUE_FILES="      valueFiles:
      - ../../${EDITION_VALUES}"
fi

log "Applying Argo CD Application ${APP_NAME}"
cat <<EOF | kubectl apply -f -
apiVersion: argoproj.io/v1alpha1
kind: Application
metadata:
  name: ${APP_NAME}
  namespace: ${ARGOCD_NAMESPACE}
  labels:
    teg.tetrate.io/edition: ${TEG_EDITION}
spec:
  project: default
  source:
    repoURL: ${REPO_URL}
    targetRevision: ${TARGET_REVISION}
    path: ${CHART_PATH}
    helm:
      releaseName: teg
${VALUE_FILES}
      # Overrides on top of the chart's values.yaml (and the edition file). Kept
      # here, not in the vendored chart, so chart upgrades don't overwrite them.
      valuesObject:
        gateway-helm:
          config:
            envoyGateway:
              provider:
                kubernetes:
                  deploy:
                    # Run each Gateway's Envoy proxy in the Gateway's own
                    # namespace, e.g. Gateway platform/eg -> proxy pods in
                    # 'platform'. The controller stays in envoy-gateway-system.
                    type: GatewayNamespace
  destination:
    namespace: ${TEG_NAMESPACE}
    server: https://kubernetes.default.svc
  # Manual sync: no 'automated' block. Argo CD still detects drift and shows
  # OutOfSync, but only applies when you run 'argocd app sync' or click Sync.
  syncPolicy:
    syncOptions:
    - CreateNamespace=true
    - ServerSideApply=true
    # To switch to automatic sync, uncomment:
    # automated:
    #   prune: true
    #   selfHeal: true
    # (or: argocd app set ${APP_NAME} --sync-policy automated --auto-prune --self-heal)
EOF

# --- 4. Next steps ------------------------------------------------------------
log "Application ${APP_NAME} created (edition: ${TEG_EDITION})"
cat <<EOF
Argo CD reads the chart from ${REPO_URL} at '${TARGET_REVISION}', so commit and
push teg-installation/ before syncing.

Sync (manual policy, nothing is applied until you do this):
  argocd app sync ${APP_NAME}
  argocd app wait ${APP_NAME} --health --timeout 300

Verify:
  kubectl -n ${TEG_NAMESPACE} get pods     # envoy-gateway, envoy-ratelimit, teg-envoy-gateway, teg-redis
  kubectl get gatewayclass teg
EOF
