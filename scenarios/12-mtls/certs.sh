#!/usr/bin/env bash
# Certificates for scenario 12 (mutual TLS), written to ./certs (git-ignored)
# and loaded into the cluster. Safe to re-run: existing files are reused.
#
# Two separate trust domains:
#   client-ca   signs certificates of CLIENTS calling the Gateway
#               (client-a: trusted; rogue-client: signed by another CA, not trusted)
#   backend-ca  signs the BACKEND's server certificate and the certificate
#               ENVOY presents to the backend
#
# Kubernetes objects:
#   platform/mtls-client-ca        ConfigMap  CA the Gateway uses to verify clients
#   platform/envoy-backend-client  Secret     Envoy's client certificate towards backends
#   mtls-demo/backend-ca           ConfigMap  CA Envoy uses to verify the backend
#   mtls-demo/backend-tls          Secret     backend server cert + CA it uses to verify Envoy
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p certs; cd certs
BACKEND_HOST=echo-mtls.mtls-demo.svc.cluster.local

ca() {  # ca NAME CN
  [[ -f $1.crt ]] || openssl req -x509 -newkey rsa:2048 -nodes -sha256 -days 825 -subj "/O=API Gateway Demo/CN=$2" \
    -keyout $1.key -out $1.crt 2>/dev/null
}
leaf() {  # leaf NAME CN CA EKU [SAN]
  [[ -f $1.crt ]] && return
  openssl req -newkey rsa:2048 -nodes -sha256 -subj "/O=API Gateway Demo/CN=$2" -keyout $1.key -out $1.csr 2>/dev/null
  { echo "extendedKeyUsage=$4"; [[ -n "${5:-}" ]] && echo "subjectAltName=$5"; } > $1.ext
  openssl x509 -req -sha256 -days 825 -CA $3.crt -CAkey $3.key -CAcreateserial -in $1.csr -out $1.crt -extfile $1.ext 2>/dev/null
}
ca client-ca "Demo Client CA"
ca rogue-ca "Untrusted CA"
ca backend-ca "Demo Backend CA"
leaf client-a     client-a       client-ca  clientAuth "URI:spiffe://api-gateway.demo/client-a"
leaf rogue-client rogue-client   rogue-ca   clientAuth
leaf backend      "${BACKEND_HOST}" backend-ca serverAuth "DNS:${BACKEND_HOST}"
leaf envoy-client envoy-gateway  backend-ca clientAuth

apply() { kubectl apply -f - >/dev/null; }
kubectl create namespace mtls-demo --dry-run=client -o yaml | apply
kubectl label namespace mtls-demo shared-gateway-access=true --overwrite >/dev/null
kubectl -n platform create configmap mtls-client-ca --from-file=ca.crt=client-ca.crt --dry-run=client -o yaml | apply
kubectl -n platform create secret tls envoy-backend-client --cert=envoy-client.crt --key=envoy-client.key --dry-run=client -o yaml | apply
kubectl -n mtls-demo create configmap backend-ca --from-file=ca.crt=backend-ca.crt --dry-run=client -o yaml | apply
kubectl -n mtls-demo create secret generic backend-tls --from-file=tls.crt=backend.crt --from-file=tls.key=backend.key \
  --from-file=ca.crt=backend-ca.crt --dry-run=client -o yaml | apply
for c in client-a rogue-client backend envoy-client; do printf '%-13s ' $c; openssl x509 -in $c.crt -noout -subject -issuer | tr '\n' ' '; echo; done
echo "Client certificates for curl: $(pwd)/client-a.crt / client-a.key"
