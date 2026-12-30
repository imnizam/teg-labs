#!/usr/bin/env bash
# Scenario 05 - Global rate limiting with TEG's built-in rate limiter and Redis: automated checks.
set -uo pipefail
cd "$(dirname "$0")"; . ../common/lib.sh
H=ratelimit.api-gateway.demo
RUN="run-$(date +%s)"          # own buckets for this run (x-run-id is a Distinct selector)
MASK_VARS=""
TEG=envoy-gateway-system
redis() { kubectl -n $TEG exec deploy/teg-redis -- redis-cli --tls --cacert /certs/ca.crt --cert /certs/tls.crt --key /certs/tls.key "$@" 2>/dev/null; }
statuses() { local n="$1"; shift; for _ in $(seq "$n"); do _hcurl $H "$@" -o /dev/null -w '%{http_code}\n'; done; }
# Limits use fixed one-minute windows that start at :00. A step that runs across
# the minute boundary sees a fresh bucket halfway, so wait if the minute is nearly over.
fresh_window() { local sec=$((10#$(date +%S))); (( sec > 40 )) && { note "waiting $((61 - sec)) s for the next one-minute window"; sleep $((61 - sec)); }; return 0; }
tally() { echo "$1" | sort | uniq -c | awk '{printf "%s x %s  ", $1, $2}'; }

step "0. TEG's rate-limit service and Redis are running, the policies are accepted"
why "envoy-ratelimit (created by Envoy Gateway from TEG's config) and teg-redis (TEG chart)"
run kubectl -n $TEG get deploy envoy-ratelimit teg-redis
check "envoy-ratelimit available" 1 "$(kubectl -n $TEG get deploy envoy-ratelimit -o jsonpath='{.status.availableReplicas}')"
check "teg-redis available" 1 "$(kubectl -n $TEG get deploy teg-redis -o jsonpath='{.status.availableReplicas}')"
why "Where the rate limiter keeps its counters (TEG config, TLS to Redis)"
run kubectl -n $TEG get deploy envoy-ratelimit -o 'jsonpath={range .spec.template.spec.containers[0].env[?(@.name=="REDIS_URL")]}{.name}={.value}{"\n"}{end}{range .spec.template.spec.containers[0].env[?(@.name=="REDIS_TLS")]}{.name}={.value}{end}'
why "All three BackendTrafficPolicies accepted?"
run kubectl -n ratelimit-demo get backendtrafficpolicy -o 'jsonpath={range .items[*]}{.metadata.name}{"  Accepted="}{.status.ancestors[0].conditions[?(@.type=="Accepted")].status}{"\n"}{end}'
check "policies accepted" "True True True" "$(kubectl -n ratelimit-demo get backendtrafficpolicy -o jsonpath='{.items[*].status.ancestors[0].conditions[?(@.type=="Accepted")].status}')"

step "1. Per-user limit: 3 requests per minute for each x-user-id"
fresh_window
note "what the client sees on the 1st and the 4th request:"
why "alice, request 1: allowed, with the rate-limit headers"
RESP_HEADERS='x-ratelimit-.*|x-envoy-ratelimited' RESP_LINES=6 resp $H /user -H 'x-user-id: alice' -H "x-run-id: ${RUN}"
statuses 2 /user -H 'x-user-id: alice' -H "x-run-id: ${RUN}" >/dev/null
why "alice, request 4: over the limit"
RESP_HEADERS='x-ratelimit-.*|x-envoy-ratelimited' RESP_LINES=6 resp $H /user -H 'x-user-id: alice' -H "x-run-id: ${RUN}"
check "alice request 4" 429 "$(code $H /user -H 'x-user-id: alice' -H "x-run-id: ${RUN}")"
why "bob has his own bucket"
B=$(statuses 3 /user -H 'x-user-id: bob' -H "x-run-id: ${RUN}")
show "$(tally "$B")"
check "bob: 3 requests allowed" 3 "$(echo "$B" | grep -c '^200$')"

step "2. Plans: x-plan gold = 10/min, free = 2/min"
fresh_window
why "12 requests on the gold plan"
G=$(statuses 12 /plan -H 'x-plan: gold' -H "x-run-id: ${RUN}")
show "$(tally "$G")"
check "gold: allowed" 10 "$(echo "$G" | grep -c '^200$')"
check "gold: limited" 2 "$(echo "$G" | grep -c '^429$')"
why "5 requests on the free plan"
F=$(statuses 5 /plan -H 'x-plan: free' -H "x-run-id: ${RUN}")
show "$(tally "$F")"
check "free: allowed" 2 "$(echo "$F" | grep -c '^200$')"
why "No x-plan header: matches no rule, so no limit"
N=$(statuses 12 /plan -H "x-run-id: ${RUN}")
show "$(tally "$N")"
check "no plan: 12 of 12 allowed" 12 "$(echo "$N" | grep -c '^200$')"

step "3. One limit across all Envoy replicas (5/min, counted in Redis)"
fresh_window
mapfile -t PODS < <(kubectl -n platform get pods -l gateway.envoyproxy.io/owning-gateway-name=eg -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}')
why "The shared Gateway's Envoy replicas"
show "$(printf '%s\n' "${PODS[@]}")"
note "send 3 requests to each replica directly (port-forward), 6 in total"
for i in 0 1; do kubectl -n platform port-forward "pod/${PODS[$i]}" "$((18450 + i)):10443" >/dev/null 2>&1 & done
trap 'kill $(jobs -p) 2>/dev/null' EXIT
sleep 3
one() { curl -s -o /dev/null -w '%{http_code}\n' --max-time 10 --cacert "${CA_CERT}" --connect-to "$H:443:127.0.0.1:$1" -H "x-run-id: ${RUN}" "https://$H/shared"; }
cmd curl --connect-to "$H:443:127.0.0.1:18450" "https://$H/shared" '# x3, replica 1'
R1=$(one 18450; one 18450; one 18450)
show "$(tally "$R1")"
cmd curl --connect-to "$H:443:127.0.0.1:18451" "https://$H/shared" '# x3, replica 2'
R2=$(one 18451; one 18451; one 18451)
show "$(tally "$R2")"
check "allowed in total across both replicas" 5 "$(printf '%s\n%s\n' "$R1" "$R2" | grep -c '^200$')"
check "6th request (on replica 2) limited" 429 "$(echo "$R2" | tail -1)"

step "4. The counters live in TEG's Redis"
why "Rate-limit keys of this run in teg-redis (one per bucket)"
cmd kubectl -n $TEG exec deploy/teg-redis -- redis-cli --tls ... --scan --pattern "*${RUN}*"
KEYS=$(redis --scan --pattern "*${RUN}*")
show "$(echo "$KEYS" | sed -E 's#^.*/match/0/##' )"
check "keys for this run in Redis" yes "$([[ $(echo "$KEYS" | grep -c .) -ge 4 ]] && echo yes || echo "no ($(echo "$KEYS" | grep -c .))")"

summary
