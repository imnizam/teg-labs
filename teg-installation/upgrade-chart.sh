#!/usr/bin/env bash
# Replace the vendored TEG Helm chart (charts/teg-envoy-gateway-helm) with another version.
# This only changes files in this repo; it does not touch any cluster.
#
# Usage:
#   ./upgrade-chart.sh v1.11.0      # the leading 'v' is optional
#
# After it finishes:
#   1. Update the image tags in values/enterprise.yaml and values/fips.yaml from
#      https://docs.tetrate.io/envoy-gateway/installation/editions (they don't follow the chart version exactly).
#   2. Roll out with the install method the cluster uses:
#        Argo CD : commit + push, then 'argocd app sync teg-gitops'
#        Helm    : ./teg-helm-install.sh  (with the same TEG_EDITION)

set -euo pipefail

CHART_REPO="oci://docker.io/tetrate/teg-envoy-gateway-helm"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHART_DIR="${SCRIPT_DIR}/charts/teg-envoy-gateway-helm"

log() { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
die() { printf '\033[1;31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }

[[ $# -eq 1 ]] || die "usage: $0 <teg-version>   e.g. $0 v1.11.0"
VERSION="v${1#v}"
command -v helm >/dev/null || die "helm not found (brew install helm)"

CURRENT="$(awk '/^version:/{print $2}' "${CHART_DIR}/Chart.yaml" 2>/dev/null || echo none)"
echo "Current chart : ${CURRENT}"
echo "Target chart  : ${VERSION}"
[[ "${CURRENT}" != "${VERSION}" ]] || { echo "Already at ${VERSION}; nothing to do."; exit 0; }

TMP="$(mktemp -d)"
trap 'rm -rf "${TMP}"' EXIT

# --- 1. Download -------------------------------------------------------------
log "Pulling ${CHART_REPO}:${VERSION}"
helm pull "${CHART_REPO}" --version "${VERSION}" --untar --untardir "${TMP}" \
  || die "could not pull ${VERSION}; check the version at https://docs.tetrate.io/envoy-gateway/"

PULLED="$(awk '/^version:/{print $2}' "${TMP}/teg-envoy-gateway-helm/Chart.yaml")"
[[ "${PULLED}" == "${VERSION}" ]] || die "pulled chart reports version ${PULLED}, expected ${VERSION}"

# --- 2. Check it renders with our settings, for every edition ----------------
# Same override as teg-gitops-install.sh / teg-helm-install.sh.
for values in "" values/enterprise.yaml values/fips.yaml; do
  log "Checking the new chart renders (edition values: ${values:-community defaults})"
  args=()
  [[ -n "${values}" ]] && args=(--values "${SCRIPT_DIR}/${values}")
  helm template teg "${TMP}/teg-envoy-gateway-helm" --namespace envoy-gateway-system \
    ${args[@]+"${args[@]}"} \
    --set gateway-helm.config.envoyGateway.provider.kubernetes.deploy.type=GatewayNamespace >/dev/null \
    || die "new chart does not render with ${values:-community defaults}; chart left unchanged"
done

# --- 3. Replace --------------------------------------------------------------
log "Replacing ${CHART_DIR}"
rm -rf "${CHART_DIR}"
mkdir -p "$(dirname "${CHART_DIR}")"
mv "${TMP}/teg-envoy-gateway-helm" "${CHART_DIR}"

if git -C "${SCRIPT_DIR}" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  echo "Changed files:"
  git -C "${SCRIPT_DIR}" status --short -- "${CHART_DIR}" | head -20
fi

# --- 4. Next steps -----------------------------------------------------------
log "Chart updated: ${CURRENT} -> ${VERSION}"
cat <<EOF
Before rolling out:
  - Read the TEG release notes for breaking changes.
  - Update the image tags in values/enterprise.yaml and values/fips.yaml from
    https://docs.tetrate.io/envoy-gateway/installation/editions
    (community needs nothing: its images come from the chart defaults).

Roll out with the install method the cluster uses:
  Argo CD : git add charts values && git commit -m "Upgrade TEG chart to ${VERSION}" && git push
            argocd app sync teg-gitops
  Helm    : TEG_EDITION=<edition> ./teg-helm-install.sh      (also applies the updated CRDs)
EOF
