# 21 – Relationship-based authorization with OpenFGA

`openfga.api-gateway.demo` asks **OpenFGA** (Zanzibar-style relationship-based access control) whether the caller may act on the document in the path.
Permissions are relationship tuples stored in OpenFGA (`user:bob editor document:roadmap`), so they change at runtime **without redeploying anything**.

TEG feature: the `openfga` filter of TEG's built-in `composer` module, plus an `EnvoyPatchPolicy` that gives Envoy a private cluster to reach OpenFGA.

## Tested with

| Component | Version |
|-----------|---------|
| TEG | Tetrate Enterprise Gateway for Envoy v1.10.1.3, enterprise edition (chart `teg-envoy-gateway-helm` v1.10.1, Envoy Gateway v1.10.1 inside) |
| Envoy proxy | v1.40.2 (TEG image `envoy:distroless-v1.10.1.1`) |
| Extension | composer filter `openfga` (built into the TEG Envoy image) |
| OpenFGA | v1.8.0, in-memory store |
| Kubernetes | Amazon EKS v1.37 |
| Tested on | 2026-12-30: **13/13 checks passed** |

## What it shows

Model: an `owner` is also an `editor`, an `editor` is also a `viewer`. Tuples: alice owns the roadmap, bob edits it, carol views it, dave owns the budget.

| Request | Needs | Result |
|---------|-------|--------|
| carol, bob, alice `GET /documents/roadmap` | viewer | 200 (owners and editors are viewers too) |
| dave `GET /documents/roadmap` | viewer | **403** `Denied by OpenFGA` |
| dave `GET /documents/budget` | viewer | 200 |
| `GET` without `x-subject` | | **403** |
| carol `PUT` / bob `PUT` the roadmap | editor | **403** / 200 |
| bob `DELETE` / alice `DELETE` the roadmap | owner | **403** / 200 |
| write tuple `user:dave viewer document:roadmap`, then dave `GET` | | 200 right away; after deleting the tuple, **403** again |

## How it works

```
client ──► Envoy (filter openfga) ── Check(user:dave, viewer, document:roadmap) ──► cluster "openfga" ──► OpenFGA
                │ allowed?                                                        (EnvoyPatchPolicy)
                ▼
           echo backend
```

1. **The check.** For each request the filter asks OpenFGA: does `user:<x-subject>` have `<relation>` on `document:<path segment 1>`?
   `user` and `object` are value sources (`header`, `path_segment`, `query_param` or a fixed `value`, with an optional `prefix`).
   The `rules` pick the relation: the first rule whose `match.headers` match wins (`":method": GET` → `viewer`, `DELETE` → `owner`), and the last rule is the catch-all (`editor`).
2. **Reaching OpenFGA.** The filter names its upstream by **Envoy cluster name** (`cluster: openfga`). Gateway API only creates clusters for routes, and a route would publish OpenFGA's API on the Gateway.
   [`platform/openfga-cluster.yaml`](platform/openfga-cluster.yaml) adds a private cluster with an `EnvoyPatchPolicy` (JSON patch `add` of a `Cluster`), which TEG enables in its config.
3. **Setup.** [`setup.sh`](setup.sh) deploys OpenFGA ([`openfga.yaml`](openfga.yaml), ClusterIP only), creates the store, the authorization model and the tuples over a port-forward, applies the patch, and applies the app with the store ID filled in.

## Files

| File | Purpose |
|------|---------|
| [`openfga.yaml`](openfga.yaml) | OpenFGA server in namespace `openfga` (in-memory, demo only) |
| [`setup.sh`](setup.sh) | Store, model, tuples; applies the patch and the app |
| [`platform/openfga-cluster.yaml`](platform/openfga-cluster.yaml) | EnvoyPatchPolicy: Envoy cluster `openfga` on Gateway `eg` |
| [`app.yaml`](app.yaml) | Namespace `openfga-demo`, echo backend, HTTPRoute, the openfga policy (`__STORE_ID__` filled in by `setup.sh`) |
| [`test.sh`](test.sh) | Automated checks, including a live tuple write |

## Prerequisites

TEG enterprise edition and the platform build (`kubectl apply -k scenarios/00-quickstart`). Local `curl` and `jq`.

## Deploy

```bash
./scenarios/21-openfga-authz/setup.sh
```

## Test

```bash
./scenarios/21-openfga-authz/test.sh
```

## Results

Recorded on 2026-12-30 on TEG with `./scenarios/21-openfga-authz/test.sh`. `$GW` is the Gateway's load balancer address.

