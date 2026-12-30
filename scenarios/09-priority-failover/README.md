# 09 – Priority-based failover

`failover.api-gateway.demo` (HTTPS) has three backend tiers with strict priorities:
- **primary** takes all traffic while it is healthy.
- **secondary** takes over only when primary is unhealthy.
- **tertiary** takes over only when both are unhealthy.

Traffic moves back up as soon as a higher tier recovers.

## Tested with

| Component | Version |
|-----------|---------|
| TEG | Tetrate Enterprise Gateway for Envoy v1.10.1.3, enterprise edition (chart `teg-envoy-gateway-helm` v1.10.1, Envoy Gateway v1.10.1 inside) |
| Envoy proxy | v1.40.2 (TEG image `envoy:distroless-v1.10.1.1`) |
| Gateway API CRDs | v1.6.1, experimental channel (bundled with the chart) |
| Kubernetes | Amazon EKS v1.37 |
| Tested on | 2026-12-30: **7/7 checks passed** |

## What it shows

| State | Traffic (20-30 requests each) | Client errors |
|-------|-------------------------------|---------------|
| All healthy | 20/20 → **primary** | 0 |
| Primary unhealthy (pods Ready, but refusing connections) | 30/30 → **secondary** | **0** |
| Primary and secondary unhealthy | 20/20 → **tertiary** | 0 |
| Secondary recovers | 20/20 → **secondary** | 0 |
| Primary recovers | 20/20 → **primary** | 0 |

The Envoy config check confirms one cluster whose endpoints carry priorities `0 0 1 2`.

## How it works

The priority of each backendRef is set with Envoy Gateway's **`HTTPRouteFilter.backendPriority`**, attached to the backendRef ([`app.yaml`](app.yaml)):

```yaml
rules:
  - backendRefs:
      - name: primary            # no filter → priority 0 (highest)
        port: 3000
      - name: secondary
        port: 3000
        filters: [{type: ExtensionRef, extensionRef: {group: gateway.envoyproxy.io, kind: HTTPRouteFilter, name: priority-1}}]
      - name: tertiary
        port: 3000
        filters: [{type: ExtensionRef, extensionRef: {group: gateway.envoyproxy.io, kind: HTTPRouteFilter, name: priority-2}}]
```

Envoy Gateway merges the three Services into **one Envoy cluster** and sets each endpoint's Envoy priority level.
Envoy sends everything to the lowest priority level that has enough healthy endpoints. Health has to be *detected*, so the BackendTrafficPolicy combines three mechanisms:
- **Active health check** (HTTP `GET /` every 2 s, unhealthy after 2 failures): Envoy probes every endpoint itself, so it marks broken pods unhealthy without client traffic hitting them.
- **Passive health check:** ejects endpoints that fail real requests between probes.
- **Retry** on connect failure or 503 (2 retries, always to a different host): the request that discovers a dead endpoint is served elsewhere.

This uses only Services. The `Backend` API (`Backend.spec.fallback`), which Envoy Gateway's failover task uses, isn't needed and stays disabled.

## Files

| File | Purpose |
|------|---------|
| [`app.yaml`](app.yaml) | Namespace `failover-demo`, 3 tiers (Deployment + Service each), 2 HTTPRouteFilters, HTTPRoute, BackendTrafficPolicy |
| [`test.sh`](test.sh) | Breaks and restores tiers (`HTTP_PORT=5000` makes a pod refuse connections while staying Ready) and checks where traffic goes |

## Prerequisites

Platform with the HTTPS listener: `./scenarios/00-quickstart/certs.sh && kubectl apply -k scenarios/00-quickstart`.

## Deploy

```bash
kubectl apply -f scenarios/09-priority-failover/app.yaml
```

## Test

```bash
./scenarios/09-priority-failover/test.sh
```

By hand: break primary and watch traffic move.

```bash
GW=$(kubectl -n platform get gateway eg -o jsonpath='{.status.addresses[0].value}')
hit() { for i in $(seq 10); do curl -s --cacert scenarios/00-quickstart/certs/ca.crt --connect-to failover.api-gateway.demo:443:$GW:443 https://failover.api-gateway.demo/ | jq -r .pod; done | sort | uniq -c; }
hit                                                                  # primary
kubectl -n failover-demo set env deploy/primary HTTP_PORT=5000; sleep 15; hit   # secondary
kubectl -n failover-demo set env deploy/primary HTTP_PORT-;     sleep 15; hit   # primary
```

## Results

Recorded on 2026-12-30 on TEG with `./scenarios/09-priority-failover/test.sh` (full run of all scenarios, every check passed). `$GW` is the Gateway's load balancer address. For how to read the `$`, `|` and `#` lines, see [Reading the test output](../../README.md#reading-the-test-output).

