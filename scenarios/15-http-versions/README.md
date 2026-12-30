# 15 – Protocol support: HTTP/1.1, HTTP/2 and HTTP/3

One backend at `proto.api-gateway.demo`, reached with every HTTP version:
- **HTTP/1.1 and HTTP/2 over TLS** (TCP 443, chosen by ALPN), and over cleartext on port 80 (HTTP/2 there is h2c with prior knowledge).
- **HTTP/3** over QUIC (UDP), advertised to clients with `alt-svc`.
- **HTTP/2 to the backend** (h2c), when the Service says so.

The backend reports the protocol it received, so both hops are visible: client → Envoy and Envoy → backend.

## Tested with

| Component | Version |
|-----------|---------|
| TEG | Tetrate Enterprise Gateway for Envoy v1.10.1.3, enterprise edition (chart `teg-envoy-gateway-helm` v1.10.1, Envoy Gateway v1.10.1 inside) |
| Envoy proxy | v1.40.2 (TEG image `envoy:distroless-v1.10.1.1`) |
| Gateway API CRDs | v1.6.1, experimental channel |
| Load balancer | AWS NLB, AWS Load Balancer Controller v2.7.1 |
| Backend | nginx 1.29 (alpine), `http2 on` on a cleartext port, reports `$server_protocol` |
| HTTP/3 client | curl 8.14 from Debian trixie (built with HTTP/3), in a local Docker container |
| Kubernetes | Amazon EKS v1.37 |
| Tested on | 2026-12-30: **11/11 checks passed** |

## What it shows

| Client → Envoy | How | Envoy → backend |
|----------------|-----|-----------------|
| HTTP/1.1 over TLS | `curl --http1.1` | HTTP/1.1 |
| HTTP/2 over TLS | ALPN picks `h2` | HTTP/1.1 (Envoy converts) |
| HTTP/1.1 cleartext (:80) | `curl --http1.1 http://…` | HTTP/1.1 |
| HTTP/2 cleartext (:80) | `curl --http2-prior-knowledge` (h2c) | HTTP/1.1 |
| HTTP/1.1 to `/h2c` | Service `appProtocol: kubernetes.io/h2c` | **HTTP/2** |
| HTTP/3 over QUIC | `curl --http3-only` to UDP 8443 | HTTP/1.1 |

HTTPS responses carry `alt-svc: h3=":8443"; ma=86400`. Envoy's access log records each request's protocol: `HTTP/1.1`, `HTTP/2` or `HTTP/3`.

## How it works

**Client side.** The HTTPS listener offers `h2` and `http/1.1` with ALPN; the client picks. The HTTP listener accepts HTTP/1.1, and HTTP/2 from clients that start with the HTTP/2 preface (h2c prior knowledge).

**HTTP/3** is a platform setting ([`platform/`](platform), a component enabled in [`00-quickstart/kustomization.yaml`](../00-quickstart/kustomization.yaml)):

```yaml
kind: ClientTrafficPolicy        # targets Gateway eg: every HTTPS listener
spec:
  http3:
    advertisedPort: 8443         # alt-svc: h3=":8443"
  tls:
    alpnProtocols: [h2, http/1.1]
```

Envoy Gateway then adds a QUIC (UDP) listener on the same port as each HTTPS listener and the `alt-svc` header. Browsers start on HTTP/2, see `alt-svc`, and move to HTTP/3.

**Why UDP 8443 and not 443** (found during testing): the AWS Load Balancer Controller in this cluster (v2.7.1) kept only the TCP listener when the Envoy Service had TCP and UDP on port 443. The NLB got no UDP 443 listener, and HTTP/3 timed out.
The component therefore patches the Envoy Service to publish the QUIC listener as UDP **8443**, and `advertisedPort: 8443` puts that port in `alt-svc`. With a controller that creates TCP_UDP listeners, drop both and use 443.

**Backend side.** Envoy speaks HTTP/1.1 to Services by default, whatever the client used. `appProtocol: kubernetes.io/h2c` on the Service port ([`app.yaml`](app.yaml), Service `echo-h2c`) switches that hop to cleartext HTTP/2.
Use `kubernetes.io/ws` for WebSocket and `https` with a BackendTLSPolicy for TLS (see [scenario 12](../12-mtls)).

## Files

