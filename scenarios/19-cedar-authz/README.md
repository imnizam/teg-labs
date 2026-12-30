# 19 – Authorization with Cedar policies inside Envoy

`cedar.api-gateway.demo` is protected by **Cedar** policies (the policy language behind Amazon Verified Permissions), evaluated inside Envoy.
Group membership comes from a Cedar entities file that TEG auto-mount delivers to the Envoy pods.

TEG feature: the `cedar-auth` filter of TEG's built-in `composer` module.

## Tested with

| Component | Version |
|-----------|---------|
| TEG | Tetrate Enterprise Gateway for Envoy v1.10.1.3, enterprise edition (chart `teg-envoy-gateway-helm` v1.10.1, Envoy Gateway v1.10.1 inside) |
| Envoy proxy | v1.40.2 (TEG image `envoy:distroless-v1.10.1.1`) |
| Extension | composer filter `cedar-auth` (built into the TEG Envoy image) |
| Kubernetes | Amazon EKS v1.37 |
| Tested on | 2026-12-30: **11/11 checks passed** |

## What it shows

Users: alice is in `admins` (and through it in `editors`), bob is in `editors`, carol is in no group.

| Request | Decision |
|---------|----------|
| `GET /docs` without `x-subject` | **403** (no principal) |
| carol `GET /docs` (also with `?page=2`) | 200: everyone may read |
| carol `POST /docs` | **403**, body `Denied by Cedar policy` |
| bob `POST /docs` | 200: editors may create |
| bob `DELETE /docs/1` | **403** |
| alice `DELETE /docs/1`, `POST /docs` | 200: admins may do anything |
| bob `GET /audit` | 200 |
| alice `DELETE /audit` | **403**: the `forbid` rule beats the admins' `permit` |

## How it works

For each request the filter builds a Cedar request:

| Cedar | From | Example |
|-------|------|---------|
| principal | `principal_type` + the `principal_id_header` value | `User::"bob"` |
| action | `action_type` (default `Action`) + HTTP method | `Action::"POST"` |
| resource | `resource_type` (default `Resource`) + path without query string | `Resource::"/docs"` |

The policies (inline in [`app.yaml`](app.yaml)):

```cedar
permit (principal, action == Action::"GET", resource);
permit (principal in Group::"editors", action == Action::"POST", resource == Resource::"/docs");
permit (principal in Group::"admins", action, resource);
forbid (principal, action, resource == Resource::"/audit") unless { action == Action::"GET" };
```

Cedar denies by default, and a matching `forbid` always wins over any `permit`.
`principal in Group::"editors"` is resolved through the entities file (`entities_file`), a ConfigMap in `platform` mounted by TEG auto-mount. Groups can be nested: `admins` is a member of `editors`.

## Files

| File | Purpose |
|------|---------|
| [`app.yaml`](app.yaml) | Namespace `cedar-demo`, entities ConfigMap (auto-mount, in `platform`), echo backend, HTTPRoute, Cedar policy |
| [`test.sh`](test.sh) | Automated checks |

## Prerequisites

TEG enterprise edition (composer in the Envoy image) and the platform build (`kubectl apply -k scenarios/00-quickstart`).

## Deploy

```bash
kubectl apply -f scenarios/19-cedar-authz/app.yaml
kubectl -n platform rollout status deploy/eg      # the auto-mount adds a volume: Envoy pods roll
```

## Test

```bash
./scenarios/19-cedar-authz/test.sh
```

## Results

Recorded on 2026-12-30 on TEG with `./scenarios/19-cedar-authz/test.sh`. `$GW` is the Gateway's load balancer address.

