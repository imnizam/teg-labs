#!/usr/bin/env bash
# Scenario 17 - OpenAPI request validation (composer openapi-validator): automated checks.
set -uo pipefail
cd "$(dirname "$0")"; . ../common/lib.sh
H=openapi.api-gateway.demo
J=(-H 'content-type: application/json')
# body PATH [curl args] - status and the first line of the body
body() { _hcurl $H "$@" -o - -w '\n[%{http_code}]' | sed -n '1p;$p' | tr '\n' ' '; }

step "0. The spec is auto-mounted into Envoy and the policy is accepted"
require_module composer
why "TEG auto-mount: the labelled ConfigMap in the Envoy namespace and its targets"
run kubectl -n platform get configmap petstore-openapi -o 'jsonpath={"auto-mount="}{.metadata.labels.teg\.tetrate\.io/auto-mount}{"  scope="}{.metadata.annotations.teg\.tetrate\.io/scope}{"  targets="}{.metadata.annotations.teg\.tetrate\.io/targets}{"  items="}{.metadata.annotations.teg\.tetrate\.io/items}'
why "teg-envoy-gateway added a volume for it to the Envoy Deployment of Gateway eg"
run kubectl -n platform get deploy eg -o 'jsonpath={range .spec.template.spec.volumes[?(@.configMap.name=="petstore-openapi")]}{.name}{" <- configmap "}{.configMap.name}{end}'
check "auto-mount volume on the Envoy Deployment" petstore-openapi "$(kubectl -n platform get deploy eg -o jsonpath='{.spec.template.spec.volumes[?(@.configMap.name=="petstore-openapi")].configMap.name}')"
why "Validation policy on the route"
run kubectl -n openapi-demo get envoyextensionpolicy openapi-validation -o jsonpath='{.spec.dynamicModule[0].filterName}{"  spec: "}{.spec.dynamicModule[0].config.spec.file}{"  Accepted="}{.status.ancestors[0].conditions[?(@.type=="Accepted")].status}'

step "1. Requests that follow the spec reach the backend"
why "List pets"
check "GET /pets" 200 "$(code $H /pets)"
why "Query parameter within its range"
check "GET /pets?limit=10" 200 "$(code $H '/pets?limit=10')"
why "Integer path parameter"
check "GET /pets/42" 200 "$(code $H /pets/42)"
why "Valid JSON body"
check "POST /pets valid body" 200 "$(code $H /pets -X POST "${J[@]}" -d '{"name":"rex","species":"dog"}')"
why "DELETE with the required header"
check "DELETE /pets/1 with x-api-version: 2" 200 "$(code $H /pets/1 -X DELETE -H 'x-api-version: 2')"

step "2. Requests that break the spec are rejected at the Gateway (422)"
note "the rejection says what is wrong:"
why "Body without the required field 'species'"
cmd curl -X POST -H 'content-type: application/json' -d '{"name":"rex"}' "https://$H/pets"
show "$(body /pets -X POST "${J[@]}" -d '{"name":"rex"}')"
why "Missing required field"
check "POST missing 'species'"      422 "$(code $H /pets -X POST "${J[@]}" -d '{"name":"rex"}')"
why "Value outside the enum"
check "POST species=lion (enum)"    422 "$(code $H /pets -X POST "${J[@]}" -d '{"name":"rex","species":"lion"}')"
why "Property not in the schema (additionalProperties: false): blocks mass assignment"
check "POST extra property 'admin'" 422 "$(code $H /pets -X POST "${J[@]}" -d '{"name":"rex","species":"dog","admin":true}')"
why "Wrong content type"
check "POST text/plain body"        422 "$(code $H /pets -X POST -H 'content-type: text/plain' -d hello)"
why "Query parameter above its maximum"
check "GET /pets?limit=500"         422 "$(code $H '/pets?limit=500')"
why "Path parameter that isn't an integer"
check "GET /pets/abc"               422 "$(code $H /pets/abc)"
why "Required header missing"
check "DELETE without x-api-version" 422 "$(code $H /pets/1 -X DELETE)"
why "Method the spec doesn't define for this path"
check "PUT /pets"                   422 "$(code $H /pets -X PUT)"
why "Path the spec doesn't define (allow_unmatched_paths is false)"
cmd curl "https://$H/admin"
show "$(body /admin)"
check "GET /admin (not in spec)"    422 "$(code $H /admin)"

step "3. Body size limit (max_body_bytes: 65536)"
BIG=$(mktemp); python3 -c 'import json; print(json.dumps({"name":"x","species":"dog","pad":"a"*70000}))' > "$BIG"
why "A 70 KB JSON body"
check "POST 70 KB body" 413 "$(code $H /pets -X POST "${J[@]}" --data-binary @"$BIG")"
rm -f "$BIG"

summary
