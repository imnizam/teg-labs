#!/usr/bin/env bash
# Scenario 10 - round robin vs least request: automated checks.
# Load is sent to ONE Envoy replica (port-forward): each replica balances on its own.
set -uo pipefail
cd "$(dirname "$0")"; . ../common/lib.sh
H=lb.api-gateway.demo
N=150; C=15     # requests, concurrency

step "0. Setup"
why "Backend pods and the delay each adds per request"
run kubectl -n lb-demo get pods -o custom-columns=POD:.metadata.name,DELAY_MS:.spec.containers[0].env[0].value
why "The two load-balancing policies"
run kubectl -n lb-demo get backendtrafficpolicy -o jsonpath='{range .items[*]}{.metadata.name}{": "}{.spec.loadBalancer}{"\n"}{end}'
POD=$(kubectl -n platform get pods -l gateway.envoyproxy.io/owning-gateway-name=eg -o jsonpath='{.items[0].metadata.name}')
why "Talk to one Envoy replica directly"
cmd kubectl -n platform port-forward "pod/${POD}" 18443:10443 '&'
kubectl -n platform port-forward "pod/${POD}" 18443:10443 >/dev/null 2>&1 & PF=$!
trap 'kill $PF 2>/dev/null' EXIT
sleep 3
LOCAL="--connect-to $H:443:127.0.0.1:18443"
req() { curl -s --max-time 30 --cacert "${CA_CERT}" --connect-to "$H:443:127.0.0.1:18443" "https://$H$1" | jq -r .pod; }
export -f req; export H CA_CERT

# sequential PATH N: N requests one after another on one connection
sequential() { local urls=(); for _ in $(seq "$2"); do urls+=("https://$H$1"); done
  cmd curl $LOCAL "https://$H$1" "https://$H$1" ... '| jq .pod'; note "$2 sequential requests on one connection"
  curl -s --cacert "${CA_CERT}" --connect-to "$H:443:127.0.0.1:18443" "${urls[@]}" | grep -o '"pod": "[^"]*"' | cut -d'"' -f4; }
# concurrent PATH: N requests, C at a time
concurrent() { cmd seq $N "| xargs -P $C -I{}" curl $LOCAL "https://$H$1" '| jq .pod'; seq $N | xargs -P $C -I{} bash -c "req $1"; }
share_slow() { local t s; t=$(echo "$1" | grep -c .); s=$(echo "$1" | grep -c '^slow-'); echo $(( 100 * s / t )); }
per_pod() { echo "$1" | sort | uniq -c | awk '{printf "%s=%s ", $2, $1}'; }

step "1. Round robin, sequential: each pod gets exactly one third"
why "60 requests, one after another, to the round-robin route"
SEQ=$(sequential /rr 60)
show "first 6 answers: $(echo "$SEQ" | head -6 | sed -E 's/^([a-z]+)-[a-z0-9]+-([a-z0-9]+)$/\1-\2/' | xargs)"
show "per pod: $(per_pod "$SEQ")"
check "60 requests -> 20 per pod" "20 20 20" "$(echo "$SEQ" | sort | uniq -c | awk '{print $1}' | xargs)"
check "strict rotation (pattern repeats every 3)" yes "$(echo "$SEQ" | head -6 | awk 'NR<=3{a[NR]=$0} NR>3 && a[NR-3]!=$0{bad=1} END{print bad ? "no" : "yes"}')"

step "2. Under concurrent load ($N requests, $C in parallel)"
why "150 requests, 15 at a time, to the round-robin route"
START=$(date +%s); RR=$(concurrent /rr); RR_T=$(( $(date +%s) - START ))
show "RoundRobin  : $(per_pod "$RR")-> slow pod got $(share_slow "$RR")%  (${RR_T}s)"
why "Same load to the least-request route"
START=$(date +%s); LR=$(concurrent /lr); LR_T=$(( $(date +%s) - START ))
show "LeastRequest: $(per_pod "$LR")-> slow pod got $(share_slow "$LR")%  (${LR_T}s)"
check "RoundRobin: slow pod still gets ~1/3 (25-42%)" yes "$(s=$(share_slow "$RR"); [[ $s -ge 25 && $s -le 42 ]] && echo yes || echo "no ($s%)")"
# Envoy's LeastRequest compares 2 random endpoints per request ("power of two choices"),
# so with 3 endpoints the slow pod still wins when it is drawn twice: expect ~10-25%.
check "LeastRequest: slow pod gets <= 25%" yes "$(s=$(share_slow "$LR"); [[ $s -le 25 ]] && echo yes || echo "no ($s%)")"
check "LeastRequest gives the slow pod at least 8 points less than RoundRobin" yes "$(r=$(share_slow "$RR"); l=$(share_slow "$LR"); [[ $((r - l)) -ge 8 ]] && echo yes || echo "no (RR $r%, LR $l%)")"
note "wall time: RoundRobin ${RR_T}s, LeastRequest ${LR_T}s (informational, depends on client)"

summary
