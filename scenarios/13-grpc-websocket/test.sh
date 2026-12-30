#!/usr/bin/env bash
# Scenario 13 - gRPC and WebSocket through the Gateway: automated checks.
# Needs grpcurl (https://github.com/fullstorydev/grpcurl) and python3.
set -uo pipefail
cd "$(dirname "$0")"; . ../common/lib.sh
GH=grpc.api-gateway.demo
WH=ws.api-gateway.demo
command -v grpcurl >/dev/null || { echo "grpcurl is required (brew install grpcurl)" >&2; exit 1; }
MASK_VARS="CA_CERT"
# g [FLAGS] METHOD -> grpcurl through the Gateway (TLS with the demo CA, :authority + SNI = grpc host)
g() { local m="${@: -1}"; set -- "${@:1:$#-1}"
  cmd grpcurl -cacert "${CA_CERT}" -authority $GH "$@" "${GATEWAY_HOST}:443" "$m"; grpcurl -cacert "${CA_CERT}" -authority $GH "$@" "${GATEWAY_HOST}:443" "$m" 2>&1; }

step "1. gRPC over HTTPS (HTTP/2 via ALPN, GRPCRoute)"
why "List services through server reflection, which the GRPCRoute also routes"
OUT=$(g list); show "$OUT"
check "reflection works through the Gateway" yes "$(echo "$OUT" | grep -qx yages.Echo && echo yes || echo no)"
why "Unary call with an empty request"
OUT=$(g yages.Echo/Ping); show "$OUT"
check "Ping -> pong" pong "$(echo "$OUT" | jq -r .text 2>/dev/null)"
why "Unary call with a request message, -v shows the response headers"
OUT=$(g -v -d '{"text":"envoy gateway"}' yages.Echo/Reverse)
show "$(echo "$OUT" | grep -E '^(content-type|server):' ; echo "$OUT" | sed -n '/^Response contents:/,/^}/p' | tr -d '\n' | sed 's/Response contents://'; echo; echo "$OUT" | grep -E '^Response trailers|^grpc-status' | tr '\n' ' ')"
check "Reverse -> reversed text" "yawetag yovne" "$(echo "$OUT" | sed -n '/^Response contents:/,/^}/p' | sed '1d' | jq -r .text 2>/dev/null)"
check "content-type is application/grpc" yes "$(echo "$OUT" | grep -q '^content-type: application/grpc' && echo yes || echo no)"

step "2. GRPCRoute matches on the gRPC service name"
why "grpc.health.v1.Health exists on the server but is not in the route"
OUT=$(g grpc.health.v1.Health/Check); show "$OUT"
check "unrouted service -> gRPC status Unimplemented" yes "$(echo "$OUT" | grep -q 'Code: Unimplemented' && echo yes || echo no)"

step "3. WebSocket (HTTP/1.1 Upgrade) over HTTPS"
why "Open wss://$WH/, read the greeting, send two messages, close (Python, standard library only)"
cmd python3 ws_client.py $WH "${GATEWAY_HOST}" "${CA_CERT}" hello "second message"
OUT=$(python3 -I ws_client.py $WH "${GATEWAY_HOST}" "${CA_CERT}" hello "second message" 2>&1); show "$OUT" 10
check "handshake: 101 Switching Protocols" "HTTP/1.1 101 Switching Protocols" "$(echo "$OUT" | sed -n 's/^handshake: //p')"
check "server greeting from the backend pod" yes "$(echo "$OUT" | grep -q '^server says: Request served by ws-echo-' && echo yes || echo no)"
check "both messages echoed on one connection" 2 "$(echo "$OUT" | grep -c '^sent .* -> received')"
check "clean close" acknowledged "$(echo "$OUT" | sed -n 's/^close: //p')"
why "The same host as a normal HTTP request (no Upgrade): plain HTTP still works"
check "non-WebSocket request -> 200" 200 "$(code $WH /)"

summary
