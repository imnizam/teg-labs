# 17 – OpenAPI request validation at the Gateway

Every request to `openapi.api-gateway.demo` is checked against the API's **OpenAPI 3 spec** before it reaches the backend:
method and path, path and query parameters, required headers, and the JSON body (required fields, types, enums, unknown properties).
Requests that don't conform get **422** from the Gateway with a message saying what is wrong.

TEG feature: the `openapi-validator` filter of TEG's built-in `composer` module, with the spec delivered to Envoy by **TEG auto-mount**.

## Tested with

| Component | Version |
|-----------|---------|
| TEG | Tetrate Enterprise Gateway for Envoy v1.10.1.3, enterprise edition (chart `teg-envoy-gateway-helm` v1.10.1, Envoy Gateway v1.10.1 inside) |
| Envoy proxy | v1.40.2 (TEG image `envoy:distroless-v1.10.1.1`) |
| Extension | composer filter `openapi-validator` (built into the TEG Envoy image) |
| Kubernetes | Amazon EKS v1.37 |
| Tested on | 2026-12-30: **16/16 checks passed** |

## What it shows

| Request | Result |
|---------|--------|
| `GET /pets`, `GET /pets?limit=10`, `GET /pets/42`, valid `POST /pets`, `DELETE /pets/1` with `x-api-version: 2` | 200 (reaches the backend) |
| `POST /pets` without `species`, with `species: lion`, with an extra `admin` property, as `text/plain` | **422** |
| `GET /pets?limit=500` (max 100), `GET /pets/abc` (integer), `DELETE` without the required header | **422** |
| `PUT /pets` (method not in the spec), `GET /admin` (path not in the spec) | **422** |
| 70 KB body (`max_body_bytes: 65536`) | **413** |

Example rejection body: `request body has an error: doesn't match schema: Error at "/species": property "species" is missing`.

## How it works

```
ConfigMap platform/petstore-openapi          EnvoyExtensionPolicy openapi-demo/openapi-validation
 label teg.tetrate.io/auto-mount: "true"      targetRefs: HTTPRoute petstore
 targets: platform/eg                         dynamicModule: composer / openapi-validator
        │ teg-envoy-gateway adds a volume      config.spec.file: /etc/teg/auto-mounts/petstore-openapi/openapi.yaml
        ▼
 Envoy pods of Gateway eg: /etc/teg/auto-mounts/petstore-openapi/openapi.yaml
```

1. **Delivering the spec: TEG auto-mount.** A ConfigMap (or Secret) labelled `teg.tetrate.io/auto-mount: "true"` in the Envoy namespace
   is mounted into the Envoy pods of the Gateways it targets, at `/etc/teg/auto-mounts/<name>/<key>`.
   Annotations: `teg.tetrate.io/scope` (`Gateway` or `GatewayClass`), `teg.tetrate.io/targets` (`platform/eg`), optionally `teg.tetrate.io/items` (which keys).
   With `GatewayNamespace` mode the Envoy namespace is the Gateway's, `platform`.
2. **Validating.** The `openapi-validator` filter loads the spec and validates each request on the route. `deny_response` sets the status (422 here; the default is 400) and headers.
3. **Unknown paths are rejected** (`allow_unmatched_paths: false`, the default). The spec is an allow-list of the API's surface.

## Files

| File | Purpose |
|------|---------|
| [`app.yaml`](app.yaml) | Namespace `openapi-demo`, the spec as an auto-mount ConfigMap in `platform`, echo backend, HTTPRoute, validation policy |
| [`test.sh`](test.sh) | Automated checks |

## Prerequisites

TEG enterprise edition (composer in the Envoy image) and the platform build (`kubectl apply -k scenarios/00-quickstart`).

## Deploy

```bash
kubectl apply -f scenarios/17-openapi-validation/app.yaml
kubectl -n platform rollout status deploy/eg      # the auto-mount adds a volume: Envoy pods roll
```

## Test

```bash
./scenarios/17-openapi-validation/test.sh
```

By hand:

```bash
GW=$(kubectl -n platform get gateway eg -o jsonpath='{.status.addresses[0].value}')
curl -s --cacert scenarios/00-quickstart/certs/ca.crt --connect-to openapi.api-gateway.demo:443:$GW:443 \
  -X POST -H 'content-type: application/json' -d '{"name":"rex","species":"lion"}' https://openapi.api-gateway.demo/pets
```

## Results

Recorded on 2026-12-30 on TEG with `./scenarios/17-openapi-validation/test.sh`. `$GW` is the Gateway's load balancer address.

