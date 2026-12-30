#!/usr/bin/env bash
# Deploy scenario 02. The /client-ip rule sends requests from CLIENT_IP
# (default: your current public IP) to v2.
#   CLIENT_IP=203.0.113.7 ./deploy.sh           # one address
#   CLIENT_IP_REGEX='203\.0\.113\..*' ./deploy.sh  # any regex (RE2)
set -euo pipefail
cd "$(dirname "$0")"
CLIENT_IP="${CLIENT_IP:-$(curl -s https://checkip.amazonaws.com)}"
CLIENT_IP_REGEX="${CLIENT_IP_REGEX:-${CLIENT_IP//./\\.}}"
echo "Client-IP rule regex: ${CLIENT_IP_REGEX}"
# Escape backslashes and '|' for the sed replacement.
REPL=$(printf '%s' "${CLIENT_IP_REGEX}" | sed -e 's/[\\|&]/\\&/g')
sed "s|CLIENT_IP_REGEX|${REPL}|" app.yaml | kubectl apply -f -
kubectl -n routing-demo rollout status deploy/echo-v1 --timeout=120s
kubectl -n routing-demo rollout status deploy/echo-v2 --timeout=120s
