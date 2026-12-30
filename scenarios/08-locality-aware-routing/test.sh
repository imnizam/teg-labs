#!/usr/bin/env bash
# Scenario 08 - locality-aware routing and zone failover: automated checks.
# Requests are sent to each zone's Envoy replica directly (port-forward), so we
# know which zone the request entered and can see which zone served it.
set -uo pipefail
cd "$(dirname "$0")"; . ../common/lib.sh
H=locality.api-gateway.demo

step "0. Setup: one Envoy per zone, 2 backends per zone"
zone_of_node() { kubectl get node "$1" -o jsonpath='{.metadata.labels.topology\.kubernetes\.io/zone}'; }
read -r ZONE_A ZONE_B < <(kubectl get nodes -o jsonpath='{range .items[*]}{.metadata.labels.topology\.kubernetes\.io/zone}{"\n"}{end}' | sort -u | head -2 | xargs)
for p in $(kubectl -n platform get pods -l gateway.envoyproxy.io/owning-gateway-name=eg -o jsonpath='{.items[*].metadata.name}'); do
  z=$(zone_of_node "$(kubectl -n platform get pod "$p" -o jsonpath='{.spec.nodeName}')")
  [[ "$z" == "$ZONE_A" ]] && ENVOY_A=$p; [[ "$z" == "$ZONE_B" ]] && ENVOY_B=$p
done
[[ -n "${ENVOY_A:-}" && -n "${ENVOY_B:-}" ]] || { echo "Need one Envoy replica in each of ${ZONE_A}, ${ZONE_B}" >&2; exit 1; }
note "Envoy in ${ZONE_A}: ${ENVOY_A}   Envoy in ${ZONE_B}: ${ENVOY_B}"
why "Envoy in ${ZONE_A} on local port 18443"
cmd kubectl -n platform port-forward "pod/${ENVOY_A}" 18443:10443 '&'
kubectl -n platform port-forward "pod/${ENVOY_A}" 18443:10443 >/dev/null 2>&1 & PFA=$!
why "Envoy in ${ZONE_B} on local port 18444"
cmd kubectl -n platform port-forward "pod/${ENVOY_B}" 18444:10443 '&'
kubectl -n platform port-forward "pod/${ENVOY_B}" 18444:10443 >/dev/null 2>&1 & PFB=$!
trap 'kill $PFA $PFB 2>/dev/null; kubectl -n locality-demo scale deploy/echo-zone-a --replicas=2 >/dev/null' EXIT INT TERM PIPE
# Start from a known state: 2 backends in each zone.
why "Start with 2 backends in each zone"
run kubectl -n locality-demo scale deploy/echo-zone-a deploy/echo-zone-b --replicas=2
kubectl -n locality-demo rollout status deploy/echo-zone-a --timeout=120s >/dev/null
kubectl -n locality-demo rollout status deploy/echo-zone-b --timeout=120s >/dev/null
backends() { why "Backend pods with the zone of their node"; cmd kubectl -n locality-demo get pods -o custom-columns=POD:.metadata.name,NODE:.spec.nodeName '| + node zone'
  kubectl -n locality-demo get pods -o custom-columns=POD:.metadata.name,NODE:.spec.nodeName --no-headers | while read -r p n; do echo "$p  $n  $(zone_of_node "$n")"; done | out; }
backends
sleep 3

# served PORT N [PATH] -> which backend groups answered N requests, e.g. "20 echo-zone-a"
served() { local urls=(); for _ in $(seq "$2"); do urls+=("https://$H${3:-/}"); done
  cmd curl --connect-to "$H:443:127.0.0.1:$1" "https://$H${3:-/}" '| jq .pod'; note "x $2, via port $1 = Envoy in $([[ $1 == 18443 ]] && echo "$ZONE_A" || echo "$ZONE_B")"
  curl -s --max-time 60 --cacert "${CA_CERT}" --connect-to "$H:443:127.0.0.1:$1" "${urls[@]}" \
    | grep -o '"pod": *"[^"]*"' | cut -d'"' -f4 | sed -E 's/-[a-z0-9]+-[a-z0-9]+$//' | sort | uniq -c | xargs; }

step "1. Baseline (no zone-aware policy): traffic crosses zones"
why "The route without zone awareness, through the ${ZONE_A} Envoy"
B=$(served 18443 20 /baseline)
show "$B"
check "20 /baseline requests entering ${ZONE_A} reach both zones" yes "$([[ "$B" == *echo-zone-a* && "$B" == *echo-zone-b* ]] && echo yes || echo "no ($B)")"

step "2. Each zone's Envoy prefers backends in its own zone"
why "The zone-aware load-balancing policy"
run kubectl -n locality-demo get backendtrafficpolicy -o jsonpath='{range .items[*]}{.metadata.name}{": "}{.spec.loadBalancer}{"\n"}{end}'
why "Through the ${ZONE_A} Envoy"
check "20 requests entering ${ZONE_A}" "20 echo-zone-a" "$(served 18443 20)"
why "Through the ${ZONE_B} Envoy"
check "20 requests entering ${ZONE_B}" "20 echo-zone-b" "$(served 18444 20)"

step "3. Zone failover: all backends in ${ZONE_A} go away"
why "Remove all backends in ${ZONE_A} (zone outage)"
run kubectl -n locality-demo scale deploy/echo-zone-a --replicas=0
kubectl -n locality-demo wait --for=delete pod -l zone=a --timeout=90s >/dev/null 2>&1
backends
sleep 3
why "The ${ZONE_A} Envoy now has no local backends"
check "20 requests entering ${ZONE_A} fail over to ${ZONE_B}" "20 echo-zone-b" "$(served 18443 20)"
why "The ${ZONE_B} Envoy should not notice"
check "20 requests entering ${ZONE_B} unaffected" "20 echo-zone-b" "$(served 18444 20)"

step "4. Recovery: ${ZONE_A} backends return, traffic goes local again"
why "Bring the ${ZONE_A} backends back"
run kubectl -n locality-demo scale deploy/echo-zone-a --replicas=2
why "Wait until they are ready"
run kubectl -n locality-demo rollout status deploy/echo-zone-a --timeout=120s
sleep 5
why "Through the ${ZONE_A} Envoy again"
check "20 requests entering ${ZONE_A}" "20 echo-zone-a" "$(served 18443 20)"

summary
