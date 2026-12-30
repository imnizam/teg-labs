# 18 – Authorization with OPA (Rego) inside Envoy

`opa.api-gateway.demo` is protected by a **Rego policy evaluated inside Envoy**: no OPA server, no external authorization call.
The policy decides by identity, role, method, path and **JSON body**, and returns its own status code, body and headers.

TEG feature: the `opa` filter of TEG's built-in `composer` module.

## Tested with

| Component | Version |
|-----------|---------|
| TEG | Tetrate Enterprise Gateway for Envoy v1.10.1.3, enterprise edition (chart `teg-envoy-gateway-helm` v1.10.1, Envoy Gateway v1.10.1 inside) |
| Envoy proxy | v1.40.2 (TEG image `envoy:distroless-v1.10.1.1`) |
| Extension | composer filter `opa` (built into the TEG Envoy image) |
| Kubernetes | Amazon EKS v1.37 |
| Tested on | 2026-12-30: **10/10 checks passed** |

## What it shows

| Request | Policy rule | Result |
|---------|-------------|--------|
| `GET /health` | public path | 200 |
| `GET /orders` without `x-subject` | no identity | **401**, body `Who are you? Send x-subject`, header `x-authz-reason: no-identity` |
| `GET /orders` as alice | anyone identified may read | 200 |
| `POST /orders` as a clerk, `{"amount": 500}` | clerks may create up to 1000 | 200 |
| `POST /orders` as a clerk, `{"amount": 5000}` | the body is read: over the clerk limit | **403**, `x-authz-reason: role-not-allowed` |
| `POST /orders` as a manager, `{"amount": 5000}` | managers have no limit | 200 |
| `POST /orders` as a viewer, `DELETE` as a clerk | role not allowed | **403** |
| `DELETE /orders/1` as an admin | only admins delete | 200 |
| Allowed request | the decision adds `x-authz-user` | the backend receives `x-authz-user: alice` |

## How it works

The policy is inline in the `EnvoyExtensionPolicy` ([`app.yaml`](app.yaml)). The filter builds an OPA input document for each request and evaluates `decision_path` (`envoy.authz.decision`):

| Input | Example |
|-------|---------|
| `input.attributes.request.http.method` / `.path` / `.headers` | `POST`, `/orders/7?x=1`, headers lower-cased, one string per header |
| `input.parsed_path` | `["orders", "7"]` |
| `input.parsed_query` | `{"x": ["1"]}` |
| `input.body` | parsed JSON body (only with `with_body: true`) |
| `input.attributes.source.address`, `.certificate` | client IP and port, client certificate (mTLS) |

The decision is either a boolean or an object: `{"allowed": false, "http_status": 401, "body": "...", "headers": {...}}`.
On an allowed request, `headers` are added to the request sent upstream.
`fail_open: false`: if the policy fails to evaluate, the request is denied.

## Files

| File | Purpose |
|------|---------|
| [`app.yaml`](app.yaml) | Namespace `opa-demo`, echo backend, HTTPRoute, the OPA policy |
| [`test.sh`](test.sh) | Automated checks |

## Prerequisites

TEG enterprise edition (composer in the Envoy image) and the platform build (`kubectl apply -k scenarios/00-quickstart`).

## Deploy

```bash
kubectl apply -f scenarios/18-opa-authz/app.yaml
```

## Test

```bash
./scenarios/18-opa-authz/test.sh
```

By hand:

```bash
GW=$(kubectl -n platform get gateway eg -o jsonpath='{.status.addresses[0].value}')
curl -i --cacert scenarios/00-quickstart/certs/ca.crt --connect-to opa.api-gateway.demo:443:$GW:443 \
  -X POST -H 'x-subject: bob' -H 'x-role: clerk' -H 'content-type: application/json' -d '{"amount":5000}' \
  https://opa.api-gateway.demo/orders                 # 403, x-authz-reason: role-not-allowed
```

## Results

Recorded on 2026-12-30 on TEG with `./scenarios/18-opa-authz/test.sh`. `$GW` is the Gateway's load balancer address.

