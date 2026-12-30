# 02 – Path, header, session and client-IP based routing

One HTTPRoute on `tls.api-gateway.demo` (HTTPS) sends requests to two backend versions, using four kinds of match.

## Tested with

| Component | Version |
|-----------|---------|
| TEG | Tetrate Enterprise Gateway for Envoy v1.10.1.3, enterprise edition (chart `teg-envoy-gateway-helm` v1.10.1, Envoy Gateway v1.10.1 inside) |
| Envoy proxy | v1.40.2 (TEG image `envoy:distroless-v1.10.1.1`) |
| Gateway API CRDs | v1.6.1, experimental channel (bundled with the chart) |
| Kubernetes | Amazon EKS v1.37, 2 nodes (us-west-2a, us-west-2b) |
| AWS Load Balancer Controller | v2.7.1 (internet-facing NLB, client IP preserved) |
| Tested on | 2026-12-30: **12/12 checks passed** |

## What it shows

| Path | Routing rule | Result |
|------|--------------|--------|
| `/v1/*`, `/v2/*` | **Path**: `PathPrefix` | v1 or v2 |
| `/header` | **Header**: `x-version: v2` (exact match) | v2 if the header is present, otherwise v1 |
| `/session` | **Session**: `sessionPersistence` (cookie `routing-session`) | Same v1 pod for every request that carries the cookie |
| `/client-ip` | **Client IP**: regex on `x-envoy-external-address` | Your IP → v2, any other IP → v1 |

Backends: `echo-v1` (3 replicas, so stickiness is visible) and `echo-v2` (1 replica), both in namespace `routing-demo`.

## How it works

**Path and header.** These are standard Gateway API matches.
For `/header`, the rule with the header match is more specific than the plain path rule, so it wins when the header is present.

**Session (sticky sessions).** `sessionPersistence` on the rule:
- The first response sets `Set-Cookie: routing-session=...`.
- Envoy maps that cookie to the pod that served the first request.
- Requests without the cookie are load balanced normally.

`absoluteTimeout: 300s` caps how long a session sticks.

**Client IP.** Gateway API has no source-IP match, so the rule matches a header that Envoy sets itself:
- **The NLB preserves the client IP.** [`scenarios/00-quickstart/platform.yaml`](../00-quickstart/platform.yaml) sets the target-group attribute `preserve_client_ip.enabled=true`, so Envoy sees the real client address.
- **Envoy writes `X-Envoy-External-Address`.** Its value is that real address, and it **overwrites** any value the client sends, so it can't be spoofed. The test checks this.
- **`X-Forwarded-For` is not safe to match.** It is client-controlled: Envoy appends to it, and the client can prepend anything.

[`deploy.sh`](deploy.sh) puts your current public IP into the regex. Use `CLIENT_IP=...` or `CLIENT_IP_REGEX=...` to set another address or range.

## Files

| File | Purpose |
|------|---------|
| [`app.yaml`](app.yaml) | Namespace, `echo-v1` and `echo-v2`, HTTPRoute `routing` (contains the `CLIENT_IP_REGEX` placeholder) |
| [`deploy.sh`](deploy.sh) | Fills in the client-IP regex and applies |
| [`test.sh`](test.sh) | Automated checks, including a second client (an in-cluster pod that egresses through the NAT gateway, so it has a different IP) |

## Prerequisites

Platform with the HTTPS listener: `./scenarios/00-quickstart/certs.sh && kubectl apply -k scenarios/00-quickstart`.

## Deploy

```bash
./scenarios/02-advanced-routing/deploy.sh                          # client-IP rule = your current public IP
CLIENT_IP=203.0.113.7 ./scenarios/02-advanced-routing/deploy.sh    # or a specific IP
CLIENT_IP_REGEX='203\.0\.113\..*' ./scenarios/02-advanced-routing/deploy.sh   # or a range
```

## Test

```bash
./scenarios/02-advanced-routing/test.sh
```

By hand:

```bash
GW=$(kubectl -n platform get gateway eg -o jsonpath='{.status.addresses[0].value}')
c() { curl -s --cacert scenarios/00-quickstart/certs/ca.crt --connect-to tls.api-gateway.demo:443:$GW:443 "$@"; }

c https://tls.api-gateway.demo/v2/users | jq -r .pod                        # echo-v2-...
c -H 'x-version: v2' https://tls.api-gateway.demo/header | jq -r .pod       # echo-v2-...
c -c /tmp/jar -b /tmp/jar https://tls.api-gateway.demo/session | jq -r .pod # repeat: same pod
c https://tls.api-gateway.demo/client-ip | jq -r .pod                       # echo-v2-... from your IP
```

## Results

Recorded on 2026-12-30 on TEG with `./scenarios/02-advanced-routing/test.sh` (full run of all scenarios, every check passed). `$GW` is the Gateway's load balancer address. For how to read the `$`, `|` and `#` lines, see [Reading the test output](../../README.md#reading-the-test-output).

Public IP addresses are replaced with documentation addresses: 203.0.113.10 is the test machine, 198.51.100.20 is the cluster's NAT gateway.

