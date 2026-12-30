#!/usr/bin/env bash
# Scenario 09 - priority-based failover: automated checks.
set -uo pipefail
cd "$(dirname "$0")"; . ../common/lib.sh
H=failover.api-gateway.demo
restore() {
  kubectl -n failover-demo set env deploy/primary HTTP_PORT- >/dev/null
  kubectl -n failover-demo set env deploy/secondary HTTP_PORT- >/dev/null
}
trap restore EXIT INT TERM PIPE

# served N -> status codes and backend tiers for N requests, e.g. "20 primary"
served() { local urls=(); for _ in $(seq "$1"); do urls+=("https://$H/"); done
  cmd curl "https://$H/" '| jq .pod'; note "x $1 on one connection; result = count per tier (errors counted too)"
  curl -s --max-time 90 --cacert "${CA_CERT}" --connect-to "$H:443:${GATEWAY_HOST}:443" "${urls[@]}" \
    | grep -o '"pod": *"[^"]*"\|upstream connect error\|no healthy upstream' | sed -E 's/"pod": *"//; s/"$//; s/-[a-z0-9]+-[a-z0-9]+$//' | sort | uniq -c | xargs; }
wait_ready() { kubectl -n failover-demo rollout status "deploy/$1" --timeout=120s >/dev/null; }
# break_tier / fix_tier DEPLOY: make the app listen on the wrong port (pods stay Ready) / undo
break_tier() { why "Make $1 listen on the wrong port: pods stay Ready but refuse connections"; run kubectl -n failover-demo set env "deploy/$1" HTTP_PORT=5000; wait_ready "$1"; }
fix_tier()   { why "Restore $1"; run kubectl -n failover-demo set env "deploy/$1" HTTP_PORT-;    wait_ready "$1"; }

step "0. Envoy config: one cluster, endpoints carry priorities 0/1/2"
why "Backend pods and their IPs, to match against Envoy's endpoints"
run kubectl -n failover-demo get pods -o custom-columns=POD:.metadata.name,IP:.status.podIP
P=$(kubectl -n platform get pods -l gateway.envoyproxy.io/owning-gateway-name=eg -o jsonpath='{.items[0].metadata.name}')
why "Reach one Envoy's admin API"
cmd kubectl -n platform port-forward "pod/$P" 19001:19000 '&'
kubectl -n platform port-forward "pod/$P" 19001:19000 >/dev/null 2>&1 & PF=$!; sleep 3
why "Priority Envoy assigned to each endpoint"
cmd curl -s localhost:19001/clusters "| grep 'failover-demo/failover/rule/0::.*::priority::'"
CL=$(curl -s localhost:19001/clusters | grep '^httproute/failover-demo/failover/rule/0::.*::priority::')
show "$(echo "$CL" | sed 's/^[^:]*:://')"
PRIOS=$(echo "$CL" | awk -F'::' '{print $NF}' | sort | xargs)
kill $PF 2>/dev/null
check "endpoint priorities (primary x2, secondary, tertiary)" "0 0 1 2" "$PRIOS"

step "1. Normal operation: everything goes to priority 0"
why "20 requests with every tier healthy"
check "20 requests" "20 primary" "$(served 20)"

step "2. Primary becomes unhealthy (pods Ready, but refuse connections)"
break_tier primary
note "sleep 6   (> 2 failed active health checks at 2 s)"; sleep 6
why "30 requests with primary broken"
R=$(served 30)
show "$R"
check "traffic fails over to priority 1, no client errors" yes "$([[ "$R" == "30 secondary" ]] && echo yes || echo "no ($R)")"
why "20 more requests"
check "steady state after ejection" "20 secondary" "$(served 20)"

step "3. Secondary becomes unhealthy too"
# Note: break the tier, don't scale it to 0. In Envoy Gateway v1.10.1 a backendRef
# with zero endpoints makes the route fall back to a weighted split (see README).
break_tier secondary; sleep 6
why "20 requests with primary and secondary broken"
check "20 requests go to priority 2" "20 tertiary" "$(served 20)"

step "4. Recovery: higher priorities take traffic back"
fix_tier secondary; sleep 5
why "20 requests with secondary healthy again"
check "secondary back (primary still broken)" "20 secondary" "$(served 20)"
fix_tier primary; sleep 5
why "20 requests with every tier healthy again"
check "primary healthy again" "20 primary" "$(served 20)"

summary
