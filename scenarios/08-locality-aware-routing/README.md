# 08 – Locality (zone) aware routing and zone failover

Each Envoy replica sends traffic for `locality.api-gateway.demo` (HTTPS) to backends **in its own availability zone**.
This avoids cross-zone latency and AWS cross-AZ data transfer charges. When a zone has no healthy backends left, traffic **fails over** to the other zone, and returns once the zone recovers.

## Tested with

| Component | Version |
|-----------|---------|
| TEG | Tetrate Enterprise Gateway for Envoy v1.10.1.3, enterprise edition (chart `teg-envoy-gateway-helm` v1.10.1, Envoy Gateway v1.10.1 inside) |
| Envoy proxy | v1.40.2 (TEG image `envoy:distroless-v1.10.1.1`), 2 replicas: one per zone |
| Gateway API CRDs | v1.6.1, experimental channel (bundled with the chart) |
| Kubernetes | Amazon EKS v1.37, 2 nodes: us-west-2a and us-west-2b (`topology.kubernetes.io/zone` labels) |
| Tested on | 2026-12-30: **6/6 checks passed** |

## What it shows

| Step | Requests entering us-west-2a | Requests entering us-west-2b |
|------|------------------------------|------------------------------|
| Baseline route, no policy | spread over both zones (8 local, 12 remote in the recorded run) | n/a |
| Zone-aware policy | **20/20 → echo-zone-a** | **20/20 → echo-zone-b** |
| us-west-2a backends scaled to 0 | **20/20 → echo-zone-b** (failover) | 20/20 → echo-zone-b |
| us-west-2a backends back | **20/20 → echo-zone-a** (traffic stays local again) | n/a |

## How it works

```
             us-west-2a                                   us-west-2b
   ┌───────────────────────────┐               ┌───────────────────────────┐
   │ Envoy eg-…-9l7nt          │               │ Envoy eg-…-dp94w          │
   │   └─► echo-zone-a (x2)    │  failover ──► │   └─► echo-zone-b (x2)    │
   └───────────────────────────┘  (no local    └───────────────────────────┘
                                   endpoints)
```

- **Platform** ([`scenarios/00-quickstart/platform.yaml`](../00-quickstart/platform.yaml)): `envoyDeployment.replicas: 2`, with a topology spread constraint on `topology.kubernetes.io/zone`, so there is one Envoy per zone.
  Envoy Gateway tells each Envoy which zone it runs in. The EndpointSlices tell it which zone each backend pod is in.
- **Application** ([`app.yaml`](app.yaml)): one Service `echo` over two Deployments pinned to the two zones. `deploy.sh` fills in the zone names from the nodes.
- **The policy:** a BackendTrafficPolicy with zone-aware load balancing:

```yaml
loadBalancer:
  type: RoundRobin
  zoneAware:
    preferLocal:
      minEndpointsThreshold: 1   # Envoy's default is 6; below it zone-aware routing is silently off
healthCheck:
  passive: {consecutive5XxErrors: 2, consecutiveGatewayErrors: 2, interval: 2s, baseEjectionTime: 30s, maxEjectionPercent: 100}
```

With `preferLocal`, Envoy sends as much traffic as the local zone can take, in proportion to Envoy instances and endpoints per zone. With equal capacity in both zones, that means 100% local.
When the local zone has no healthy endpoints, everything goes to the remaining zones.
The passive health check makes failover react to broken pods, not only to pods disappearing.

## Files

| File | Purpose |
|------|---------|
| [`app.yaml`](app.yaml) | Namespace `locality-demo`, zone-pinned Deployments, Service, HTTPRoutes (`/` with the policy, `/baseline` without), BackendTrafficPolicy |
| [`deploy.sh`](deploy.sh) | Detects the first two zones, fills in `ZONE_A`/`ZONE_B` and applies |
| [`test.sh`](test.sh) | Sends traffic to each zone's Envoy pod (port-forward), simulates a zone outage, checks recovery |

## Prerequisites

- Nodes in at least **two zones**, with `topology.kubernetes.io/zone` labels (EKS sets them).
- Platform base applied, with **one Envoy replica per zone**:
  `kubectl -n platform get pods -o wide` shows the two `eg-*` pods on nodes in different zones.

## Deploy

```bash
./scenarios/08-locality-aware-routing/deploy.sh
```

## Test

```bash
./scenarios/08-locality-aware-routing/test.sh
```

The test scales `echo-zone-a` to 0 and back. If it is interrupted, it restores both Deployments to 2 replicas when it exits, and again at the start of the next run.

## Results

Recorded on 2026-12-30 on TEG with `./scenarios/08-locality-aware-routing/test.sh` (full run of all scenarios, every check passed). `$GW` is the Gateway's load balancer address. For how to read the `$`, `|` and `#` lines, see [Reading the test output](../../README.md#reading-the-test-output).