| File | Purpose |
|------|---------|
| [`platform/kustomization.yaml`](platform/kustomization.yaml), [`platform/http3.yaml`](platform/http3.yaml) | Component: HTTP/3 ClientTrafficPolicy, Envoy Service patch (QUIC on UDP 8443) |
| [`app.yaml`](app.yaml) | Namespace `http-versions-demo`, nginx (reports the protocol), Services `echo` and `echo-h2c`, HTTPRoute on the `https` and `http` listeners |
| [`test.sh`](test.sh) | Each protocol from the client side, the backend's view, `alt-svc`, the HTTP/3 request, access-log entries |

## Prerequisites

- Platform with the HTTPS listener: `./scenarios/00-quickstart/certs.sh && kubectl apply -k scenarios/00-quickstart` (includes this component).
- For the HTTP/3 request: Docker on the machine running the test. The test builds `eg-labs/curl-http3:trixie` once. macOS curl isn't built with HTTP/3.

## Deploy

```bash
kubectl apply -k scenarios/00-quickstart
kubectl apply -f scenarios/15-http-versions/app.yaml
```

## Test

```bash
./scenarios/15-http-versions/test.sh
```

By hand:

```bash
GW=$(kubectl -n platform get gateway eg -o jsonpath='{.status.addresses[0].value}')
C="--cacert scenarios/00-quickstart/certs/ca.crt --connect-to proto.api-gateway.demo:443:$GW:443"
curl -s $C --http1.1 https://proto.api-gateway.demo/ -w ' (%{http_version})\n'
curl -s $C --http2   https://proto.api-gateway.demo/ -w ' (%{http_version})\n'
curl -s $C https://proto.api-gateway.demo/h2c
curl -s --http2-prior-knowledge -H 'Host: proto.api-gateway.demo' http://$GW/ -w ' (%{http_version})\n'
docker run --rm -v $PWD/scenarios/00-quickstart/certs/ca.crt:/ca.crt eg-labs/curl-http3:trixie -s --http3-only \
  --cacert /ca.crt --connect-to proto.api-gateway.demo:443:$GW:8443 https://proto.api-gateway.demo/ -w ' (%{http_version})\n'
```

## Results

Recorded on 2026-12-30 on TEG with `./scenarios/15-http-versions/test.sh` (full run of all scenarios, every check passed). `$GW` is the Gateway's load balancer address. For how to read the `$`, `|` and `#` lines, see [Reading the test output](../../README.md#reading-the-test-output).

