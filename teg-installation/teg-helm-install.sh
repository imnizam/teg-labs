#!/usr/bin/env bash
# Install (or upgrade) Tetrate Enterprise Gateway (TEG) directly with Helm, without Argo CD.
# Uses the same vendored chart and the same settings as teg-gitops-install.sh.
#
# Use one install method per cluster: either this script or Argo CD, not both.
#
# Usage:
#   ./teg-helm-install.sh                                              # community edition
#   TEG_EDITION=enterprise TEG_USER=<user> TEG_PASS=<pass> ./teg-helm-install.sh
#   TEG_EDITION=fips       TEG_USER=<user> TEG_PASS=<pass> ./teg-helm-install.sh
#
# Overridable settings (environment variables):
#   TEG_EDITION             community | enterprise | fips             (default community)
#   TEG_USER / TEG_PASS     Tetrate registry credentials; enterprise and fips only
#   TEG_GATEWAY_NAMESPACES  space-separated Gateway namespaces that get the pull secret (default platform)
#   TEG_RELEASE             Helm release name                         (default teg)
#
# Safe to re-run: 'helm upgrade --install' installs the first time and upgrades after that.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib.sh
source "${SCRIPT_DIR}/lib.sh"

TEG_RELEASE="${TEG_RELEASE:-teg}"
CHART_DIR="${SCRIPT_DIR}/charts/teg-envoy-gateway-helm"

# --- 1. Prerequisites -------------------------------------------------------
log "Checking prerequisites"
command -v kubectl >/dev/null || die "kubectl not found"
command -v helm >/dev/null || die "helm not found (brew install helm)"
[[ -f "${CHART_DIR}/Chart.yaml" ]] || die "chart not found at ${CHART_DIR}"
kubectl cluster-info >/dev/null 2>&1 || die "cannot reach the cluster; check your kubeconfig"
resolve_edition
check_no_oss_envoy_gateway
if kubectl get application.argoproj.io -A 2>/dev/null | grep -q 'teg-gitops'; then
  die "an Argo CD Application for TEG already exists; manage it through Argo CD instead"
fi

VALUES_ARGS=()
[[ -n "${EDITION_VALUES}" ]] && VALUES_ARGS=(--values "${SCRIPT_DIR}/${EDITION_VALUES}")

CONTEXT="$(kubectl config current-context)"
CHART_VERSION="$(awk '/^version:/{print $2}' "${CHART_DIR}/Chart.yaml")"
echo "Cluster context : ${CONTEXT}"
echo "Edition         : ${TEG_EDITION}${EDITION_VALUES:+ (${EDITION_VALUES})}"
echo "Chart           : ${CHART_DIR} (${CHART_VERSION})"
echo "Release         : ${TEG_RELEASE} in ${TEG_NAMESPACE}"
if [[ -t 0 ]]; then
  read -r -p "Install TEG into '${CONTEXT}'? [y/N] " ans
  [[ "${ans}" =~ ^[Yy]$ ]] || die "aborted"
fi

# --- 2. Registry pull secret (enterprise / fips) ----------------------------
if [[ -n "${PULL_SECRET}" ]]; then
  log "Creating pull secret ${PULL_SECRET} in: ${TEG_NAMESPACE} ${TEG_GATEWAY_NAMESPACES}"
  ensure_pull_secrets
fi

# --- 3. CRDs ------------------------------------------------------------------
# Helm installs CRDs from a chart's crds/ directories only on first install and
# never upgrades them, so apply them explicitly (server-side: they are large).
#   charts/gateway-helm/charts/crds/crds : Gateway API + Envoy Gateway CRDs
#   crds/                                : TEG CRDs (ExtendedSecurityPolicy)
log "Applying Gateway API, Envoy Gateway and TEG CRDs"
kubectl apply --server-side --force-conflicts -R -f "${CHART_DIR}/charts/gateway-helm/charts/crds/crds"
kubectl apply --server-side --force-conflicts -R -f "${CHART_DIR}/crds"

# --- 4. Install / upgrade ---------------------------------------------------
log "Installing TEG ${CHART_VERSION} (${TEG_EDITION})"
# deploy.type=GatewayNamespace: each Gateway's Envoy proxy runs in the Gateway's
# own namespace (e.g. Gateway platform/eg -> proxy pods in 'platform').
helm upgrade --install "${TEG_RELEASE}" "${CHART_DIR}" \
  --namespace "${TEG_NAMESPACE}" --create-namespace \
  ${VALUES_ARGS[@]+"${VALUES_ARGS[@]}"} \
  --set gateway-helm.config.envoyGateway.provider.kubernetes.deploy.type=GatewayNamespace \
  --wait --timeout 5m

# --- 5. Verify ----------------------------------------------------------------
log "Waiting for the controllers to be available"
kubectl -n "${TEG_NAMESPACE}" wait deployment/envoy-gateway --for=condition=Available --timeout=300s
kubectl -n "${TEG_NAMESPACE}" wait deployment/teg-envoy-gateway --for=condition=Available --timeout=300s
kubectl -n "${TEG_NAMESPACE}" get pods

log "TEG is ready"
cat <<EOF
Next step - run the quickstart from the repo root:
  ./scenarios/00-quickstart/certs.sh
  kubectl apply -k scenarios/00-quickstart
  kubectl apply -f scenarios/00-quickstart/backend.yaml

Upgrade or change config : ./upgrade-chart.sh <version> or edit values/, then re-run this script
Uninstall                : helm uninstall ${TEG_RELEASE} -n ${TEG_NAMESPACE}
EOF
