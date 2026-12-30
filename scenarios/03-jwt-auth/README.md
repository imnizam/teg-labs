# 03 – JWT authentication, claim-based routing and authorization (Keycloak)

`token-auth.api-gateway.demo` (HTTPS) is protected with JWTs issued by an in-cluster Keycloak.
Envoy validates every token at the Gateway, routes requests by a claim, and allows one path only for a specific claim value.

## Tested with

| Component | Version |
|-----------|---------|
| TEG | Tetrate Enterprise Gateway for Envoy v1.10.1.3, enterprise edition (chart `teg-envoy-gateway-helm` v1.10.1, Envoy Gateway v1.10.1 inside) |
| Envoy proxy | v1.40.2 (TEG image `envoy:distroless-v1.10.1.1`) |
| Gateway API CRDs | v1.6.1, experimental channel (bundled with the chart) |
| Keycloak | 26.8.4 (`start-dev`) |
| Kubernetes | Amazon EKS v1.37, 2 nodes (us-west-2a, us-west-2b) |
| Tested on | 2026-12-30: **19/19 checks passed** |

## What it shows

| Request | Result |
|---------|--------|
| `/public` without a token | 200 (route has no policy) |
| No token | **401** `Jwt is missing` |
| Valid token | **200** |
| Malformed token, or altered signature | **401** |
| Valid signature, wrong audience | **403** `Audiences in Jwt are not allowed` |
| Expired token | **401** `Jwt is expired` (after the 60 s clock-skew allowance) |
| `tier=premium` claim | Routed to `echo-premium` |
| `tier=basic` claim | Routed to `echo-standard` |
| `tier=basic` token plus a spoofed `x-tier: premium` header | Still `echo-standard` (the claim overwrites the header) |
| `/reports` with `tier=premium` | **200** |
| `/reports` with `tier=basic` (invalid claim) | **403** |

## How it works

```
                      ┌─ SecurityPolicy jwt-api ─────────────────────────────┐
client ─Bearer JWT──► │ verify signature (JWKS from Keycloak), iss, aud, exp │──► HTTPRoute api
                      │ claimToHeaders: tier → x-tier, preferred_username → x-user │    x-tier: premium → echo-premium
                      │ recomputeRoute: true (route re-selected on x-tier)   │    otherwise       → echo-standard
                      └───────────────────────────────────────────────────────┘
                      ┌─ SecurityPolicy jwt-reports ─────────────────────────┐
                      │ same JWT checks + authorization: Allow tier=premium, │──► HTTPRoute reports (/reports)
                      │ defaultAction: Deny (403)                            │
                      └───────────────────────────────────────────────────────┘
```

**Keycloak** ([`keycloak-setup.sh`](keycloak-setup.sh)) creates a `demo` realm:

| Item | Detail |
|------|--------|
| User `alice` / `alice` | Attribute `tier=premium` |
| User `bob` / `bob` | Attribute `tier=basic` |
| Client `demo-client` | Public client with password grant. Tokens carry `aud=api-gateway-demo` and the `tier` claim. 5-minute tokens |
| Client `short-lived-client` | Same, with 10-second tokens (for the expiry test) |
| Client `other-client` | No `api-gateway-demo` audience (for the audience test) |

`KC_HOSTNAME` pins the issuer to `http://keycloak.keycloak.svc.cluster.local:8080/realms/demo`.
Tokens fetched through a `kubectl port-forward` therefore carry the same `iss` that the Gateway expects.

**Gateway** ([`app.yaml`](app.yaml)):
- **JWKS:** `remoteJWKS.uri` points at Keycloak's certificates endpoint through the in-cluster Service DNS name. No `Backend` resource is needed.
- **Audience:** `audiences: [api-gateway-demo]` rejects tokens minted for other clients.
- **Claim routing:** `claimToHeaders` with `recomputeRoute: true` lets an ordinary HTTPRoute header match route on a claim.
- **Claim authorization:** `authorization.rules[].principal.jwt.claims` allows only matching claims, and `defaultAction: Deny` blocks everything else.