```
0. Policy accepted, entities auto-mounted

    # Which dynamic modules does TEG load into every Envoy (fleet config)?
    $ kubectl -n envoy-gateway-system get configmap envoy-gateway-config | grep -A6 dynamicModules
    | composer 

    # Cedar policy on the route
    $ kubectl -n cedar-demo get envoyextensionpolicy cedar-authz -o 'jsonpath={.spec.dynamicModule[0].filterName}{"  principal: "}{.spec.dynamicModule[0].config.principal_type}{" from header "}{.spec.dynamicModule[0].config.principal_id_header}{"  Accepted="}{.status.ancestors[0].conditions[?(@.type=="Accepted")].status}'
    | cedar-auth  principal: User from header x-subject  Accepted=True

    # Entities file (group membership) mounted into Envoy by TEG auto-mount
    $ kubectl -n platform get deploy eg -o 'jsonpath={range .spec.template.spec.volumes[?(@.configMap.name=="cedar-entities")]}{.name}{" <- configmap "}{.configMap.name}{end}'
    | teg-auto-mount-27015635ae34 <- configmap cedar-entities
  PASS entities ConfigMap mounted (got cedar-entities)

1. Reading: every identified user

    # No principal at all
    $ curl -o /dev/null -w "%{http_code}" https://cedar.api-gateway.demo/docs
  PASS GET /docs without x-subject (got 403)

    # carol (no group) reads
    $ curl -H "x-subject: carol" -o /dev/null -w "%{http_code}" https://cedar.api-gateway.demo/docs
  PASS carol GET /docs (got 200)

    # The query string is not part of the resource
    $ curl -H "x-subject: carol" -o /dev/null -w "%{http_code}" "https://cedar.api-gateway.demo/docs?page=2"
  PASS carol GET /docs?page=2 (got 200)

2. Writing: groups from the entities file

    # denied requests get the configured deny_body:
    # carol (no group) tries to create a document
    $ curl -X POST -H "x-subject: carol" https://cedar.api-gateway.demo/docs
    | Denied by Cedar policy
    |  [403]
    $ curl -X POST -H "x-subject: carol" -o /dev/null -w "%{http_code}" https://cedar.api-gateway.demo/docs
  PASS carol POST /docs (got 403)

    # bob is an editor
    $ curl -X POST -H "x-subject: bob" -o /dev/null -w "%{http_code}" https://cedar.api-gateway.demo/docs
  PASS bob POST /docs (got 200)

    # Editors can't delete
    $ curl -X DELETE -H "x-subject: bob" -o /dev/null -w "%{http_code}" https://cedar.api-gateway.demo/docs/1
  PASS bob DELETE /docs/1 (got 403)

    # alice is an admin (and, through the group hierarchy, an editor)
    $ curl -X DELETE -H "x-subject: alice" -o /dev/null -w "%{http_code}" https://cedar.api-gateway.demo/docs/1
  PASS alice DELETE /docs/1 (got 200)
    $ curl -X POST -H "x-subject: alice" -o /dev/null -w "%{http_code}" https://cedar.api-gateway.demo/docs
  PASS alice POST /docs (got 200)

3. forbid beats permit

    # Anyone may read the audit log
    $ curl -H "x-subject: bob" -o /dev/null -w "%{http_code}" https://cedar.api-gateway.demo/audit
  PASS bob GET /audit (got 200)

    # Even an admin may not change it: the forbid rule wins over 'admins may do anything'
    $ curl -X DELETE -H "x-subject: alice" -o /dev/null -w "%{http_code}" https://cedar.api-gateway.demo/audit
  PASS alice DELETE /audit (got 403)

11 passed, 0 failed
```

## Notes

- **No principal gets the filter's own 403** (`Forbidden`), not the configured `deny_body`.
- **Cedar or OPA?** Cedar policies are short, analyzable and default-deny, with `forbid` overriding `permit`; good for permissions an auditor reads. OPA ([18](../18-opa-authz)) is more general (any input, the request body, custom response). Both run in-process in TEG.
- **Entities change without a policy change.** Editing the ConfigMap changes group membership; the policy stays the same. For memberships that change often, see OpenFGA ([21](../21-openfga-authz)).
- **Identity from a header is for the demo.** Put JWT validation in front and use a header the Gateway sets from a claim. Don't use `x-user` on this Gateway (see [18](../18-opa-authz/README.md#notes)).

## Clean up

```bash
kubectl delete -f scenarios/19-cedar-authz/app.yaml
```
