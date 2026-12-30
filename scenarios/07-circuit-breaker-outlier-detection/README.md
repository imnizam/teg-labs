# 07 – Circuit breaker and outlier detection

Two resilience features on `resilience.api-gateway.demo` (HTTPS):
- **Circuit breaker:** caps the requests in flight to a backend, and fails the excess fast instead of letting it queue on a slow service.
- **Outlier detection** (passive health checking): takes a misbehaving pod out of rotation automatically.

## Tested with

| Component | Version |
|-----------|---------|
| TEG | Tetrate Enterprise Gateway for Envoy v1.10.1.3, enterprise edition (chart `teg-envoy-gateway-helm` v1.10.1, Envoy Gateway v1.10.1 inside) |
| Envoy proxy | v1.40.2 (TEG image `envoy:distroless-v1.10.1.1`) |
| Gateway API CRDs | v1.6.1, experimental channel (bundled with the chart) |
| Kubernetes | Amazon EKS v1.37 |
| Tested on | 2026-12-30: **9/9 checks passed** |

## What it shows

**Circuit breaker** (`/cb`, limit: 5 parallel requests). 20 concurrent requests that each take 3 s:

| | Result |
|-|--------|
| Let through | **5** (200 after 3 s) |
| Rejected immediately | **15** (503, body `... reset reason: overflow`) |
| Envoy `upstream_rq_*overflow` counter | +15 |
| After the burst | Requests succeed normally |

**Outlier detection.** The `flaky` Service has 3 healthy pods and 1 broken pod: the broken pod is Ready, but its process listens on the wrong port.

| Route | First 40 requests | Next 40 requests |
|-------|-------------------|------------------|
| `/baseline` (no policy) | about 25% fail (27 × 200, 13 × 503 in the recorded run) | keeps failing |
| `/outlier` (passive health check) | **exactly 3 fail**, then the pod is ejected (`ejections_active = 1`) | **40 × 200** |

## How it works

Both features are `BackendTrafficPolicy` settings, each attached to its own HTTPRoute ([`app.yaml`](app.yaml)):

```yaml
# Circuit breaker
circuitBreaker:
  maxParallelRequests: 5        # request 6+ → immediate 503

# Outlier detection
healthCheck:
  passive:
    consecutive5XxErrors: 3      # 3 errors in a row from one endpoint ...
    consecutiveGatewayErrors: 3  # (connect failures / 502-504 count too)
    interval: 2s
    baseEjectionTime: 60s        # ... ejects it for 60 s (longer on repeat offences)
    maxEjectionPercent: 50       # never eject more than half the pool
```

`/baseline` and `/outlier` point at the same Service, but the policy targets only the `outlier` route. Envoy builds a separate cluster per route, which gives a direct side-by-side comparison.

## Files

| File | Purpose |
|------|---------|
| [`app.yaml`](app.yaml) | Namespace `resilience-demo`, `echo` (2 pods), `flaky` (3 good + 1 broken), 3 HTTPRoutes, 2 BackendTrafficPolicies |
| [`test.sh`](test.sh) | Automated checks against one Envoy replica (port-forward). Reads Envoy admin stats |

## Prerequisites

Platform with the HTTPS listener: `./scenarios/00-quickstart/certs.sh && kubectl apply -k scenarios/00-quickstart`.

## Deploy

```bash
kubectl apply -f scenarios/07-circuit-breaker-outlier-detection/app.yaml
```

## Test

```bash
./scenarios/07-circuit-breaker-outlier-detection/test.sh
```

After a test run, the broken pod stays ejected for 60 s or more. Wait about 70 s before re-running, so step 3 starts with the pod back in the pool.

By hand (through one Envoy replica):

```bash
POD=$(kubectl -n platform get pods -l gateway.envoyproxy.io/owning-gateway-name=eg -o name | head -1)
kubectl -n platform port-forward $POD 18443:10443 19000:19000 &
H=resilience.api-gateway.demo
seq 20 | xargs -P 20 -I{} curl -s -o /dev/null -w '%{http_code}\n' --cacert scenarios/00-quickstart/certs/ca.crt \
  --connect-to $H:443:127.0.0.1:18443 "https://$H/cb?delay=3s" | sort | uniq -c     # 5 x 200, 15 x 503
curl -s localhost:19000/stats | grep -E 'resilience-demo/outlier.*ejections_active'
```

## Results

Recorded on 2026-12-30 on TEG with `./scenarios/07-circuit-breaker-outlier-detection/test.sh` (full run of all scenarios, every check passed). `$GW` is the Gateway's load balancer address. For how to read the `$`, `|` and `#` lines, see [Reading the test output](../../README.md#reading-the-test-output).