## Files

| File | Purpose |
|------|---------|
| [`keycloak-setup.sh`](keycloak-setup.sh) | Installs Keycloak and imports the realm (namespace `keycloak`). Safe to re-run |
| [`app.yaml`](app.yaml) | Namespace `jwt-demo`, two backends, three HTTPRoutes, two SecurityPolicies |
| [`test.sh`](test.sh) | Automated checks. Fetches real tokens from Keycloak; takes about 2 minutes because of the expiry test |

## Prerequisites

Platform with the HTTPS listener: `./scenarios/00-quickstart/certs.sh && kubectl apply -k scenarios/00-quickstart`.

## Deploy

```bash
./scenarios/03-jwt-auth/keycloak-setup.sh          # about 1-2 minutes until Keycloak is ready
kubectl apply -f scenarios/03-jwt-auth/app.yaml
```

## Test

```bash
./scenarios/03-jwt-auth/test.sh
```

By hand:

```bash
kubectl -n keycloak port-forward svc/keycloak 18080:8080 &
TOKEN=$(curl -s -d grant_type=password -d client_id=demo-client -d username=alice -d password=alice \
  http://localhost:18080/realms/demo/protocol/openid-connect/token | jq -r .access_token)

GW=$(kubectl -n platform get gateway eg -o jsonpath='{.status.addresses[0].value}')
c() { curl -s --cacert scenarios/00-quickstart/certs/ca.crt --connect-to token-auth.api-gateway.demo:443:$GW:443 "$@"; }

c -o /dev/null -w '%{http_code}\n' https://token-auth.api-gateway.demo/orders                 # 401
c -H "Authorization: Bearer $TOKEN" https://token-auth.api-gateway.demo/orders | jq -r .pod  # echo-premium-...
c -H "Authorization: Bearer $TOKEN" -o /dev/null -w '%{http_code}\n' https://token-auth.api-gateway.demo/reports/q4  # 200
```

## Results

Recorded on 2026-12-30 on TEG with `./scenarios/03-jwt-auth/test.sh` (full run of all scenarios, every check passed). `$GW` is the Gateway's load balancer address. For how to read the `$`, `|` and `#` lines, see [Reading the test output](../../README.md#reading-the-test-output).