```
1. Path based routing

    # Path /v1/... should go to echo-v1
    $ curl https://tls.api-gateway.demo/v1/users
    | {"pod":"echo-v1-76656ff67c-pjxz2","path":"/v1/users"}
  PASS /v1/users -> v1 (got echo-v1)

    # Path /v2/... should go to echo-v2
    $ curl https://tls.api-gateway.demo/v2/users
    | {"pod":"echo-v2-dc58979d-f9sqs","path":"/v2/users"}
  PASS /v2/users -> v2 (got echo-v2)

2. Header based routing

    # No x-version header: the default rule sends it to v1
    $ curl https://tls.api-gateway.demo/header
    | {"pod":"echo-v1-76656ff67c-jr72t","path":"/header"}
  PASS /header (no header) -> v1 (got echo-v1)

    # x-version: v2 matches the header rule
    $ curl -H "x-version: v2" https://tls.api-gateway.demo/header
    | {"pod":"echo-v2-dc58979d-f9sqs","path":"/header"}
  PASS /header x-version: v2 -> v2 (got echo-v2)

    # Unknown header value falls back to v1
    $ curl -H "x-version: v3" https://tls.api-gateway.demo/header
    | {"pod":"echo-v1-76656ff67c-pjxz2","path":"/header"}
  PASS /header x-version: v3 -> v1 (got echo-v1)

3. Session based routing (sticky sessions)

    # 15 requests without a cookie: which pods answer?
    $ for i in 1..15: curl https://tls.api-gateway.demo/session | jq .pod
    |    5 echo-v1-76656ff67c-jr72t
    |    6 echo-v1-76656ff67c-pjxz2
    |    4 echo-v1-76656ff67c-vj6ss
  PASS without a cookie, requests spread over several v1 pods (got yes)

    # Look for the session cookie the Gateway sets
    $ curl -D - -o /dev/null https://tls.api-gateway.demo/session
    | HTTP/2 200 
    | set-cookie: routing-session="ChAxNzIuMjAuNi44NDozMDAw"; Path=/; HttpOnly
  PASS first response sets the session cookie (got routing-session)

    # Same 15 requests, now sending the cookie back
    $ for i in 1..15: curl -H 'Cookie: routing-session="ChAxNzIuMjAuNi44NDozMDA...' https://tls.api-gateway.demo/session | jq .pod
    |   15 echo-v1-76656ff67c-jr72t
  PASS with the cookie, 15 requests hit one pod (got 1)

4. Client IP based routing

    # Show which client IP the route sends to v2
    $ kubectl -n routing-demo get httproute routing -o json | jq -c '.. | .headers? // empty'
    | [{"name":"x-envoy-external-address","type":"RegularExpression","value":"182\\.77\\.65\\.83"}]

    # Request from this machine's public IP
    $ curl https://tls.api-gateway.demo/client-ip
    | {"pod":"echo-v2-dc58979d-f9sqs","path":"/client-ip","X-Envoy-External-Address":"<client-ip>","X-Forwarded-For":"<client-ip>"}
  PASS from this machine's IP -> v2 (got echo-v2)

    # Try to fake the client IP with the X-Envoy-External-Address header
    $ curl -H "X-Envoy-External-Address: 9.9.9.9" https://tls.api-gateway.demo/client-ip
    | {"pod":"echo-v2-dc58979d-f9sqs","path":"/client-ip","X-Envoy-External-Address":"<client-ip>","X-Forwarded-For":"<client-ip>"}
  PASS spoofed X-Envoy-External-Address is ignored -> v2 (got echo-v2)

    # Try to fake the client IP with X-Forwarded-For
    $ curl -H "X-Forwarded-For: 9.9.9.9" https://tls.api-gateway.demo/client-ip
    | {"pod":"echo-v2-dc58979d-f9sqs","path":"/client-ip","X-Envoy-External-Address":"<client-ip>","X-Forwarded-For":"9.9.9.9,<client-ip>"}
  PASS spoofed X-Forwarded-For is ignored -> v2 (got echo-v2)

    # Same request from a pod in the cluster, which has a different public IP
    $ kubectl run routing-test-client -n routing-demo --rm -i --restart=Never --image=curlimages/curl:8.11.1 -- -sk --connect-to tls.api-gateway.demo:443:$GW:443 https://tls.api-gateway.demo/client-ip
    | "X-Envoy-External-Address":"32.191.249.61"
    | "pod":"echo-v1-76656ff67c-jr72t"
  PASS from another IP (in-cluster pod via NAT) -> v1 (got echo-v1)

12 passed, 0 failed
```

## Notes

- **Client-IP routing depends on the platform.** Without `preserve_client_ip` on the NLB, Envoy sees the NLB's private IPs and the rule never matches.
  With ingress paths that have extra proxy hops (for example CloudFront in front of the NLB), configure `ClientTrafficPolicy.clientIPDetection` (`xForwardedFor.numTrustedHops`) on the Gateway.
- **To allow or deny by IP rather than route by it**, use `SecurityPolicy.authorization` with `principal.clientCIDRs`. It takes real CIDRs.
- **Session persistence keeps a session on one pod, not one version.** Combine it with header or path rules when a session must also pin a version.
  Each rule on the same host needs its own `sessionName`.
- These routes share `tls.api-gateway.demo` with [scenario 01](../01-tls-termination). Longer path prefixes take precedence over 01's `/`.

## Clean up

```bash
kubectl delete namespace routing-demo
```
