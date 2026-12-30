# 10 – Load-balancing algorithms: round robin vs least request

The same three backend pods sit behind two routes on `lb.api-gateway.demo` (HTTPS), each with a different algorithm.
One pod is deliberately slow, which makes the difference visible:
- **Round robin** keeps giving the slow pod its full third of requests.
- **Least request** notices that requests pile up on the slow pod, and sends new ones elsewhere.

## Tested with

| Component | Version |
|-----------|---------|
| TEG | Tetrate Enterprise Gateway for Envoy v1.10.1.3, enterprise edition (chart `teg-envoy-gateway-helm` v1.10.1, Envoy Gateway v1.10.1 inside) |
| Envoy proxy | v1.40.2 (TEG image `envoy:distroless-v1.10.1.1`) |
| Gateway API CRDs | v1.6.1, experimental channel (bundled with the chart) |
| Backend | Small Python HTTP server (`python:3.13-alpine`) with a per-pod delay |
| Kubernetes | Amazon EKS v1.37 |
| Tested on | 2026-12-30: **5/5 checks passed** |

## What it shows

Backends: `fast` × 2 (no delay) and `slow` × 1 (1000 ms per request), all behind one Service.

| Test | RoundRobin (`/rr`) | LeastRequest (`/lr`) |
|------|--------------------|----------------------|
| 60 sequential requests | exactly **20 / 20 / 20**, strict rotation | n/a |
| 150 requests, 15 concurrent: share sent to the slow pod | **33%** (50 of 150) | **18%** (14-21% across runs) |

## How it works

Each route has its own BackendTrafficPolicy ([`app.yaml`](app.yaml)):

```yaml
loadBalancer:
  type: RoundRobin      # /rr: rotate through endpoints in order
---
loadBalancer:
  type: LeastRequest    # /lr: prefer the endpoint with fewer active requests
```

