# 01 – TLS termination at the Gateway

Clients connect over HTTPS to `tls.api-gateway.demo`. TLS ends at the shared Gateway, and the backend receives plain HTTP.
Plain HTTP requests for the host are redirected to HTTPS.

## Tested with

| Component | Version |
|-----------|---------|
| TEG | Tetrate Enterprise Gateway for Envoy v1.10.1.3, enterprise edition (chart `teg-envoy-gateway-helm` v1.10.1, Envoy Gateway v1.10.1 inside) |
| Envoy proxy | v1.40.2 (TEG image `envoy:distroless-v1.10.1.1`) |
| Gateway API CRDs | v1.6.1, experimental channel (bundled with the chart) |
| Kubernetes | Amazon EKS v1.37, 2 nodes (us-west-2a, us-west-2b) |
| AWS Load Balancer Controller | v2.7.1 (internet-facing NLB) |
| Tested on | 2026-12-30: **10/10 checks passed** |

## What it shows

| Behavior | How |
|----------|-----|
| HTTPS with a wildcard certificate | Gateway listener `https` (port 443, host `*.api-gateway.demo`), Secret `platform/api-gateway-demo-tls` |
| TLS ends at the Gateway | Backend sees `X-Forwarded-Proto: https` over a plain HTTP connection |
| Modern protocols | TLS 1.3 by default, TLS 1.2 still accepted, HTTP/2 negotiated with ALPN |
| HTTP → HTTPS redirect | HTTPRoute on the `http` listener with a `RequestRedirect` filter (301) |
| No certificate for unknown hosts | SNI outside `*.api-gateway.demo` gets no TLS handshake |

## How it works

```
client ──HTTPS (SNI tls.api-gateway.demo)──► NLB :443 ──► Envoy (platform/eg, listener "https")
                                                          │ TLS terminated with *.api-gateway.demo cert
                                                          └─HTTP──► Service tls-demo/echo:3000
client ──HTTP :80──► Envoy (listener "http") ──► 301 Location: https://tls.api-gateway.demo/...
```

**Platform team** (in [`../00-quickstart/platform.yaml`](../00-quickstart/platform.yaml)): the `https` listener and its certificate.
[`../00-quickstart/certs.sh`](../00-quickstart/certs.sh) creates a demo CA and a `*.api-gateway.demo` certificate, and stores them as the Secret.
Every `*.api-gateway.demo` scenario reuses this listener.

**Application team** ([`app.yaml`](app.yaml)): two HTTPRoutes that pick a listener with `sectionName`:
- `tls-echo` attaches to `sectionName: https` and forwards to the backend.
- `tls-echo-redirect` attaches to `sectionName: http` and only redirects.

## Files

| File | Purpose |
|------|---------|
| [`app.yaml`](app.yaml) | Namespace `tls-demo`, echo backend, HTTPS route and HTTP redirect route |
| [`test.sh`](test.sh) | Automated checks |

## Prerequisites

1. TEG installed ([`teg-installation`](../../teg-installation/README.md)).
2. Platform applied, with the certificate created:
   ```bash
   ./scenarios/00-quickstart/certs.sh
   kubectl apply -k scenarios/00-quickstart
   ```

## Deploy

```bash
kubectl apply -f scenarios/01-tls-termination/app.yaml
kubectl -n tls-demo rollout status deploy/echo
```

## Test

```bash
./scenarios/01-tls-termination/test.sh
```

To test by hand: there is no DNS for `api-gateway.demo`, so send requests to the load balancer with `--connect-to`.
This keeps the right SNI and Host header.

```bash
GW=$(kubectl -n platform get gateway eg -o jsonpath='{.status.addresses[0].value}')

# HTTPS, verified against the demo CA
curl -v --cacert scenarios/00-quickstart/certs/ca.crt --connect-to tls.api-gateway.demo:443:$GW:443 https://tls.api-gateway.demo/

# Served certificate and negotiated protocol
openssl s_client -connect $GW:443 -servername tls.api-gateway.demo -CAfile scenarios/00-quickstart/certs/ca.crt -brief </dev/null

# HTTP is redirected
curl -i -H 'Host: tls.api-gateway.demo' http://$GW/path
```