```
1. HTTP/1.1 and HTTP/2 over TLS (TCP :443, ALPN)

    # Which protocols does the HTTPS listener offer? (client offers h2 and http/1.1)
    $ openssl s_client -connect $GW:443 -servername proto.api-gateway.demo -alpn h2,http/1.1 | grep ALPN
    | ALPN protocol: h2
  PASS server picks h2 (got ALPN protocol: h2)

    # Force HTTP/1.1
    $ curl --http1.1 -w "client=%{http_version}" https://proto.api-gateway.demo/v11-17151
    | {"pod":"echo-5884d56cd9-87cgw","proto":"HTTP/1.1","host":"proto.api-gateway.demo","x_forwarded_proto":"https"}
    | client=1.1
  PASS client -> Envoy: HTTP/1.1, Envoy -> backend: HTTP/1.1 (got 1.1 HTTP/1.1)

    # Let ALPN negotiate (curl prefers HTTP/2)
    $ curl --http2 -w "client=%{http_version}" https://proto.api-gateway.demo/v2-17151
    | {"pod":"echo-5884d56cd9-87cgw","proto":"HTTP/1.1","host":"proto.api-gateway.demo","x_forwarded_proto":"https"}
    | client=2
  PASS client -> Envoy: HTTP/2, Envoy -> backend: still HTTP/1.1 (got 2 HTTP/1.1)

2. Cleartext HTTP on :80

    # Plain HTTP/1.1 on port 80
    $ curl --http1.1 -H "Host: proto.api-gateway.demo" http://$GW/
  PASS HTTP/1.1 over cleartext (got 1.1)

    # Cleartext HTTP/2 (h2c) with prior knowledge: no TLS, no ALPN, the client just starts in HTTP/2
    $ curl --http2-prior-knowledge -H "Host: proto.api-gateway.demo" http://$GW/
    | {"pod":"echo-5884d56cd9-87cgw","proto":"HTTP/1.1","host":"proto.api-gateway.demo","x_forwarded_proto":"http"}
    | client=2
  PASS h2c accepted on the HTTP listener (got 2)

3. Envoy -> backend over HTTP/2 (h2c)

    # Route /h2c goes to Service echo-h2c (appProtocol: kubernetes.io/h2c)
    $ kubectl -n http-versions-demo get svc echo-h2c -o 'jsonpath={.spec.ports[0].name}{" appProtocol="}{.spec.ports[0].appProtocol}'
    | h2c appProtocol=kubernetes.io/h2c
    $ curl --http1.1 https://proto.api-gateway.demo/h2c
    | {"pod":"echo-5884d56cd9-87cgw","proto":"HTTP/2.0","host":"proto.api-gateway.demo","x_forwarded_proto":"https"}
  PASS client HTTP/1.1, backend receives HTTP/2 (got HTTP/2.0)

4. HTTP/3 (QUIC over UDP)

    # HTTPS responses advertise HTTP/3 with alt-svc
    $ curl -o /dev/null -D - https://proto.api-gateway.demo/
    | alt-svc: h3=":8443"; ma=86400
  PASS alt-svc advertises h3 on UDP 8443 (got h3=":8443"; ma=86400)

    # The NLB publishes Envoy's QUIC listener on UDP 8443 (see platform/kustomization.yaml)
    $ kubectl -n platform get svc eg -o 'jsonpath={range .spec.ports[*]}{.port}{"/"}{.protocol}{" "}{end}'
    | 80/TCP 443/TCP 8443/UDP 

    # HTTP/3 only (QUIC to UDP 8443), from a local container with an HTTP/3 curl
    $ docker run --rm -v scenarios/00-quickstart/certs/ca.crt:/ca.crt eg-labs/curl-http3:trixie --http3-only --cacert /ca.crt --connect-to proto.api-gateway.demo:443:$GW:8443 https://proto.api-gateway.demo/v3-17151
    | {"pod":"echo-5884d56cd9-87cgw","proto":"HTTP/1.1","host":"proto.api-gateway.demo","x_forwarded_proto":"https"}
    | client=3
  PASS client -> Envoy: HTTP/3, Envoy -> backend: HTTP/1.1 (got 3 HTTP/1.1)

5. Envoy's access log records the client protocol of each request

    # Access-log lines for this run's requests (paths /v11-17151, /v2-17151, /v3-17151)
    $ kubectl -n platform logs -l gateway.envoyproxy.io/owning-gateway-name=eg -c envoy --since=2m | grep -- -17151 | jq '{path, protocol}'
    | {"path":"/v11-17151","protocol":"HTTP/1.1"}
    | {"path":"/v2-17151","protocol":"HTTP/2"}
    | {"path":"/v3-17151","protocol":"HTTP/3"}
  PASS HTTP/1.1 request logged as HTTP/1.1 (got yes)
  PASS HTTP/2 request logged as HTTP/2 (got yes)
  PASS HTTP/3 request logged as HTTP/3 (got yes)

11 passed, 0 failed
```

## Notes

- **ALPN must be set explicitly** (found during testing, Envoy Gateway v1.10.1). When this ClientTrafficPolicy was first attached without `tls.alpnProtocols`, the HTTPS listeners offered only `http/1.1`. HTTP/2 disappeared for every application, including gRPC.
  `alpnProtocols: [h2, http/1.1]` fixes it. The test checks that the listener still picks `h2`.
- **HTTP/3 from inside the VPC timed out.** A pod that reached the NLB's public address through the NAT gateway got no QUIC answer, while TCP worked the same way and HTTP/3 from the internet worked.
  That's why the test runs its HTTP/3 request from the machine running the test, not from a pod.
- **Clients need a reason to switch.** Browsers use HTTP/3 only after they see `alt-svc` (or an HTTPS DNS record), and fall back to HTTP/2 if UDP is blocked.
- **Envoy logs the client protocol** (`protocol` in the access log, `http.protocol` on traces in scenario 16). This is the easiest way to see what clients actually use.

## Clean up

```bash
kubectl delete -f scenarios/15-http-versions/app.yaml
# HTTP/3: comment out the 15-http-versions component in scenarios/00-quickstart/kustomization.yaml, then
kubectl apply -k scenarios/00-quickstart
kubectl -n platform delete clienttrafficpolicy http3   # an apply doesn't remove resources that left the build
```
