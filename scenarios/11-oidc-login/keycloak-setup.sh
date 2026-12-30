#!/usr/bin/env bash
# Keycloak (dev mode) for scenario 11: browser login (OIDC authorization-code flow).
# Its own instance in namespace "oidc-idp", separate from scenario 03's Keycloak.
# Safe to re-run.
#
# Keycloak is NOT published on the internet. It serves HTTPS itself, with the
# shared *.api-gateway.demo certificate, as https://login.api-gateway.demo:8443.
# A browser reaches it through a port-forward plus a hosts entry:
#   kubectl -n oidc-idp port-forward svc/keycloak 8443:8443
#   /etc/hosts:  127.0.0.1 login.api-gateway.demo
# Envoy talks to Keycloak in-cluster (code exchange, JWKS) over the Service on
# plain http :8080.  (Envoy Gateway requires an https issuer URL.)
#
# Realm "demo":
#   users   alice / alice   tier=premium
#           bob   / bob     tier=basic
#   client  oidc-client     confidential, authorization-code flow,
#                           redirect https://oidc.api-gateway.demo/oauth2/callback
#
# The admin password and the client secret are random. They are kept in
# Secrets (oidc-idp/keycloak-admin, oidc-demo/oidc-client-secret) and reused on
# re-runs.
set -euo pipefail

KEYCLOAK_IMAGE="${KEYCLOAK_IMAGE:-quay.io/keycloak/keycloak:26.8.4}"
NS=oidc-idp
APP_NS=oidc-demo
PUBLIC_URL="https://login.api-gateway.demo:8443"   # what the browser uses (port-forward)
APP_HOST="oidc.api-gateway.demo"

for n in ${NS} ${APP_NS}; do kubectl create namespace $n --dry-run=client -o yaml | kubectl apply -f - >/dev/null; done
kubectl label namespace ${APP_NS} shared-gateway-access=true --overwrite >/dev/null

# existing_or_random NS SECRET KEY -> keep a value across re-runs
existing_or_random() {
  local v; v=$(kubectl -n "$1" get secret "$2" -o jsonpath="{.data.$3}" 2>/dev/null | base64 -d 2>/dev/null || true)
  [[ -n "$v" ]] && echo "$v" || openssl rand -hex 16
}
ADMIN_PASSWORD=$(existing_or_random ${NS} keycloak-admin password)
CLIENT_SECRET=$(existing_or_random ${APP_NS} oidc-client-secret client-secret)
kubectl -n ${NS} create secret generic keycloak-admin --from-literal=username=admin --from-literal=password="${ADMIN_PASSWORD}" \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null
# The SecurityPolicy reads the client secret from here (key "client-secret").
# Keycloak's TLS certificate: a copy of the shared wildcard cert (from 00-quickstart/certs.sh).
kubectl -n platform get secret api-gateway-demo-tls -o json \
  | jq '{apiVersion, kind, type, data, metadata: {name: "keycloak-tls", namespace: "'${NS}'"}}' | kubectl apply -f - >/dev/null
kubectl -n ${APP_NS} create secret generic oidc-client-secret --from-literal=client-secret="${CLIENT_SECRET}" \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null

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
  "ssoSessionIdleTimeout": 1800,
  "components": {
    "org.keycloak.userprofile.UserProfileProvider": [
      {"providerId": "declarative-user-profile",
       "config": {"kc.user.profile.config": [$(jq -Rn --arg p "${USER_PROFILE}" '$p')]}}
    ]
  },
  "clients": [
    {"clientId":"oidc-client","publicClient":false,"secret":"${CLIENT_SECRET}",
     "standardFlowEnabled":true,"directAccessGrantsEnabled":false,
     "redirectUris":["https://${APP_HOST}/oauth2/callback"],
     "attributes":{"post.logout.redirect.uris":"https://${APP_HOST}/*"},
     "protocolMappers":[
       {"name":"audience","protocol":"openid-connect","protocolMapper":"oidc-audience-mapper",
        "config":{"included.custom.audience":"api-gateway-demo","access.token.claim":"true","id.token.claim":"false"}},
       {"name":"tier","protocol":"openid-connect","protocolMapper":"oidc-usermodel-attribute-mapper",
        "config":{"user.attribute":"tier","claim.name":"tier","jsonType.label":"String","access.token.claim":"true","id.token.claim":"true","userinfo.token.claim":"true"}}]}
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
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null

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
            # Frontend URL (issuer, login page): what the browser uses.
            - {name: KC_HOSTNAME, value: "${PUBLIC_URL}"}
            # Back-channel (token, JWKS) answers on whatever host is called: Envoy uses the Service.
            - {name: KC_HOSTNAME_BACKCHANNEL_DYNAMIC, value: "true"}
            - {name: KC_HTTP_ENABLED, value: "true"}           # :8080 for in-cluster callers
            - {name: KC_HTTPS_CERTIFICATE_FILE, value: /tls/tls.crt}   # :8443 for browsers
            - {name: KC_HTTPS_CERTIFICATE_KEY_FILE, value: /tls/tls.key}
            - {name: KC_HEALTH_ENABLED, value: "true"}
          ports:
            - {name: http, containerPort: 8080}
            - {name: https, containerPort: 8443}
            - {name: management, containerPort: 9000}
          readinessProbe:
            httpGet: {path: /health/ready, port: 9000, scheme: HTTPS}   # management port uses TLS once HTTPS is on
            periodSeconds: 5
            failureThreshold: 60
          resources:
            requests: {cpu: 250m, memory: 768Mi}
            limits: {memory: 1536Mi}
          volumeMounts:
            - {name: realm, mountPath: /opt/keycloak/data/import}
            - {name: tls, mountPath: /tls, readOnly: true}
      volumes:
        - name: realm
          configMap: {name: keycloak-realm}
        - name: tls
          secret: {secretName: keycloak-tls}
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
    - {name: https, port: 8443, targetPort: 8443}
YAML

kubectl -n ${NS} rollout status deploy/keycloak --timeout=300s
echo "Keycloak ready (not published). Issuer: ${PUBLIC_URL}/realms/demo"
echo "Browser access: kubectl -n ${NS} port-forward svc/keycloak 8443:8443   (and 127.0.0.1 login.api-gateway.demo in /etc/hosts)"
echo "Admin password: kubectl -n ${NS} get secret keycloak-admin -o jsonpath='{.data.password}' | base64 -d"