```
0. The policy is accepted

    # Which dynamic modules does TEG load into every Envoy (fleet config)?
    $ kubectl -n envoy-gateway-system get configmap envoy-gateway-config | grep -A6 dynamicModules
    | composer 

    # OPA policy on the route (filter opa of the composer module)
    $ kubectl -n opa-demo get envoyextensionpolicy opa-authz -o 'jsonpath={.spec.dynamicModule[0].filterName}{"  decision_path="}{.spec.dynamicModule[0].config.decision_path}{"  Accepted="}{.status.ancestors[0].conditions[?(@.type=="Accepted")].status}'
    | opa  decision_path=envoy.authz.decision  Accepted=True

1. Identity

    # Public path: no identity needed
    $ curl -o /dev/null -w "%{http_code}" https://opa.api-gateway.demo/health
  PASS GET /health (got 200)

    # no x-subject header: the policy answers with its own status, body and header
    # Read orders without saying who you are
    $ curl -D - https://opa.api-gateway.demo/orders
    | HTTP/2 401 
    | x-authz-reason: no-identity
    | Who are you? Send x-subject

    # Read orders without saying who you are
    $ curl -o /dev/null -w "%{http_code}" https://opa.api-gateway.demo/orders
  PASS GET /orders without identity (got 401)

    # Read orders as alice
    $ curl -H "x-subject: alice" -o /dev/null -w "%{http_code}" https://opa.api-gateway.demo/orders
  PASS GET /orders as alice (got 200)

2. Roles and request body

    # A clerk creates a 500 order
    $ curl -X POST -H "content-type: application/json" -H "x-subject: bob" -H "x-role: clerk" -d '{"amount":500}' -o /dev/null -w "%{http_code}" https://opa.api-gateway.demo/orders
  PASS clerk, amount 500 (got 200)

    # the policy reads the JSON body (with_body: true): clerks are capped at 1000
    # The same clerk creates a 5000 order
    $ curl -D - -X POST -H "content-type: application/json" -H "x-subject: bob" -H "x-role: clerk" -d '{"amount":5000}' https://opa.api-gateway.demo/orders
    | HTTP/2 403 
    | x-authz-reason: role-not-allowed
    | Forbidden by policy

    # The same clerk creates a 5000 order
    $ curl -X POST -H "content-type: application/json" -H "x-subject: bob" -H "x-role: clerk" -d '{"amount":5000}' -o /dev/null -w "%{http_code}" https://opa.api-gateway.demo/orders
  PASS clerk, amount 5000 (got 403)

    # A manager creates a 5000 order
    $ curl -X POST -H "content-type: application/json" -H "x-subject: carol" -H "x-role: manager" -d '{"amount":5000}' -o /dev/null -w "%{http_code}" https://opa.api-gateway.demo/orders
  PASS manager, amount 5000 (got 200)

    # A viewer (default role) can't create orders
    $ curl -X POST -H "content-type: application/json" -H "x-subject: dan" -d '{"amount":5}' -o /dev/null -w "%{http_code}" https://opa.api-gateway.demo/orders
  PASS viewer, POST (got 403)

    # A clerk can't delete
    $ curl -X DELETE -H "x-subject: bob" -H "x-role: clerk" -o /dev/null -w "%{http_code}" https://opa.api-gateway.demo/orders/1
  PASS clerk, DELETE (got 403)

    # An admin can delete
    $ curl -X DELETE -H "x-subject: eve" -H "x-role: admin" -o /dev/null -w "%{http_code}" https://opa.api-gateway.demo/orders/1
  PASS admin, DELETE (got 200)

3. Allowed requests carry the policy's headers to the backend

    # What the backend receives for alice (echo of the request headers)
    $ curl -H "x-subject: alice" https://opa.api-gateway.demo/orders | jq '.headers["X-Authz-User"]'
    | alice
  PASS backend sees x-authz-user (got alice)

10 passed, 0 failed
```

## Notes

- **Identity from headers is for the demo only.** In production validate a JWT first (Envoy Gateway `SecurityPolicy jwt`, [03](../03-jwt-auth)) and let OPA read the claims it forwards, or verify the token in Rego with `io.jwt.decode_verify` (as [24](../24-jwe-decrypt) does).
- **`x-user` doesn't reach the policy on this Gateway.** Scenarios 03 and 11 map a JWT claim to `x-user` (`claimToHeaders`), and Envoy Gateway then strips client-sent `x-user` headers from **every** request on the listener, so they can't be spoofed. Found while building this scenario: the first version used `x-user` and every request looked anonymous. It uses `x-subject` instead.
- **A Rego compile error rejects the whole listener update** (`opa: failed to compile policy` in the Envoy log), like any dynamic-module config error. For example, a `default` rule can't contain a function call. Try policy changes on a route of Gateway `eg-waf` first.
- **Policies can be files.** Instead of `inline`, use `file:` with a ConfigMap delivered by TEG auto-mount ([17](../17-openapi-validation)), so the policy is managed separately from the route.
- **Dry run:** `dry_run: true` logs the decisions and allows everything; use it to test a new policy on live traffic.

## Clean up

```bash
kubectl delete -f scenarios/18-opa-authz/app.yaml
```
