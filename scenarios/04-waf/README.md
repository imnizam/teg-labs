# 04 – Web Application Firewall: TEG's Gateway WAF and a per-route WAF

TEG has a Web Application Firewall built in: Coraza with the OWASP Core Rule Set (CRS), running inside Envoy.
This scenario uses it in both ways TEG offers:

| | A. Gateway-level WAF | B. Route-level WAF |
|---|---|---|
| Host | `waf.api-gateway.demo` on Gateway **`eg-waf`** | `waf-route.api-gateway.demo` on the shared Gateway `eg` |
| API | `ExtendedSecurityPolicy` (`teg.tetrate.io/v1alpha1`), TEG's own CRD | `EnvoyExtensionPolicy` with the `coraza-waf` filter of TEG's `composer` module |
| Owner | Platform team: every route on the Gateway is inspected | Application team: only its own route |
| Rules | TEG defaults + CRS + a platform rule (`/admin` blocked) | Coraza defaults + CRS + an app rule (`?debug` blocked) |

## Tested with

| Component | Version |
|-----------|---------|
| TEG | Tetrate Enterprise Gateway for Envoy v1.10.1.3, enterprise edition (chart `teg-envoy-gateway-helm` v1.10.1, Envoy Gateway v1.10.1 inside) |
| Envoy proxy | v1.40.2 (TEG image `envoy:distroless-v1.10.1.1`, Coraza and composer built in) |
| WAF | Coraza + OWASP CRS, TEG default policy `/etc/teg/waf/teg-default.conf` |
| Kubernetes | Amazon EKS v1.37 |
| Tested on | 2026-12-30: **17/17 checks passed** |

## What it shows

