# 24 – Decrypt and verify encrypted tokens (JWE) at the Gateway

Some identity providers issue **encrypted** tokens (JWE), so the claims are hidden from the client and anything in between.
On `jwe.api-gateway.demo` the Gateway decrypts the token with its private key, **verifies** the signed JWT inside (issuer, audience, expiry, signature), and forwards the plain JWT to the backend.

TEG feature: two filters of TEG's built-in `composer` module chained on one route, `jwe-decrypt` then `opa`, with the private key delivered as a **Secret by TEG auto-mount**.

## Tested with

| Component | Version |
|-----------|---------|
| TEG | Tetrate Enterprise Gateway for Envoy v1.10.1.3, enterprise edition (chart `teg-envoy-gateway-helm` v1.10.1, Envoy Gateway v1.10.1 inside) |
| Envoy proxy | v1.40.2 (TEG image `envoy:distroless-v1.10.1.1`) |
| Extension | composer filters `jwe-decrypt` and `opa` (built into the TEG Envoy image; not in the FIPS image) |
| Tokens | JWE `RSA-OAEP` + `A256GCM`, inner JWT `RS256`, made by [`jwe.js`](jwe.js) (Node.js, no packages) |
| Kubernetes | Amazon EKS v1.37 |
| Tested on | 2026-12-30: **12/12 checks passed** |

## What it shows

| Token sent | Result |
|------------|--------|
| JWE (5 parts) wrapping a valid JWT | 200; backend gets the inner JWT (3 parts) and `x-jwt-subject: alice` |
| none | **401** `Missing, undecryptable or invalid token` |
| JWE encrypted for another key | **401** |
| JWE with a forged inner JWT (signed by someone else) | **401** |
| JWE with an inner JWT for another audience, or expired | **401** |
| plain valid JWT, not encrypted | 200: encryption itself isn't enforced (see Notes) |

## How it works

```
Bearer <JWE> ──► jwe-decrypt ── Authorization: Bearer <JWT> ──► opa: io.jwt.decode_verify(JWT, JWKS, iss, aud) ──► backend
                 key: /etc/teg/auto-mounts/jwe-key/private.pem      401 unless valid
```

1. **The key.** [`setup.sh`](setup.sh) creates the key pairs in `certs/` (git-ignored) and the Secret `platform/jwe-key` with the auto-mount label and annotations.
   TEG mounts it into the Envoy pods; the script waits for that rollout before applying the policy.
2. **Decrypting.** `jwe-decrypt` (`algorithm: RSA-OAEP`) reads `Authorization`, strips `Bearer `, decrypts, and writes the inner JWT back to `Authorization`.
   It only transforms: a token it can't decrypt passes through unchanged.
3. **Verifying.** The next filter in the same policy is `opa`. Its Rego verifies the JWT with the issuer's public key (a JWKS that `setup.sh` fills in), checks `iss` and `aud` (and `exp`), and denies everything else with 401.
   On success it adds `x-jwt-subject` for the backend.
4. **Why not Envoy Gateway's JWT check?** `SecurityPolicy jwt` runs before dynamic modules, so it would see the encrypted token.
   `EnvoyProxy.filterOrder` could move dynamic modules first, but only for the whole Gateway, which would also put OPA and Cedar ahead of authentication on every other route.

## Files

| File | Purpose |
|------|---------|
| [`setup.sh`](setup.sh) | Keys, the auto-mount Secret, waits for the Envoy rollout, applies the app with the JWKS |
| [`jwe.js`](jwe.js) | Builds test tokens: signed JWT, JWE, JWKS (Node.js built-in crypto) |
| [`app.yaml`](app.yaml) | Namespace `jwe-demo`, echo backend, HTTPRoute, policy with `jwe-decrypt` + `opa` (`__ISSUER_JWKS__` filled in by `setup.sh`) |
| [`test.sh`](test.sh) | Automated checks |

## Prerequisites

TEG enterprise edition (not FIPS), the platform build, local `openssl` and `node`.

## Deploy

```bash
./scenarios/24-jwe-decrypt/setup.sh
```

## Test

```bash
./scenarios/24-jwe-decrypt/test.sh
```

## Results

Recorded on 2026-12-30 on TEG with `./scenarios/24-jwe-decrypt/test.sh`. `$GW` is the Gateway's load balancer address; `$JWE` and `$JWT` are the test tokens.

