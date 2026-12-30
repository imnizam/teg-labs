# Quickstart: shared Gateway with routes from other namespaces

A minimal test: send a request through Tetrate Enterprise Gateway for Envoy (TEG) and get a reply from a sample backend.
The platform team and the application team each own their own namespace. Use it as the base for later use cases.

The shared Gateway uses TEG's own GatewayClass, `teg`, which the TEG Helm chart creates. Its EnvoyProxy
(`envoy-gateway-system/teg-envoy-proxy`) sets TEG's enterprise Envoy image, and TEG's fleet-wide config adds the
registry pull secret and the `composer` dynamic module (Coraza WAF and the Built On Envoy extensions).
The Gateway's own EnvoyProxy `eg-proxy` uses `mergeType: StrategicMerge`, so its settings are merged on top of those instead of replacing them.

## Namespace layout

| Namespace | Owner | Contents | Manifest |
|-----------|-------|----------|----------|
| `envoy-gateway-system` | Platform | TEG controllers (`envoy-gateway`, `teg-envoy-gateway`), the global rate limiter (`envoy-ratelimit`, `teg-redis`), GatewayClass `teg` and EnvoyProxy `teg-envoy-proxy` (installed by Argo CD) | [`teg-installation`](../../teg-installation/README.md) |
| `platform` | Platform | Shared Gateway `eg` (listeners `http` :80 and `https` :443), EnvoyProxy `eg-proxy` (replicas and load balancer settings), the wildcard TLS Secret, the registry pull secret (created by the TEG install script), and the Envoy proxy pods and Service. Plus the opt-in platform features below | [`platform.yaml`](platform.yaml), [`kustomization.yaml`](kustomization.yaml), [`certs.sh`](certs.sh) |
| `backend` | Application | `backend` echo server and its HTTPRoute | [`backend.yaml`](backend.yaml) |

```
client ──► Envoy proxy ──► Gateway platform/eg ──► HTTPRoute backend/backend ──► Service backend/backend:3000
           (platform)              listener http:80     host www.example.com, path /
```

### Listeners

| Listener | Port | Hostname | Used by |
|----------|------|----------|---------|
| `http` | 80 | any | This quickstart (`www.example.com`), HTTP → HTTPS redirects |
| `https` | 443 | `*.api-gateway.demo` | Most scenarios. TLS terminates here with Secret `platform/api-gateway-demo-tls` |
| `mtls` | 443 | `mtls.api-gateway.demo` | Scenario 12 (component): same port, its own listener, so only this host requires client certificates |

The scenario 14 component adds a second Gateway, `eg-l4`, with its own NLB and TCP 9000 / UDP 9001 listeners.
The scenario 04 component adds a third, `eg-waf`, with its own NLB: TEG's Gateway-level WAF protects everything on it.

[`certs.sh`](certs.sh) creates a demo CA and a `*.api-gateway.demo` certificate (files in `scenarios/00-quickstart/certs/`, which is git-ignored), and stores them as that Secret.
Clients trust `scenarios/00-quickstart/certs/ca.crt`. Run it before applying `platform.yaml`. Without the Secret, the `https` listener reports `ResolvedRefs=False`, while `http` keeps working.

### Envoy replicas

`eg-proxy` runs **2 Envoy replicas spread across zones** (`topologySpreadConstraints` on `topology.kubernetes.io/zone`).
The Gateway survives losing a zone, and zone-aware routing ([scenario 08](../08-locality-aware-routing)) has a local Envoy in each zone.

### Load balancer (AWS)

The Gateway points at the EnvoyProxy `platform/eg-proxy` through `spec.infrastructure.parametersRef`.
The EnvoyProxy adds these annotations to the Envoy Service, and the AWS Load Balancer Controller reads them:

