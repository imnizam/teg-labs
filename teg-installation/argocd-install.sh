#!/usr/bin/env bash
# Install Argo CD into the current kubectl context, then log the argocd CLI in.
# Run this first, then ./teg-gitops-install.sh to deploy Tetrate Enterprise Gateway (TEG)
# through Argo CD. Same script as installation/argocd-install.sh; skip it if Argo CD is already installed.
#
# Usage:
#   ./argocd-install.sh                      # install + port-forward + CLI login
#   GITHUB_PAT=<token> ./argocd-install.sh   # also register the private Git repo
#
# Overridable settings (environment variables):
#   ARGOCD_VERSION    Argo CD release to install        (default v3.6.7)
#   ARGOCD_NAMESPACE  namespace for Argo CD             (default argocd)
#   ARGOCD_PORT       local port for the UI/API forward (default 8080)
#   ARGOCD_EXPOSE     portforward | loadbalancer        (default portforward)
#   REPO_URL          Git repo Argo CD reads from       (default the envoy-gateway repo)
#   GITHUB_USER       Git username for REPO_URL         (default imnizam)
#   GITHUB_PAT        GitHub personal access token; repo is registered only if set
#
# Safe to re-run: every step is idempotent.

set -euo pipefail

ARGOCD_VERSION="${ARGOCD_VERSION:-v3.6.7}"
ARGOCD_NAMESPACE="${ARGOCD_NAMESPACE:-argocd}"
ARGOCD_PORT="${ARGOCD_PORT:-8080}"
ARGOCD_EXPOSE="${ARGOCD_EXPOSE:-portforward}"
REPO_URL="${REPO_URL:-https://github.com/imnizam/envoy-gateway.git}"
GITHUB_USER="${GITHUB_USER:-imnizam}"
GITHUB_PAT="${GITHUB_PAT:-}"

MANIFEST_URL="https://raw.githubusercontent.com/argoproj/argo-cd/${ARGOCD_VERSION}/manifests/install.yaml"

