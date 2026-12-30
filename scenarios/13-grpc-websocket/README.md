# 13 – Protocol support: gRPC and WebSocket

Two long-lived or streaming-style protocols through the shared HTTPS listener:
- **gRPC** on `grpc.api-gateway.demo`, routed with a **GRPCRoute** by gRPC service name. Server reflection works through the Gateway.
- **WebSocket** on `ws.api-gateway.demo`, with an ordinary HTTPRoute. The HTTP/1.1 `Upgrade` handshake passes through, and messages flow both ways on one connection.

## Tested with

| Component | Version |
|-----------|---------|
| TEG | Tetrate Enterprise Gateway for Envoy v1.10.1.3, enterprise edition (chart `teg-envoy-gateway-helm` v1.10.1, Envoy Gateway v1.10.1 inside) |
| Envoy proxy | v1.40.2 (TEG image `envoy:distroless-v1.10.1.1`) |
| Gateway API CRDs | v1.6.1, experimental channel (`GRPCRoute` v1) |
| gRPC backend | `ghcr.io/projectcontour/yages:v0.1.0` (echo service with reflection), client grpcurl |
| WebSocket backend | `jmalloc/echo-server:v0.3.7`, client [`ws_client.py`](ws_client.py) (Python standard library only) |
| Kubernetes | Amazon EKS v1.37 |
| Tested on | 2026-12-30: **10/10 checks passed** |

## What it shows

| Request | Result |
|---------|--------|
| `grpcurl … list` | Services listed through server reflection |
| `yages.Echo/Ping` | `{"text": "pong"}` |
| `yages.Echo/Reverse {"text":"envoy gateway"}` | `{"text": "yawetag yovne"}`, `content-type: application/grpc` |
| `grpc.health.v1.Health/Check` (on the server, not in the route) | gRPC status `Unimplemented` |
| WebSocket handshake | `101 Switching Protocols` |
| 2 messages on one connection | Both echoed, then a clean close |

## How it works

**gRPC** ([`app.yaml`](app.yaml)):

```yaml
kind: GRPCRoute
spec:
  parentRefs: [{name: eg, namespace: platform, sectionName: https}]
  hostnames: ["grpc.api-gateway.demo"]
  rules:
    - matches:
        - method: {service: yages.Echo}
        - method: {service: grpc.reflection.v1alpha.ServerReflection}
        - method: {service: grpc.reflection.v1.ServerReflection}
      backendRefs: [{name: yages, port: 9000}]
```

- gRPC runs over HTTP/2. The client negotiates HTTP/2 with ALPN on the HTTPS listener, and because the route is a GRPCRoute, Envoy speaks cleartext HTTP/2 (h2c) to the backend. The Service needs no `appProtocol`.
- Matches are on gRPC service and method names (the `/package.Service/Method` path). A call to a service that no rule matches gets gRPC status `Unimplemented`.
- Reflection is a gRPC service too, so it has to be in the route for `grpcurl list` and `describe` to work.

**WebSocket:** a plain HTTPRoute to the echo server. Envoy Gateway enables the `websocket` upgrade on HTTP routes by default, so the `Upgrade: websocket` handshake is forwarded and the connection then carries WebSocket frames both ways.

## Files

| File | Purpose |
|------|---------|
| [`app.yaml`](app.yaml) | Namespace `protocols-demo`, yages (2 replicas), GRPCRoute, echo-server, HTTPRoute |
| [`ws_client.py`](ws_client.py) | Minimal WebSocket client over TLS: handshake, greeting, echo of each message, close |
| [`test.sh`](test.sh) | grpcurl calls through the Gateway, and the WebSocket exchange |

## Prerequisites

- Platform with the HTTPS listener: `./scenarios/00-quickstart/certs.sh && kubectl apply -k scenarios/00-quickstart`.
- `grpcurl` (`brew install grpcurl`) and `python3`.

## Deploy

```bash
kubectl apply -f scenarios/13-grpc-websocket/app.yaml
```

## Test

```bash
./scenarios/13-grpc-websocket/test.sh
```

By hand:

