#!/usr/bin/env bash
# Scenario 23: add realm "exchange" to the Keycloak of scenario 03 (installs it if
# missing), then apply the Envoy cluster for Keycloak and the app, with the gateway
# client's secret filled in. Safe to re-run: an existing realm is kept, and the
# secret is read back from Keycloak.
#
# Realm "exchange":
#   web-app     public client, password grant (stands in for the user's front end);
#               its tokens carry aud=gateway, so the gateway may exchange them
#   gateway     confidential client with Standard Token Exchange enabled; the
#               gateway's identity when it calls Keycloak
#   orders-api  the backend's audience: tokens the backend accepts must say aud=orders-api
#   user alice / alice
set -euo pipefail
cd "$(dirname "$0")"
PORT="${PORT:-18082}"
NS=keycloak

if ! kubectl -n ${NS} get deploy keycloak >/dev/null 2>&1; then
  ../03-jwt-auth/keycloak-setup.sh
fi
kubectl -n ${NS} rollout status deploy/keycloak --timeout=300s >/dev/null
kubectl -n ${NS} port-forward svc/keycloak "${PORT}:8080" >/dev/null 2>&1 & PF=$!
trap 'kill $PF 2>/dev/null' EXIT
for _ in $(seq 30); do curl -sf "localhost:${PORT}/realms/master" >/dev/null && break; sleep 1; done

ADMIN_PW=$(kubectl -n ${NS} get secret keycloak-admin -o jsonpath='{.data.password}' | base64 -d)
TOKEN=$(curl -sS -d grant_type=password -d client_id=admin-cli -d username=admin --data-urlencode "password=${ADMIN_PW}" \
  "localhost:${PORT}/realms/master/protocol/openid-connect/token" | jq -r .access_token)
kc() { curl -sS --fail-with-body -H "Authorization: Bearer ${TOKEN}" -H 'content-type: application/json' "$@"; }

if ! kc "localhost:${PORT}/admin/realms/exchange" >/dev/null 2>&1; then
  SECRET=$(openssl rand -hex 16)
  kc -X POST "localhost:${PORT}/admin/realms" -d @- <<JSON
{
  "realm": "exchange", "enabled": true, "accessTokenLifespan": 300,
  "clients": [
    {"clientId": "web-app", "publicClient": true, "directAccessGrantsEnabled": true, "standardFlowEnabled": false,
     "protocolMappers": [{"name": "aud-gateway", "protocol": "openid-connect", "protocolMapper": "oidc-audience-mapper",
       "config": {"included.client.audience": "gateway", "access.token.claim": "true", "id.token.claim": "false"}}]},
    {"clientId": "gateway", "publicClient": false, "secret": "${SECRET}",
     "standardFlowEnabled": false, "directAccessGrantsEnabled": false, "serviceAccountsEnabled": false,
     "attributes": {"standard.token.exchange.enabled": "true"},
     "protocolMappers": [{"name": "aud-orders-api", "protocol": "openid-connect", "protocolMapper": "oidc-audience-mapper",
       "config": {"included.client.audience": "orders-api", "access.token.claim": "true", "id.token.claim": "false"}}]},
    {"clientId": "orders-api", "publicClient": false, "standardFlowEnabled": false, "directAccessGrantsEnabled": false}
  ],
  "users": [
    {"username": "alice", "enabled": true, "emailVerified": true, "email": "alice@api-gateway.demo",
     "firstName": "Alice", "lastName": "Demo", "credentials": [{"type": "password", "value": "alice", "temporary": false}]}
  ]
}
JSON
  echo "Realm 'exchange' created"
fi
CID=$(kc "localhost:${PORT}/admin/realms/exchange/clients?clientId=gateway" | jq -r '.[0].id')
SECRET=$(kc "localhost:${PORT}/admin/realms/exchange/clients/${CID}/client-secret" | jq -r .value)

kubectl apply -f platform/keycloak-cluster.yaml >/dev/null
sed "s/__CLIENT_SECRET__/${SECRET}/" app.yaml | kubectl apply -f -