```
0. Setup: one Envoy per zone, 2 backends per zone

    # Envoy in us-west-2a: eg-6b965899df-5br7h   Envoy in us-west-2b: eg-6b965899df-gdn7g
    # Envoy in us-west-2a on local port 18443
    $ kubectl -n platform port-forward pod/eg-6b965899df-5br7h 18443:10443 &

    # Envoy in us-west-2b on local port 18444
    $ kubectl -n platform port-forward pod/eg-6b965899df-gdn7g 18444:10443 &

    # Start with 2 backends in each zone
    $ kubectl -n locality-demo scale deploy/echo-zone-a deploy/echo-zone-b --replicas=2
    | deployment.apps/echo-zone-a scaled
    | deployment.apps/echo-zone-b scaled

    # Backend pods with the zone of their node
    $ kubectl -n locality-demo get pods -o custom-columns=POD:.metadata.name,NODE:.spec.nodeName | + node zone
    | echo-zone-a-56bd6c65cd-s56xf  ip-172-20-10-25.us-west-2.compute.internal  us-west-2a
    | echo-zone-a-56bd6c65cd-sw79q  ip-172-20-10-25.us-west-2.compute.internal  us-west-2a
    | echo-zone-b-79684f944d-lcmnl  ip-172-20-20-185.us-west-2.compute.internal  us-west-2b
    | echo-zone-b-79684f944d-pjmmm  ip-172-20-20-185.us-west-2.compute.internal  us-west-2b

1. Baseline (no zone-aware policy): traffic crosses zones

    # The route without zone awareness, through the us-west-2a Envoy
    $ curl --connect-to locality.api-gateway.demo:443:127.0.0.1:18443 https://locality.api-gateway.demo/baseline | jq .pod

    # x 20, via port 18443 = Envoy in us-west-2a
    | 10 echo-zone-a 10 echo-zone-b
  PASS 20 /baseline requests entering us-west-2a reach both zones (got yes)

2. Each zone's Envoy prefers backends in its own zone

    # The zone-aware load-balancing policy
    $ kubectl -n locality-demo get backendtrafficpolicy -o 'jsonpath={range .items[*]}{.metadata.name}{": "}{.spec.loadBalancer}{"\n"}{end}'
    | zone-aware: {"type":"RoundRobin","zoneAware":{"preferLocal":{"minEndpointsThreshold":1}}}

    # Through the us-west-2a Envoy
    $ curl --connect-to locality.api-gateway.demo:443:127.0.0.1:18443 https://locality.api-gateway.demo/ | jq .pod

    # x 20, via port 18443 = Envoy in us-west-2a
  PASS 20 requests entering us-west-2a (got 20 echo-zone-a)

    # Through the us-west-2b Envoy
    $ curl --connect-to locality.api-gateway.demo:443:127.0.0.1:18444 https://locality.api-gateway.demo/ | jq .pod

    # x 20, via port 18444 = Envoy in us-west-2b
  PASS 20 requests entering us-west-2b (got 20 echo-zone-b)

3. Zone failover: all backends in us-west-2a go away

    # Remove all backends in us-west-2a (zone outage)
    $ kubectl -n locality-demo scale deploy/echo-zone-a --replicas=0
    | deployment.apps/echo-zone-a scaled

    # Backend pods with the zone of their node
    $ kubectl -n locality-demo get pods -o custom-columns=POD:.metadata.name,NODE:.spec.nodeName | + node zone
    | echo-zone-b-79684f944d-lcmnl  ip-172-20-20-185.us-west-2.compute.internal  us-west-2b
    | echo-zone-b-79684f944d-pjmmm  ip-172-20-20-185.us-west-2.compute.internal  us-west-2b

    # The us-west-2a Envoy now has no local backends
    $ curl --connect-to locality.api-gateway.demo:443:127.0.0.1:18443 https://locality.api-gateway.demo/ | jq .pod

    # x 20, via port 18443 = Envoy in us-west-2a
  PASS 20 requests entering us-west-2a fail over to us-west-2b (got 20 echo-zone-b)

    # The us-west-2b Envoy should not notice
    $ curl --connect-to locality.api-gateway.demo:443:127.0.0.1:18444 https://locality.api-gateway.demo/ | jq .pod

    # x 20, via port 18444 = Envoy in us-west-2b
  PASS 20 requests entering us-west-2b unaffected (got 20 echo-zone-b)

4. Recovery: us-west-2a backends return, traffic goes local again

    # Bring the us-west-2a backends back
    $ kubectl -n locality-demo scale deploy/echo-zone-a --replicas=2
    | deployment.apps/echo-zone-a scaled

    # Wait until they are ready
    $ kubectl -n locality-demo rollout status deploy/echo-zone-a --timeout=120s
    | deployment "echo-zone-a" successfully rolled out

    # Through the us-west-2a Envoy again
    $ curl --connect-to locality.api-gateway.demo:443:127.0.0.1:18443 https://locality.api-gateway.demo/ | jq .pod

    # x 20, via port 18443 = Envoy in us-west-2a
  PASS 20 requests entering us-west-2a (got 20 echo-zone-a)

6 passed, 0 failed
```

## Notes

- **The NLB can still cross zones.** Cross-zone load balancing is on (`load_balancing.cross_zone.enabled=true`), so a client connection can land on the Envoy in either zone.
  Zone awareness covers the Envoy → backend hop, which carries most of the traffic. To keep the client → Envoy hop in-zone too, turn cross-zone off on the NLB, at the cost of uneven Envoy load when zones differ in size.
- **`minEndpointsThreshold`.** Envoy turns zone-aware routing off when the cluster has fewer endpoints than this (default 6). Small demos must lower it.
- **Unbalanced zones.** Without `force`, Envoy spills part of a zone's traffic over when it has proportionally fewer backends than Envoy instances.
  `preferLocal.force.minEndpointsInZoneThreshold` keeps traffic strictly local as long as the zone has that many endpoints.
- **Alternatives.** Kubernetes `Service.spec.trafficDistribution: PreferClose` (or Topology Aware Routing) also works. If both are set, the BackendTrafficPolicy wins.
  For fixed per-zone weights, `zoneAware.weightedZones` sets them explicitly.

## Clean up

```bash
kubectl delete namespace locality-demo
```
