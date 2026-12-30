#!/usr/bin/env bash
# Scenario 03 - JWT authentication with Keycloak: automated checks.
set -uo pipefail
cd "$(dirname "$0")"; . ../common/lib.sh
H=token-auth.api-gateway.demo
MASK_VARS="TAMPERED ALICE BOB OTHER SHORT"

step "0. Get tokens from Keycloak (realm demo)"
run_bg() { cmd "$@" '&'; "$@" >/dev/null 2>&1 & }
why "Reach Keycloak on localhost to request tokens"
run_bg kubectl -n keycloak port-forward svc/keycloak 18080:8080; PF=$!
trap 'kill $PF 2>/dev/null' EXIT
sleep 3
TOKEN_URL=http://localhost:18080/realms/demo/protocol/openid-connect/token
token() {  # token <client> <user>
  curl -s -d grant_type=password -d client_id="$1" -d username="$2" -d password="$2" "$TOKEN_URL" | jq -r .access_token
}
# claims TOKEN -> the payload fields that matter here
claims() { cut -d. -f2 <<<"$1" | tr '_-' '/+' | awk '{while (length($0) % 4) $0 = $0 "="; print}' | base64 -d 2>/dev/null \
  | jq -c '{iss, aud, azp, preferred_username, tier, ttl_s: (.exp - .iat)}'; }
get() {  # get VAR CLIENT USER
  why "Log in to Keycloak as $3 through client $2 and keep the token (output: its claims)"
  cmd "$1=\$(curl -s -d grant_type=password -d client_id=$2 -d username=$3 -d password=$3 $TOKEN_URL | jq -r .access_token)"
  printf -v "$1" '%s' "$(token "$2" "$3")"; show "$(claims "${!1}")"
}
get ALICE demo-client alice        # tier=premium
get BOB demo-client bob            # tier=basic
get OTHER other-client alice       # no api-gateway-demo audience
get SHORT short-lived-client bob   # expires after 10 s
# Same header and payload as ALICE, last signature characters altered.
TAMPERED="${ALICE%?????}AAAAA"
note "TAMPERED = \$ALICE with the last 5 signature characters replaced by AAAAA"

RESP_HEADERS=www-authenticate

step "1. Authentication"
why "/public has no JWT policy: no token needed"
check "/public without a token" 200 "$(code $H /public)"
why "Protected route without a token: see the rejection"
resp $H /orders
why "Status code without a token"
check "no token -> 401" 401 "$(code $H /orders)"
why "Valid token for alice (tier=premium)"
check "valid token (alice) -> 200" 200 "$(code $H /orders -H "Authorization: Bearer $ALICE")"
why "Valid token for bob (tier=basic)"
check "valid token (bob) -> 200" 200 "$(code $H /orders -H "Authorization: Bearer $BOB")"
why "Garbage instead of a JWT: see the rejection"
resp $H /orders -H 'Authorization: Bearer not-a-jwt'
why "Status code for the garbage token"
check "malformed token -> 401" 401 "$(code $H /orders -H 'Authorization: Bearer not-a-jwt')"
why "Token with a broken signature: see the rejection"
resp $H /orders -H "Authorization: Bearer $TAMPERED"
why "Status code for the tampered token"
check "tampered signature -> 401" 401 "$(code $H /orders -H "Authorization: Bearer $TAMPERED")"
# Envoy answers 403 (not 401) when the token is authentic but its audience is not allowed.
why "Token issued to other-client, without the api-gateway-demo audience"
check "wrong audience (other-client) -> 403" 403 "$(code $H /orders -H "Authorization: Bearer $OTHER")"
why "Body of that rejection"
check "403 body" "Audiences in Jwt are not allowed" "$(hcurl $H /orders -H "Authorization: Bearer $OTHER")"

step "2. Expired token (\$SHORT lives 10 s)"
why "The 10 s token, used right away"
check "short-lived token while fresh -> 200" 200 "$(code $H /orders -H "Authorization: Bearer $SHORT")"
# Envoy's JWT filter allows 60 s of clock skew (not configurable in Envoy Gateway v1.10),
# so a token is rejected only 60 s after its exp claim.
note "sleep 30   (token is now 20 s past exp, inside Envoy's 60 s clock-skew allowance)"
why "Same token, 20 s after it expired"
check "still accepted inside the 60s clock-skew window (exp + 20s)" 200 "$(sleep 30; code $H /orders -H "Authorization: Bearer $SHORT")"
note "sleep 45   (exp + 75 s)"; sleep 45
why "Same token, 75 s after it expired"
check "same token after expiry -> 401" 401 "$(code $H /orders -H "Authorization: Bearer $SHORT")"
why "Body of that rejection"
check "401 body" "Jwt is expired" "$(hcurl $H /orders -H "Authorization: Bearer $SHORT")"

step "3. Claim-based routing (tier claim -> x-tier header -> route)"
# svc ARGS -> backend deployment that answered; shows pod and the identity headers it received
svc() { local b; b=$(hcurl $H "$@"); show "$(echo "$b" | jq -c '{pod, "X-Tier": .headers["X-Tier"][0], "X-User": .headers["X-User"][0]}')"
  echo "$b" | jq -r '.pod // "none"' | sed -E 's/-[a-z0-9]+-[a-z0-9]+$//'; }
why "alice's token carries tier=premium"
check "alice (tier=premium) -> echo-premium" echo-premium "$(svc /orders -H "Authorization: Bearer $ALICE")"
why "bob's token carries tier=basic"
check "bob (tier=basic) -> echo-standard" echo-standard "$(svc /orders -H "Authorization: Bearer $BOB")"
why "bob also sends x-tier: premium himself, trying to get premium"
check "bob with spoofed x-tier: premium -> echo-standard" echo-standard "$(svc /orders -H "Authorization: Bearer $BOB" -H 'x-tier: premium')"
check "backend sees x-user from the token" alice "$(QUIET=1 hcurl $H /orders -H "Authorization: Bearer $ALICE" | jq -r '.headers["X-User"][0]')"

step "4. Claim-based authorization on /reports (tier=premium only)"
why "alice (premium) asks for a report"
check "alice -> 200" 200 "$(code $H /reports/q4 -H "Authorization: Bearer $ALICE")"
why "bob (basic) asks for a report: see the rejection"
resp $H /reports/q4 -H "Authorization: Bearer $BOB"
why "Status code for bob"
check "bob -> 403" 403 "$(code $H /reports/q4 -H "Authorization: Bearer $BOB")"
why "A report without any token"
check "no token -> 401" 401 "$(code $H /reports/q4)"

summary