```
0. OpenFGA, the private Envoy cluster and the policy

    # OpenFGA server (in-memory store, ClusterIP only)
    $ kubectl -n openfga get deploy,svc openfga
    | NAME                      READY   UP-TO-DATE   AVAILABLE   AGE
    | deployment.apps/openfga   1/1     1            1           44m
    | 
    | NAME              TYPE        CLUSTER-IP       EXTERNAL-IP   PORT(S)    AGE
    | service/openfga   ClusterIP   10.100.120.124   <none>        8080/TCP   44m

    # Cluster 'openfga' added to Gateway eg's Envoy by an EnvoyPatchPolicy
    $ kubectl -n platform get envoypatchpolicy openfga-cluster -o 'jsonpath={"Accepted="}{.status.ancestors[0].conditions[?(@.type=="Accepted")].status}{"  Programmed="}{.status.ancestors[0].conditions[?(@.type=="Programmed")].status}'
    | Accepted=True  Programmed=True
  PASS patch programmed (got True)

    # Relationship tuples in store 'docs'
    $ curl -X POST 'localhost:18081/stores/$STORE/read' | jq '.tuples[].key'
    | user:alice owner document:roadmap
    | user:bob editor document:roadmap
    | user:carol viewer document:roadmap
    | user:dave owner document:budget

    # Policy on the route
    $ kubectl -n openfga-demo get envoyextensionpolicy openfga-authz -o 'jsonpath={.spec.dynamicModule[0].filterName}{"  cluster="}{.spec.dynamicModule[0].config.cluster}{"  Accepted="}{.status.ancestors[0].conditions[?(@.type=="Accepted")].status}'
    | openfga  cluster=openfga  Accepted=True

1. GET needs 'viewer' (owners and editors are viewers too)
    $ curl -H "x-subject: carol" -o /dev/null -w "%{http_code}" https://openfga.api-gateway.demo/documents/roadmap
  PASS carol (viewer) GET roadmap (got 200)
    $ curl -H "x-subject: bob" -o /dev/null -w "%{http_code}" https://openfga.api-gateway.demo/documents/roadmap
  PASS bob (editor) GET roadmap (got 200)
    $ curl -H "x-subject: alice" -o /dev/null -w "%{http_code}" https://openfga.api-gateway.demo/documents/roadmap
  PASS alice (owner) GET roadmap (got 200)

    # dave has no relation to the roadmap:
    # dave reads the roadmap
    $ curl -H "x-subject: dave" https://openfga.api-gateway.demo/documents/roadmap
    | Denied by OpenFGA
    |  [403]
    $ curl -H "x-subject: dave" -o /dev/null -w "%{http_code}" https://openfga.api-gateway.demo/documents/roadmap
  PASS dave GET roadmap (got 403)
    $ curl -H "x-subject: dave" -o /dev/null -w "%{http_code}" https://openfga.api-gateway.demo/documents/budget
  PASS dave (owner) GET budget (got 200)

    # No identity at all
    $ curl -o /dev/null -w "%{http_code}" https://openfga.api-gateway.demo/documents/roadmap
  PASS GET without x-subject (got 403)

2. PUT needs 'editor', DELETE needs 'owner'
    $ curl -X PUT -H "x-subject: carol" -o /dev/null -w "%{http_code}" https://openfga.api-gateway.demo/documents/roadmap
  PASS carol (viewer) PUT roadmap (got 403)
    $ curl -X PUT -H "x-subject: bob" -o /dev/null -w "%{http_code}" https://openfga.api-gateway.demo/documents/roadmap
  PASS bob (editor) PUT roadmap (got 200)
    $ curl -X DELETE -H "x-subject: bob" -o /dev/null -w "%{http_code}" https://openfga.api-gateway.demo/documents/roadmap
  PASS bob (editor) DELETE roadmap (got 403)
    $ curl -X DELETE -H "x-subject: alice" -o /dev/null -w "%{http_code}" https://openfga.api-gateway.demo/documents/roadmap
  PASS alice (owner) DELETE roadmap (got 200)

3. Permissions change at runtime: write a tuple, no redeploy

    # Share the roadmap with dave as viewer
    $ curl -X POST 'localhost:18081/stores/$STORE/write' -d '{"writes": {"tuple_keys": [{"user": "user:dave", "relation": "viewer", "object": "document:roadmap"}]}}'
    | 200
    $ curl -H "x-subject: dave" -o /dev/null -w "%{http_code}" https://openfga.api-gateway.demo/documents/roadmap
  PASS dave GET roadmap after the grant (got 200)
    | 200

    # Take it back
    $ curl -H "x-subject: dave" -o /dev/null -w "%{http_code}" https://openfga.api-gateway.demo/documents/roadmap
  PASS dave GET roadmap after the revoke (got 403)

13 passed, 0 failed
```

## Notes

- **`relation` is a value source, not a string.** `relation: viewer` made Envoy reject the whole listener update (`cannot unmarshal string into ... openfga.valueSource`); it must be `relation: {value: viewer}`. Found during this build, which is why new composer configs are now tried on Gateway `eg-waf` first.
- **Every request is a call to OpenFGA** (2 s timeout here). If OpenFGA is unreachable the filter answers 502, unless `fail_open: true`. Run OpenFGA with a real datastore and more than one replica in production; the in-memory store loses all tuples on restart (re-run `setup.sh`).
- **Pin the model** with `authorization_model_id` in production. Without it the filter uses the latest model and logs a warning.
- **Identity from a header is for the demo.** Put JWT validation in front and take `user` from a header the Gateway sets from a claim.

## Clean up

```bash
kubectl delete -f scenarios/21-openfga-authz/app.yaml -f scenarios/21-openfga-authz/platform/openfga-cluster.yaml
kubectl delete -f scenarios/21-openfga-authz/openfga.yaml
```