```
0. Get tokens from Keycloak (realm demo)

    # Reach Keycloak on localhost to request tokens
    $ kubectl -n keycloak port-forward svc/keycloak 18080:8080 &

    # Log in to Keycloak as alice through client demo-client and keep the token (output: its claims)
    $ ALICE=$(curl -s -d grant_type=password -d client_id=demo-client -d username=alice -d password=alice http://localhost:18080/realms/demo/protocol/openid-connect/token | jq -r .access_token)
    | {"iss":"http://keycloak.keycloak.svc.cluster.local:8080/realms/demo","aud":"api-gateway-demo","azp":"demo-client","preferred_username":"alice","tier":"premium","ttl_s":300}

    # Log in to Keycloak as bob through client demo-client and keep the token (output: its claims)
    $ BOB=$(curl -s -d grant_type=password -d client_id=demo-client -d username=bob -d password=bob http://localhost:18080/realms/demo/protocol/openid-connect/token | jq -r .access_token)
    | {"iss":"http://keycloak.keycloak.svc.cluster.local:8080/realms/demo","aud":"api-gateway-demo","azp":"demo-client","preferred_username":"bob","tier":"basic","ttl_s":300}

    # Log in to Keycloak as alice through client other-client and keep the token (output: its claims)
    $ OTHER=$(curl -s -d grant_type=password -d client_id=other-client -d username=alice -d password=alice http://localhost:18080/realms/demo/protocol/openid-connect/token | jq -r .access_token)
    | {"iss":"http://keycloak.keycloak.svc.cluster.local:8080/realms/demo","aud":null,"azp":"other-client","preferred_username":"alice","tier":"premium","ttl_s":300}

    # Log in to Keycloak as bob through client short-lived-client and keep the token (output: its claims)
    $ SHORT=$(curl -s -d grant_type=password -d client_id=short-lived-client -d username=bob -d password=bob http://localhost:18080/realms/demo/protocol/openid-connect/token | jq -r .access_token)
    | {"iss":"http://keycloak.keycloak.svc.cluster.local:8080/realms/demo","aud":"api-gateway-demo","azp":"short-lived-client","preferred_username":"bob","tier":"basic","ttl_s":10}

    # TAMPERED = $ALICE with the last 5 signature characters replaced by AAAAA

1. Authentication

    # /public has no JWT policy: no token needed
    $ curl -o /dev/null -w "%{http_code}" https://token-auth.api-gateway.demo/public
  PASS /public without a token (got 200)

    # Protected route without a token: see the rejection
    $ curl -D - https://token-auth.api-gateway.demo/orders
    | HTTP/2 401 
    | www-authenticate: Bearer realm="https://token-auth.api-gateway.demo/orders"
    | Jwt is missing

    # Status code without a token
    $ curl -o /dev/null -w "%{http_code}" https://token-auth.api-gateway.demo/orders
  PASS no token -> 401 (got 401)

    # Valid token for alice (tier=premium)
    $ curl -H "Authorization: Bearer $ALICE" -o /dev/null -w "%{http_code}" https://token-auth.api-gateway.demo/orders
  PASS valid token (alice) -> 200 (got 200)

    # Valid token for bob (tier=basic)
    $ curl -H "Authorization: Bearer $BOB" -o /dev/null -w "%{http_code}" https://token-auth.api-gateway.demo/orders
  PASS valid token (bob) -> 200 (got 200)

    # Garbage instead of a JWT: see the rejection
    $ curl -D - -H "Authorization: Bearer not-a-jwt" https://token-auth.api-gateway.demo/orders
    | HTTP/2 401 
    | www-authenticate: Bearer realm="https://token-auth.api-gateway.demo/orders", error="invalid_token"
    | Jwt is not in the form of Header.Payload.Signature with two dots and 3 sections

    # Status code for the garbage token
    $ curl -H "Authorization: Bearer not-a-jwt" -o /dev/null -w "%{http_code}" https://token-auth.api-gateway.demo/orders
  PASS malformed token -> 401 (got 401)

    # Token with a broken signature: see the rejection
    $ curl -D - -H "Authorization: Bearer $TAMPERED" https://token-auth.api-gateway.demo/orders
    | HTTP/2 401 
    | www-authenticate: Bearer realm="https://token-auth.api-gateway.demo/orders", error="invalid_token"
    | Jwt verification fails

    # Status code for the tampered token
    $ curl -H "Authorization: Bearer $TAMPERED" -o /dev/null -w "%{http_code}" https://token-auth.api-gateway.demo/orders
  PASS tampered signature -> 401 (got 401)

    # Token issued to other-client, without the api-gateway-demo audience
    $ curl -H "Authorization: Bearer $OTHER" -o /dev/null -w "%{http_code}" https://token-auth.api-gateway.demo/orders
  PASS wrong audience (other-client) -> 403 (got 403)

    # Body of that rejection
    $ curl -H "Authorization: Bearer $OTHER" https://token-auth.api-gateway.demo/orders
  PASS 403 body (got Audiences in Jwt are not allowed)

2. Expired token ($SHORT lives 10 s)

    # The 10 s token, used right away
    $ curl -H "Authorization: Bearer $SHORT" -o /dev/null -w "%{http_code}" https://token-auth.api-gateway.demo/orders
  PASS short-lived token while fresh -> 200 (got 200)

    # sleep 30   (token is now 20 s past exp, inside Envoy's 60 s clock-skew allowance)
    # Same token, 20 s after it expired
    $ curl -H "Authorization: Bearer $SHORT" -o /dev/null -w "%{http_code}" https://token-auth.api-gateway.demo/orders
  PASS still accepted inside the 60s clock-skew window (exp + 20s) (got 200)

    # sleep 45   (exp + 75 s)
    # Same token, 75 s after it expired
    $ curl -H "Authorization: Bearer $SHORT" -o /dev/null -w "%{http_code}" https://token-auth.api-gateway.demo/orders
  PASS same token after expiry -> 401 (got 401)

    # Body of that rejection
    $ curl -H "Authorization: Bearer $SHORT" https://token-auth.api-gateway.demo/orders
  PASS 401 body (got Jwt is expired)

3. Claim-based routing (tier claim -> x-tier header -> route)

    # alice's token carries tier=premium
    $ curl -H "Authorization: Bearer $ALICE" https://token-auth.api-gateway.demo/orders
    | {"pod":"echo-premium-86c997f5b5-z9cr5","X-Tier":"premium","X-User":"alice"}
  PASS alice (tier=premium) -> echo-premium (got echo-premium)

    # bob's token carries tier=basic
    $ curl -H "Authorization: Bearer $BOB" https://token-auth.api-gateway.demo/orders
    | {"pod":"echo-standard-7574fcf787-4nm64","X-Tier":"basic","X-User":"bob"}
  PASS bob (tier=basic) -> echo-standard (got echo-standard)

    # bob also sends x-tier: premium himself, trying to get premium
    $ curl -H "Authorization: Bearer $BOB" -H "x-tier: premium" https://token-auth.api-gateway.demo/orders
    | {"pod":"echo-standard-7574fcf787-4nm64","X-Tier":"basic","X-User":"bob"}
  PASS bob with spoofed x-tier: premium -> echo-standard (got echo-standard)
  PASS backend sees x-user from the token (got alice)

4. Claim-based authorization on /reports (tier=premium only)

    # alice (premium) asks for a report
    $ curl -H "Authorization: Bearer $ALICE" -o /dev/null -w "%{http_code}" https://token-auth.api-gateway.demo/reports/q4
  PASS alice -> 200 (got 200)

    # bob (basic) asks for a report: see the rejection
    $ curl -D - -H "Authorization: Bearer $BOB" https://token-auth.api-gateway.demo/reports/q4
    | HTTP/2 403 
    | RBAC: access denied

    # Status code for bob
    $ curl -H "Authorization: Bearer $BOB" -o /dev/null -w "%{http_code}" https://token-auth.api-gateway.demo/reports/q4
  PASS bob -> 403 (got 403)

    # A report without any token
    $ curl -o /dev/null -w "%{http_code}" https://token-auth.api-gateway.demo/reports/q4
  PASS no token -> 401 (got 401)

19 passed, 0 failed
```

## Notes

- **Expired tokens are accepted for 60 more seconds.** Envoy's JWT filter allows 60 s of clock skew, and Envoy Gateway v1.10.1 has no field to change it.
  The test uses a 10 s token and checks that it is accepted at exp + 20 s and rejected at exp + 75 s.
- **A wrong audience returns 403, not 401.** The token is authentic, but this API doesn't accept it.
- **Claim-based routing needs the policy on every route that reads the header.** Here that's the single `api` route.
  The JWT filter overwrites `x-tier` with the token's claim, so a client can't pick the premium backend by sending the header.
  This relies on every token carrying `tier`. If some tokens may lack the claim, add an `authorization` rule that requires it.
- **`claimToHeaders` also passes identity to backends.** The backend sees `X-User: alice`, without having to parse the JWT.
- **JWKS refresh.** Envoy fetches and caches the keys. After Keycloak rotates them, new tokens validate once the cache refreshes.
- Keycloak runs in dev mode (in-memory H2 database, HTTP). For production, use a persistent Keycloak served over HTTPS.
  Point `remoteJWKS` at it through a `Backend` plus `BackendTLSPolicy` if it uses a private CA.

## Clean up

```bash
kubectl delete namespace jwt-demo keycloak
```
