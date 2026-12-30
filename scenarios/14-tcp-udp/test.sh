#!/usr/bin/env bash
# Scenario 14 - raw TCP and UDP through a layer-4 Gateway: automated checks.
set -uo pipefail
cd "$(dirname "$0")"; . ../common/lib.sh
pods_seen() { awk '{print $1}' | sort -u | wc -l | tr -d ' '; }

step "0. The layer-4 Gateway eg-l4 and its NLB"
why "Second Gateway, own listeners (TCP 9000, UDP 9001) and own load balancer"
run kubectl -n platform get gateway eg-l4 -o jsonpath='{range .spec.listeners[*]}{.name}{" "}{.protocol}{"/"}{.port}{"\n"}{end}{"address: "}{.status.addresses[0].value}'
run kubectl -n platform get svc eg-l4 -o jsonpath='{range .spec.ports[*]}{.port}{"/"}{.protocol}{" "}{end}'
L4=$(kubectl -n platform get gateway eg-l4 -o jsonpath='{.status.addresses[0].value}')
IP=$(dig +short "$L4" | grep -E '^[0-9.]+$' | head -1)
[[ -n "$IP" ]] || { echo "eg-l4 has no resolvable address yet" >&2; exit 1; }
note "L4=$L4 -> $IP"
MASK_VARS="L4"
why "Wait until the UDP target group answers (a new NLB takes a few minutes to register targets)"
cmd python3 l4_client.py udp "$IP" 9001 1; note "repeated every 5 s until a reply, max 2 min"
for _ in $(seq 24); do python3 -I l4_client.py udp "$IP" 9001 1 2>/dev/null | grep -q ' udp ' && break; sleep 5; done

step "1. TCP: TCPRoute on listener tcp/9000"
why "4 new TCP connections, then 3 lines on one connection"
cmd python3 l4_client.py tcp "$IP" 9000 4
OUT=$(python3 -I l4_client.py tcp "$IP" 9000 4 2>&1); show "$OUT" 7
check "every line echoed" 7 "$(echo "$OUT" | grep -c ' tcp ')"
check "lines on one connection stay on one backend pod" 1 "$(echo "$OUT" | grep 'same connection' | pods_seen)"
why "20 more connections: does the Gateway balance them?"
cmd python3 l4_client.py tcp "$IP" 9000 20
OUT=$(python3 -I l4_client.py tcp "$IP" 9000 20 2>&1)
show "$(echo "$OUT" | grep 'connection [0-9]' | awk '{print $1}' | sort | uniq -c)"
check "connections spread over both backend pods" 2 "$(echo "$OUT" | grep 'connection [0-9]' | pods_seen)"

step "2. UDP: UDPRoute on listener udp/9001"
why "20 datagrams, each from a new source port (retried on loss, as UDP clients do)"
cmd python3 l4_client.py udp "$IP" 9001 20
OUT=$(python3 -I l4_client.py udp "$IP" 9001 20 2>&1)
show "$(echo "$OUT" | head -3; echo "..."; echo "$OUT" | awk '/ udp /{print $1}' | sort | uniq -c)"
check "every datagram answered" 20 "$(echo "$OUT" | grep -c ' udp ')"
check "datagrams spread over both backend pods" 2 "$(echo "$OUT" | grep ' udp ' | pods_seen)"

step "3. What the backend sees"
note "the address after 'tcp'/'udp' is the Envoy pod that proxied the traffic, not the client: at layer 4 the Gateway opens its own connection to the backend (no X-Forwarded-For)"
check "backend peer is an Envoy pod IP" yes "$(P=$(kubectl -n platform get pods -l gateway.envoyproxy.io/owning-gateway-name=eg-l4 -o jsonpath='{.items[*].status.podIP}'); echo "$OUT" | awk '/ udp /{sub(":","",$3); print $3}' | sort -u | while read -r a; do [[ " $P " == *" $a "* ]] || echo bad; done | grep -q bad && echo no || echo yes)"

summary