| Annotation | Value | Effect |
|------------|-------|--------|
| `aws-load-balancer-type` | `external` | The AWS Load Balancer Controller creates an NLB |
| `aws-load-balancer-scheme` | `internet-facing` | The NLB is public (the controller's default is `internal`) |
| `aws-load-balancer-nlb-target-type` | `ip` | Envoy pod IPs are registered directly as targets |
| `aws-load-balancer-attributes` | `load_balancing.cross_zone.enabled=true` | Each NLB node sends traffic to targets in every AZ |
| `aws-load-balancer-target-group-attributes` | `preserve_client_ip.enabled=true` | Envoy sees the real client IP rather than the NLB's private IP. Needed for client-IP routing, per-IP rate limits and IP allow-lists |

The public subnets must be tagged `kubernetes.io/role/elb=1` so the controller can place an internet-facing NLB in them.
To get a private NLB for an internal-only use case, set the scheme to `internal`.

### How the namespaces are connected

- **Attaching the route to the Gateway.** The Gateway's `http` listener accepts routes only from namespaces
  labelled `shared-gateway-access: "true"` (`allowedRoutes.namespaces.from: Selector`).
  The `backend` namespace has that label, and its HTTPRoute names the Gateway with
  `parentRefs: {name: eg, namespace: platform}`.
  A route in a namespace without the label is not attached to the Gateway.
- **The route and its backend.** The HTTPRoute and the Service are both in `backend`, so no ReferenceGrant is needed.
  You need a ReferenceGrant in the target namespace only when a route points at a Service in a *different* namespace.

## Platform features (kustomize components)

Some scenarios need a platform-level change: a listener, a Gateway, a proxy setting. Each ships it as a kustomize **Component** in its own `platform/` folder.
TEG needs fewer of them than open-source Envoy Gateway: the WAF, the Built On Envoy extensions and the Redis-backed global rate limiter ship with TEG, so scenarios 05 and 17–25 need no platform component.
[`kustomization.yaml`](kustomization.yaml) builds `platform.yaml` plus all of them, so one command applies the whole platform:

```bash
kubectl apply -k scenarios/00-quickstart
```

| Component | Adds | Prerequisite |
|-----------|------|--------------|
| [`04-waf/platform`](../04-waf/platform) | Gateway `eg-waf` (own NLB) with TEG's WAF (`ExtendedSecurityPolicy`) | none |
| [`12-mtls/platform`](../12-mtls/platform) | `mtls` listener, client-certificate validation, Envoy's client certificate to backends | `12-mtls/certs.sh` |
| [`14-tcp-udp/platform`](../14-tcp-udp/platform) | Gateway `eg-l4` (own NLB) for TCP and UDP | none |
| [`15-http-versions/platform`](../15-http-versions/platform) | HTTP/3, published on UDP 8443 | none |
| [`16-observability/platform`](../16-observability/platform) | Envoy metrics, OTLP access logs and traces | `16-observability/install-addons.sh` |

**Always apply the full build**, not `platform.yaml` alone, and not one scenario's piece: an apply replaces the whole EnvoyProxy and Gateway spec, so a feature that's left out is removed.
To turn a feature off, comment out its line in `kustomization.yaml` and apply again. The base keeps the lists that components append to (container `env`, volumes) empty.

Two scenarios add an Envoy cluster to Gateway `eg` with an `EnvoyPatchPolicy` in `platform` (21: OpenFGA, 23: Keycloak), applied by their `setup.sh`.
Four put files into the Envoy pods with TEG **auto-mount** (labelled ConfigMaps or Secrets in `platform`: 17, 19, 22, 24). Adding or removing one rolls the Envoy pods.

## Prerequisites

TEG must be installed and healthy, with the enterprise edition so the composer module and WAF are in the Envoy image. See [`teg-installation`](../../teg-installation/README.md).

```bash
kubectl -n envoy-gateway-system get pods     # envoy-gateway, envoy-ratelimit, teg-envoy-gateway, teg-redis
kubectl get gatewayclass teg                 # ACCEPTED should be True
kubectl -n platform get secret teg-enterprise-creds   # pull secret for the Envoy pods (TEG_GATEWAY_NAMESPACES default)
```

## 1. Deploy

Run these from the repo root.

```bash
# Platform team: TLS certificate, then namespace and the shared Gateway (once per cluster)
./scenarios/00-quickstart/certs.sh
kubectl apply -k scenarios/00-quickstart      # platform.yaml + feature components (see Platform features)

# Application team: namespace, backend and HTTPRoute
kubectl apply -f scenarios/00-quickstart/backend.yaml
```

## 2. Check that the resources are ready

```bash
kubectl get gatewayclass teg                   # ACCEPTED should be True (created by the TEG chart)
kubectl -n platform get gateway eg             # PROGRAMMED should be True; ADDRESS is filled once a load balancer is assigned
kubectl -n backend get httproute backend
kubectl -n backend get pods -l app=backend
```

Check that the route is attached to the Gateway. Both conditions should be `True`:

```bash
kubectl -n backend get httproute backend \
  -o jsonpath='{range .status.parents[*].conditions[*]}{.type}={.status} ({.reason}){"\n"}{end}'
# Accepted=True (Accepted)
# ResolvedRefs=True (ResolvedRefs)
```

The Gateway should report 1 attached route:

```bash
kubectl -n platform get gateway eg -o jsonpath='{.status.listeners[0].attachedRoutes}{"\n"}'
```

TEG runs in `GatewayNamespace` mode (set in [`teg-gitops-install.sh`](../../teg-installation/teg-gitops-install.sh)), so the Envoy proxy for this Gateway runs in the Gateway's own namespace, `platform`:

```bash
kubectl -n platform get pods,svc \
  -l gateway.envoyproxy.io/owning-gateway-namespace=platform,gateway.envoyproxy.io/owning-gateway-name=eg
```

## 3. Send a test request

The HTTPRoute matches only the host `www.example.com`, so set the `Host` header on every request.

### Option A: through the load balancer

Use this on a cloud cluster, or on a local cluster that has a load balancer implementation such as MetalLB.
On AWS, a new NLB can take a minute or two to pass health checks and start answering after the address appears.

```bash
# Check the NLB is public and cross-zone is on
kubectl -n platform get svc -l gateway.envoyproxy.io/owning-gateway-name=eg \
  -o jsonpath='{.items[0].metadata.annotations}{"\n"}{.items[0].status.loadBalancer.ingress[0].hostname}{"\n"}'

export GATEWAY_HOST=$(kubectl get gateway eg -n platform -o jsonpath='{.status.addresses[0].value}')
curl --verbose --header "Host: www.example.com" http://$GATEWAY_HOST/get
```

### Option B: through a port-forward

Use this when the Gateway has no external address, for example on kind or minikube.

```bash
export ENVOY_SERVICE=$(kubectl -n platform get svc \
  -l gateway.envoyproxy.io/owning-gateway-namespace=platform,gateway.envoyproxy.io/owning-gateway-name=eg \
  -o jsonpath='{.items[0].metadata.name}')
kubectl -n platform port-forward svc/$ENVOY_SERVICE 8888:80 &

export GATEWAY_HOST=localhost:8888
curl --verbose --header "Host: www.example.com" http://$GATEWAY_HOST/get
```

### Expected result

`HTTP/1.1 200 OK` with a JSON body from the echo server. `namespace` is `backend`:

```json
{
  "path": "/get",
  "host": "www.example.com",
  "method": "GET",
  "namespace": "backend",
  "pod": "backend-xxxxxxxxxx-xxxxx",
  ...
}
```

### Negative tests

A request with a different host gets a `404`, which shows that the route matches on hostname:

```bash
curl -i --header "Host: other.example.com" http://$GATEWAY_HOST/get
```

Removing the namespace label detaches the route, which shows that `allowedRoutes` is enforced:

```bash
kubectl label namespace backend shared-gateway-access-
kubectl -n backend get httproute backend -o jsonpath='{.status.parents[0].conditions[0]}{"\n"}'
# Accepted=False, reason NotAllowedByListeners
curl -i --header "Host: www.example.com" http://$GATEWAY_HOST/get    # 404

kubectl label namespace backend shared-gateway-access=true            # restore
```

## Adding a new use case

1. Create a namespace for the application and add the label `shared-gateway-access: "true"`.
2. Deploy the workload and an HTTPRoute in that namespace, with its own hostname. Pick the listener:
   - HTTPS: `parentRefs: [{name: eg, namespace: platform, sectionName: https}]` and a host under `*.api-gateway.demo`. Most scenarios do this; see [scenario 01](../01-tls-termination).
   - Plain HTTP: `sectionName: http` and any host, like this quickstart.
3. Leave `platform.yaml` unchanged unless the use case needs a new listener or proxy setting. Listeners and EnvoyProxy settings are platform-team changes.
   Use cases that need a platform change ship it as a kustomize **Component** in their own `platform/` folder, for example [`scenarios/04-waf/platform`](../04-waf/platform), and add it to [`kustomization.yaml`](kustomization.yaml) here.
4. To try a new dynamic-module (composer) filter config, attach it to a route on `eg-waf` first. A config that Envoy rejects blocks **every** later change on that Gateway's listener until it's fixed, so don't experiment on the shared `eg`.

`backend.yaml` is the template for step 2. The scenario folders `01-…` to `25-…` are worked examples.

## Troubleshooting

| Symptom | What to check |
|---------|---------------|
| Gateway `PROGRAMMED` is `False` | `kubectl -n platform describe gateway eg`, and the controller logs: `kubectl -n envoy-gateway-system logs deploy/envoy-gateway` |
| Gateway has no `ADDRESS` | The cluster has no load balancer; use Option B. On AWS: `kubectl -n platform describe svc -l gateway.envoyproxy.io/owning-gateway-name=eg` for controller events, for example missing subnet tags |
| NLB is still `internal` | The Gateway isn't using `eg-proxy`: `kubectl -n platform get envoyproxy eg-proxy`, and check `spec.infrastructure.parametersRef` on the Gateway |
| Route `Accepted=False`, reason `NotAllowedByListeners` | The route's namespace is missing the `shared-gateway-access=true` label |
| Route `Accepted=False`, reason `NoMatchingParent` | `parentRefs` is wrong: check that `namespace: platform` is set and `sectionName` matches the listener name |
| Route `ResolvedRefs=False`, reason `RefNotPermitted` | The route points at a Service in another namespace without a ReferenceGrant |
| `404` for `www.example.com` | The route isn't attached; see the rows above |
| `503` | The backend isn't ready: `kubectl -n backend get pods,endpoints` |
| No Envoy pods in `platform` | The controller is still in `ControllerNamespace` mode: check for pods in `envoy-gateway-system`, then see [Proxy placement](../../teg-installation/README.md#proxy-placement) |
| Envoy pods `ImagePullBackOff` | The pull secret `teg-enterprise-creds` is missing in `platform`: re-run the TEG install script with `TEG_GATEWAY_NAMESPACES=platform` |
| Config changes stop reaching Envoy | Envoy rejected a listener update (often a dynamic-module config): `kubectl -n envoy-gateway-system logs deploy/envoy-gateway \| grep rejected`, then the Envoy log for the module's own error: `kubectl -n platform logs -l gateway.envoyproxy.io/owning-gateway-name=eg -c envoy \| grep dynamic_modules` |
| Both Envoy replicas in one zone (scenario 08 stops) | The zone spread is `ScheduleAnyway`; after pod rolls (auto-mounts) both can land in one zone: `kubectl -n platform rollout restart deploy/eg` |
| Connection refused on port 8888 | The port-forward has stopped; start it again |
| `https` listener `ResolvedRefs=False` | Secret `platform/api-gateway-demo-tls` is missing; run `./scenarios/00-quickstart/certs.sh` |
| Backends see a private `172.x` client IP | The target group doesn't preserve client IPs yet: check the `aws-load-balancer-target-group-attributes` annotation; the change takes a minute to propagate |

## Clean up

```bash
kill %1 2>/dev/null                          # stop the port-forward, if you started one
kubectl delete -f scenarios/00-quickstart/backend.yaml    # application team
kubectl delete -k scenarios/00-quickstart                 # platform team; removes the shared Gateway (and eg-l4, eg-waf) for every use case
```