- **RoundRobin** ignores load: each endpoint gets the next request in turn.
- **LeastRequest** (Envoy's "power of two choices") picks 2 random endpoints and sends the request to the one with fewer requests in flight.
  The slow pod holds each request 1 s, so it usually has more in flight and loses the comparison. It only wins when it is drawn twice, which is why its share drops to about 10-25% and not to 0.

LeastRequest is Envoy Gateway's default when a route has no `loadBalancer` setting.

## Files

| File | Purpose |
|------|---------|
| [`app.yaml`](app.yaml) | Namespace `lb-demo`, ConfigMap with the Python server, `fast`/`slow` Deployments, Service, 2 HTTPRoutes, 2 BackendTrafficPolicies |
| [`test.sh`](test.sh) | Sequential and concurrent load through one Envoy replica (port-forward), with counts per pod |

## Prerequisites

Platform with the HTTPS listener: `./scenarios/00-quickstart/certs.sh && kubectl apply -k scenarios/00-quickstart`.

## Deploy

```bash
kubectl apply -f scenarios/10-load-balancing/app.yaml
kubectl -n lb-demo rollout status deploy/fast && kubectl -n lb-demo rollout status deploy/slow
```

## Test

```bash
./scenarios/10-load-balancing/test.sh
```

By hand:

```bash
GW=$(kubectl -n platform get gateway eg -o jsonpath='{.status.addresses[0].value}')
H=lb.api-gateway.demo
for p in rr lr; do
  echo "== /$p"; seq 150 | xargs -P 15 -I{} curl -s --cacert scenarios/00-quickstart/certs/ca.crt \
    --connect-to $H:443:$GW:443 https://$H/$p | jq -r .pod | sort | uniq -c
done
```

## Results

Recorded on 2026-12-30 on TEG with `./scenarios/10-load-balancing/test.sh` (full run of all scenarios, every check passed). `$GW` is the Gateway's load balancer address. For how to read the `$`, `|` and `#` lines, see [Reading the test output](../../README.md#reading-the-test-output).

```
0. Setup

    # Backend pods and the delay each adds per request
    $ kubectl -n lb-demo get pods -o "custom-columns=POD:.metadata.name,DELAY_MS:.spec.containers[0].env[0].value"
    | POD                     DELAY_MS
    | fast-7d4bc8686c-7mc2z   0
    | fast-7d4bc8686c-s9nln   0
    | slow-68c6bb56cf-csqh4   1000

    # The two load-balancing policies
    $ kubectl -n lb-demo get backendtrafficpolicy -o 'jsonpath={range .items[*]}{.metadata.name}{": "}{.spec.loadBalancer}{"\n"}{end}'
    | least-request: {"type":"LeastRequest"}
    | round-robin: {"type":"RoundRobin"}

    # Talk to one Envoy replica directly
    $ kubectl -n platform port-forward pod/eg-7df8dbd96b-gbt85 18443:10443 &

1. Round robin, sequential: each pod gets exactly one third

    # 60 requests, one after another, to the round-robin route
    $ curl --connect-to lb.api-gateway.demo:443:127.0.0.1:18443 https://lb.api-gateway.demo/rr https://lb.api-gateway.demo/rr ... | jq .pod

    # 60 sequential requests on one connection
    | first 6 answers: fast-7mc2z fast-s9nln slow-csqh4 fast-7mc2z fast-s9nln slow-csqh4
    | per pod: fast-7d4bc8686c-7mc2z=20 fast-7d4bc8686c-s9nln=20 slow-68c6bb56cf-csqh4=20 
  PASS 60 requests -> 20 per pod (got 20 20 20)
  PASS strict rotation (pattern repeats every 3) (got yes)

2. Under concurrent load (150 requests, 15 in parallel)

    # 150 requests, 15 at a time, to the round-robin route
    $ seq 150 | xargs -P 15 -I{} curl --connect-to lb.api-gateway.demo:443:127.0.0.1:18443 https://lb.api-gateway.demo/rr | jq .pod
    | RoundRobin  : fast-7d4bc8686c-7mc2z=51 fast-7d4bc8686c-s9nln=51 slow-68c6bb56cf-csqh4=48 -> slow pod got 32%  (17s)

    # Same load to the least-request route
    $ seq 150 | xargs -P 15 -I{} curl --connect-to lb.api-gateway.demo:443:127.0.0.1:18443 https://lb.api-gateway.demo/lr | jq .pod
    | LeastRequest: fast-7d4bc8686c-7mc2z=59 fast-7d4bc8686c-s9nln=62 slow-68c6bb56cf-csqh4=29 -> slow pod got 19%  (15s)
  PASS RoundRobin: slow pod still gets ~1/3 (25-42%) (got yes)
  PASS LeastRequest: slow pod gets <= 25% (got yes)
  PASS LeastRequest gives the slow pod at least 8 points less than RoundRobin (got yes)

    # wall time: RoundRobin 17s, LeastRequest 15s (informational, depends on client)

5 passed, 0 failed
```

## Notes

- **Balancing is per Envoy replica and per worker thread.** Each Envoy worker keeps its own round-robin position and in-flight counts.
  Strict 20/20/20 rotation shows up on one connection (one worker). Across many connections the split is even on average, not exactly.
  The test sends traffic to one Envoy replica for repeatable numbers.
- **Least request needs concurrency to show anything.** With one request at a time, nothing is ever in flight and it behaves like random selection.
  Its benefit grows with load and with how much backend latency varies.
- **Other algorithms:** `Random`, `ConsistentHash` (by `SourceIP`, `Headers`, `Cookie` or `QueryParams`, for affinity), and `BackendUtilization` (ORCA load reports from backends).
  `slowStart` ramps traffic to new pods gradually, and `endpointOverride` pins a request to an endpoint taken from a header.

## Clean up

```bash
kubectl delete -f scenarios/10-load-balancing/app.yaml
```
