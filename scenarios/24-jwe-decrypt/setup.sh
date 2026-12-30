#!/usr/bin/env bash
# Scenario 24: create the key pairs (local, in certs/, not committed), store the
# gateway's JWE decryption key as an auto-mounted Secret, and apply the app with
# the issuer's public key (JWKS) filled in. Needs openssl and node.
#   certs/jwe-private.pem / jwe-public.pem   the gateway decrypts with the private key;
#                                            token issuers encrypt with the public key
#   certs/issuer-private.pem                 signs the inner JWT (demo issuer)
# Safe to re-run: existing keys are reused.
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p certs
[[ -f certs/jwe-private.pem ]] || openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out certs/jwe-private.pem 2>/dev/null
openssl pkey -in certs/jwe-private.pem -pubout -out certs/jwe-public.pem
[[ -f certs/issuer-private.pem ]] || openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out certs/issuer-private.pem 2>/dev/null

kubectl -n platform create secret generic jwe-key --from-file=private.pem=certs/jwe-private.pem \
  --dry-run=client -o yaml \
  | kubectl label --local -f - teg.tetrate.io/auto-mount=true -o yaml \
  | kubectl annotate --local -f - teg.tetrate.io/scope=Gateway teg.tetrate.io/targets=platform/eg -o yaml \
  | kubectl apply -f -

# TEG adds the Secret as a volume to the Envoy Deployment, which rolls the pods.
# Wait for that before applying the policy: Envoy pods that don't have the key
# file yet reject the filter config (found while testing).
for _ in $(seq 30); do
  kubectl -n platform get deploy eg -o jsonpath='{.spec.template.spec.volumes[*].secret.secretName}' | grep -qw jwe-key && break
  sleep 2
done
kubectl -n platform rollout status deploy/eg --timeout=300s
# The OPA step verifies the decrypted JWT against the issuer's public key (JWKS).
JWKS=$(node jwe.js jwks certs/issuer-private.pem)
sed "s|__ISSUER_JWKS__|${JWKS}|" app.yaml | kubectl apply -f -
