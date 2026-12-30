# 05 – Global rate limiting with TEG's built-in rate limiter and Redis

Rate limits on `ratelimit.api-gateway.demo` that hold **across all Envoy replicas**: per user, per plan, and one shared budget.
TEG installs everything this needs: the rate-limit service (`envoy-ratelimit`) and a Redis for its counters (`teg-redis`, with TLS), both in `envoy-gateway-system`.
The application team only writes `BackendTrafficPolicy` resources with `rateLimit.type: Global`.

With open-source Envoy Gateway this scenario needed a custom Rust dynamic module, its image in ECR and our own Redis. On TEG it's configuration only.

## Tested with

| Component | Version |
|-----------|---------|
| TEG | Tetrate Enterprise Gateway for Envoy v1.10.1.3, enterprise edition (chart `teg-envoy-gateway-helm` v1.10.1, Envoy Gateway v1.10.1 inside) |
| Envoy proxy | v1.40.2 (TEG image `envoy:distroless-v1.10.1.1`), 2 replicas |
| Rate limiter | TEG `ratelimit:v2026.12.14.1` (`envoy-ratelimit`), Redis 8.6.7 (`teg-redis`, TLS) |
| Kubernetes | Amazon EKS v1.37 |
| Tested on | 2026-12-30: **12/12 checks passed** |

## What it shows

| Path | Policy | Limit | Result |
|------|--------|-------|--------|
| `/user` | `per-user` | 3 / minute **per `x-user-id`** | alice: 3 × 200, then 429; bob has his own 3 |
| `/plan` | `plans` | `x-plan: gold` 10 / minute, `x-plan: free` 2 / minute | gold: 10 × 200 then 429; free: 2; no `x-plan`: unlimited |
| `/shared` | `shared` | 5 / minute in total | 3 requests to Envoy replica 1 + 3 to replica 2 = **5 allowed**, the 6th is 429 |

Every response carries `x-ratelimit-limit`, `x-ratelimit-remaining` and `x-ratelimit-reset`, and a limited one has `x-envoy-ratelimited: true`.
The test also lists the counters in `teg-redis`.

## How it works

```
client ─► Envoy replica 1 ─┐  gRPC: "may I?"   ┌──────────────────┐  TLS  ┌───────────┐
client ─► Envoy replica 2 ─┴────────────────────► envoy-ratelimit  ├───────► teg-redis │  counters
                                                 └────────▲─────────┘       └───────────┘
                                                          │ xDS: limits from the BackendTrafficPolicies
                                                    envoy-gateway
```

1. TEG's chart configures Envoy Gateway with a Redis backend (`rateLimit.backend.redis`, URL `teg-redis.envoy-gateway-system.svc.cluster.local:6379`, TLS from the `redis-tls` Secret).
   Envoy Gateway then runs `envoy-ratelimit` and sends it the limits over xDS.
2. A `BackendTrafficPolicy` with `rateLimit.type: Global` turns into rate-limit actions on the route. For each request, Envoy asks `envoy-ratelimit` (gRPC), which increments the counter in Redis and answers yes or no.
3. `clientSelectors` decide the bucket. `type: Distinct` on a header means one bucket per value (per user); `value: gold` matches one value (per plan). Requests that match no rule aren't limited.
4. **The test's own buckets.** Each rule also selects a distinct `x-run-id` header, and every test run sends a new value, so re-running inside the same minute starts from zero.

## Files

| File | Purpose |
|------|---------|
| [`app.yaml`](app.yaml) | Namespace `ratelimit-demo`, echo backend, routes `/user`, `/plan`, `/shared`, three BackendTrafficPolicies |
| [`test.sh`](test.sh) | Automated checks (direct port-forwards to both Envoy replicas for the shared limit) |

## Prerequisites

- TEG with its default Redis (`teg-redis`) and `envoy-ratelimit` running: `kubectl -n envoy-gateway-system get deploy envoy-ratelimit teg-redis`.
- Platform with the HTTPS listener (`kubectl apply -k scenarios/00-quickstart`). No platform component.

## Deploy

```bash
kubectl apply -f scenarios/05-global-ratelimit/app.yaml
```

## Test

```bash
./scenarios/05-global-ratelimit/test.sh
```

By hand:

```bash
GW=$(kubectl -n platform get gateway eg -o jsonpath='{.status.addresses[0].value}')
for i in 1 2 3 4; do
  curl -s -o /dev/null -w '%{http_code}\n' --cacert scenarios/00-quickstart/certs/ca.crt \
    --connect-to ratelimit.api-gateway.demo:443:$GW:443 -H 'x-user-id: alice' -H "x-run-id: manual" \
    https://ratelimit.api-gateway.demo/user
done                                     # 200 200 200 429 (within one minute)
kubectl -n envoy-gateway-system exec deploy/teg-redis -- \
  redis-cli --tls --cacert /certs/ca.crt --cert /certs/tls.crt --key /certs/tls.key --scan --pattern '*manual*'
```

## Results

Recorded on 2026-12-30 on TEG with `./scenarios/05-global-ratelimit/test.sh`. `$GW` is the Gateway's load balancer address.

