#!/usr/bin/env bash
# Scenario 24 - Decrypt and verify JWE tokens (composer jwe-decrypt + opa): automated checks.
# Needs node (builds the test tokens with jwe.js) and the keys from ./setup.sh.
set -uo pipefail
cd "$(dirname "$0")"; . ../common/lib.sh
H=jwe.api-gateway.demo
[[ -f certs/jwe-public.pem && -f certs/issuer-private.pem ]] || { echo "Missing keys; run scenarios/24-jwe-decrypt/setup.sh" >&2; exit 1; }
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$TMP/rogue.pem" 2>/dev/null
openssl pkey -in "$TMP/rogue.pem" -pubout -out "$TMP/rogue.pub"
b64d() { tr '_-' '/+' | awk '{l=length($0)%4; if(l==2)$0=$0"=="; else if(l==3)$0=$0"="; print}' | base64 -d 2>/dev/null; }
jwt() { node jwe.js jwt "$1" "$2"; }          # jwt SIGNING-KEY CLAIMS
jwe() { node jwe.js jwe "$1" "$2"; }          # jwe ENCRYPTION-PUBLIC-KEY PLAINTEXT
GOOD='{"iss":"https://idp.api-gateway.demo","sub":"alice","aud":"orders-api","email":"alice@api-gateway.demo"}'
JWT=$(jwt certs/issuer-private.pem "$GOOD")
JWE=$(jwe certs/jwe-public.pem "$JWT")
MASK_VARS="JWE JWT"

step "0. Key auto-mounted, policy accepted"
require_module composer
why "Secret jwe-key mounted into the Envoy pods of Gateway eg by TEG auto-mount"
run kubectl -n platform get deploy eg -o 'jsonpath={range .spec.template.spec.volumes[?(@.secret.secretName=="jwe-key")]}{.name}{" <- secret "}{.secret.secretName}{end}'
check "jwe-key Secret mounted" jwe-key "$(kubectl -n platform get deploy eg -o jsonpath='{.spec.template.spec.volumes[?(@.secret.secretName=="jwe-key")].secret.secretName}')"
why "Two composer filters, in this order"
run kubectl -n jwe-demo get envoyextensionpolicy jwe-decrypt -o jsonpath='{.spec.dynamicModule[*].filterName}{"  Accepted="}{.status.ancestors[0].conditions[?(@.type=="Accepted")].status}'
check "filter order" "jwe-decrypt opa" "$(kubectl -n jwe-demo get envoyextensionpolicy jwe-decrypt -o jsonpath='{.spec.dynamicModule[*].filterName}')"

step "1. An encrypted token: decrypted at the Gateway, verified, forwarded as a JWT"
why "The token the client sends: 5 parts (JWE), the claims can't be read"
show "header: $(echo "$JWE" | cut -d. -f1 | b64d)   parts: $(echo "$JWE" | tr '.' '\n' | wc -l | tr -d ' ')"
check "client token is a JWE (5 parts)" 5 "$(echo "$JWE" | tr '.' '\n' | wc -l | tr -d ' ')"
why "Call the API with it"
check "valid JWE" 200 "$(code $H /orders -H "Authorization: Bearer ${JWE}")"
why "What the backend receives: the inner, signed JWT (3 parts) and the subject from OPA"
cmd curl -H "Authorization: Bearer \$JWE" "https://$H/orders" "| jq '.headers'"
R=$(_hcurl $H /orders -H "Authorization: Bearer ${JWE}")
UP=$(echo "$R" | jq -r '.headers.Authorization[0]' | sed 's/^Bearer //')
show "Authorization: Bearer $(echo "$UP" | cut -c1-24)...   x-jwt-subject: $(echo "$R" | jq -r '.headers["X-Jwt-Subject"][0]')"
check "backend gets the inner JWT" yes "$([[ "$UP" == "$JWT" ]] && echo yes || echo no)"
check "backend gets the subject" alice "$(echo "$R" | jq -r '.headers["X-Jwt-Subject"][0]')"

step "2. Rejected at the Gateway (401)"
note "what a rejected client receives:"
why "No token"
RESP_LINES=3 resp $H /orders
check "no token" 401 "$(code $H /orders)"
why "Encrypted for another gateway (wrong public key): can't be decrypted"
check "JWE for a different key" 401 "$(code $H /orders -H "Authorization: Bearer $(jwe "$TMP/rogue.pub" "$JWT")")"
why "Properly encrypted, but the inner JWT is signed by someone else (forged)"
check "forged inner JWT" 401 "$(code $H /orders -H "Authorization: Bearer $(jwe certs/jwe-public.pem "$(jwt "$TMP/rogue.pem" "$GOOD")")")"
why "Properly encrypted and signed, but for another audience"
check "wrong audience" 401 "$(code $H /orders -H "Authorization: Bearer $(jwe certs/jwe-public.pem "$(jwt certs/issuer-private.pem '{"iss":"https://idp.api-gateway.demo","sub":"alice","aud":"billing-api"}')")")"
why "Expired"
check "expired" 401 "$(code $H /orders -H "Authorization: Bearer $(jwe certs/jwe-public.pem "$(jwt certs/issuer-private.pem '{"iss":"https://idp.api-gateway.demo","sub":"alice","aud":"orders-api","exp":1000000000}')")")"

step "3. Known limit: encryption itself is not enforced"
note "jwe-decrypt passes a token it can't decrypt through unchanged, so a plain JWT signed by the"
note "trusted issuer is accepted too (the signature check is what grants access)"
why "Plain, valid JWT, not encrypted"
check "plain signed JWT (documented behaviour)" 200 "$(code $H /orders -H "Authorization: Bearer ${JWT}")"

summary