```bash
GW=$(kubectl -n platform get gateway eg -o jsonpath='{.status.addresses[0].value}')
CA=scenarios/00-quickstart/certs/ca.crt
grpcurl -cacert $CA -authority grpc.api-gateway.demo $GW:443 list
grpcurl -cacert $CA -authority grpc.api-gateway.demo -d '{"text":"hello"}' $GW:443 yages.Echo/Reverse
python3 scenarios/13-grpc-websocket/ws_client.py ws.api-gateway.demo $GW $CA hello world
```

## Results

Recorded on 2026-12-30 on TEG with `./scenarios/13-grpc-websocket/test.sh` (full run of all scenarios, every check passed). `$GW` is the Gateway's load balancer address. For how to read the `$`, `|` and `#` lines, see [Reading the test output](../../README.md#reading-the-test-output).

```
1. gRPC over HTTPS (HTTP/2 via ALPN, GRPCRoute)

    # List services through server reflection, which the GRPCRoute also routes
    $ grpcurl -cacert $CA_CERT -authority grpc.api-gateway.demo $GW:443 list
    | grpc.health.v1.Health
    | grpc.reflection.v1alpha.ServerReflection
    | yages.Echo
  PASS reflection works through the Gateway (got yes)

    # Unary call with an empty request
    $ grpcurl -cacert $CA_CERT -authority grpc.api-gateway.demo $GW:443 yages.Echo/Ping
    | {
    |   "text": "pong"
    | }
  PASS Ping -> pong (got pong)

    # Unary call with a request message, -v shows the response headers
    $ grpcurl -cacert $CA_CERT -authority grpc.api-gateway.demo -v -d '{"text":"envoy gateway"}' $GW:443 yages.Echo/Reverse
    | content-type: application/grpc
    | {  "text": "yawetag yovne"}
    | Response trailers received: 
  PASS Reverse -> reversed text (got yawetag yovne)
  PASS content-type is application/grpc (got yes)

2. GRPCRoute matches on the gRPC service name

    # grpc.health.v1.Health exists on the server but is not in the route
    $ grpcurl -cacert $CA_CERT -authority grpc.api-gateway.demo $GW:443 grpc.health.v1.Health/Check
    | ERROR:
    |   Code: Unimplemented
    |   Message: 
  PASS unrouted service -> gRPC status Unimplemented (got yes)

3. WebSocket (HTTP/1.1 Upgrade) over HTTPS

    # Open wss://ws.api-gateway.demo/, read the greeting, send two messages, close (Python, standard library only)
    $ python3 ws_client.py ws.api-gateway.demo $GW $CA_CERT hello "second message"
    | handshake: HTTP/1.1 101 Switching Protocols
    |   upgrade: websocket
    |   connection: Upgrade
    |   sec-websocket-accept: N11iAOHUBHUEfkqoCYz/SmYJ/gQ=
    | server says: Request served by ws-echo-665d969556-8mn8w
    | sent 'hello' -> received 'hello'
    | sent 'second message' -> received 'second message'
    | close: acknowledged
  PASS handshake: 101 Switching Protocols (got HTTP/1.1 101 Switching Protocols)
  PASS server greeting from the backend pod (got yes)
  PASS both messages echoed on one connection (got 2)
  PASS clean close (got acknowledged)

    # The same host as a normal HTTP request (no Upgrade): plain HTTP still works
    $ curl -o /dev/null -w "%{http_code}" https://ws.api-gateway.demo/
  PASS non-WebSocket request -> 200 (got 200)

10 passed, 0 failed
```

## Notes

- **`-authority` sets both** the HTTP/2 `:authority` and the TLS server name in grpcurl, so the Gateway's SNI and host matching both work.
- **Timeouts.** WebSocket connections and gRPC streams stay open. Envoy's default route timeout (15 s) doesn't apply to an upgraded connection, but idle timeouts do. Long-lived streams may need `BackendTrafficPolicy.timeout` or `ClientTrafficPolicy.timeout` settings.
- **Python 3.13+ and the demo CA.** Python's default `VERIFY_X509_STRICT` rejects the demo certificates (no Authority Key Identifier). `ws_client.py` turns off only that flag; it still checks the chain and the hostname.
- **gRPC-Web and JSON transcoding** are other options for browser clients: Envoy Gateway can add the gRPC-Web filter, and HTTP/JSON to gRPC conversion through extensions.

## Clean up

```bash
kubectl delete -f scenarios/13-grpc-websocket/app.yaml
```
