# TEG labs

Installation, a shared platform Gateway, and 25 tested API gateway scenarios for [Tetrate Enterprise Gateway for Envoy (TEG)](https://docs.tetrate.io/envoy-gateway/).
Scenarios 01–16 port the [Envoy Gateway labs](https://github.com/imnizam/envoy-gateway) to TEG. Scenarios 04 and 05 are rebuilt on TEG's built-in WAF and rate limiter, and 17–25 cover what TEG adds on top of Envoy Gateway.
Each scenario has its own folder, with manifests, a `test.sh` that checks the behavior automatically, and a README that includes the recorded results.

## Tested with

| Component | Version |
|-----------|---------|
| TEG | v1.10.1.3, enterprise edition (Helm chart `teg-envoy-gateway-helm` v1.10.1, vendored in [`teg-installation/charts`](teg-installation/charts/teg-envoy-gateway-helm)), installed with Argo CD |
| Envoy Gateway inside TEG | v1.10.1 |
| Envoy proxy | v1.40.2, TEG image `envoy:distroless-v1.10.1.1` (Coraza WAF and the `composer` dynamic module built in) |
| Kubernetes | Amazon EKS v1.37, 2 × m6a.xlarge in us-west-2a and us-west-2b |
| AWS Load Balancer Controller | v2.7.1 |
| Tested on | 2026-12-30: **275/275 checks passed** across all scenarios |

## Layout

```
teg-labs/
├── teg-installation/      Install TEG (Argo CD or Helm), upgrade the vendored chart
└── scenarios/
    ├── 00-quickstart/     Shared Gateway platform/eg on GatewayClass teg, NLB settings, wildcard certificate,
    │                      platform build with every scenario's platform component; base for every scenario
    ├── common/lib.sh      Helpers used by every test.sh
    ├── 01-… to 25-…       One scenario each (below); platform pieces in each one's platform/ folder
    ├── run-all-tests.sh   Runs every scenario's test.sh
    └── cleanup.sh         Removes every scenario and the shared platform (UNINSTALL_TEG=1: TEG too)
```

Commands in all READMEs are written to run from the repo root (`teg-labs/`). The scripts work from any directory.

## Scenarios

**Ported from Envoy Gateway** (Gateway API and Envoy Gateway policies; they run unchanged on TEG, which is Envoy Gateway inside):

| # | Scenario | Host | Key resources | Checks |
|---|----------|------|---------------|--------|
| 01 | [TLS termination](scenarios/01-tls-termination/README.md) | `tls.api-gateway.demo` | HTTPS listener, wildcard cert, HTTP→HTTPS redirect | 10 ✅ |
| 02 | [Path, header, session and client-IP routing](scenarios/02-advanced-routing/README.md) | `tls.api-gateway.demo` | HTTPRoute matches, `sessionPersistence`, `x-envoy-external-address` | 12 ✅ |
| 03 | [JWT auth with Keycloak](scenarios/03-jwt-auth/README.md) | `token-auth.api-gateway.demo` | SecurityPolicy `jwt` + `authorization`, `claimToHeaders` | 19 ✅ |
| 06 | [Request and response header manipulation](scenarios/06-header-manipulation/README.md) | `headers.api-gateway.demo` | `RequestHeaderModifier`, `ResponseHeaderModifier` | 12 ✅ |
| 07 | [Circuit breaker and outlier detection](scenarios/07-circuit-breaker-outlier-detection/README.md) | `resilience.api-gateway.demo` | BackendTrafficPolicy `circuitBreaker`, `healthCheck.passive` | 9 ✅ |
| 08 | [Locality-aware routing and zone failover](scenarios/08-locality-aware-routing/README.md) | `locality.api-gateway.demo` | BackendTrafficPolicy `loadBalancer.zoneAware.preferLocal` | 6 ✅ |
| 09 | [Priority-based failover](scenarios/09-priority-failover/README.md) | `failover.api-gateway.demo` | HTTPRouteFilter `backendPriority`, health checks, retries | 7 ✅ |
| 10 | [Load balancing: round robin vs least request](scenarios/10-load-balancing/README.md) | `lb.api-gateway.demo` | BackendTrafficPolicy `loadBalancer.type` | 5 ✅ |
| 11 | [Login with OIDC (Keycloak)](scenarios/11-oidc-login/README.md) | `oidc.api-gateway.demo` | SecurityPolicy `oidc` + `jwt` + `authorization`, PKCE, logout | 13 ✅ |
| 12 | [Mutual TLS: client → Gateway and Gateway → backend](scenarios/12-mtls/README.md) | `mtls.api-gateway.demo` | Dedicated listener, `clientValidation`, XFCC, BackendTLSPolicy | 11 ✅ |
| 13 | [gRPC and WebSocket](scenarios/13-grpc-websocket/README.md) | `grpc.` / `ws.api-gateway.demo` | GRPCRoute, WebSocket upgrade | 10 ✅ |
| 14 | [TCP and UDP](scenarios/14-tcp-udp/README.md) | Gateway `eg-l4` :9000/tcp, :9001/udp | Second Gateway with its own NLB, TCPRoute, UDPRoute | 6 ✅ |
| 15 | [HTTP/1.1, HTTP/2 and HTTP/3](scenarios/15-http-versions/README.md) | `proto.api-gateway.demo` | ALPN, h2c, ClientTrafficPolicy `http3` | 11 ✅ |
| 16 | [Observability: metrics, logs, traces, Grafana](scenarios/16-observability/README.md) | `obs.api-gateway.demo` | EnvoyProxy `telemetry` (as in TEG's telemetry guide), OpenTelemetry Collector, Prometheus, Tempo, Loki | 13 ✅ |

**TEG features:**

| # | Scenario | Host | TEG feature | Checks |
|---|----------|------|-------------|--------|
| 04 | [Web Application Firewall](scenarios/04-waf/README.md) | `waf.` (Gateway `eg-waf`), `waf-route.api-gateway.demo` | `ExtendedSecurityPolicy` (Gateway-level Coraza + OWASP CRS), composer `coraza-waf` per route | 17 ✅ |
| 05 | [Global rate limiting](scenarios/05-global-ratelimit/README.md) | `ratelimit.api-gateway.demo` | Built-in `envoy-ratelimit` + `teg-redis`: per user, per plan, shared across replicas | 12 ✅ |
| 17 | [OpenAPI request validation](scenarios/17-openapi-validation/README.md) | `openapi.api-gateway.demo` | composer `openapi-validator`, spec delivered by TEG auto-mount | 16 ✅ |
| 18 | [Authorization with OPA (Rego)](scenarios/18-opa-authz/README.md) | `opa.api-gateway.demo` | composer `opa`, in-process, body-aware, custom deny responses | 10 ✅ |
| 19 | [Authorization with Cedar](scenarios/19-cedar-authz/README.md) | `cedar.api-gateway.demo` | composer `cedar-auth`, entities file by auto-mount | 11 ✅ |
| 20 | [Fault injection](scenarios/20-fault-injection/README.md) | `chaos.api-gateway.demo` | BackendTrafficPolicy `faultInjection` (TEG traffic-management guide) | 11 ✅ |
| 21 | [Relationship-based authorization with OpenFGA](scenarios/21-openfga-authz/README.md) | `openfga.api-gateway.demo` | composer `openfga`, private Envoy cluster by `EnvoyPatchPolicy`, live tuple changes | 13 ✅ |
| 22 | [Static files served by Envoy](scenarios/22-file-server/README.md) | `files.api-gateway.demo` | composer `file-server`, files by auto-mount | 13 ✅ |
| 23 | [OAuth 2.0 Token Exchange](scenarios/23-token-exchange/README.md) | `exchange.api-gateway.demo` | composer `token-exchange` (RFC 8693) with Keycloak | 9 ✅ |
| 24 | [Decrypt and verify JWE tokens](scenarios/24-jwe-decrypt/README.md) | `jwe.api-gateway.demo` | composer `jwe-decrypt` + `opa` chained, key Secret by auto-mount | 12 ✅ |
| 25 | [AI gateway](scenarios/25-ai-gateway/README.md) | `ai.api-gateway.demo` | composer `llm-proxy`: model routing, token metrics, token-based rate limits | 7 ✅ |

### What TEG adds, and how the labs use it

| TEG capability | Where |
|----------------|-------|
| Enterprise Envoy image with **Coraza WAF** and the **`composer`** dynamic module (Built On Envoy extensions), loaded fleet-wide: no image volumes or allow-lists to manage | 04, 17–19, 21–25 |
| **`ExtendedSecurityPolicy`** (`teg.tetrate.io/v1alpha1`): the WAF for a whole Gateway, turned into an EnvoyPatchPolicy by `teg-envoy-gateway` | 04 |
| **Global rate limiting out of the box**: `envoy-ratelimit` and a TLS Redis (`teg-redis`) installed by the chart | 05, 25 |
| **Auto-mount**: labelled ConfigMaps and Secrets mounted into the Envoy pods of the targeted Gateways | 17, 19, 22, 24 |
| **EnvoyPatchPolicy enabled** in TEG's config, for private upstream clusters that composer filters call | 21, 23 |
| GatewayClass `teg` with EnvoyProxy `teg-envoy-proxy`, registry pull secrets, editions (community, enterprise, FIPS) | [`teg-installation`](teg-installation/README.md), [00](scenarios/00-quickstart/README.md) |

### Only in TEG: not available in open-source Envoy Gateway

These need TEG itself. Open-source Envoy Gateway has no equivalent API, controller or build.

| Only in TEG | What open-source Envoy Gateway has instead | Where |
|-------------|--------------------------------------------|-------|
| **`ExtendedSecurityPolicy`** (`teg.tetrate.io/v1alpha1`) and the **`teg-envoy-gateway` controller**: one policy turns on the WAF for a whole Gateway, with an `Accepted` status. The controller generates and maintains the Envoy patch | No Gateway-wide WAF policy kind. You attach a WAF filter to each route yourself, or write and maintain the `EnvoyPatchPolicy` by hand | 04 |
| **TEG's default WAF policy** (`/etc/teg/waf/teg-default.conf`, shipped in the image): blocking mode, body-inspection limits sized for Envoy Gateway's buffers, response inspection off. Per TEG's docs, invalid directives are reported in the policy status and the last valid WAF config keeps running | You write and tune the whole Coraza configuration yourself | 04 |
| **Auto-mount** (`teg.tetrate.io/auto-mount` label, `scope` / `targets` / `items` annotations): a ConfigMap or Secret is mounted into the Envoy pods of the Gateways it names, and a change rolls those pods | Add volumes and volume mounts to each `EnvoyProxy` by hand, for every file | 17, 19, 22, 24 |
| **Tetrate-built Envoy images with the WAF and the `composer` extensions already inside, loaded fleet-wide** (the module is built from Tetrate's own source, `tetrateio/envoy-dynamic-modules/teg`, found in the binary) | Upstream Envoy images. Modules come from images you mount and allow-list on each EnvoyProxy (see the next table) | all composer scenarios |
| **FIPS edition**: Envoy images from Tetrate's FIPS registry (`fips-containers.teg.tetratelabs.com`), with a FIPS build of the extensions (per TEG's docs, `jwe-decrypt`, `opa` and `saml` are left out) | No FIPS images | [`teg-installation`](teg-installation/README.md#editions) |
| **Enterprise distribution**: images from Tetrate's registry with credentials, phone home off by default (opt in), and a vendor behind them | Community images on Docker Hub | [`teg-installation`](teg-installation/README.md#editions) |

### Ready-made in TEG, but possible with open-source Envoy Gateway

TEG makes these easy, but they aren't exclusive. Don't count them as TEG-only when comparing products.

| In TEG | How to do it with open-source Envoy Gateway | Where |
|--------|---------------------------------------------|-------|
| Extensions: `coraza-waf`, `openapi-validator`, `opa`, `cedar-auth`, `openfga`, `file-server`, `token-exchange`, `jwe-decrypt`, `llm-proxy` and others | They are open source ([Built On Envoy](https://builtonenvoy.io/extensions/), the `composer` module). Mount the composer image as an image volume and allow-list it in `EnvoyProxy.spec.dynamicModules`, as the [Envoy Gateway labs' scenario 04](https://github.com/imnizam/envoy-gateway/tree/main/scenarios/04-waf-dynamic-module) does. Versions differ from TEG's build, and you maintain the image | 04, 17–19, 21–25 |
| Global rate limiting with Redis | Configure `rateLimit.backend.redis` in Envoy Gateway and run your own Redis. TEG adds the Redis, its TLS certificates and the wiring | 05, 25 |
| `EnvoyPatchPolicy` | An Envoy Gateway feature that is off by default (`extensionApis.enableEnvoyPatchPolicy`). TEG turns it on | 21, 23 |
| Everything in scenarios 01–03, 06–16 and 20 | Gateway API and Envoy Gateway policies: identical on both | 01–16, 20 |

### Not covered, and why

| TEG feature | Reason |
|-------------|--------|
| composer `saml` | Needs a browser login against a SAML IdP; not automatable with the curl-based tests here |
| composer `mcp-openapi` | Writes a config file for Envoy's native MCP filters, which must be added to the filter chain by hand; not attachable with an EnvoyExtensionPolicy |
| composer `azure-content-safety`, `bedrock-guardrails` | Need an Azure Content Safety resource or an AWS Bedrock guardrail, and credentials |
| composer `dynamic-fault-injection` | Upstream (cluster) filter: Envoy rejects it as a route policy (tested, see [20](scenarios/20-fault-injection/README.md#notes)) |
| composer `cluster-router`, `goplugin-loader`, `chat-completions-decoder`, `anthropic-decoder` | Multi-Envoy mesh routing, Go plugin loading from images, and metadata-only decoders (`llm-proxy` in 25 covers token accounting) |
| `teg-demo-helm` chart | It installs TEG itself, with its own Grafana/Loki/Tempo/Prometheus; this cluster already runs TEG from `teg-installation`. Scenario 16 builds the same observability stack on the installed TEG |

## Getting started

```bash
# 1. Install TEG (Argo CD or Helm), enterprise edition
cd teg-installation && ./argocd-install.sh \
  && TEG_EDITION=enterprise TEG_USER=<user> TEG_PASS=<pass> ./teg-gitops-install.sh \
  && argocd app sync teg-gitops; cd ..

# 2. Shared platform Gateway + wildcard certificate, with the scenarios' platform components
./scenarios/00-quickstart/certs.sh
./scenarios/12-mtls/certs.sh                    # prerequisite of the 12 component
./scenarios/16-observability/install-addons.sh  # prerequisite of the 16 component
kubectl apply -k scenarios/00-quickstart

# 3. Any scenario: follow its README, then run its test
kubectl apply -f scenarios/17-openapi-validation/app.yaml
./scenarios/17-openapi-validation/test.sh

# Run every scenario's test (all deployed)
./scenarios/run-all-tests.sh

# Clean up: every scenario + the shared platform; add UNINSTALL_TEG=1 to remove TEG too
./scenarios/cleanup.sh
```

Scenarios with a `setup.sh` (21, 23, 24) are deployed with it instead of `kubectl apply`, and 02, 03, 08, 11 have their own deploy or Keycloak scripts; see each README.

> **Always apply the platform with `kubectl apply -k scenarios/00-quickstart`.** Scenarios 04, 12, 14, 15 and 16 change the platform through kustomize components that this build combines.
> Applying plain `platform.yaml`, or one scenario's piece, replaces the whole EnvoyProxy/Gateway spec and removes the other features.
> See [Platform features](scenarios/00-quickstart/README.md#platform-features-kustomize-components).

### Reading the test output

Every `test.sh` prints what it runs, what came back, and the verdict:

```
    $ curl -H "Authorization: Bearer $BOB" -D - https://token-auth.api-gateway.demo/reports/q4
    | HTTP/2 403
    | RBAC: access denied
  PASS bob -> 403 (got 403)
```

- `$ ...` is a command. `curl https://<host>/...` is shorthand for `curl -sS --cacert scenarios/00-quickstart/certs/ca.crt --connect-to <host>:443:$GW:443 https://<host>/...`, and the test prints `GW` at the start.
  Tokens are shown as variables (`$ALICE`, `$BOB`, `$TOKEN`).
- `| ...` is the output that matters for the check, trimmed to a few lines.
- `# ...` explains a step, such as a wait or a port-forward.
- `QUIET=1 ./scenarios/run-all-tests.sh` (or `QUIET=1 ./scenarios/17-openapi-validation/test.sh`) prints only the PASS/FAIL lines.

There's no DNS for `*.api-gateway.demo`. The tests and README examples send requests to the Gateway's load balancer with
`curl --connect-to <host>:443:<gateway-address>:443 --cacert scenarios/00-quickstart/certs/ca.crt`, which keeps the right SNI and Host header.

## Findings worth knowing

These came up while building and testing on TEG. Each scenario README has the details.

- **A dynamic-module config that Envoy rejects blocks the whole listener.** Envoy keeps serving the last good config, but no later route or policy change on that listener applies until the bad config is removed. It happened three times while building: a wrong field type (`relation: viewer` instead of `{value: viewer}`, [21](scenarios/21-openfga-authz/README.md#notes)), an upstream-only filter ([20](scenarios/20-fault-injection/README.md#notes)), and a key file that wasn't mounted yet ([24](scenarios/24-jwe-decrypt/README.md#notes)). Look for `rejected` in the `envoy-gateway` log and `dynamic_modules` in the Envoy log, and try new composer configs on Gateway `eg-waf`, not the shared `eg`.
- **`ExtendedSecurityPolicy` can't target a listener** (`sectionName` is rejected in TEG v1.10), so the Gateway-level WAF covers every route on the Gateway. Scenario 04 gives it a Gateway of its own ([04](scenarios/04-waf/README.md#how-it-works)).
- **The OWASP CRS blocks PUT and DELETE by default** (rule 911100); a REST API behind the Gateway-level WAF needs `tx.allowed_methods` ([04](scenarios/04-waf/README.md#notes)).
- **`claimToHeaders` strips that header gateway-wide.** Because 03 and 11 map a claim to `x-user`, Envoy Gateway removes client-sent `x-user` from every request on the listener, so other scenarios can't use that header name ([18](scenarios/18-opa-authz/README.md#notes)).
- **Auto-mount: apply the ConfigMap or Secret before the policy that reads the file**, and wait for the Envoy rollout it triggers ([24](scenarios/24-jwe-decrypt/README.md#notes)).
- **Global rate limits use fixed one-minute windows** starting at :00, and **buckets are per route rule** as well as per selector ([05](scenarios/05-global-ratelimit/README.md#notes), [25](scenarios/25-ai-gateway/README.md#notes)).
- **An injected fault delay isn't cut short by the route timeout**: Envoy starts the timeout in the router, after the fault filter ([20](scenarios/20-fault-injection/README.md#what-it-shows)).
- **Envoy pod rollouts can leave both replicas in one zone.** The topology spread is `ScheduleAnyway`, and every auto-mount change rolls the pods; zone-aware routing ([08](scenarios/08-locality-aware-routing/README.md)) then has no local Envoy in one zone. `kubectl -n platform rollout restart deploy/eg` spreads them again.
- **`jwe-decrypt` only transforms**; pair it with a signature check. Its `output_metadata` didn't reach the next filter in TEG v1.10, so "encrypted tokens only" can't be enforced that way ([24](scenarios/24-jwe-decrypt/README.md#notes)).

Carried over from the Envoy Gateway labs, and still true on TEG v1.10.1.3 (same Envoy Gateway and Envoy):

- **Expired JWTs are accepted for another 60 s** (Envoy's clock skew), and a wrong audience returns **403**, not 401 ([03](scenarios/03-jwt-auth/README.md#notes)).
- **`maxPendingRequests: 0` rejects every request** with HTTP/1.1 backends ([07](scenarios/07-circuit-breaker-outlier-detection/README.md#notes)).
- **Zone-aware routing is silently off below 6 endpoints** unless you lower `minEndpointsThreshold` ([08](scenarios/08-locality-aware-routing/README.md#notes)).
- **A priority tier with zero endpoints breaks priority failover**: the route falls back to a weighted split ([09](scenarios/09-priority-failover/README.md#notes)).
- **Attaching a ClientTrafficPolicy dropped HTTP/2** until `tls.alpnProtocols: [h2, http/1.1]` was set explicitly ([15](scenarios/15-http-versions/README.md#notes), [12](scenarios/12-mtls/README.md#notes)).
- **AWS Load Balancer Controller v2.7.1 drops UDP when a Service has TCP and UDP on the same port**, so HTTP/3 is published on UDP 8443 ([15](scenarios/15-http-versions/README.md#how-it-works)).
- **The OIDC issuer must be `https://`**; giving all provider endpoints explicitly allows a private identity provider ([11](scenarios/11-oidc-login/README.md#how-it-works)).
- **Client-IP features need `preserve_client_ip` on the NLB**, and should match `X-Envoy-External-Address` rather than `X-Forwarded-For` ([02](scenarios/02-advanced-routing/README.md#how-it-works)).
