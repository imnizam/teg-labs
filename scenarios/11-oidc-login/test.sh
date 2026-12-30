#!/usr/bin/env bash
# Scenario 11 - OIDC login with Keycloak: automated checks.
# A browser is simulated with curl and a cookie jar: follow the redirect to the
# Keycloak login page, submit the form, return to /oauth2/callback.
set -uo pipefail
cd "$(dirname "$0")"; . ../common/lib.sh
H=oidc.api-gateway.demo
KC_PORT=18443
JAR_ALICE=$(mktemp); JAR_BOB=$(mktemp)
KC="--connect-to login.api-gateway.demo:8443:127.0.0.1:${KC_PORT} --cacert ${CA_CERT}"
MASK_VARS="JAR_ALICE JAR_BOB CA_CERT"   # shown as $JAR_ALICE etc. in the commands
loc() { awk 'tolower($1)=="location:"{print $2}'; }

step "0. Keycloak is private: reach it through a port-forward"
why "The test's 'browser' reaches Keycloak's login page through this port-forward"
cmd kubectl -n oidc-idp port-forward svc/keycloak ${KC_PORT}:8443 '&'
kubectl -n oidc-idp port-forward svc/keycloak ${KC_PORT}:8443 >/dev/null 2>&1 & PF=$!
trap 'kill $PF 2>/dev/null; rm -f $JAR_ALICE $JAR_BOB' EXIT
sleep 3
note "login.api-gateway.demo:8443 is sent to 127.0.0.1:${KC_PORT} with --connect-to (a browser would use /etc/hosts)"

step "1. Without a session, the app redirects to the Keycloak login page"
why "Open the app with an empty cookie jar"
R=$(hcurl $H /hello -c $JAR_ALICE -b $JAR_ALICE -o /dev/null -D - | tr -d '\r')
show "$(echo "$R" | grep -E '^HTTP/'; echo "$R" | loc | cut -c1-150; echo "$R" | grep -io '^set-cookie: [A-Za-z]*-oidc-demo' | sort -u)"
LOC=$(echo "$R" | loc)
check "302 to Keycloak's authorization endpoint" "302 https://login.api-gateway.demo:8443/realms/demo/protocol/openid-connect/auth" "$(echo "$R" | awk 'NR==1{print $2}') ${LOC%%\?*}"
check "PKCE is used (code_challenge in the URL)" yes "$([[ "$LOC" == *code_challenge=*code_challenge_method=S256* ]] && echo yes || echo no)"

step "2. Log in as alice (tier=premium)"
why "Load the login page and find the form's action URL"
cmd curl $KC -c $JAR_ALICE -b $JAR_ALICE "${LOC:0:90}..."
ACTION=$(curl -sS $KC -c $JAR_ALICE -b $JAR_ALICE "$LOC" | grep -o 'action="[^"]*"' | head -1 | cut -d'"' -f2 | sed 's/&amp;/\&/g')
show "form action: ${ACTION:0:110}..."
why "Submit username and password, like the browser does"
cmd curl $KC -c $JAR_ALICE -b $JAR_ALICE -D - --data-urlencode username=alice --data-urlencode password=alice "${ACTION:0:70}..."
R=$(curl -sS $KC -c $JAR_ALICE -b $JAR_ALICE -o /dev/null -D - --data-urlencode username=alice --data-urlencode password=alice "$ACTION" | tr -d '\r')
CB=$(echo "$R" | loc); show "$(echo "$R" | grep -E '^HTTP/'; echo "location: ${CB:0:110}...")"
check "Keycloak redirects back to /oauth2/callback with a code" yes "$([[ "$CB" == https://$H/oauth2/callback\?*code=* ]] && echo yes || echo "no ($CB)")"
why "Follow the redirect: Envoy exchanges the code for tokens and sets session cookies"
cmd curl -c $JAR_ALICE -b $JAR_ALICE -D - "https://$H/oauth2/callback?state=...&code=..."
R=$(curl -sS --cacert "${CA_CERT}" --connect-to "$H:443:${GATEWAY_HOST}:443" -c $JAR_ALICE -b $JAR_ALICE -o /dev/null -D - "$CB" | tr -d '\r')
show "$(echo "$R" | grep -E '^HTTP/'; echo "$R" | grep -i '^location'; echo "$R" | grep -i '^set-cookie' | grep -v deleted | cut -c1-70 | sed 's/$/.../')"
check "back to the page first requested" "https://$H/hello" "$(echo "$R" | loc)"
check "session cookies set (access, ID, refresh token)" 3 "$(echo "$R" | grep -ciE '^set-cookie: (AccessToken|IdToken|RefreshToken)-oidc-demo=[^d]')"

