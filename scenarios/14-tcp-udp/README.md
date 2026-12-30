# 14 – Protocol support: TCP and UDP

Raw layer-4 traffic through Envoy Gateway: a **TCPRoute** on port 9000 and a **UDPRoute** on port 9001.
Both go to a small echo server with 2 replicas. They're on a second Gateway, `eg-l4`, which has its own Envoy deployment and NLB.

## Tested with

| Component | Version |
|-----------|---------|
| TEG | Tetrate Enterprise Gateway for Envoy v1.10.1.3, enterprise edition (chart `teg-envoy-gateway-helm` v1.10.1, Envoy Gateway v1.10.1 inside) |
| Envoy proxy | v1.40.2 (TEG image `envoy:distroless-v1.10.1.1`), 2 replicas for `eg-l4` |
| Gateway API CRDs | v1.6.1, experimental channel (`TCPRoute` and `UDPRoute` v1) |
| Load balancer | AWS NLB (AWS Load Balancer Controller v2.7.1): TCP and UDP listeners |
| Backend | Python echo server (`python:3.13-alpine`), client [`l4_client.py`](l4_client.py) |
| Kubernetes | Amazon EKS v1.37 |
| Tested on | 2026-12-30: **6/6 checks passed** |

## What it shows

| Test | Result |
|------|--------|
| 4 TCP connections + 3 lines on one connection | All echoed. One connection stays on one backend pod |
| 20 TCP connections | Spread over both backend pods |
| 20 UDP datagrams (new source port each) | All answered, spread over both backend pods |
| Backend's view of the peer | An Envoy pod IP: at layer 4 Envoy opens its own connection to the backend |

## How it works

```
 client ──TCP :9000──►┐                    ┌─► TCPRoute echo-tcp ──► echo-l4:9000 ─┐
                      ├─ NLB ─► eg-l4 Envoy┤                                      ├─ 2 pods
 client ──UDP :9001──►┘   (own LB)         └─► UDPRoute echo-udp ──► echo-l4:9001 ─┘
```

**Platform** ([`platform/l4-gateway.yaml`](platform/l4-gateway.yaml), a component enabled in [`00-quickstart/kustomization.yaml`](../00-quickstart/kustomization.yaml)): Gateway `eg-l4` with listeners `tcp` (TCP 9000) and `udp` (UDP 9001).
Each accepts only its route kind (`allowedRoutes.kinds`) from labelled namespaces. Its EnvoyProxy `eg-l4-proxy` has the same NLB settings as the shared Gateway, plus an HTTP health check:

```yaml
service.beta.kubernetes.io/aws-load-balancer-healthcheck-protocol: HTTP
service.beta.kubernetes.io/aws-load-balancer-healthcheck-port: "19003"   # Envoy readiness endpoint
service.beta.kubernetes.io/aws-load-balancer-healthcheck-path: /ready
```

An NLB can't health-check a UDP target group over UDP. Envoy's readiness endpoint answers on TCP for every target group.

**Application** ([`app.yaml`](app.yaml)):

```yaml
kind: TCPRoute
spec:
  parentRefs: [{name: eg-l4, namespace: platform, sectionName: tcp}]
  rules: [{backendRefs: [{name: echo-l4, port: 9000}]}]
---
kind: UDPRoute
spec:
  parentRefs: [{name: eg-l4, namespace: platform, sectionName: udp}]
  rules: [{backendRefs: [{name: echo-l4, port: 9001}]}]
```

There are no hostnames or paths at layer 4: a listener (port) leads to its route's backends. Envoy balances TCP per connection and UDP per session (source address and port).

**Why a separate Gateway:** the HTTP health check and the UDP listener change how the NLB checks targets. On their own Gateway and NLB, layer-4 experiments can't disturb the shared HTTPS Gateway.
It's also a common production split between HTTP and L4 entry points.

## Files

| File | Purpose |
|------|---------|
| [`platform/kustomization.yaml`](platform/kustomization.yaml), [`platform/l4-gateway.yaml`](platform/l4-gateway.yaml) | Component: EnvoyProxy `eg-l4-proxy` and Gateway `eg-l4` |
| [`app.yaml`](app.yaml) | Namespace `l4-demo`, echo server (ConfigMap + Deployment), Service, TCPRoute, UDPRoute |
| [`l4_client.py`](l4_client.py) | TCP and UDP client that prints which pod answered |
| [`test.sh`](test.sh) | Waits for the NLB, then the TCP and UDP checks |

## Prerequisites

Envoy Gateway installed. `eg-l4` needs nothing from the shared Gateway.

## Deploy

```bash
kubectl apply -k scenarios/00-quickstart           # platform build with the 14-tcp-udp component
kubectl apply -f scenarios/14-tcp-udp/app.yaml
kubectl -n platform get gateway eg-l4              # wait for ADDRESS; a new NLB takes a few minutes
```

## Test

```bash
./scenarios/14-tcp-udp/test.sh
```

By hand:

```bash
L4=$(kubectl -n platform get gateway eg-l4 -o jsonpath='{.status.addresses[0].value}')
python3 scenarios/14-tcp-udp/l4_client.py tcp $L4 9000 3
python3 scenarios/14-tcp-udp/l4_client.py udp $L4 9001 3
# or: echo hi | nc $L4 9000   /   echo hi | nc -u -w2 $L4 9001
```

