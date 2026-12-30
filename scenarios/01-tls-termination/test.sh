#!/usr/bin/env bash
# Scenario 01 - TLS termination: automated checks.
set -uo pipefail
cd "$(dirname "$0")"; . ../common/lib.sh
H=tls.api-gateway.demo
# tls_info -> openssl s_client handshake summary for $H against the Gateway
tls_info() { echo | openssl s_client -connect "${GATEWAY_HOST}:443" -servername $H -CAfile "${CA_CERT}" "$@" 2>&1; }

step "1. HTTPS request is served with the wildcard certificate (verified against the demo CA)"
why "Plain HTTPS request; expect 200 from the backend"
check "HTTPS status" 200 "$(code $H /)"
why "Fetch the certificate the Gateway presents for this hostname"
cmd openssl s_client -connect "${GATEWAY_HOST}:443" -servername $H -CAfile "${CA_CERT#${REPO_ROOT}/}" '| openssl x509 -noout -subject -issuer -dates'
HS=$(tls_info)
CERT=$(echo "$HS" | openssl x509 -noout -subject -issuer -dates 2>/dev/null)
show "$CERT"
check "certificate CN" '*.api-gateway.demo' "$(echo "$CERT" | sed -n 's/^subject=.*CN *= *//p')"
show "$(echo "$HS" | grep 'Verify return code')"
check "certificate chain verifies" "0 (ok)" "$(echo "$HS" | awk -F': ' '/Verify return code/{print $2; exit}')"

step "2. TLS ends at the Gateway: the backend gets plain HTTP plus X-Forwarded-Proto"
why "Ask the echo backend what request it received"
BODY=$(hcurl $H /)
show "$(echo "$BODY" | jq -c '{namespace, pod, path, "X-Forwarded-Proto": .headers["X-Forwarded-Proto"][0]}')"
check "X-Forwarded-Proto seen by backend" https "$(echo "$BODY" | jq -r '.headers["X-Forwarded-Proto"][0]')"
check "backend namespace" tls-demo "$(echo "$BODY" | jq -r .namespace)"

step "3. Protocol negotiation"
why "Show the TLS version and cipher that were negotiated"
cmd openssl s_client -connect "${GATEWAY_HOST}:443" -servername $H -brief
BRIEF=$(tls_info -brief)
show "$(echo "$BRIEF" | grep -E '^(Protocol version|Ciphersuite|Verification)')"
check "TLS 1.3 negotiated" "TLSv1.3" "$(echo "$BRIEF" | awk -F': ' '/^Protocol version/{print $2; exit}')"
why "Which HTTP version did ALPN pick?"
check "HTTP/2 via ALPN" 2 "$(hcurl $H / -o /dev/null -w '%{http_version}')"
why "Force TLS 1.2 to confirm older clients still connect"
check "TLS 1.2 still accepted" 200 "$(code $H / --tlsv1.2 --tls-max 1.2)"

step "4. Plain HTTP is redirected to HTTPS"
why "Plain HTTP on port 80; expect a 301 redirect to https"
cmd curl -sI -H "Host: $H" "http://${GATEWAY_HOST}/path?q=1"
show "$(curl -sI -H "Host: $H" "http://${GATEWAY_HOST}/path?q=1" | tr -d '\r' | grep -iE '^(HTTP|location)')"
R=$(curl -s -o /dev/null -w '%{http_code} %{redirect_url}' -H "Host: $H" "http://${GATEWAY_HOST}/path?q=1")
check "HTTP redirect" "301 https://$H/path?q=1" "$R"

step "5. A hostname outside *.api-gateway.demo gets no TLS handshake"
why "Hostname not covered by the listener; expect no TLS handshake"
cmd curl --connect-to "other.example.org:443:${GATEWAY_HOST}:443" https://other.example.org/
ERR=$(curl -sS --max-time 10 --cacert "${CA_CERT}" --connect-to "other.example.org:443:${GATEWAY_HOST}:443" https://other.example.org/ -o /dev/null 2>&1); RC=$?
show "$ERR"
check "handshake for other.example.org fails" fails "$([[ $RC -ne 0 ]] && echo fails || echo succeeds)"

summary
