# 12 – Mutual TLS: client → Gateway and Gateway → backend

`https://mtls.api-gateway.demo` requires mutual TLS on both hops:
- **Client → Gateway:** the client must present a certificate signed by the demo client CA. The backend learns who the client is from the `X-Forwarded-Client-Cert` header.
- **Gateway → backend:** Envoy connects to the backend over TLS, verifies the backend's certificate, and presents its own client certificate, which the backend requires.

Other `*.api-gateway.demo` applications on the same port keep working without client certificates.

## Tested with

| Component | Version |
|-----------|---------|
| TEG | Tetrate Enterprise Gateway for Envoy v1.10.1.3, enterprise edition (chart `teg-envoy-gateway-helm` v1.10.1, Envoy Gateway v1.10.1 inside) |
| Envoy proxy | v1.40.2 (TEG image `envoy:distroless-v1.10.1.1`) |
| Gateway API CRDs | v1.6.1, experimental channel (`BackendTLSPolicy` v1) |
| Backend | nginx 1.29 (alpine) with `ssl_verify_client on` |
| Kubernetes | Amazon EKS v1.37 |
| Tested on | 2026-12-30: **11/11 checks passed** |

## What it shows

| Request | Result |
|---------|--------|
| No client certificate | TLS handshake fails (alert "certificate required") |
| Certificate from an untrusted CA | TLS handshake fails (alert "unknown ca") |
| Certificate from the demo client CA | **200**. The backend sees `X-Forwarded-Client-Cert` with the client's subject and SPIFFE URI |
| Client sends its own `X-Forwarded-Client-Cert` | Replaced with the verified one |
| Gateway → backend | TLS 1.3; the backend verified Envoy's certificate `CN=envoy-gateway` |
| Pod calling the backend directly, no certificate | **400** "No required SSL certificate was sent" |
| `tls.api-gateway.demo` without a certificate | **200**, unaffected |
| Connection opened for `tls.api-gateway.demo`, request for `mtls.api-gateway.demo` | **404**: no way around the client-certificate check |

## How it works

```
 client ──mTLS──► listener "mtls" (mtls.api-gateway.demo:443) ──mTLS──► echo-mtls (nginx :8443)
   cert: client-a          verify with client-ca                Envoy cert: envoy-gateway
   (client-ca)             add XFCC header                      verify backend with backend-ca
```

Two separate trust domains, created by [`certs.sh`](certs.sh): `client-ca` for clients of the Gateway, and `backend-ca` for the backend's server certificate and Envoy's client certificate.

**Platform** ([`platform/`](platform), a kustomize component enabled in [`00-quickstart/kustomization.yaml`](../00-quickstart/kustomization.yaml)):

```yaml
# Gateway eg: an extra listener on the same port, for one host
- name: mtls
  protocol: HTTPS
  port: 443
  hostname: mtls.api-gateway.demo
  tls: {mode: Terminate, certificateRefs: [{name: api-gateway-demo-tls}]}
---
# ClientTrafficPolicy, only for that listener
targetRefs: [{kind: Gateway, name: eg, sectionName: mtls}]
tls:
  alpnProtocols: [h2, http/1.1]
  clientValidation:
    caCertificateRefs: [{kind: ConfigMap, name: mtls-client-ca}]
headers:
  xForwardedClientCert: {mode: SanitizeSet, certDetailsToAdd: [Subject, URI]}
---
# EnvoyProxy eg-proxy: the certificate Envoy presents to TLS backends
backendTLS:
  clientCertificateRef: {kind: Secret, name: envoy-backend-client}
```

- **Its own listener.** TLS settings such as client validation belong to a listener. A separate listener for `mtls.api-gateway.demo` on port 443 gets its own filter chain, selected by SNI, so the wildcard listener and its applications are untouched.
- **`SanitizeSet`** drops any `X-Forwarded-Client-Cert` the client sent and sets one built from the verified certificate.

**Application** ([`app.yaml`](app.yaml)): nginx on 8443 requires a client certificate from `backend-ca`. A **BackendTLSPolicy** tells Envoy to use TLS to that Service, trust `backend-ca`, and expect the name `echo-mtls.mtls-demo.svc.cluster.local` (sent as SNI and checked against the certificate).

