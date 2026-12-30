#!/usr/bin/env bash
# Scenario 07 - circuit breaker and outlier detection: automated checks.
# Traffic goes to ONE Envoy replica through a port-forward, because both the
# circuit-breaker counters and outlier ejections are kept per Envoy replica.
set -uo pipefail
cd "$(dirname "$0")"; . ../common/lib.sh
H=resilience.api-gateway.demo

POD=$(kubectl -n platform get pods -l gateway.envoyproxy.io/owning-gateway-name=eg -o jsonpath='{.items[0].metadata.name}')
why "Talk to one Envoy replica directly (HTTPS and admin ports)"
cmd kubectl -n platform port-forward "pod/${POD}" 18443:10443 19000:19000 '&'
note "18443 = this Envoy's HTTPS listener, 19000 = its admin API (stats, clusters)"
kubectl -n platform port-forward "pod/${POD}" 18443:10443 19000:19000 >/dev/null 2>&1 & PF=$!
trap 'kill $PF 2>/dev/null' EXIT
sleep 3
LOCAL="--connect-to $H:443:127.0.0.1:18443"
one() { curl -s -o /dev/null -w '%{http_code}\n' --max-time 20 --cacert "${CA_CERT}" --connect-to "$H:443:127.0.0.1:18443" "https://$H$1"; }
export -f one; export H CA_CERT
# many PATH N: N sequential requests on one reused connection, one status per line
many() { local urls=(); for _ in $(seq "$2"); do urls+=(-o /dev/null "https://$H$1"); done
  cmd curl $LOCAL -w '%{http_code}\n' -o /dev/null "https://$H$1" -o /dev/null "https://$H$1" ...; note "$2 sequential requests on one connection"
  curl -s --max-time 60 --cacert "${CA_CERT}" --connect-to "$H:443:127.0.0.1:18443" -w '%{http_code}\n' "${urls[@]}"; }
stat() { curl -s "localhost:19000/stats?filter=$1" | awk -F': ' '{s+=$2} END{print s+0}'; }
count() { grep -c "^$1$" || true; }
tally() { echo "$1" | sort | uniq -c | awk '{printf "%s x %s  ", $1, $2}'; }

step "1. Circuit breaker: 20 concurrent slow requests (3 s each), limit 5 in flight"
OVERFLOW_BEFORE=$(stat 'httproute/resilience-demo/cb/.*upstream_rq_.*overflow$')
why "20 slow requests at once; only 5 may be in flight"
cmd seq 20 '| xargs -P 20 -I{}' curl $LOCAL -o /dev/null -w '%{http_code}' "https://$H/cb?delay=3s"
RESULTS=$(seq 20 | xargs -P 20 -I{} bash -c 'one "/cb?delay=3s"')
show "$(tally "$RESULTS")"
check "requests let through" 5 "$(echo "$RESULTS" | count 200)"
check "requests rejected fast with 503" 15 "$(echo "$RESULTS" | count 503)"
why "Envoy's counters of requests rejected by the circuit breaker"
cmd curl -s "localhost:19000/stats?filter=httproute/resilience-demo/cb/.*upstream_rq_.*overflow$"
show "$(curl -s 'localhost:19000/stats?filter=httproute/resilience-demo/cb/.*upstream_rq_.*overflow$')"
check "Envoy overflow counter grew by 15" 15 "$(( $(stat 'httproute/resilience-demo/cb/.*upstream_rq_.*overflow$') - OVERFLOW_BEFORE ))"
# While 6 slow requests occupy the circuit, look at what a rejected client gets.
note "6 slow requests in the background fill the circuit; meanwhile one more request:"
for _ in $(seq 6); do one "/cb?delay=4s" >/dev/null & done; sleep 1.5
why "One more request while the circuit is full"
cmd curl $LOCAL -i "https://$H/cb"
FULL=$(curl -s -i --max-time 5 --cacert "${CA_CERT}" --connect-to "$H:443:127.0.0.1:18443" "https://$H/cb" | tr -d '\r')
show "$(echo "$FULL" | grep -E '^HTTP/'; echo "$FULL" | sed '1,/^$/d')"
BODY=$(echo "$FULL" | sed '1,/^$/d')
check "rejection body names the reason" "reset reason: overflow" "${BODY##*. }"
sleep 4
why "A normal request once the burst is over"
cmd curl $LOCAL -o /dev/null -w '%{http_code}' "https://$H/cb"
check "after the burst, normal requests succeed" 200 "$(one /cb)"

step "2. Without outlier detection: the broken pod keeps receiving traffic"
why "The 4 flaky pods: the "bad" one always returns 503"
run kubectl -n resilience-demo get pods -l app=flaky -o custom-columns=POD:.metadata.name,HEALTH:.metadata.labels.health,IP:.status.podIP
why "40 requests to the route without outlier detection"
BASE=$(many /baseline 40)
show "$(tally "$BASE")"
check "some of 40 /baseline requests fail (broken pod = 1 of 4)" yes "$([[ $(echo "$BASE" | count 503) -gt 3 ]] && echo yes || echo "no ($(echo "$BASE" | count 503) failures)")"

step "3. With outlier detection: the broken pod is ejected after 3 consecutive errors"
why "40 requests to the route with outlier detection"
FIRST=$(many /outlier 40)
show "$(tally "$FIRST")"
check "at most 3 failures before ejection" yes "$([[ $(echo "$FIRST" | count 503) -le 3 ]] && echo yes || echo "no ($(echo "$FIRST" | count 503))")"
why "How many endpoints Envoy has ejected"
cmd curl -s "localhost:19000/stats?filter=httproute/resilience-demo/outlier/.*outlier_detection.ejections_(active|enforced_total)"
show "$(curl -s 'localhost:19000/stats?filter=httproute/resilience-demo/outlier/.*outlier_detection.ejections_(active|enforced_total)$')"
check "endpoints currently ejected" 1 "$(stat 'httproute/resilience-demo/outlier/.*outlier_detection.ejections_active$')"
why "Health flag of each endpoint: the bad pod should be marked failed"
cmd curl -s localhost:19000/clusters "| grep 'resilience-demo/outlier/.*health_flags'"
show "$(curl -s localhost:19000/clusters | grep 'httproute/resilience-demo/outlier/.*::health_flags::' | sed 's/^[^:]*:://')"
why "40 more requests, after the ejection"
NEXT=$(many /outlier 40)
show "$(tally "$NEXT")"
check "next 40 requests: all succeed" 40 "$(echo "$NEXT" | count 200)"

summary
