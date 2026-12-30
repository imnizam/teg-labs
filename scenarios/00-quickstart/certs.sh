#!/usr/bin/env bash
# Platform team: create a demo CA and a wildcard certificate for *.api-gateway.demo,
# and store it as the TLS Secret the shared Gateway's HTTPS listener uses.
#
# Usage: ./certs.sh            (re-running reuses the existing CA and cert files)
# Output: certs/ca.crt (give this to clients: curl --cacert certs/ca.crt)
set -euo pipefail
cd "$(dirname "$0")"

DOMAIN="${DOMAIN:-api-gateway.demo}"
NAMESPACE="${NAMESPACE:-platform}"
SECRET="${SECRET:-api-gateway-demo-tls}"
mkdir -p certs

if [[ ! -f certs/ca.crt ]]; then
  openssl req -x509 -sha256 -nodes -days 3650 -newkey rsa:2048 \
    -subj "/O=API Gateway Demo/CN=API Gateway Demo CA" \
    -keyout certs/ca.key -out certs/ca.crt
fi

if [[ ! -f certs/wildcard.crt ]]; then
  openssl req -nodes -newkey rsa:2048 -subj "/O=API Gateway Demo/CN=*.${DOMAIN}" \
    -keyout certs/wildcard.key -out certs/wildcard.csr
  printf 'subjectAltName=DNS:*.%s,DNS:%s\nextendedKeyUsage=serverAuth\n' "${DOMAIN}" "${DOMAIN}" > certs/ext.cnf
  openssl x509 -req -sha256 -days 825 -CA certs/ca.crt -CAkey certs/ca.key -CAcreateserial \
    -in certs/wildcard.csr -out certs/wildcard.crt -extfile certs/ext.cnf
fi

kubectl create namespace "${NAMESPACE}" --dry-run=client -o yaml | kubectl apply -f -
kubectl -n "${NAMESPACE}" create secret tls "${SECRET}" \
  --cert=certs/wildcard.crt --key=certs/wildcard.key --dry-run=client -o yaml | kubectl apply -f -

openssl x509 -in certs/wildcard.crt -noout -subject -ext subjectAltName -enddate
echo "Secret ${NAMESPACE}/${SECRET} is ready. Clients trust: $(pwd)/certs/ca.crt"