```
    # Talk to one Envoy replica directly (HTTPS and admin ports)
    $ kubectl -n platform port-forward pod/eg-6b965899df-5br7h 18443:10443 19000:19000 &

    # 18443 = this Envoy's HTTPS listener, 19000 = its admin API (stats, clusters)

1. Circuit breaker: 20 concurrent slow requests (3 s each), limit 5 in flight

    # 20 slow requests at once; only 5 may be in flight
    $ seq 20 | xargs -P 20 -I{} curl --connect-to resilience.api-gateway.demo:443:127.0.0.1:18443 -o /dev/null -w "%{http_code}" "https://resilience.api-gateway.demo/cb?delay=3s"
    | 5 x 200  15 x 503  
  PASS requests let through (got 5)
  PASS requests rejected fast with 503 (got 15)

    # Envoy's counters of requests rejected by the circuit breaker
    $ curl -s 'localhost:19000/stats?filter=httproute/resilience-demo/cb/.*upstream_rq_.*overflow$'
    | cluster.httproute/resilience-demo/cb/rule/0.upstream_rq_active_overflow: 15
    | cluster.httproute/resilience-demo/cb/rule/0.upstream_rq_pending_overflow: 0
    | cluster.httproute/resilience-demo/cb/rule/0.upstream_rq_retry_overflow: 0
  PASS Envoy overflow counter grew by 15 (got 15)

    # 6 slow requests in the background fill the circuit; meanwhile one more request:
    # One more request while the circuit is full
    $ curl --connect-to resilience.api-gateway.demo:443:127.0.0.1:18443 -i https://resilience.api-gateway.demo/cb
    | HTTP/2 503 
    | upstream connect error or disconnect/reset before headers. reset reason: overflow
  PASS rejection body names the reason (got reset reason: overflow)

    # A normal request once the burst is over
    $ curl --connect-to resilience.api-gateway.demo:443:127.0.0.1:18443 -o /dev/null -w "%{http_code}" https://resilience.api-gateway.demo/cb
  PASS after the burst, normal requests succeed (got 200)

2. Without outlier detection: the broken pod keeps receiving traffic

    # The 4 flaky pods: the bad one always returns 503
    $ kubectl -n resilience-demo get pods -l app=flaky -o custom-columns=POD:.metadata.name,HEALTH:.metadata.labels.health,IP:.status.podIP
    | POD                           HEALTH   IP
    | flaky-bad-648cd8776f-6qdfn    bad      172.20.7.175
    | flaky-good-645b5b6465-gt5jm   good     172.20.29.62
    | flaky-good-645b5b6465-msmq7   good     172.20.7.231
    | flaky-good-645b5b6465-q6lpl   good     172.20.28.54

    # 40 requests to the route without outlier detection
    $ curl --connect-to resilience.api-gateway.demo:443:127.0.0.1:18443 -w '%{http_code}\n' -o /dev/null https://resilience.api-gateway.demo/baseline -o /dev/null https://resilience.api-gateway.demo/baseline ...

    # 40 sequential requests on one connection
    | 33 x 200  7 x 503  
  PASS some of 40 /baseline requests fail (broken pod = 1 of 4) (got yes)

3. With outlier detection: the broken pod is ejected after 3 consecutive errors

    # 40 requests to the route with outlier detection
    $ curl --connect-to resilience.api-gateway.demo:443:127.0.0.1:18443 -w '%{http_code}\n' -o /dev/null https://resilience.api-gateway.demo/outlier -o /dev/null https://resilience.api-gateway.demo/outlier ...

    # 40 sequential requests on one connection
    | 37 x 200  3 x 503  
  PASS at most 3 failures before ejection (got yes)

    # How many endpoints Envoy has ejected
    $ curl -s "localhost:19000/stats?filter=httproute/resilience-demo/outlier/.*outlier_detection.ejections_(active|enforced_total)"
    | cluster.httproute/resilience-demo/outlier/rule/0.outlier_detection.ejections_active: 1
    | cluster.httproute/resilience-demo/outlier/rule/0.outlier_detection.ejections_enforced_total: 1
  PASS endpoints currently ejected (got 1)

    # Health flag of each endpoint: the bad pod should be marked failed
    $ curl -s localhost:19000/clusters | grep 'resilience-demo/outlier/.*health_flags'
    | 172.20.28.54:3000::health_flags::healthy
    | 172.20.7.231:3000::health_flags::healthy
    | 172.20.29.62:3000::health_flags::healthy
    | 172.20.7.175:3000::health_flags::/failed_outlier_check

    # 40 more requests, after the ejection
    $ curl --connect-to resilience.api-gateway.demo:443:127.0.0.1:18443 -w '%{http_code}\n' -o /dev/null https://resilience.api-gateway.demo/outlier -o /dev/null https://resilience.api-gateway.demo/outlier ...

    # 40 sequential requests on one connection
    | 40 x 200  
  PASS next 40 requests: all succeed (got 40)

9 passed, 0 failed
```

## Notes

- **Don't set `maxPendingRequests: 0`.** With HTTP/1.1 backends, every new request briefly waits in the pending queue while its upstream connection opens.
  A pending limit of 0 rejected **every** request in testing, even single ones. Limit `maxParallelRequests`, and leave pending at its default or set it small (≥ 1).
- **No `x-envoy-overloaded` header.** Envoy Gateway suppresses Envoy's `x-envoy-*` response headers. Rejected clients get a plain 503 with body `upstream connect error ... reset reason: overflow`.
  Count rejections with the Envoy stats `upstream_rq_pending_overflow` / `upstream_rq_overflow`.
- **Counters are per Envoy replica.** Circuit-breaker limits and ejections aren't shared. With 2 Envoy replicas, the effective cluster-wide limit is about 2 × `maxParallelRequests`, and each replica ejects a bad pod independently.
  This is why the test pins traffic to one replica.
- **Passive checks need traffic to fail first.** Each Envoy replica sends `consecutive5XxErrors` failing requests to a bad pod before ejecting it, and again after every ejection period.
  Add **active** health checks (`healthCheck.active`, used in [scenario 09](../09-priority-failover)) or retries (`BackendTrafficPolicy.retry`) to hide those requests from clients.
- **`maxEjectionPercent`** stops outlier detection from ejecting the whole pool when the real problem is shared, such as a database outage.

## Clean up

```bash
kubectl delete -f scenarios/07-circuit-breaker-outlier-detection/app.yaml
```