```yaml
kind: BackendTLSPolicy
spec:
  targetRefs: [{kind: Service, name: echo-mtls, sectionName: https}]
  validation:
    caCertificateRefs: [{kind: ConfigMap, name: backend-ca}]
    hostname: echo-mtls.mtls-demo.svc.cluster.local
```

## Files

| File | Purpose |
|------|---------|
| [`certs.sh`](certs.sh) | CAs and certificates in `./certs` (git-ignored), plus the ConfigMaps and Secrets in `platform` and `mtls-demo` |
| [`platform/kustomization.yaml`](platform/kustomization.yaml) | Component: `mtls` listener, EnvoyProxy `backendTLS.clientCertificateRef` |
| [`platform/client-traffic-policy.yaml`](platform/client-traffic-policy.yaml) | Client-certificate validation and XFCC for the `mtls` listener |
| [`app.yaml`](app.yaml) | Namespace `mtls-demo`, nginx with mTLS, Service, BackendTLSPolicy, HTTPRoute on `sectionName: mtls` |
| [`test.sh`](test.sh) | Handshakes with no, untrusted and trusted certificates; XFCC; backend side; other hosts unaffected |

## Prerequisites

Platform with the HTTPS listener (`./scenarios/00-quickstart/certs.sh`).

## Deploy

```bash
./scenarios/12-mtls/certs.sh                       # certificates and their Secrets/ConfigMaps
kubectl apply -k scenarios/00-quickstart           # platform build with the 12-mtls component
kubectl apply -f scenarios/12-mtls/app.yaml
```

## Test

```bash
./scenarios/12-mtls/test.sh
```

By hand:

```bash
GW=$(kubectl -n platform get gateway eg -o jsonpath='{.status.addresses[0].value}')
C=scenarios/12-mtls/certs
curl --cacert scenarios/00-quickstart/certs/ca.crt --connect-to mtls.api-gateway.demo:443:$GW:443 \
  --cert $C/client-a.crt --key $C/client-a.key https://mtls.api-gateway.demo/
```

## Results

Recorded on 2026-12-30 on TEG with `./scenarios/12-mtls/test.sh` (full run of all scenarios, every check passed). `$GW` is the Gateway's load balancer address. For how to read the `$`, `|` and `#` lines, see [Reading the test output](../../README.md#reading-the-test-output).