```
0. Envoy config: one cluster, endpoints carry priorities 0/1/2

    # Backend pods and their IPs, to match against Envoy's endpoints
    $ kubectl -n failover-demo get pods -o custom-columns=POD:.metadata.name,IP:.status.podIP
    | POD                          IP
    | primary-66969c4f99-lddrr     172.20.18.207
    | primary-66969c4f99-wng7m     172.20.4.186
    | secondary-866b89fd79-424vf   172.20.25.71
    | tertiary-7dddc64cb7-mwjb4    172.20.16.126

    # Reach one Envoy's admin API
    $ kubectl -n platform port-forward pod/eg-7df8dbd96b-gbt85 19001:19000 &

    # Priority Envoy assigned to each endpoint
    $ curl -s localhost:19001/clusters | grep 'failover-demo/failover/rule/0::.*::priority::'
    | 172.20.18.207:3000::priority::0
    | 172.20.4.186:3000::priority::0
    | 172.20.25.71:3000::priority::1
    | 172.20.16.126:3000::priority::2
  PASS endpoint priorities (primary x2, secondary, tertiary) (got 0 0 1 2)

1. Normal operation: everything goes to priority 0

    # 20 requests with every tier healthy
    $ curl https://failover.api-gateway.demo/ | jq .pod

    # x 20 on one connection; result = count per tier (errors counted too)
  PASS 20 requests (got 20 primary)

2. Primary becomes unhealthy (pods Ready, but refuse connections)

    # Make primary listen on the wrong port: pods stay Ready but refuse connections
    $ kubectl -n failover-demo set env deploy/primary HTTP_PORT=5000
    | deployment.apps/primary env updated

    # sleep 6   (> 2 failed active health checks at 2 s)
    # 30 requests with primary broken
    $ curl https://failover.api-gateway.demo/ | jq .pod

    # x 30 on one connection; result = count per tier (errors counted too)
    | 30 secondary
  PASS traffic fails over to priority 1, no client errors (got yes)

    # 20 more requests
    $ curl https://failover.api-gateway.demo/ | jq .pod

    # x 20 on one connection; result = count per tier (errors counted too)
  PASS steady state after ejection (got 20 secondary)

3. Secondary becomes unhealthy too

    # Make secondary listen on the wrong port: pods stay Ready but refuse connections
    $ kubectl -n failover-demo set env deploy/secondary HTTP_PORT=5000
    | deployment.apps/secondary env updated

    # 20 requests with primary and secondary broken
    $ curl https://failover.api-gateway.demo/ | jq .pod

    # x 20 on one connection; result = count per tier (errors counted too)
  PASS 20 requests go to priority 2 (got 20 tertiary)

4. Recovery: higher priorities take traffic back

    # Restore secondary
    $ kubectl -n failover-demo set env deploy/secondary HTTP_PORT-
    | deployment.apps/secondary env updated

    # 20 requests with secondary healthy again
    $ curl https://failover.api-gateway.demo/ | jq .pod

    # x 20 on one connection; result = count per tier (errors counted too)
  PASS secondary back (primary still broken) (got 20 secondary)

    # Restore primary
    $ kubectl -n failover-demo set env deploy/primary HTTP_PORT-
    | deployment.apps/primary env updated

    # 20 requests with every tier healthy again
    $ curl https://failover.api-gateway.demo/ | jq .pod

    # x 20 on one connection; result = count per tier (errors counted too)
  PASS primary healthy again (got 20 primary)

7 passed, 0 failed
```

## Notes

- **Don't let a tier drop to zero endpoints** (known behavior in Envoy Gateway v1.10.1, found during testing).
  - **What goes wrong:** when a backendRef's Service has **no endpoints at all** (for example `kubectl scale --replicas=0`), Envoy Gateway stops building the single prioritized cluster.
    It renders a **weighted split** instead: `invalid-backend-cluster` plus the remaining backends, 1:1:1. Requests are then spread evenly, a share fails with 500/503, and the priorities are lost.
  - **Avoid it:** keep at least 1 replica per tier, and rely on health checks to mark tiers unhealthy, as this test does.
  - **Or switch to Backends:** if tiers can scale to zero, use `Backend` resources with `fallback: true` (requires `config.envoyGateway.extensionApis.enableBackend=true`).
- **Partial degradation spills over gradually.** Envoy uses an overprovisioning factor of 1.4. If half of primary is unhealthy (50% × 1.4 = 70%), about 70% of traffic stays on primary and 30% spills to secondary.
  The tests break whole tiers, so traffic moves completely.
- **Active vs passive checks.** With only passive checks, a few client requests fail every time an ejection period ends and the broken pods are retried.
  The first version of this test showed exactly that. Active checks remove the problem.
- **Across clusters or regions:** the same pattern works with tiers that point at other clusters or regions, for example through `Backend` FQDN endpoints or multicluster Services.

## Clean up

```bash
kubectl delete -f scenarios/09-priority-failover/app.yaml
```