## Results

Recorded on 2026-12-30 on TEG with `./scenarios/01-tls-termination/test.sh` (full run of all scenarios, every check passed). `$GW` is the Gateway's load balancer address. For how to read the `$`, `|` and `#` lines, see [Reading the test output](../../README.md#reading-the-test-output).

```
1. HTTPS request is served with the wildcard certificate (verified against the demo CA)

    # Plain HTTPS request; expect 200 from the backend
    $ curl -o /dev/null -w "%{http_code}" https://tls.api-gateway.demo/
  PASS HTTPS status (got 200)

    # Fetch the certificate the Gateway presents for this hostname
    $ openssl s_client -connect $GW:443 -servername tls.api-gateway.demo -CAfile scenarios/00-quickstart/certs/ca.crt | openssl x509 -noout -subject -issuer -dates
    | subject=O=API Gateway Demo, CN=*.api-gateway.demo
    | issuer=O=API Gateway Demo, CN=API Gateway Demo CA
    | notBefore=Dec 30 06:07:32 2026 GMT
    | notAfter=Apr  3 06:07:32 2029 GMT
  PASS certificate CN (got *.api-gateway.demo)
    | Verify return code: 0 (ok)
  PASS certificate chain verifies (got 0 (ok))

2. TLS ends at the Gateway: the backend gets plain HTTP plus X-Forwarded-Proto

    # Ask the echo backend what request it received
    $ curl https://tls.api-gateway.demo/
    | {"namespace":"tls-demo","pod":"echo-69cbc54b6b-7khvk","path":"/","X-Forwarded-Proto":"https"}
  PASS X-Forwarded-Proto seen by backend (got https)
  PASS backend namespace (got tls-demo)

3. Protocol negotiation

    # Show the TLS version and cipher that were negotiated
    $ openssl s_client -connect $GW:443 -servername tls.api-gateway.demo -brief
    | Protocol version: TLSv1.3
    | Ciphersuite: TLS_AES_256_GCM_SHA384
    | Verification: OK
  PASS TLS 1.3 negotiated (got TLSv1.3)

    # Which HTTP version did ALPN pick?
    $ curl -o /dev/null -w "%{http_version}" https://tls.api-gateway.demo/
  PASS HTTP/2 via ALPN (got 2)

    # Force TLS 1.2 to confirm older clients still connect
    $ curl --tlsv1.2 --tls-max 1.2 -o /dev/null -w "%{http_code}" https://tls.api-gateway.demo/
  PASS TLS 1.2 still accepted (got 200)

4. Plain HTTP is redirected to HTTPS

    # Plain HTTP on port 80; expect a 301 redirect to https
    $ curl -sI -H "Host: tls.api-gateway.demo" "http://$GW/path?q=1"
    | HTTP/1.1 301 Moved Permanently
    | location: https://tls.api-gateway.demo/path?q=1
  PASS HTTP redirect (got 301 https://tls.api-gateway.demo/path?q=1)

5. A hostname outside *.api-gateway.demo gets no TLS handshake

    # Hostname not covered by the listener; expect no TLS handshake
    $ curl --connect-to other.example.org:443:$GW:443 https://other.example.org/
    | curl: (35) Recv failure: Connection reset by peer
  PASS handshake for other.example.org fails (got fails)

10 passed, 0 failed
```

## Notes

- **Wildcard listener, one Secret.** New `*.api-gateway.demo` apps need no platform change.
  A host outside the wildcard gets no TLS handshake, because no filter chain matches its SNI.
- **Routes pick the listener** with `sectionName`. Without it, a route attaches to both listeners, and the redirect route would loop on HTTPS.
- **`tls.api-gateway.demo` is shared with [scenario 02](../02-advanced-routing).** This scenario's route matches `/`.
  Scenario 02's routes use longer path prefixes, so they take precedence for their paths.
- The certificate is self-signed for the demo. In production, use cert-manager or another real CA. The listener configuration stays the same.

## Clean up

```bash
kubectl delete -f scenarios/01-tls-termination/app.yaml
```