```
0. Platform: mtls listener with client-certificate validation

    # The ClientTrafficPolicy that requires client certificates on the mtls listener
    $ kubectl -n platform get clienttrafficpolicy mtls-clients -o 'jsonpath={.spec.targetRefs[0].sectionName}{" <- client CA: "}{.spec.tls.clientValidation.caCertificateRefs[0].name}{"  Accepted="}{.status.ancestors[0].conditions[0].status}'
    | mtls <- client CA: mtls-client-ca  Accepted=True

    # The certificate Envoy presents to backends, and the BackendTLSPolicy for this backend
    $ kubectl -n platform get envoyproxy eg-proxy -o 'jsonpath={"Envoy client cert: "}{.spec.backendTLS.clientCertificateRef.name}'
    | Envoy client cert: envoy-backend-client
    $ kubectl -n mtls-demo get backendtlspolicy echo-mtls -o 'jsonpath={"backend CA: "}{.spec.validation.caCertificateRefs[0].name}{", hostname: "}{.spec.validation.hostname}{"  Accepted="}{.status.ancestors[0].conditions[0].status}'
    | backend CA: backend-ca, hostname: echo-mtls.mtls-demo.svc.cluster.local  Accepted=True

1. Client -> Gateway: a client certificate is required

    # No client certificate: the TLS handshake must fail
    $ curl https://mtls.api-gateway.demo/
    | curl: (56) LibreSSL SSL_read: LibreSSL/3.3.6: error:1404C45C:SSL routines:ST_OK:reason(1116), errno 0
  PASS rejected during the TLS handshake (got fails)

    # Certificate from an untrusted CA
    $ curl --cert certs/rogue-client.crt --key certs/rogue-client.key https://mtls.api-gateway.demo/
    | curl: (56) LibreSSL SSL_read: LibreSSL/3.3.6: error:1404C418:SSL routines:ST_OK:tlsv1 alert unknown ca, errno 0
  PASS rejected: unknown CA (got yes)

    # Certificate signed by the demo client CA
    $ curl --cert certs/client-a.crt --key certs/client-a.key https://mtls.api-gateway.demo/
    | backend: echo-mtls-57bbf7b57f-vlfng
    | tls: TLSv1.3
    | peer_cert_subject: CN=envoy-gateway,O=API Gateway Demo
    | peer_cert_verify: SUCCESS
    | x-forwarded-client-cert: Hash=c465ba557d945bae2ce63eed36bf84ffba81d3e4d9534165120ec1b494d77aed;Subject="CN=client-a,O=API Gateway Demo";URI=spiffe://api-gateway.demo/client-a
  PASS accepted (got echo-mtls)

2. The backend learns who the client is (X-Forwarded-Client-Cert)
  PASS XFCC carries the client subject (got yes)
  PASS XFCC carries the client's SPIFFE URI (got yes)

    # A client trying to inject its own XFCC header
    $ curl --cert certs/client-a.crt --key certs/client-a.key -H 'X-Forwarded-Client-Cert: Subject="CN=admin"' https://mtls.api-gateway.demo/
    | Hash=c465ba557d945bae2ce63eed36bf84ffba81d3e4d9534165120ec1b494d77aed;Subject="CN=client-a,O=API Gateway Demo";URI=spiffe://api-gateway.demo/client-a
  PASS spoofed XFCC replaced by the real one (got no)

3. Gateway -> backend: TLS, and Envoy presents its own certificate
  PASS backend connection uses TLS (got TLSv1.3)
  PASS backend verified Envoy's client certificate (got CN=envoy-gateway,O=API Gateway Demo SUCCESS)

    # Call the backend directly from a pod without a client certificate: nginx must refuse
    $ kubectl run mtls-probe -n mtls-demo --rm -i --restart=Never --image=curlimages/curl:8.11.1 -- -sk https://echo-mtls.mtls-demo:8443/
    | <title>400 No required SSL certificate was sent</title>
  PASS backend rejects callers without a certificate (got yes)

4. Other applications on :443 are unaffected

    # tls.api-gateway.demo (wildcard listener) still works without a client certificate
    $ curl -o /dev/null -w "%{http_code}" https://tls.api-gateway.demo/
  PASS other host, no client cert -> 200 (got 200)

    # Connection opened for tls.api-gateway.demo (no client cert), request for mtls.api-gateway.demo: no bypass
    $ curl --connect-to tls.api-gateway.demo:443:$GW:443 -H "Host: mtls.api-gateway.demo" https://tls.api-gateway.demo/
  PASS mtls host not served on the wildcard listener -> 404 (got 404)

11 passed, 0 failed
```

## Notes

- **ALPN must be set explicitly** (found during testing, Envoy Gateway v1.10.1). With a ClientTrafficPolicy attached, the listener offered only `http/1.1`, and HTTP/2 clients silently fell back to HTTP/1.1.
  The documented default is `[h2, http/1.1]`. Setting `tls.alpnProtocols: [h2, http/1.1]` restores HTTP/2. Scenario 15's policy needs the same.
- **`OverlappingTLSConfig`.** The Gateway flags both HTTPS listeners, because `mtls.api-gateway.demo` also matches `*.api-gateway.demo`. HTTP/2 clients may reuse a connection for every host the certificate covers.
  The test confirms that a request for the mTLS host on a wildcard-listener connection gets 404, not the backend. Separate certificates per listener remove the overlap.
- **Envoy's client certificate is global.** `EnvoyProxy.spec.backendTLS.clientCertificateRef` applies to every backend that Envoy reaches over TLS (every BackendTLSPolicy).
- **Certificate-based authorization.** Envoy Gateway's SecurityPolicy can also authorize on client-certificate fields; XFCC is the simplest way for the backend to decide.
- **Optional client certificates.** `clientValidation.optional: true` accepts clients without a certificate and validates those that present one.

## Clean up

```bash
kubectl delete -f scenarios/12-mtls/app.yaml
# platform side: comment out the 12-mtls component in scenarios/00-quickstart/kustomization.yaml, then
kubectl apply -k scenarios/00-quickstart
```
