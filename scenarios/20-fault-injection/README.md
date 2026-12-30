# 20 – Fault injection for chaos testing

From TEG's traffic-management guide: Envoy fails or delays a share of the requests to `chaos.api-gateway.demo` **on purpose**, without touching the backend.
Use it to see how clients and upstream services cope with errors and slowness before a real outage does it for you.

## Tested with

| Component | Version |
|-----------|---------|
| TEG | Tetrate Enterprise Gateway for Envoy v1.10.1.3, enterprise edition (chart `teg-envoy-gateway-helm` v1.10.1, Envoy Gateway v1.10.1 inside) |
| Envoy proxy | v1.40.2 (TEG image `envoy:distroless-v1.10.1.1`) |
| Kubernetes | Amazon EKS v1.37 |
| Tested on | 2026-12-30: **11/11 checks passed** |

## What it shows

| Path | Fault | Result |
|------|-------|--------|
| `/abort` | `abort: {httpStatus: 503, percentage: 50}` | about half of 40 requests get **503** `fault filter abort` straight from Envoy |
| `/delay` | `delay: {fixedDelay: 2s, percentage: 100}` | 200 after at least 2 s |
| `/steady` | none | 200 in well under a second (baseline) |
| `/timeout?delay=3s` | none; route `timeouts.request: 1s`, backend waits 3 s | **504** after 1 s |
| `/timeout-fault` | `delay 3s`, same 1 s route timeout | 200 after 3 s: the injected delay is **not** cut short by the timeout |

## How it works

A `BackendTrafficPolicy` with `faultInjection` targets one HTTPRoute. Envoy's fault filter runs before the router:
an abort answers without contacting the backend; a delay holds the request, then lets it continue.

The last two rows show an Envoy detail worth knowing: the route timeout is started by the router, **after** the fault filter.
A slow backend is cut off at 1 s, but an injected delay isn't counted against the timeout.
To test a client's timeout handling, make the backend slow (here the echo server's `?delay=`), or inject a delay longer than the **client's** timeout.

## Files

| File | Purpose |
|------|---------|
| [`app.yaml`](app.yaml) | Namespace `chaos-demo`, echo backend, routes `/abort`, `/delay`, `/timeout`, `/timeout-fault`, `/steady`, three fault policies |
| [`test.sh`](test.sh) | Automated checks |

## Prerequisites

Platform with the HTTPS listener (`kubectl apply -k scenarios/00-quickstart`).

## Deploy

```bash
kubectl apply -f scenarios/20-fault-injection/app.yaml
```

## Test

```bash
./scenarios/20-fault-injection/test.sh
```

## Results

Recorded on 2026-12-30 on TEG with `./scenarios/20-fault-injection/test.sh`. `$GW` is the Gateway's load balancer address.

```
0. Policies accepted

    # The three fault policies
    $ kubectl -n chaos-demo get backendtrafficpolicy -o 'jsonpath={range .items[*]}{.metadata.name}{": "}{.spec.faultInjection}{"  Accepted="}{.status.ancestors[0].conditions[?(@.type=="Accepted")].status}{"\n"}{end}'
    | abort: {"abort":{"httpStatus":503,"percentage":50}}  Accepted=True
    | delay: {"delay":{"fixedDelay":"2s","percentage":100}}  Accepted=True
    | timeout-fault: {"delay":{"fixedDelay":"3s","percentage":100}}  Accepted=True
  PASS policies accepted (got True True True)

1. Abort: 50 % of requests fail with 503

    # 40 requests
    $ for i in 1..40: curl -o /dev/null -w "%{http_code}" https://chaos.api-gateway.demo/abort
    | 19 x 200  21 x 503  
  PASS between 10 and 30 of 40 aborted (expect ~20) (got yes)
  PASS the rest reached the backend (got 40)

    # an aborted request never reaches the backend; Envoy answers itself:
    # Show one aborted response
    $ curl https://chaos.api-gateway.demo/abort
    | fault filter abort [503]
  PASS abort body (got fault filter abort [503])

2. Delay: every request waits 2 s
    | 200 0.822327 s
  PASS steady route answers under 1.5 s (got yes)
    | 200 2.827967 s
  PASS delayed route: 200 (got 200)
  PASS delayed route takes at least 2 s (got yes)

3. Route timeout (1 s) against slow backends and injected delays
    | 504 1.809377 s
  PASS slow backend: 504 (got 504)
  PASS 504 arrives in under 2 s (got yes)

    # the injected 3 s delay runs before the router starts the timeout, so it is not cut short:
    | 200 3.788609 s
  PASS injected delay: still 200 (got 200)
  PASS injected delay: at least 3 s (got yes)

11 passed, 0 failed
```

## Notes

- **TEG's `dynamic-fault-injection` extension doesn't attach as a route policy.** TEG's composer module also contains `dynamic-fault-injection` (latency distributions, load-based faults, `x-fault-*` headers). It is an **upstream** (cluster) filter, and when attached with an `EnvoyExtensionPolicy` (a listener filter) Envoy rejected the listener update with `Failed to initialize dynamic module` (tested). That rejection blocked every later change on the shared Gateway until the policy was removed, so don't experiment with it there.
- **Retries don't help against injected aborts.** The abort happens before the router, which is where retries live. To test retry behaviour, make the backend fail instead (see [09](../09-priority-failover)).
- **Keep it scoped.** Target one route (or put the fault on a dedicated test route as here) so a chaos experiment can't spill into production traffic. The TEG guide uses 501 at 50 %; any status works.

## Clean up

```bash
kubectl delete -f scenarios/20-fault-injection/app.yaml
```