log()  { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33mWARN: %s\033[0m\n' "$*" >&2; }
die()  { printf '\033[1;31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }

# --- 1. Prerequisites -------------------------------------------------------
log "Checking prerequisites"
command -v kubectl >/dev/null || die "kubectl not found"
if ! command -v argocd >/dev/null; then
  warn "argocd CLI not found; install it with 'brew install argocd'"
  warn "(or see https://argo-cd.readthedocs.io/en/stable/cli_installation/)"
  warn "Argo CD will still be installed, but CLI login and repo registration are skipped."
fi
kubectl cluster-info >/dev/null 2>&1 || die "cannot reach the cluster; check your kubeconfig"

CONTEXT="$(kubectl config current-context)"
echo "Cluster context : ${CONTEXT}"
echo "Argo CD version : ${ARGOCD_VERSION}"
echo "Namespace       : ${ARGOCD_NAMESPACE}"
if [[ -t 0 ]]; then
  read -r -p "Install Argo CD into '${CONTEXT}'? [y/N] " ans
  [[ "${ans}" =~ ^[Yy]$ ]] || die "aborted"
fi

# --- 2. Install Argo CD -----------------------------------------------------
log "Creating namespace ${ARGOCD_NAMESPACE}"
kubectl create namespace "${ARGOCD_NAMESPACE}" --dry-run=client -o yaml | kubectl apply -f -

log "Applying Argo CD ${ARGOCD_VERSION} manifests"
# Server-side apply: the Argo CD CRDs exceed the client-side
# last-applied-configuration annotation size limit.
kubectl apply -n "${ARGOCD_NAMESPACE}" --server-side --force-conflicts -f "${MANIFEST_URL}"

# --- 3. Wait until ready ----------------------------------------------------
log "Waiting for Argo CD components to become ready"
for d in argocd-server argocd-repo-server argocd-redis argocd-applicationset-controller \
         argocd-dex-server argocd-notifications-controller; do
  kubectl -n "${ARGOCD_NAMESPACE}" rollout status deployment/"${d}" --timeout=300s
done
kubectl -n "${ARGOCD_NAMESPACE}" rollout status statefulset/argocd-application-controller --timeout=300s

# --- 4. Initial admin password ----------------------------------------------
log "Reading the initial admin password"
ADMIN_PASSWORD=""
for _ in $(seq 1 30); do
  ADMIN_PASSWORD="$(kubectl -n "${ARGOCD_NAMESPACE}" get secret argocd-initial-admin-secret \
    -o jsonpath='{.data.password}' 2>/dev/null | base64 -d || true)"
  [[ -n "${ADMIN_PASSWORD}" ]] && break
  sleep 2
done
if [[ -z "${ADMIN_PASSWORD}" ]]; then
  warn "argocd-initial-admin-secret not found (it is deleted once you change the admin password)."
  warn "Log in with your existing admin password instead."
fi

# --- 5. Expose the API/UI ---------------------------------------------------
case "${ARGOCD_EXPOSE}" in
  loadbalancer)
    log "Exposing argocd-server as a LoadBalancer"
    kubectl -n "${ARGOCD_NAMESPACE}" patch svc argocd-server -p '{"spec":{"type":"LoadBalancer"}}'
    ARGOCD_SERVER=""
    for _ in $(seq 1 60); do
      ARGOCD_SERVER="$(kubectl -n "${ARGOCD_NAMESPACE}" get svc argocd-server \
        -o jsonpath='{.status.loadBalancer.ingress[0].hostname}{.status.loadBalancer.ingress[0].ip}')"
      [[ -n "${ARGOCD_SERVER}" ]] && break
      sleep 5
    done
    [[ -n "${ARGOCD_SERVER}" ]] || die "LoadBalancer address not assigned after 5 minutes"
    ;;
  portforward)
    log "Port-forwarding argocd-server to localhost:${ARGOCD_PORT}"
    if lsof -iTCP:"${ARGOCD_PORT}" -sTCP:LISTEN >/dev/null 2>&1; then
      warn "localhost:${ARGOCD_PORT} is already in use; assuming an existing port-forward"
    else
      nohup kubectl -n "${ARGOCD_NAMESPACE}" port-forward svc/argocd-server \
        "${ARGOCD_PORT}":443 >/tmp/argocd-port-forward.log 2>&1 &
      echo "port-forward PID $! (log: /tmp/argocd-port-forward.log; stop with: kill $!)"
      sleep 3
    fi
    ARGOCD_SERVER="localhost:${ARGOCD_PORT}"
    ;;
  *) die "ARGOCD_EXPOSE must be 'portforward' or 'loadbalancer'" ;;
esac

# --- 6. CLI login and repo registration -------------------------------------
if command -v argocd >/dev/null && [[ -n "${ADMIN_PASSWORD}" ]]; then
  log "Logging the argocd CLI in to ${ARGOCD_SERVER}"
  argocd login "${ARGOCD_SERVER}" --username admin --password "${ADMIN_PASSWORD}" --insecure --grpc-web

  if [[ -n "${GITHUB_PAT}" ]]; then
    log "Registering repo ${REPO_URL}"
    argocd repo add "${REPO_URL}" --username "${GITHUB_USER}" --password "${GITHUB_PAT}" --upsert
  else
    echo "GITHUB_PAT not set: skipping repo registration (not needed if the repo is public)."
  fi
fi

# --- 7. Summary --------------------------------------------------------------
log "Argo CD is ready"
cat <<EOF
  UI        : https://${ARGOCD_SERVER}   (self-signed certificate)
  Username  : admin
  Password  : ${ADMIN_PASSWORD:-<unchanged existing password>}

  Change the admin password : argocd account update-password
  Then delete the bootstrap secret:
    kubectl -n ${ARGOCD_NAMESPACE} delete secret argocd-initial-admin-secret

Next step - deploy Tetrate Enterprise Gateway through Argo CD:
  ./teg-gitops-install.sh                      # community edition
  TEG_EDITION=enterprise TEG_USER=... TEG_PASS=... ./teg-gitops-install.sh
  argocd app sync teg-gitops
EOF
