# 06 – Add, set and remove request and response headers

The Gateway rewrites headers for `headers.api-gateway.demo` (HTTPS) in both directions.
It injects and normalizes request headers before the backend sees them, and hardens and cleans response headers before the client sees them.

## Tested with

| Component | Version |
|-----------|---------|
| TEG | Tetrate Enterprise Gateway for Envoy v1.10.1.3, enterprise edition (chart `teg-envoy-gateway-helm` v1.10.1, Envoy Gateway v1.10.1 inside) |
| Envoy proxy | v1.40.2 (TEG image `envoy:distroless-v1.10.1.1`) |
| Gateway API CRDs | v1.6.1, experimental channel (bundled with the chart) |
| Backend | go-httpbin 2.26.0 |
| Kubernetes | Amazon EKS v1.37 |
| Tested on | 2026-12-30: **12/12 checks passed** |

## What it shows

| Direction | Operation | Header | Effect |
|-----------|-----------|--------|--------|
| Request | `add` | `X-Gateway: envoy-gateway` | Appended. If the client sent one too, the backend gets both values |
| Request | `set` | `X-Tenant: acme` | Always `acme`: a client-supplied value is replaced |
| Request | `remove` | `X-Debug`, `X-Internal-Token` | Stripped. The backend never sees them |
| Response | `add` | `Strict-Transport-Security` | Added to every response |
| Response | `set` | `X-Frame-Options: DENY` | Overrides the backend's own value (`SAMEORIGIN` in the test) |
| Response | `remove` | `X-Powered-By`, `X-Backend-Version` | Implementation details hidden from clients |

## How it works

Both modifiers are standard Gateway API HTTPRoute filters ([`app.yaml`](app.yaml)):

```yaml
filters:
  - type: RequestHeaderModifier
    requestHeaderModifier:
      add:    [{name: X-Gateway, value: envoy-gateway}]
      set:    [{name: X-Tenant,  value: acme}]
      remove: [X-Debug, X-Internal-Token]
  - type: ResponseHeaderModifier
    responseHeaderModifier:
      add:    [{name: Strict-Transport-Security, value: "max-age=31536000; includeSubDomains"}]
      set:    [{name: X-Frame-Options, value: DENY}]
      remove: [X-Powered-By, X-Backend-Version]
```

The backend is go-httpbin:
- `/headers` returns the request headers it received.
- `/response-headers?Name=value` makes it send any response header, here simulating a backend that leaks `X-Powered-By`.

## Files

| File | Purpose |
|------|---------|
| [`app.yaml`](app.yaml) | Namespace `headers-demo`, go-httpbin, HTTPRoute with both filters |
| [`test.sh`](test.sh) | Automated checks |

## Prerequisites

Platform with the HTTPS listener: `./scenarios/00-quickstart/certs.sh && kubectl apply -k scenarios/00-quickstart`.

## Deploy

```bash
kubectl apply -f scenarios/06-header-manipulation/app.yaml
kubectl -n headers-demo rollout status deploy/httpbin
```

## Test

```bash
./scenarios/06-header-manipulation/test.sh
```

By hand:

```bash
GW=$(kubectl -n platform get gateway eg -o jsonpath='{.status.addresses[0].value}')
c() { curl -s --cacert scenarios/00-quickstart/certs/ca.crt --connect-to headers.api-gateway.demo:443:$GW:443 "$@"; }

# What the backend receives
c -H 'X-Tenant: evil-corp' -H 'X-Debug: true' https://headers.api-gateway.demo/headers | jq .headers

# What the client receives
c -D - -o /dev/null 'https://headers.api-gateway.demo/response-headers?X-Powered-By=PHP%2F5.6&X-Frame-Options=SAMEORIGIN'
```

## Results

Recorded on 2026-12-30 on TEG with `./scenarios/06-header-manipulation/test.sh` (full run of all scenarios, every check passed). `$GW` is the Gateway's load balancer address. For how to read the `$`, `|` and `#` lines, see [Reading the test output](../../README.md#reading-the-test-output).

```
1. Request headers (what the backend receives)

    # all headers the backend received for a request carrying X-Gateway, X-Tenant, X-Debug, X-Internal-Token, X-Custom:
    # Send headers that the policy adds, sets and removes; show what arrives
    $ curl -H "X-Gateway: client" -H "X-Tenant: evil-corp" -H "X-Debug: true" -H "X-Internal-Token: s3cr3t" -H "X-Custom: hello" https://headers.api-gateway.demo/headers
    | X-Custom: hello
    | X-Gateway: client,envoy-gateway
    | X-Tenant: acme

    # No X-Gateway from the client: the gateway adds it
    $ curl https://headers.api-gateway.demo/headers
  PASS add: X-Gateway added (got envoy-gateway)

    # Client sends X-Gateway: the gateway appends its own value
    $ curl -H "X-Gateway: client" https://headers.api-gateway.demo/headers
  PASS add: client's X-Gateway kept, gateway's appended (got client,envoy-gateway)

    # No X-Tenant from the client: the gateway sets it
    $ curl https://headers.api-gateway.demo/headers
  PASS set: X-Tenant added when missing (got acme)

    # Client sends a fake X-Tenant
    $ curl -H "X-Tenant: evil-corp" https://headers.api-gateway.demo/headers
  PASS set: client's X-Tenant overwritten (got acme)

    # Client sends X-Debug
    $ curl -H "X-Debug: true" https://headers.api-gateway.demo/headers
  PASS remove: X-Debug stripped (got <absent>)

    # Client sends X-Internal-Token
    $ curl -H "X-Internal-Token: s3cr3t" https://headers.api-gateway.demo/headers
  PASS remove: X-Internal-Token stripped (got <absent>)

    # An unrelated client header
    $ curl -H "X-Custom: hello" https://headers.api-gateway.demo/headers
  PASS other client headers pass through (got hello)

2. Response headers (what the client receives)

    # the backend sends X-Powered-By, X-Backend-Version, X-Frame-Options: SAMEORIGIN, X-App; the client receives:
    # Make the backend send these response headers; show what the client gets
    $ curl -o /dev/null -D - "https://headers.api-gateway.demo/response-headers?X-Powered-By=PHP%2F5.6&X-Backend-Version=1.4.2&X-Frame-Options=SAMEORIGIN&X-App=demo"
    | HTTP/2 200 
    | x-app: demo
    | x-frame-options: DENY
    | strict-transport-security: max-age=31536000; includeSubDomains
  PASS add: Strict-Transport-Security added (got max-age=31536000; includeSubDomains)
  PASS set: backend's X-Frame-Options overwritten (got DENY)
  PASS remove: X-Powered-By hidden (got <absent>)
  PASS remove: X-Backend-Version hidden (got <absent>)
  PASS other backend headers pass through (got demo)

12 passed, 0 failed
```

## Notes

- **Use `set`, not `add`, for headers the backend trusts** (tenant, user, or role). `add` keeps whatever the client sent, as the test shows (`client,envoy-gateway`).
- **`remove` on requests is a security control.** Strip internal headers (`X-Internal-*`, debug flags) so a client can't inject them.
- **Scope.** The filters here apply to the whole rule. They can also go on a single rule, or on one `backendRef` to differ per backend.
- **Dynamic values.** For values computed per request (client IP, request ID, JWT claims), see `claimToHeaders` in [scenario 03](../03-jwt-auth), or Envoy Gateway's `HTTPRouteFilter` and `ClientTrafficPolicy.headers`.

## Clean up

```bash
kubectl delete -f scenarios/06-header-manipulation/app.yaml
```