step "3. Logged in: the backend gets the user's identity"
why "Same request again, now with the session cookies"
B=$(hcurl $H /hello -b $JAR_ALICE)
show "$(echo "$B" | jq -c '{path, "X-User": .headers["X-User"][0], "X-Tier": .headers["X-Tier"][0], Authorization: ((.headers["Authorization"][0] // "")[0:25] + "...")}')"
check "app answers" alice "$(echo "$B" | jq -r '.headers["X-User"][0]')"
TOKEN=$(echo "$B" | jq -r '.headers["Authorization"][0]' | cut -d' ' -f2)
MASK_VARS="$MASK_VARS TOKEN"

step "4. /admin requires tier=premium"
why "alice (premium) opens /admin"
check "alice -> 200" 200 "$(code $H /admin -b $JAR_ALICE)"
note "log bob (tier=basic) in the same way, in a second cookie jar (commands not repeated)"
QUIET_SAVE=$QUIET; QUIET=1
R=$(_hcurl $H /hello -c $JAR_BOB -b $JAR_BOB -o /dev/null -D - | tr -d '\r'); LOC=$(echo "$R" | loc)
ACTION=$(curl -sS $KC -c $JAR_BOB -b $JAR_BOB "$LOC" | grep -o 'action="[^"]*"' | head -1 | cut -d'"' -f2 | sed 's/&amp;/\&/g')
CB=$(curl -sS $KC -c $JAR_BOB -b $JAR_BOB -o /dev/null -D - --data-urlencode username=bob --data-urlencode password=bob "$ACTION" | tr -d '\r' | loc)
curl -sS --cacert "${CA_CERT}" --connect-to "$H:443:${GATEWAY_HOST}:443" -c $JAR_BOB -b $JAR_BOB -o /dev/null "$CB"
QUIET=$QUIET_SAVE
why "bob opens the app"
check "bob -> / 200" 200 "$(code $H / -b $JAR_BOB)"
why "bob opens /admin"
resp $H /admin -b $JAR_BOB
check "bob -> /admin 403" 403 "$(QUIET=1 code $H /admin -b $JAR_BOB)"

step "5. API clients: a bearer token skips the login redirect"
why "alice's access token (as the backend saw it), sent as a header, no cookies"
check "valid bearer token -> 200" 200 "$(code $H /api/orders -H "Authorization: Bearer $TOKEN")"
why "A forged bearer token is rejected, not redirected"
check "invalid bearer token -> 401" 401 "$(code $H /api/orders -H 'Authorization: Bearer abc.def.ghi')"

step "6. Logout"
why "/logout clears the session cookies and sends the browser to Keycloak's logout"
R=$(hcurl $H /logout -b $JAR_ALICE -c $JAR_ALICE -o /dev/null -D - | tr -d '\r')
show "$(echo "$R" | grep -E '^HTTP/'; echo "$R" | loc | cut -c1-110 | sed 's/$/.../'; echo "$R" | grep -i '^set-cookie: AccessToken')"
check "redirect to Keycloak end-session endpoint" "https://login.api-gateway.demo:8443/realms/demo/protocol/openid-connect/logout" "$(echo "$R" | loc | cut -d'?' -f1)"
why "The app again, with what is left in the cookie jar"
check "after logout: back to the login redirect" 302 "$(code $H /hello -b $JAR_ALICE)"

summary