```
0. TEG's rate-limit service and Redis are running, the policies are accepted

    # envoy-ratelimit (created by Envoy Gateway from TEG's config) and teg-redis (TEG chart)
    $ kubectl -n envoy-gateway-system get deploy envoy-ratelimit teg-redis
    | NAME              READY   UP-TO-DATE   AVAILABLE   AGE
    | envoy-ratelimit   1/1     1            1           113m
    | teg-redis         1/1     1            1           113m
  PASS envoy-ratelimit available (got 1)
  PASS teg-redis available (got 1)

    # Where the rate limiter keeps its counters (TEG config, TLS to Redis)
    $ kubectl -n envoy-gateway-system get deploy envoy-ratelimit -o 'jsonpath={range .spec.template.spec.containers[0].env[?(@.name=="REDIS_URL")]}{.name}={.value}{"\n"}{end}{range .spec.template.spec.containers[0].env[?(@.name=="REDIS_TLS")]}{.name}={.value}{end}'
    | REDIS_URL=teg-redis.envoy-gateway-system.svc.cluster.local:6379
    | REDIS_TLS=true

    # All three BackendTrafficPolicies accepted?
    $ kubectl -n ratelimit-demo get backendtrafficpolicy -o 'jsonpath={range .items[*]}{.metadata.name}{"  Accepted="}{.status.ancestors[0].conditions[?(@.type=="Accepted")].status}{"\n"}{end}'
    | per-user  Accepted=True
    | plans  Accepted=True
    | shared  Accepted=True
  PASS policies accepted (got True True True)

1. Per-user limit: 3 requests per minute for each x-user-id

    # waiting 4 s for the next one-minute window

    # what the client sees on the 1st and the 4th request:
    # alice, request 1: allowed, with the rate-limit headers
    $ curl -D - -H "x-user-id: alice" -H "x-run-id: run-1798616030" https://ratelimit.api-gateway.demo/user
    | HTTP/2 200 
    | x-ratelimit-limit: 3, 3;w=60
    | x-ratelimit-remaining: 2
    | x-ratelimit-reset: 58
    | {
    |  "path": "/user",
    | ... (41 more lines)

    # alice, request 4: over the limit
    $ curl -D - -H "x-user-id: alice" -H "x-run-id: run-1798616030" https://ratelimit.api-gateway.demo/user
    | HTTP/2 429 
    | x-ratelimit-limit: 3, 3;w=60
    | x-ratelimit-remaining: 0
    | x-ratelimit-reset: 56

    # alice, request 4: over the limit
    $ curl -H "x-user-id: alice" -H "x-run-id: run-1798616030" -o /dev/null -w "%{http_code}" https://ratelimit.api-gateway.demo/user
  PASS alice request 4 (got 429)
    | 3 x 200  
  PASS bob: 3 requests allowed (got 3)

2. Plans: x-plan gold = 10/min, free = 2/min
    | 10 x 200  2 x 429  
  PASS gold: allowed (got 10)
  PASS gold: limited (got 2)
    | 2 x 200  3 x 429  
  PASS free: allowed (got 2)
    | 12 x 200  
  PASS no plan: 12 of 12 allowed (got 12)

3. One limit across all Envoy replicas (5/min, counted in Redis)
    | eg-7df8dbd96b-gbt85
    | eg-7df8dbd96b-qhzfk

    # send 3 requests to each replica directly (port-forward), 6 in total
    # The shared Gateway's Envoy replicas
    $ curl --connect-to ratelimit.api-gateway.demo:443:127.0.0.1:18450 https://ratelimit.api-gateway.demo/shared "# x3, replica 1"
    | 3 x 200  
    $ curl --connect-to ratelimit.api-gateway.demo:443:127.0.0.1:18451 https://ratelimit.api-gateway.demo/shared "# x3, replica 2"
    | 2 x 200  1 x 429  
  PASS allowed in total across both replicas (got 5)
  PASS 6th request (on replica 2) limited (got 429)

4. The counters live in TEG's Redis

    # Rate-limit keys of this run in teg-redis (one per bucket)
    $ kubectl -n envoy-gateway-system exec deploy/teg-redis -- redis-cli --tls ... --scan --pattern "*run-1798616030*"
    | ratelimit_api-gateway_demo_rule-0-match-0_alice_rule-0-match-1_run-1798616030_1798616040
    | ratelimit_api-gateway_demo_rule-0-match-0_run-1798616030_1798616040
    | ratelimit_api-gateway_demo_rule-0-match-0_bob_rule-0-match-1_run-1798616030_1798616040
    | ratelimit_api-gateway_demo_rule-0-match-0_rule-0-match-0_rule-0-match-1_run-1798616030_1798616040
    | ratelimit_api-gateway_demo_rule-1-match-0_rule-1-match-0_rule-1-match-1_run-1798616030_1798616040
  PASS keys for this run in Redis (got yes)

12 passed, 0 failed
```

## Notes

- **Fixed one-minute windows.** A window starts at :00 (the Redis key ends with the window start). A burst that crosses the minute boundary sees a fresh bucket halfway through. The test waits for a new window when fewer than 20 s are left; a first version failed on exactly this (6 allowed instead of 5).
- **Rules are OR'd, not AND'd.** Two rules matching the same request are two buckets; the request is limited when either is empty.
- **The bundled Redis is for demos:** one replica, no persistence. For production, point `gateway-helm.config.envoyGateway.rateLimit.backend.redis.url` (or `urlRef`, from TEG 1.9) at your own Redis and set `redis.disabled: true` in the TEG chart values.
- **If the rate limiter is down,** Envoy Gateway's default is to fail open (requests pass). Check `envoy-ratelimit` when limits suddenly stop applying.
- **Header names:** don't pick names that another scenario maps from JWT claims (`x-user` in 03 and 11): Envoy Gateway strips those from every request on the listener.

## Clean up

```bash
kubectl delete -f scenarios/05-global-ratelimit/app.yaml
```
