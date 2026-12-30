#!/usr/bin/env bash
# Deploy scenario 08, pinning the two backend groups to the cluster's first two zones.
set -euo pipefail
cd "$(dirname "$0")"
read -r ZONE_A ZONE_B < <(kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.labels.topology\.kubernetes\.io/zone}{"\n"}{end}' | sort -u | head -2 | xargs)
[[ -n "${ZONE_B:-}" ]] || { echo "Need nodes in at least two zones" >&2; exit 1; }
echo "Zone a = ${ZONE_A}, zone b = ${ZONE_B}"
sed -e "s/ZONE_A/${ZONE_A}/" -e "s/ZONE_B/${ZONE_B}/" app.yaml | kubectl apply -f -
kubectl -n locality-demo rollout status deploy/echo-zone-a --timeout=120s
kubectl -n locality-demo rollout status deploy/echo-zone-b --timeout=120s
