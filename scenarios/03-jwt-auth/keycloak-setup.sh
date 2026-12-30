#!/usr/bin/env bash
# Install Keycloak (dev mode) in namespace "keycloak" with a "demo" realm for
# the JWT scenario. Safe to re-run.
#
# Realm "demo":
#   users   alice / alice   tier=premium
#           bob   / bob     tier=basic
#   clients demo-client         public, password grant, aud=api-gateway-demo, 5 min tokens
#           short-lived-client  same, but 10 s tokens (to test expiry)
#           other-client        public, password grant, NO api-gateway-demo audience
#
# Issuer: http://keycloak.keycloak.svc.cluster.local:8080/realms/demo
# KC_HOSTNAME pins it, so tokens fetched through a port-forward have the same
# "iss" that the Gateway validates against.
#
# Get a token:
#   kubectl -n keycloak port-forward svc/keycloak 18080:8080 &
#   curl -s -d grant_type=password -d client_id=demo-client -d username=alice -d password=alice \
#     http://localhost:18080/realms/demo/protocol/openid-connect/token | jq -r .access_token
set -euo pipefail

KEYCLOAK_IMAGE="${KEYCLOAK_IMAGE:-quay.io/keycloak/keycloak:26.8.4}"
NS=keycloak
ISSUER_HOST="http://keycloak.${NS}.svc.cluster.local:8080"

kubectl create namespace ${NS} --dry-run=client -o yaml | kubectl apply -f -

# Admin credentials (demo only).
kubectl -n ${NS} create secret generic keycloak-admin \
  --from-literal=username=admin --from-literal=password=admin \
  --dry-run=client -o yaml | kubectl apply -f -

# Client definition shared by the three clients (audience + tier claim mappers).
client() {  # client <clientId> <token lifespan seconds> <with audience: true|false>
  local aud_mapper=""
  [[ "$3" == true ]] && aud_mapper='{"name":"audience","protocol":"openid-connect","protocolMapper":"oidc-audience-mapper","config":{"included.custom.audience":"api-gateway-demo","access.token.claim":"true","id.token.claim":"false"}},'
  cat <<JSON
    {"clientId":"$1","publicClient":true,"directAccessGrantsEnabled":true,"standardFlowEnabled":false,
     "attributes":{"access.token.lifespan":"$2"},
     "protocolMappers":[${aud_mapper}
       {"name":"tier","protocol":"openid-connect","protocolMapper":"oidc-usermodel-attribute-mapper",
        "config":{"user.attribute":"tier","claim.name":"tier","jsonType.label":"String","access.token.claim":"true","id.token.claim":"false","userinfo.token.claim":"false"}}]}
JSON
}

user() {  # user <name> <tier>
  cat <<JSON
    {"username":"$1","enabled":true,"emailVerified":true,"email":"$1@api-gateway.demo",
     "firstName":"$1","lastName":"Demo","attributes":{"tier":["$2"]},
     "credentials":[{"type":"password","value":"$1","temporary":false}]}
JSON
}

# Keycloak 24+ drops attributes that are not in the user profile; allow "tier".
USER_PROFILE='{"attributes":[{"name":"username","displayName":"${username}","permissions":{"view":["admin","user"],"edit":["admin","user"]},"validations":{"length":{"min":3,"max":255}}},{"name":"email","displayName":"${email}","permissions":{"view":["admin","user"],"edit":["admin","user"]},"validations":{"email":{}}},{"name":"firstName","displayName":"${firstName}","permissions":{"view":["admin","user"],"edit":["admin","user"]}},{"name":"lastName","displayName":"${lastName}","permissions":{"view":["admin","user"],"edit":["admin","user"]}},{"name":"tier","displayName":"Tier","permissions":{"view":["admin"],"edit":["admin"]}}]}'

REALM=$(cat <<JSON
{
  "realm": "demo",
  "enabled": true,
  "accessTokenLifespan": 300,
  "components": {
    "org.keycloak.userprofile.UserProfileProvider": [
      {"providerId": "declarative-user-profile",
       "config": {"kc.user.profile.config": [$(jq -Rn --arg p "${USER_PROFILE}" '$p')]}}
    ]
  },
  "clients": [
$(client demo-client 300 true),
$(client short-lived-client 10 true),
$(client other-client 300 false)
  ],
  "users": [
$(user alice premium),
$(user bob basic)
  ]
}
JSON
)
echo "${REALM}" | jq . >/dev/null   # validate JSON
kubectl -n ${NS} create configmap keycloak-realm --from-literal=demo-realm.json="${REALM}" \
  --dry-run=client -o yaml | kubectl apply -f -

cat <<YAML | kubectl apply -f -
apiVersion: apps/v1
kind: Deployment
metadata:
  name: keycloak
  namespace: ${NS}
spec:
  replicas: 1
  selector:
    matchLabels: {app: keycloak}
  template:
    metadata:
      labels: {app: keycloak}
      annotations:
        realm-checksum: "$(echo "${REALM}" | shasum | cut -c1-12)"
    spec:
      containers:
        - name: keycloak
          image: ${KEYCLOAK_IMAGE}
          args: ["start-dev", "--import-realm"]
          env:
            - {name: KC_BOOTSTRAP_ADMIN_USERNAME, valueFrom: {secretKeyRef: {name: keycloak-admin, key: username}}}
            - {name: KC_BOOTSTRAP_ADMIN_PASSWORD, valueFrom: {secretKeyRef: {name: keycloak-admin, key: password}}}
            - {name: KC_HOSTNAME, value: "${ISSUER_HOST}"}
            - {name: KC_HTTP_ENABLED, value: "true"}
            - {name: KC_HEALTH_ENABLED, value: "true"}
          ports:
            - {name: http, containerPort: 8080}
            - {name: management, containerPort: 9000}
          readinessProbe:
            httpGet: {path: /health/ready, port: 9000}
            periodSeconds: 5
            failureThreshold: 60
          resources:
            requests: {cpu: 250m, memory: 768Mi}
            limits: {memory: 1536Mi}
          volumeMounts:
            - {name: realm, mountPath: /opt/keycloak/data/import}
      volumes:
        - name: realm
          configMap: {name: keycloak-realm}
---
apiVersion: v1
kind: Service
metadata:
  name: keycloak
  namespace: ${NS}
spec:
  selector: {app: keycloak}
  ports:
    - {name: http, port: 8080, targetPort: 8080}
YAML

kubectl -n ${NS} rollout status deploy/keycloak --timeout=300s
echo "Keycloak ready. Issuer: ${ISSUER_HOST}/realms/demo"
echo "JWKS:   ${ISSUER_HOST}/realms/demo/protocol/openid-connect/certs"
