#!/usr/bin/env bash
# Scenario 19 - Authorization with Cedar inside Envoy (composer cedar-auth): automated checks.
set -uo pipefail
cd "$(dirname "$0")"; . ../common/lib.sh
H=cedar.api-gateway.demo
as() { local u="$1"; shift; code $H "$@" -H "x-subject: $u"; }

step "0. Policy accepted, entities auto-mounted"
require_module composer
why "Cedar policy on the route"
run kubectl -n cedar-demo get envoyextensionpolicy cedar-authz -o jsonpath='{.spec.dynamicModule[0].filterName}{"  principal: "}{.spec.dynamicModule[0].config.principal_type}{" from header "}{.spec.dynamicModule[0].config.principal_id_header}{"  Accepted="}{.status.ancestors[0].conditions[?(@.type=="Accepted")].status}'
why "Entities file (group membership) mounted into Envoy by TEG auto-mount"
run kubectl -n platform get deploy eg -o 'jsonpath={range .spec.template.spec.volumes[?(@.configMap.name=="cedar-entities")]}{.name}{" <- configmap "}{.configMap.name}{end}'
check "entities ConfigMap mounted" cedar-entities "$(kubectl -n platform get deploy eg -o jsonpath='{.spec.template.spec.volumes[?(@.configMap.name=="cedar-entities")].configMap.name}')"

step "1. Reading: every identified user"
why "No principal at all"
check "GET /docs without x-subject" 403 "$(code $H /docs)"
why "carol (no group) reads"
check "carol GET /docs" 200 "$(as carol /docs)"
why "The query string is not part of the resource"
check "carol GET /docs?page=2" 200 "$(as carol '/docs?page=2')"

step "2. Writing: groups from the entities file"
note "denied requests get the configured deny_body:"
why "carol (no group) tries to create a document"
cmd curl -X POST -H 'x-subject: carol' "https://$H/docs"
show "$(_hcurl $H /docs -X POST -H 'x-subject: carol' -w ' [%{http_code}]')"
check "carol POST /docs"     403 "$(as carol /docs -X POST)"
why "bob is an editor"
check "bob POST /docs"       200 "$(as bob /docs -X POST)"
why "Editors can't delete"
check "bob DELETE /docs/1"   403 "$(as bob /docs/1 -X DELETE)"
why "alice is an admin (and, through the group hierarchy, an editor)"
check "alice DELETE /docs/1" 200 "$(as alice /docs/1 -X DELETE)"
check "alice POST /docs"     200 "$(as alice /docs -X POST)"

step "3. forbid beats permit"
why "Anyone may read the audit log"
check "bob GET /audit"       200 "$(as bob /audit)"
why "Even an admin may not change it: the forbid rule wins over 'admins may do anything'"
check "alice DELETE /audit"  403 "$(as alice /audit -X DELETE)"

summary