## Results

Recorded on 2026-12-30 on TEG with `./scenarios/14-tcp-udp/test.sh` (full run of all scenarios, every check passed). `$GW` is the Gateway's load balancer address. For how to read the `$`, `|` and `#` lines, see [Reading the test output](../../README.md#reading-the-test-output).

The load balancer's address is replaced with a placeholder hostname and the documentation address 198.51.100.40.

```
0. The layer-4 Gateway eg-l4 and its NLB

    # Second Gateway, own listeners (TCP 9000, UDP 9001) and own load balancer
    $ kubectl -n platform get gateway eg-l4 -o 'jsonpath={range .spec.listeners[*]}{.name}{" "}{.protocol}{"/"}{.port}{"\n"}{end}{"address: "}{.status.addresses[0].value}'
    | tcp TCP/9000
    | udp UDP/9001
    | address: k8s-platform-egl4-4d0391d574-6d3fdbb49a0be6c1.elb.us-west-2.amazonaws.com
    $ kubectl -n platform get svc eg-l4 -o 'jsonpath={range .spec.ports[*]}{.port}{"/"}{.protocol}{" "}{end}'
    | 9000/TCP 9001/UDP 

    # L4=k8s-platform-egl4-4d0391d574-6d3fdbb49a0be6c1.elb.us-west-2.amazonaws.com -> 52.25.206.6
    # Wait until the UDP target group answers (a new NLB takes a few minutes to register targets)
    $ python3 l4_client.py udp 52.25.206.6 9001 1

    # repeated every 5 s until a reply, max 2 min

1. TCP: TCPRoute on listener tcp/9000

    # 4 new TCP connections, then 3 lines on one connection
    $ python3 l4_client.py tcp 52.25.206.6 9000 4
    | echo-l4-75cc449dbc-v8fgb tcp 172.20.11.217: connection 1
    | echo-l4-75cc449dbc-v8fgb tcp 172.20.28.124: connection 2
    | echo-l4-75cc449dbc-v8fgb tcp 172.20.28.124: connection 3
    | echo-l4-75cc449dbc-x9gkj tcp 172.20.28.124: connection 4
    | echo-l4-75cc449dbc-v8fgb tcp 172.20.11.217: same connection, line 1
    | echo-l4-75cc449dbc-v8fgb tcp 172.20.11.217: same connection, line 2
    | echo-l4-75cc449dbc-v8fgb tcp 172.20.11.217: same connection, line 3
  PASS every line echoed (got 7)
  PASS lines on one connection stay on one backend pod (got 1)

    # 20 more connections: does the Gateway balance them?
    $ python3 l4_client.py tcp 52.25.206.6 9000 20
    |   10 echo-l4-75cc449dbc-v8fgb
    |   10 echo-l4-75cc449dbc-x9gkj
  PASS connections spread over both backend pods (got 2)

2. UDP: UDPRoute on listener udp/9001

    # 20 datagrams, each from a new source port (retried on loss, as UDP clients do)
    $ python3 l4_client.py udp 52.25.206.6 9001 20
    | echo-l4-75cc449dbc-x9gkj udp 172.20.28.124: datagram 1
    | echo-l4-75cc449dbc-v8fgb udp 172.20.11.217: datagram 2
    | echo-l4-75cc449dbc-v8fgb udp 172.20.11.217: datagram 3
    | ...
    |    9 echo-l4-75cc449dbc-v8fgb
    |   11 echo-l4-75cc449dbc-x9gkj
  PASS every datagram answered (got 20)
  PASS datagrams spread over both backend pods (got 2)

3. What the backend sees

    # the address after 'tcp'/'udp' is the Envoy pod that proxied the traffic, not the client: at layer 4 the Gateway opens its own connection to the backend (no X-Forwarded-For)
  PASS backend peer is an Envoy pod IP (got yes)

6 passed, 0 failed
```

## Notes

- **A new NLB drops the first UDP datagrams.** While the UDP target group registers its targets (a few minutes after creation), some datagrams got no reply during testing. The test waits until UDP answers before it counts.
- **No client IP at the backend.** At layer 4 there are no headers, so the backend sees Envoy's address. To pass the client address, use the PROXY protocol (`BackendTrafficPolicy.proxyProtocol`) with a backend that understands it.
- **TLS at layer 4.** For TLS without HTTP, use a `TLS` listener with a **TLSRoute**: passthrough routes by SNI without decrypting, or terminate at the Gateway and forward TCP.
- **Mixed TCP and UDP on one port** (such as DNS on 53) needs a load balancer that supports TCP_UDP listeners. See scenario 15's note about AWS Load Balancer Controller v2.7.1.

## Clean up

```bash
kubectl delete -f scenarios/14-tcp-udp/app.yaml
# Gateway eg-l4 and its NLB: comment out the 14-tcp-udp component in scenarios/00-quickstart/kustomization.yaml,
# then delete them (an apply doesn't remove resources that are no longer in the build):
kubectl -n platform delete gateway eg-l4 && kubectl -n platform delete envoyproxy eg-l4-proxy
```