```
0. Key auto-mounted, policy accepted

    # Which dynamic modules does TEG load into every Envoy (fleet config)?
    $ kubectl -n envoy-gateway-system get configmap envoy-gateway-config | grep -A6 dynamicModules
    | composer 

    # Secret jwe-key mounted into the Envoy pods of Gateway eg by TEG auto-mount
    $ kubectl -n platform get deploy eg -o 'jsonpath={range .spec.template.spec.volumes[?(@.secret.secretName=="jwe-key")]}{.name}{" <- secret "}{.secret.secretName}{end}'
    | teg-auto-mount-f44f00f26b7a <- secret jwe-key
  PASS jwe-key Secret mounted (got jwe-key)

    # Two composer filters, in this order
    $ kubectl -n jwe-demo get envoyextensionpolicy jwe-decrypt -o 'jsonpath={.spec.dynamicModule[*].filterName}{"  Accepted="}{.status.ancestors[0].conditions[?(@.type=="Accepted")].status}'
    | jwe-decrypt opa  Accepted=True
  PASS filter order (got jwe-decrypt opa)

1. An encrypted token: decrypted at the Gateway, verified, forwarded as a JWT
    | header: {"alg":"RSA-OAEP","enc":"A256GCM","cty":"JWT"}   parts: 5
  PASS client token is a JWE (5 parts) (got 5)

    # Call the API with it
    $ curl -H "Authorization: Bearer $JWE" -o /dev/null -w "%{http_code}" https://jwe.api-gateway.demo/orders
  PASS valid JWE (got 200)

    # What the backend receives: the inner, signed JWT (3 parts) and the subject from OPA
    $ curl -H 'Authorization: Bearer $JWE' https://jwe.api-gateway.demo/orders | jq '.headers'
    | Authorization: Bearer eyJhbGciOiJSUzI1NiIsInR5...   x-jwt-subject: alice
  PASS backend gets the inner JWT (got yes)
  PASS backend gets the subject (got alice)

2. Rejected at the Gateway (401)

    # what a rejected client receives:
    # No token
    $ curl -D - https://jwe.api-gateway.demo/orders
    | HTTP/2 401 
    | Missing, undecryptable or invalid token

    # No token
    $ curl -o /dev/null -w "%{http_code}" https://jwe.api-gateway.demo/orders
  PASS no token (got 401)

    # Encrypted for another gateway (wrong public key): can't be decrypted
    $ curl -H "Authorization: Bearer eyJhbGciO…" -o /dev/null -w "%{http_code}" https://jwe.api-gateway.demo/orders
  PASS JWE for a different key (got 401)

    # Properly encrypted, but the inner JWT is signed by someone else (forged)
    $ curl -H "Authorization: Bearer eyJhbGciO…" -o /dev/null -w "%{http_code}" https://jwe.api-gateway.demo/orders
  PASS forged inner JWT (got 401)

    # Properly encrypted and signed, but for another audience
    $ curl -H "Authorization: Bearer eyJhbGciO…" -o /dev/null -w "%{http_code}" https://jwe.api-gateway.demo/orders
  PASS wrong audience (got 401)

    # Expired
    $ curl -H "Authorization: Bearer eyJhbGciO…" -o /dev/null -w "%{http_code}" https://jwe.api-gateway.demo/orders
  PASS expired (got 401)

3. Known limit: encryption itself is not enforced

    # jwe-decrypt passes a token it can't decrypt through unchanged, so a plain JWT signed by the

    # trusted issuer is accepted too (the signature check is what grants access)
    # Plain, valid JWT, not encrypted
    $ curl -H "Authorization: Bearer $JWT" -o /dev/null -w "%{http_code}" https://jwe.api-gateway.demo/orders
  PASS plain signed JWT (documented behaviour) (got 200)

12 passed, 0 failed
```

## Notes

- **Apply the Secret first, then the policy.** The first attempt applied both together: the old Envoy pods got the filter config before they had the key file, and Envoy rejected the listener update. `setup.sh` now waits for the rollout.
- **Encryption isn't enforced, the signature is.** A plain JWT signed by the trusted issuer is accepted too, because `jwe-decrypt` passes it through.
  The idea was to have `jwe-decrypt` write the JWT to dynamic metadata (`output_metadata`), which clients can't forge, and have OPA verify only that; in TEG v1.10 the metadata didn't reach the `opa` filter (tested with and without `output_header`).
  The signature check is what grants access; encryption only keeps the claims confidential in transit.
- **Keys:** the gateway holds the JWE **private** key; issuers encrypt with its public key. Rotating it means a new Secret, a rollout, and issuers switching keys; plan an overlap.

## Clean up

```bash
kubectl delete -f scenarios/24-jwe-decrypt/app.yaml
kubectl -n platform delete secret jwe-key       # rolls the Envoy pods
```