| Request | A: `waf.api-gateway.demo` | B: `waf-route.api-gateway.demo` |
|---------|---------------------------|----------------------------------|
| Normal GET and JSON POST | 200 | 200 |
| SQL injection (`?id=1' OR '1'='1`, form body `user=admin'--`) | **403** | **403** |
| Cross-site scripting (`<script>`) | **403** | |
| Path traversal, command injection, `sqlmap` user agent | **403** | |
| `/admin/*` | **403** (platform rule 100001) | 200 (not this route's rule) |
| `?debug=true` | | **403** (app rule 100002) |
| Same SQL injection on `tls.api-gateway.demo` (no WAF) | | 200 |

## How it works

```
 A. platform team                                      B. application team
 ┌───────────────────────────────────────────┐        ┌──────────────────────────────────────────┐
 │ ExtendedSecurityPolicy platform/waf        │        │ EnvoyExtensionPolicy waf-demo/waf-route   │
 │  targetRefs: Gateway eg-waf                │        │  targetRefs: HTTPRoute waf-route          │
 │  waf.directives: teg-default + CRS + rule  │        │  dynamicModule: composer / coraza-waf     │
 └─────────────────────┬─────────────────────┘        │  config.directives: CRS + rule            │
                       │ teg-envoy-gateway             └──────────────────────────────────────────┘
                       ▼
 EnvoyPatchPolicy platform/eg-waf-esp-waf.teg.tetrate.io  ──► Envoy of eg-waf
```

1. **Gateway level.** The platform component ([`platform/waf-gateway.yaml`](platform/waf-gateway.yaml)) creates Gateway `eg-waf` with its own EnvoyProxy and NLB, and an `ExtendedSecurityPolicy` that targets it.
   The `teg-envoy-gateway` controller turns the policy into an `EnvoyPatchPolicy` that adds the WAF to that Gateway's listeners (TEG enables EnvoyPatchPolicy in its config for this).
   `waf: {}` alone applies TEG's default policy. The directives here are that default plus one platform rule:
   `Include /etc/teg/waf/teg-default.conf` (blocking mode, 4 KiB body inspection window, no response body inspection), `Include @crs-setup.conf`, the rule, `Include @owasp_crs/*.conf`.
2. **Why a Gateway of its own.** An `ExtendedSecurityPolicy` covers a whole Gateway. TEG v1.10 rejects `sectionName`
   (`this policy does not yet support the sectionName field`), so it can't be limited to one listener of the shared Gateway, where it would inspect every scenario's traffic.
3. **Route level.** The app's `EnvoyExtensionPolicy` ([`app.yaml`](app.yaml)) attaches the `coraza-waf` filter of TEG's `composer` dynamic module to its HTTPRoute.
   No platform change: TEG loads `composer` in every Envoy (fleet config, `envoyProxy.dynamicModules`), unlike open-source Envoy Gateway, where the module had to be mounted from an image and allow-listed.
4. **Blocking.** TEG's default policy blocks (`SecRuleEngine On`). Coraza's own `@coraza.conf` only detects, so the route-level config sets `SecRuleEngine On` itself.

## Files

| File | Purpose |
|------|---------|
| [`platform/kustomization.yaml`](platform/kustomization.yaml) | Platform component, enabled in [`00-quickstart/kustomization.yaml`](../00-quickstart/kustomization.yaml) |
| [`platform/waf-gateway.yaml`](platform/waf-gateway.yaml) | EnvoyProxy `eg-waf-proxy`, Gateway `eg-waf`, ExtendedSecurityPolicy `waf` |
| [`app.yaml`](app.yaml) | Namespace `waf-demo`, echo backend, HTTPRoutes `waf` (on `eg-waf`) and `waf-route` (on `eg`), the route-level policy |
| [`test.sh`](test.sh) | Automated checks |

## Prerequisites

- TEG **enterprise** edition (the WAF and `composer` ship in its Envoy image from TEG v1.8.2; the FIPS edition needs the FIPS Envoy image).
- The platform build with this component: `kubectl apply -k scenarios/00-quickstart`. The new NLB's DNS name takes a few minutes to resolve; the test waits for it.

## Deploy

```bash
kubectl apply -k scenarios/00-quickstart      # platform team: Gateway eg-waf + ExtendedSecurityPolicy
kubectl apply -f scenarios/04-waf/app.yaml    # application team: app, both routes, route-level WAF
```

## Test

```bash
./scenarios/04-waf/test.sh
```

By hand:

```bash
WAF_GW=$(kubectl -n platform get gateway eg-waf -o jsonpath='{.status.addresses[0].value}')
curl -s -o /dev/null -w '%{http_code}\n' --cacert scenarios/00-quickstart/certs/ca.crt \
  --connect-to waf.api-gateway.demo:443:$WAF_GW:443 "https://waf.api-gateway.demo/get?arg=%3Cscript%3Ealert(0)%3C%2Fscript%3E"   # 403
kubectl -n platform logs -l gateway.envoyproxy.io/owning-gateway-name=eg-waf -c envoy | grep 'Coraza: Warning'
```

## Results

Recorded on 2026-12-30 on TEG with `./scenarios/04-waf/test.sh`. `$GW` is the address of the Gateway the request goes to (`eg-waf` for host A).

```
0. TEG WAF policy, its generated Envoy patch, and the composer module

    # TEG's own policy kind, attached to the whole Gateway eg-waf
    $ kubectl -n platform get extendedsecuritypolicy waf -o 'jsonpath={"target: "}{.spec.targetRefs[0].kind}{"/"}{.spec.targetRefs[0].name}{"  Accepted="}{.status.conditions[?(@.type=="Accepted")].status}{" ("}{.status.conditions[?(@.type=="Accepted")].message}{")"}'
    | target: Gateway/eg-waf  Accepted=True (ExtendedSecurityPolicy has been reconciled successfully)
  PASS ExtendedSecurityPolicy accepted (got True)

    # teg-envoy-gateway turns it into an EnvoyPatchPolicy that Envoy Gateway applies
    $ kubectl -n platform get envoypatchpolicy
    | NAME                            ACCEPTED   PROGRAMMED   AGE
    | eg-waf-esp-waf.teg.tetrate.io   True       True         61m
    | keycloak-cluster                True       True         26m
    | openfga-cluster                 True       True         34m
  PASS generated EnvoyPatchPolicy exists (got yes)

    # Which dynamic modules does TEG load into every Envoy (fleet config)?
    $ kubectl -n envoy-gateway-system get configmap envoy-gateway-config | grep -A6 dynamicModules
    | composer 

    # Route-level policy accepted?
    $ kubectl -n waf-demo get envoyextensionpolicy waf-route -o 'jsonpath={.spec.dynamicModule[0].name}{" / "}{.spec.dynamicModule[0].filterName}{"  Accepted="}{.status.ancestors[0].conditions[?(@.type=="Accepted")].status}'
    | composer / coraza-waf  Accepted=True

A1. Gateway-level WAF: normal traffic passes

    # Harmless GET with a query parameter
    $ curl -o /dev/null -w "%{http_code}" "https://waf.api-gateway.demo/products?id=42"
  PASS GET /products?id=42 (got 200)

    # Harmless JSON POST
    $ curl -X POST -H "Content-Type: application/json" -d '{"item":"book","qty":1}' -o /dev/null -w "%{http_code}" https://waf.api-gateway.demo/orders
  PASS POST JSON body (got 200)

A2. Gateway-level WAF: OWASP CRS blocks common attacks

    # what a blocked client receives:
    # Classic SQL injection: see what the client gets
    $ curl -D - "https://waf.api-gateway.demo/products?id=1'%20OR%20'1'%3D'1"
    | HTTP/2 403 

    # SQL injection in the query string
    $ curl -o /dev/null -w "%{http_code}" "https://waf.api-gateway.demo/products?id=1'%20OR%20'1'%3D'1"
  PASS SQL injection in query (got 403)

    # Script tag in the query string (XSS), the TEG docs' example
    $ curl -o /dev/null -w "%{http_code}" "https://waf.api-gateway.demo/get?arg=%3Cscript%3Ealert(0)%3C%2Fscript%3E"
  PASS XSS in query (got 403)

    # ../ path traversal in a parameter
    $ curl -o /dev/null -w "%{http_code}" "https://waf.api-gateway.demo/download?file=..%2F..%2F..%2Fetc%2Fpasswd"
  PASS path traversal (got 403)

    # Shell command chained onto a parameter
    $ curl -o /dev/null -w "%{http_code}" "https://waf.api-gateway.demo/ping?host=127.0.0.1%3Bcat%20%2Fetc%2Fpasswd"
  PASS remote command injection (got 403)

    # User agent of the sqlmap attack tool
    $ curl -A sqlmap/1.7 -o /dev/null -w "%{http_code}" https://waf.api-gateway.demo/
  PASS scanner user agent (got 403)

    # SQL injection in a form body
    $ curl -X POST -d "user=admin'--&pass=x" -o /dev/null -w "%{http_code}" https://waf.api-gateway.demo/login
  PASS SQL injection in form body (got 403)

    # /admin is blocked by the platform's rule 100001
    $ curl -o /dev/null -w "%{http_code}" https://waf.api-gateway.demo/admin/users
  PASS /admin blocked by platform rule 100001 (got 403)

    # Coraza log in the eg-waf Envoy: which rules matched (count, rule id, message):
    # Read the WAF's decisions from the Envoy log
    $ kubectl -n platform logs -l gateway.envoyproxy.io/owning-gateway-name=eg-waf -c envoy --since=1m | grep 'Coraza: Warning' | grep -o '[id ...] [msg ...]'
    |    3 942100  SQL Injection Attack Detected via libinjection
    |    2 932160  Remote Command Execution: Unix Shell Code Found
    |    2 930120  OS File Access Attempt
    |    1 941390  Javascript method detected
    |    1 941160  NoScript XSS InjectionChecker: HTML Injection
    |    1 941110  XSS Filter - Category 1: Script Tag Vector
    |    1 941100  XSS Attack Detected via libinjection
    |    1 930110  Path Traversal Attack (/../) or (/.../)
    |    1 930100  Path Traversal Attack (/../) or (/.../)
    |    1 913100  Found User-Agent associated with security scanner
    | ... (1 more lines)
  PASS Envoy logged 'Coraza: Warning' lines (got yes)

B. Route-level WAF (composer coraza-waf) on the shared Gateway

    # Harmless request
    $ curl -o /dev/null -w "%{http_code}" "https://waf-route.api-gateway.demo/products?id=42"
  PASS GET /products?id=42 (got 200)

    # Same SQL injection, blocked by the route's own CRS
    $ curl -o /dev/null -w "%{http_code}" "https://waf-route.api-gateway.demo/products?id=1'%20OR%20'1'%3D'1"
  PASS SQL injection in query (got 403)

    # The app team's own rule 100002: no ?debug parameter
    $ curl -o /dev/null -w "%{http_code}" "https://waf-route.api-gateway.demo/products?debug=true"
  PASS ?debug blocked by app rule 100002 (got 403)

    # /admin is allowed here: rule 100001 is the eg-waf platform's, not this route's
    $ curl -o /dev/null -w "%{http_code}" https://waf-route.api-gateway.demo/admin/users
  PASS /admin passes on the route-level WAF (got 200)

C. The WAF applies only where it is attached

    # Same attack on a host of the shared Gateway without a WAF
    $ curl -o /dev/null -w "%{http_code}" "https://tls.api-gateway.demo/products?id=1'%20OR%20'1'%3D'1"
  PASS same SQLi on tls.api-gateway.demo (no WAF) (got 200)

17 passed, 0 failed
```

## Notes

- **Tune in `DetectionOnly` first.** Put `SecRuleEngine DetectionOnly` after `Include /etc/teg/waf/teg-default.conf` (order matters), watch for `Coraza: Warning` in the Envoy log, add exclusions, then switch back.
- **Invalid directives don't break traffic.** TEG reports the error in the `ExtendedSecurityPolicy` status and the controller log; Envoy keeps the last valid WAF config.
- **CRS blocks PUT and DELETE by default** (rule 911100 allows GET, HEAD, POST, OPTIONS). A REST API behind the Gateway-level WAF needs `tx.allowed_methods` set in `crs-setup`. Found when another scenario's PUT requests were tested through `eg-waf`.
- **Body inspection is limited to 4 KiB by default** (TEG keeps it below Envoy Gateway's 32 KiB buffer and processes partial bodies). An attack placed after the first 4 KiB is not seen.
- **FIPS edition:** no `t:md5` / `t:sha1` transformations, no rule 900130 and no CRS sampling below 100 %.

## Clean up

```bash
kubectl delete -f scenarios/04-waf/app.yaml
# Gateway eg-waf: comment out ../04-waf/platform in 00-quickstart/kustomization.yaml, then
kubectl -n platform delete gateway/eg-waf envoyproxy/eg-waf-proxy extendedsecuritypolicy/waf
```
