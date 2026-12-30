#!/usr/bin/env bash
# Scenario 20 - Fault injection (BackendTrafficPolicy faultInjection): automated checks.
set -uo pipefail
cd "$(dirname "$0")"; . ../common/lib.sh
H=chaos.api-gateway.demo
secs() { _hcurl $H "$@" -o /dev/null -w '%{http_code} %{time_total}'; }   # "status seconds"
ge() { awk -v a="$1" -v b="$2" 'BEGIN{print (a>=b)?"yes":"no"}'; }
lt() { awk -v a="$1" -v b="$2" 'BEGIN{print (a<b)?"yes":"no"}'; }

step "0. Policies accepted"
why "The three fault policies"
run kubectl -n chaos-demo get backendtrafficpolicy -o 'jsonpath={range .items[*]}{.metadata.name}{": "}{.spec.faultInjection}{"  Accepted="}{.status.ancestors[0].conditions[?(@.type=="Accepted")].status}{"\n"}{end}'
check "policies accepted" "True True True" "$(kubectl -n chaos-demo get backendtrafficpolicy -o jsonpath='{.items[*].status.ancestors[0].conditions[?(@.type=="Accepted")].status}')"

step "1. Abort: 50 % of requests fail with 503"
why "40 requests"
cmd for i in 1..40: curl -o /dev/null -w '%{http_code}' "https://$H/abort"
R=$(for _ in $(seq 40); do _hcurl $H /abort -o /dev/null -w '%{http_code}\n'; done)
show "$(echo "$R" | sort | uniq -c | awk '{printf "%s x %s  ", $1, $2}')"
F=$(echo "$R" | grep -c '^503$')
check "between 10 and 30 of 40 aborted (expect ~20)" yes "$([[ $F -ge 10 && $F -le 30 ]] && echo yes || echo "no ($F)")"
check "the rest reached the backend" 40 "$(( F + $(echo "$R" | grep -c '^200$') ))"
note "an aborted request never reaches the backend; Envoy answers itself:"
why "Show one aborted response"
for _ in $(seq 10); do B=$(_hcurl $H /abort -w ' [%{http_code}]'); [[ "$B" == *"[503]" ]] && break; done
cmd curl "https://$H/abort"
show "$B"
check "abort body" "fault filter abort [503]" "$B"

step "2. Delay: every request waits 2 s"
why "Baseline without faults"
S=$(secs /steady); show "$S s"
check "steady route answers under 1.5 s" yes "$(lt "${S#* }" 1.5)"
why "Delayed route"
D=$(secs /delay); show "$D s"
check "delayed route: 200" 200 "${D% *}"
check "delayed route takes at least 2 s" yes "$(ge "${D#* }" 2)"

step "3. Route timeout (1 s) against slow backends and injected delays"
why "Backend itself slow (echo waits 3 s): the route timeout answers 504 after 1 s"
T=$(secs '/timeout?delay=3s'); show "$T s"
check "slow backend: 504" 504 "${T% *}"
check "504 arrives in under 2 s" yes "$(lt "${T#* }" 2)"
note "the injected 3 s delay runs before the router starts the timeout, so it is not cut short:"
why "Route /timeout-fault: same 1 s timeout, plus an injected 3 s delay"
I=$(secs /timeout-fault); show "$I s"
check "injected delay: still 200" 200 "${I% *}"
check "injected delay: at least 3 s" yes "$(ge "${I#* }" 3)"

summary
