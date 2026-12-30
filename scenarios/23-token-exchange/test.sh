#!/usr/bin/env bash
# Scenario 23 - OAuth 2.0 Token Exchange at the Gateway (composer token-exchange): automated checks.
set -uo pipefail
cd "$(dirname "$0")"; . ../common/lib.sh
H=exchange.api-gateway.demo
PORT=18083
kubectl -n keycloak port-forward svc/keycloak "${PORT}:8080" >/dev/null 2>&1 & PF=$!
trap 'kill $PF 2>/dev/null' EXIT
sleep 3
# claims JWT - the claims that matter here, from a token's payload
claims() { cut -d. -f2 | tr '_-' '/+' | awk '{l=length($0)%4; if(l==2)$0=$0"=="; else if(l==3)$0=$0"="; print}' | base64 -d 2>/dev/null | jq -c '{aud, azp, user: .preferred_username}'; }

step "0. Keycloak cluster and the policy"
why "Cluster 'keycloak' added to Gateway eg's Envoy by an EnvoyPatchPolicy (Keycloak is not published)"
run kubectl -n platform get envoypatchpolicy keycloak-cluster -o jsonpath='{"Programmed="}{.status.ancestors[0].conditions[?(@.type=="Programmed")].status}'
check "patch programmed" True "$(kubectl -n platform get envoypatchpolicy keycloak-cluster -o jsonpath='{.status.ancestors[0].conditions[?(@.type=="Programmed")].status}')"
why "Token-exchange policy on the route (the client secret is not shown)"
run kubectl -n exchange-demo get envoyextensionpolicy token-exchange -o jsonpath='{.spec.dynamicModule[0].filterName}{"  client_id="}{.spec.dynamicModule[0].config.client_id}{"  audience="}{.spec.dynamicModule[0].config.audience}{"  Accepted="}{.status.ancestors[0].conditions[?(@.type=="Accepted")].status}'

step "1. alice logs in to the web app"
why "Token for alice from client web-app (password grant, demo only)"
cmd curl -d grant_type=password -d client_id=web-app -d username=alice -d password=alice "localhost:${PORT}/realms/exchange/protocol/openid-connect/token" "| jq -r .access_token"
TOKEN=$(curl -s -d grant_type=password -d client_id=web-app -d username=alice -d password=alice "localhost:${PORT}/realms/exchange/protocol/openid-connect/token" | jq -r .access_token)
MASK_VARS="TOKEN"
C1=$(echo "$TOKEN" | claims); show "$C1"
check "user's token is for the gateway" '"gateway"' "$(echo "$C1" | jq -c .aud)"

step "2. The Gateway exchanges it; the backend gets a token minted for it"
why "Call the API with alice's token; the echo backend shows the Authorization header it received"
cmd curl -H "Authorization: Bearer \$TOKEN" "https://$H/orders" "| jq -r '.headers.Authorization[0]'"
R=$(_hcurl $H /orders -H "Authorization: Bearer ${TOKEN}")
UP=$(echo "$R" | jq -r '.headers.Authorization[0] // ""' | sed 's/^Bearer //')
C2=$(echo "$UP" | claims); show "$C2"
check "request allowed" 200 "$(code $H /orders -H "Authorization: Bearer ${TOKEN}")"
check "backend token audience" '"orders-api"' "$(echo "$C2" | jq -c .aud)"
check "backend token issued to the gateway client" gateway "$(echo "$C2" | jq -r .azp)"
check "backend token still names the user" alice "$(echo "$C2" | jq -r .user)"
check "the user's original token did not reach the backend" yes "$([[ -n "$UP" && "$UP" != "$TOKEN" ]] && echo yes || echo no)"

step "3. No token or a bad token: the exchange fails at the Gateway"
why "No Authorization header"
check "no token" 401 "$(code $H /orders)"
why "A token Keycloak didn't issue"
cmd curl -H 'Authorization: Bearer not-a-real-token' "https://$H/orders"
show "$(_hcurl $H /orders -H 'Authorization: Bearer not-a-real-token' -w ' [%{http_code}]')"
check "invalid token" 401 "$(code $H /orders -H 'Authorization: Bearer not-a-real-token')"

summary
