#!/usr/bin/env bash
# Scenario 15 - HTTP/1.1, HTTP/2 and HTTP/3: automated checks.
# HTTP/3 needs a curl built with HTTP/3 support; macOS curl isn't, so those
# requests run in a local Docker container (image built once from Debian trixie).
set -uo pipefail
cd "$(dirname "$0")"; . ../common/lib.sh
H=proto.api-gateway.demo
RUN=$RANDOM
H3_IMAGE=eg-labs/curl-http3:trixie
proto() { jq -r .proto 2>/dev/null; }

step "1. HTTP/1.1 and HTTP/2 over TLS (TCP :443, ALPN)"
why "Which protocols does the HTTPS listener offer? (client offers h2 and http/1.1)"
cmd openssl s_client -connect "${GATEWAY_HOST}:443" -servername $H -alpn h2,http/1.1 '| grep ALPN'
ALPN=$(echo | openssl s_client -connect "${GATEWAY_HOST}:443" -servername $H -alpn h2,http/1.1 2>/dev/null | grep 'ALPN protocol')
show "$ALPN"
check "server picks h2" "ALPN protocol: h2" "$ALPN"
why "Force HTTP/1.1"
B=$(hcurl $H /v11-$RUN --http1.1 -w 'client=%{http_version}'); show "$B"
check "client -> Envoy: HTTP/1.1, Envoy -> backend: HTTP/1.1" "1.1 HTTP/1.1" "$(echo "$B" | sed -n 's/^client=//p') $(echo "$B" | head -1 | proto)"
why "Let ALPN negotiate (curl prefers HTTP/2)"
B=$(hcurl $H /v2-$RUN --http2 -w 'client=%{http_version}'); show "$B"
check "client -> Envoy: HTTP/2, Envoy -> backend: still HTTP/1.1" "2 HTTP/1.1" "$(echo "$B" | sed -n 's/^client=//p') $(echo "$B" | head -1 | proto)"

step "2. Cleartext HTTP on :80"
why "Plain HTTP/1.1 on port 80"
cmd curl --http1.1 -H "Host: $H" "http://${GATEWAY_HOST}/"
check "HTTP/1.1 over cleartext" 1.1 "$(curl -s --http1.1 -H "Host: $H" "http://${GATEWAY_HOST}/" -o /dev/null -w '%{http_version}')"
why "Cleartext HTTP/2 (h2c) with prior knowledge: no TLS, no ALPN, the client just starts in HTTP/2"
cmd curl --http2-prior-knowledge -H "Host: $H" "http://${GATEWAY_HOST}/"
B=$(curl -s --http2-prior-knowledge -H "Host: $H" "http://${GATEWAY_HOST}/" -w 'client=%{http_version}'); show "$B"
check "h2c accepted on the HTTP listener" 2 "$(echo "$B" | sed -n 's/^client=//p')"

step "3. Envoy -> backend over HTTP/2 (h2c)"
why "Route /h2c goes to Service echo-h2c (appProtocol: kubernetes.io/h2c)"
run kubectl -n http-versions-demo get svc echo-h2c -o jsonpath='{.spec.ports[0].name}{" appProtocol="}{.spec.ports[0].appProtocol}'
B=$(hcurl $H /h2c --http1.1); show "$B"
check "client HTTP/1.1, backend receives HTTP/2" HTTP/2.0 "$(echo "$B" | proto)"

step "4. HTTP/3 (QUIC over UDP)"
why "HTTPS responses advertise HTTP/3 with alt-svc"
R=$(hcurl $H / -o /dev/null -D - | tr -d '\r'); show "$(echo "$R" | grep -i '^alt-svc')"
check "alt-svc advertises h3 on UDP 8443" 'h3=":8443"; ma=86400' "$(echo "$R" | awk -F': ' 'tolower($1)=="alt-svc"{print $2}')"
why "The NLB publishes Envoy's QUIC listener on UDP 8443 (see platform/kustomization.yaml)"
run kubectl -n platform get svc eg -o jsonpath='{range .spec.ports[*]}{.port}{"/"}{.protocol}{" "}{end}'
if command -v docker >/dev/null && docker info >/dev/null 2>&1; then
  if ! docker image inspect $H3_IMAGE >/dev/null 2>&1; then
    note "building $H3_IMAGE (Debian trixie curl has HTTP/3), once"
    printf 'FROM debian:trixie-slim\nRUN apt-get update -qq && apt-get install -y -qq curl ca-certificates && rm -rf /var/lib/apt/lists/*\nENTRYPOINT ["curl"]\n' \
      | docker build -q -t $H3_IMAGE - >/dev/null
  fi
  why "HTTP/3 only (QUIC to UDP 8443), from a local container with an HTTP/3 curl"
  cmd docker run --rm -v "${CA_CERT}:/ca.crt" $H3_IMAGE --http3-only --cacert /ca.crt --connect-to "$H:443:${GATEWAY_HOST}:8443" "https://$H/v3-$RUN"
  B=$(docker run --rm -v "${CA_CERT}:/ca.crt:ro" $H3_IMAGE -sS --max-time 15 --http3-only --cacert /ca.crt \
        --connect-to "$H:443:${GATEWAY_HOST}:8443" "https://$H/v3-$RUN" -w 'client=%{http_version}' 2>&1); show "$B"
  check "client -> Envoy: HTTP/3, Envoy -> backend: HTTP/1.1" "3 HTTP/1.1" "$(echo "$B" | sed -n 's/^client=//p') $(echo "$B" | head -1 | proto)"
else
  note "Docker not available: skipping the HTTP/3 request (needs an HTTP/3-capable curl)"
fi

step "5. Envoy's access log records the client protocol of each request"
why "Access-log lines for this run's requests (paths /v11-$RUN, /v2-$RUN, /v3-$RUN)"
cmd kubectl -n platform logs -l gateway.envoyproxy.io/owning-gateway-name=eg -c envoy --since=2m "| grep -- -$RUN | jq '{path, protocol}'"
# Envoy flushes access logs in batches: retry until all of this run's requests are there (max ~15 s).
WANT=$( (command -v docker >/dev/null && docker info >/dev/null 2>&1) && echo 3 || echo 2)
for _ in $(seq 8); do
  LOGS=$(kubectl -n platform logs -l gateway.envoyproxy.io/owning-gateway-name=eg -c envoy --since=2m --tail=-1 2>/dev/null | grep -- "-$RUN\"" \
    | jq -rc '{path: .["x-envoy-origin-path"], protocol}' 2>/dev/null | sort)
  [[ $(echo "$LOGS" | grep -c .) -ge $WANT ]] && break; sleep 2
done
show "$LOGS"
check "HTTP/1.1 request logged as HTTP/1.1" yes "$(echo "$LOGS" | grep -q "v11-$RUN\",\"protocol\":\"HTTP/1.1\"" && echo yes || echo no)"
check "HTTP/2 request logged as HTTP/2" yes "$(echo "$LOGS" | grep -q "v2-$RUN\",\"protocol\":\"HTTP/2\"" && echo yes || echo no)"
command -v docker >/dev/null && docker info >/dev/null 2>&1 && \
check "HTTP/3 request logged as HTTP/3" yes "$(echo "$LOGS" | grep -q "v3-$RUN\",\"protocol\":\"HTTP/3\"" && echo yes || echo no)"

summary
