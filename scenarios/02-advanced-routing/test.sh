#!/usr/bin/env bash
# Scenario 02 - advanced routing: automated checks.
set -uo pipefail
cd "$(dirname "$0")"; . ../common/lib.sh
H=tls.api-gateway.demo
# version HOST PATH [curl args] -> "echo-v1" / "echo-v2" (deployment of the pod that answered)
version() { local b; b=$(hcurl "$@"); show "$(echo "$b" | jq -c '{pod, path} + (if (.path|startswith("/client-ip")) then {"X-Envoy-External-Address": .headers["X-Envoy-External-Address"][0], "X-Forwarded-For": .headers["X-Forwarded-For"][0]} else {} end)' 2>/dev/null || echo "$b")"
  echo "$b" | jq -r '.pod // "none"' | sed -E 's/-[a-z0-9]+-[a-z0-9]+$//'; }

step "1. Path based routing"
why "Path /v1/... should go to echo-v1"
check "/v1/users -> v1" echo-v1 "$(version $H /v1/users)"
why "Path /v2/... should go to echo-v2"
check "/v2/users -> v2" echo-v2 "$(version $H /v2/users)"

step "2. Header based routing"
why "No x-version header: the default rule sends it to v1"
check "/header (no header) -> v1"   echo-v1 "$(version $H /header)"
why "x-version: v2 matches the header rule"
check "/header x-version: v2 -> v2" echo-v2 "$(version $H /header -H 'x-version: v2')"
why "Unknown header value falls back to v1"
check "/header x-version: v3 -> v1" echo-v1 "$(version $H /header -H 'x-version: v3')"

step "3. Session based routing (sticky sessions)"
why "15 requests without a cookie: which pods answer?"
cmd for i in 1..15: curl https://$H/session '| jq .pod'
SPREAD=$(for _ in $(seq 15); do _hcurl $H /session | jq -r .pod; done | sort | uniq -c)
show "$SPREAD"
NOCOOKIE=$(echo "$SPREAD" | wc -l | tr -d ' ')
check "without a cookie, requests spread over several v1 pods" yes "$([[ $NOCOOKIE -gt 1 ]] && echo yes || echo "no ($NOCOOKIE pod)")"
why "Look for the session cookie the Gateway sets"
HDRS=$(hcurl $H /session -D - -o /dev/null | tr -d '\r')
show "$(echo "$HDRS" | grep -iE '^(HTTP|set-cookie)')"
COOKIE=$(echo "$HDRS" | awk -F'[: ;]+' 'tolower($1)=="set-cookie"{print $2; exit}')
check "first response sets the session cookie" routing-session "${COOKIE%%=*}"
why "Same 15 requests, now sending the cookie back"
cmd for i in 1..15: curl -H "Cookie: ${COOKIE:0:40}..." https://$H/session '| jq .pod'
STICKY=$(for _ in $(seq 15); do _hcurl $H /session -H "Cookie: ${COOKIE}" | jq -r .pod; done | sort | uniq -c)
show "$STICKY"
check "with the cookie, 15 requests hit one pod" 1 "$(echo "$STICKY" | wc -l | tr -d ' ')"

step "4. Client IP based routing"
why "Show which client IP the route sends to v2"
cmd kubectl -n routing-demo get httproute routing -o json "| jq -c '.. | .headers? // empty'"
show "$(kubectl -n routing-demo get httproute routing -o json | jq -c '.spec.rules[].matches[]?.headers? // empty | select(.[0].name=="x-envoy-external-address")')"
why "Request from this machine's public IP"
check "from this machine's IP -> v2" echo-v2 "$(version $H /client-ip)"
why "Try to fake the client IP with the X-Envoy-External-Address header"
check "spoofed X-Envoy-External-Address is ignored -> v2" echo-v2 "$(version $H /client-ip -H 'X-Envoy-External-Address: 9.9.9.9')"
why "Try to fake the client IP with X-Forwarded-For"
check "spoofed X-Forwarded-For is ignored -> v2" echo-v2 "$(version $H /client-ip -H 'X-Forwarded-For: 9.9.9.9')"
# A client with a different IP: a pod in the cluster (egress via the VPC NAT gateway).
why "Same request from a pod in the cluster, which has a different public IP"
cmd kubectl run routing-test-client -n routing-demo --rm -i --restart=Never --image=curlimages/curl:8.11.1 -- -sk --connect-to "$H:443:${GATEWAY_HOST}:443" "https://$H/client-ip"
OUT=$(kubectl run routing-test-client -n routing-demo --rm -i --restart=Never --quiet \
  --image=curlimages/curl:8.11.1 -- -sk --max-time 10 --connect-to "$H:443:${GATEWAY_HOST}:443" "https://$H/client-ip" 2>/dev/null)
show "$(echo "$OUT" | tr -d '\n ' | grep -oE '"(pod|X-Envoy-External-Address)":\[?"[^"]*"' | head -2 | tr -d '[')"
OTHER=$(echo "$OUT" | grep -o '"pod": *"[^"]*"' | head -1 | cut -d'"' -f4 | sed -E 's/-[a-z0-9]+-[a-z0-9]+$//')
check "from another IP (in-cluster pod via NAT) -> v1" echo-v1 "$OTHER"

summary
