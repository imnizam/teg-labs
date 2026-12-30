#!/usr/bin/env bash
# Scenario 18 - Authorization with OPA / Rego inside Envoy (composer opa): automated checks.
set -uo pipefail
cd "$(dirname "$0")"; . ../common/lib.sh
H=opa.api-gateway.demo
J=(-H 'content-type: application/json')

step "0. The policy is accepted"
require_module composer
why "OPA policy on the route (filter opa of the composer module)"
run kubectl -n opa-demo get envoyextensionpolicy opa-authz -o jsonpath='{.spec.dynamicModule[0].filterName}{"  decision_path="}{.spec.dynamicModule[0].config.decision_path}{"  Accepted="}{.status.ancestors[0].conditions[?(@.type=="Accepted")].status}'

step "1. Identity"
why "Public path: no identity needed"
check "GET /health" 200 "$(code $H /health)"
note "no x-subject header: the policy answers with its own status, body and header"
why "Read orders without saying who you are"
RESP_HEADERS='x-authz-.*' resp $H /orders
check "GET /orders without identity" 401 "$(code $H /orders)"
why "Read orders as alice"
check "GET /orders as alice" 200 "$(code $H /orders -H 'x-subject: alice')"

step "2. Roles and request body"
why "A clerk creates a 500 order"
check "clerk, amount 500"   200 "$(code $H /orders -X POST "${J[@]}" -H 'x-subject: bob' -H 'x-role: clerk' -d '{"amount":500}')"
note "the policy reads the JSON body (with_body: true): clerks are capped at 1000"
why "The same clerk creates a 5000 order"
RESP_HEADERS='x-authz-.*' resp $H /orders -X POST "${J[@]}" -H 'x-subject: bob' -H 'x-role: clerk' -d '{"amount":5000}'
check "clerk, amount 5000"  403 "$(code $H /orders -X POST "${J[@]}" -H 'x-subject: bob' -H 'x-role: clerk' -d '{"amount":5000}')"
why "A manager creates a 5000 order"
check "manager, amount 5000" 200 "$(code $H /orders -X POST "${J[@]}" -H 'x-subject: carol' -H 'x-role: manager' -d '{"amount":5000}')"
why "A viewer (default role) can't create orders"
check "viewer, POST"        403 "$(code $H /orders -X POST "${J[@]}" -H 'x-subject: dan' -d '{"amount":5}')"
why "A clerk can't delete"
check "clerk, DELETE"       403 "$(code $H /orders/1 -X DELETE -H 'x-subject: bob' -H 'x-role: clerk')"
why "An admin can delete"
check "admin, DELETE"       200 "$(code $H /orders/1 -X DELETE -H 'x-subject: eve' -H 'x-role: admin')"

step "3. Allowed requests carry the policy's headers to the backend"
why "What the backend receives for alice (echo of the request headers)"
cmd curl -H 'x-subject: alice' "https://$H/orders" "| jq '.headers[\"X-Authz-User\"]'"
U=$(_hcurl $H /orders -H 'x-subject: alice' | jq -r '.headers["X-Authz-User"][0] // "none"')
show "$U"
check "backend sees x-authz-user" alice "$U"

summary