```
0. The spec is auto-mounted into Envoy and the policy is accepted

    # Which dynamic modules does TEG load into every Envoy (fleet config)?
    $ kubectl -n envoy-gateway-system get configmap envoy-gateway-config | grep -A6 dynamicModules
    | composer 

    # TEG auto-mount: the labelled ConfigMap in the Envoy namespace and its targets
    $ kubectl -n platform get configmap petstore-openapi -o 'jsonpath={"auto-mount="}{.metadata.labels.teg\.tetrate\.io/auto-mount}{"  scope="}{.metadata.annotations.teg\.tetrate\.io/scope}{"  targets="}{.metadata.annotations.teg\.tetrate\.io/targets}{"  items="}{.metadata.annotations.teg\.tetrate\.io/items}'
    | auto-mount=true  scope=Gateway  targets=platform/eg  items=openapi.yaml

    # teg-envoy-gateway added a volume for it to the Envoy Deployment of Gateway eg
    $ kubectl -n platform get deploy eg -o 'jsonpath={range .spec.template.spec.volumes[?(@.configMap.name=="petstore-openapi")]}{.name}{" <- configmap "}{.configMap.name}{end}'
    | teg-auto-mount-13e202b3cb52 <- configmap petstore-openapi
  PASS auto-mount volume on the Envoy Deployment (got petstore-openapi)

    # Validation policy on the route
    $ kubectl -n openapi-demo get envoyextensionpolicy openapi-validation -o 'jsonpath={.spec.dynamicModule[0].filterName}{"  spec: "}{.spec.dynamicModule[0].config.spec.file}{"  Accepted="}{.status.ancestors[0].conditions[?(@.type=="Accepted")].status}'
    | openapi-validator  spec: /etc/teg/auto-mounts/petstore-openapi/openapi.yaml  Accepted=True

1. Requests that follow the spec reach the backend

    # List pets
    $ curl -o /dev/null -w "%{http_code}" https://openapi.api-gateway.demo/pets
  PASS GET /pets (got 200)

    # Query parameter within its range
    $ curl -o /dev/null -w "%{http_code}" "https://openapi.api-gateway.demo/pets?limit=10"
  PASS GET /pets?limit=10 (got 200)

    # Integer path parameter
    $ curl -o /dev/null -w "%{http_code}" https://openapi.api-gateway.demo/pets/42
  PASS GET /pets/42 (got 200)

    # Valid JSON body
    $ curl -X POST -H "content-type: application/json" -d '{"name":"rex","species":"dog"}' -o /dev/null -w "%{http_code}" https://openapi.api-gateway.demo/pets
  PASS POST /pets valid body (got 200)

    # DELETE with the required header
    $ curl -X DELETE -H "x-api-version: 2" -o /dev/null -w "%{http_code}" https://openapi.api-gateway.demo/pets/1
  PASS DELETE /pets/1 with x-api-version: 2 (got 200)

2. Requests that break the spec are rejected at the Gateway (422)

    # the rejection says what is wrong:
    # Body without the required field 'species'
    $ curl -X POST -H "content-type: application/json" -d '{"name":"rex"}' https://openapi.api-gateway.demo/pets
    | request body has an error: doesn't match schema: Error at "/species": property "species" is missing [422]

    # Missing required field
    $ curl -X POST -H "content-type: application/json" -d '{"name":"rex"}' -o /dev/null -w "%{http_code}" https://openapi.api-gateway.demo/pets
  PASS POST missing 'species' (got 422)

    # Value outside the enum
    $ curl -X POST -H "content-type: application/json" -d '{"name":"rex","species":"lion"}' -o /dev/null -w "%{http_code}" https://openapi.api-gateway.demo/pets
  PASS POST species=lion (enum) (got 422)

    # Property not in the schema (additionalProperties: false): blocks mass assignment
    $ curl -X POST -H "content-type: application/json" -d '{"name":"rex","species":"dog","admin":true}' -o /dev/null -w "%{http_code}" https://openapi.api-gateway.demo/pets
  PASS POST extra property 'admin' (got 422)

    # Wrong content type
    $ curl -X POST -H "content-type: text/plain" -d hello -o /dev/null -w "%{http_code}" https://openapi.api-gateway.demo/pets
  PASS POST text/plain body (got 422)

    # Query parameter above its maximum
    $ curl -o /dev/null -w "%{http_code}" "https://openapi.api-gateway.demo/pets?limit=500"
  PASS GET /pets?limit=500 (got 422)

    # Path parameter that isn't an integer
    $ curl -o /dev/null -w "%{http_code}" https://openapi.api-gateway.demo/pets/abc
  PASS GET /pets/abc (got 422)

    # Required header missing
    $ curl -X DELETE -o /dev/null -w "%{http_code}" https://openapi.api-gateway.demo/pets/1
  PASS DELETE without x-api-version (got 422)

    # Method the spec doesn't define for this path
    $ curl -X PUT -o /dev/null -w "%{http_code}" https://openapi.api-gateway.demo/pets
  PASS PUT /pets (got 422)

    # Path the spec doesn't define (allow_unmatched_paths is false)
    $ curl https://openapi.api-gateway.demo/admin
    | no matching operation for GET /admin [422]
    $ curl -o /dev/null -w "%{http_code}" https://openapi.api-gateway.demo/admin
  PASS GET /admin (not in spec) (got 422)

3. Body size limit (max_body_bytes: 65536)

    # A 70 KB JSON body
    $ curl -X POST -H "content-type: application/json" --data-binary @/var/folders/p1/glk9jjmx56s3wdwv04bjrm_m0000gp/T/tmp.5BUsPhgyag -o /dev/null -w "%{http_code}" https://openapi.api-gateway.demo/pets
  PASS POST 70 KB body (got 413)

16 passed, 0 failed
```

## Notes

- **Roll out with `dry_run: true` first.** The filter then logs violations without rejecting, so you can compare the spec with real traffic before enforcing it.
- **The rejection message is detailed** (it includes the schema). Good for API consumers; if you'd rather not reveal the schema, set `deny_response.body` to a fixed text.
- **Auto-mount rolls the Envoy pods** whenever a mounted ConfigMap is added or removed. Changing the content of an existing one doesn't need a roll, but the filter reads the file at config load.
- **Apply order.** Envoy pods that don't have the file yet reject the filter config until they are replaced. Here the ConfigMap and the policy are applied together and the old pods are replaced within a minute; in production apply the ConfigMap first and wait for the rollout (as [24](../24-jwe-decrypt/setup.sh) does).
- **`additionalProperties: false`** in the schema is what blocks mass assignment (the `admin: true` test). Without it, unknown fields pass.

## Clean up

```bash
kubectl delete -f scenarios/17-openapi-validation/app.yaml
```
