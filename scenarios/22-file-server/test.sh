#!/usr/bin/env bash
# Scenario 22 - Static files served by Envoy (composer file-server): automated checks.
set -uo pipefail
cd "$(dirname "$0")"; . ../common/lib.sh
H=files.api-gateway.demo
ctype() { _hcurl $H "$1" -o /dev/null -w '%{content_type}'; }

step "0. Files auto-mounted into Envoy, policy accepted"
require_module composer
why "ConfigMap site-files mounted into the Envoy pods of Gateway eg by TEG auto-mount"
run kubectl -n platform get deploy eg -o 'jsonpath={range .spec.template.spec.volumes[?(@.configMap.name=="site-files")]}{.name}{" <- configmap "}{.configMap.name}{end}'
check "site-files mounted" site-files "$(kubectl -n platform get deploy eg -o jsonpath='{.spec.template.spec.volumes[?(@.configMap.name=="site-files")].configMap.name}')"
why "file-server policy on the /site route"
run kubectl -n files-demo get envoyextensionpolicy file-server -o jsonpath='{.spec.dynamicModule[0].filterName}{"  "}{.spec.dynamicModule[0].config.path_mappings[0].request_path_prefix}{" -> "}{.spec.dynamicModule[0].config.path_mappings[0].file_path_prefix}{"  Accepted="}{.status.ancestors[0].conditions[?(@.type=="Accepted")].status}'

step "1. Envoy serves the files"
why "/site/ returns the directory index (index.html)"
RESP_HEADERS='content-type' resp $H /site/
check "GET /site/ (index)" 200 "$(code $H /site/)"
check "index content type" "text/html; charset=utf-8" "$(ctype /site/)"
why "Stylesheet, JSON and YAML with their own content types"
check "style.css"   text/css         "$(ctype /site/style.css)"
check "status.json" application/json "$(ctype /site/status.json)"
check "openapi.yaml" application/yaml "$(ctype /site/openapi.yaml)"
why "The JSON file's content"
cmd curl "https://$H/site/status.json"
J=$(_hcurl $H /site/status.json); show "$J"
check "status.json served by Envoy" "envoy file-server" "$(echo "$J" | jq -r .served_by)"
why "No backend pod was involved: the echo backend would have answered with its JSON echo"
check "no backend echo in the reply" no "$(echo "$J" | jq -e .pod >/dev/null 2>&1 && echo yes || echo no)"

step "2. HTTP details"
why "Missing file"
check "GET /site/missing.txt" 404 "$(code $H /site/missing.txt)"
why "Range request: first 15 bytes"
check "Range: bytes=0-14" 206 "$(code $H /site/index.html -H 'Range: bytes=0-14')"
why "HEAD"
check "HEAD /site/status.json" 200 "$(code $H /site/status.json -I)"
why "Path traversal attempt, sent as-is (curl would normally clean up ../)"
check "GET /site/../../../etc/passwd" 404 "$(code $H '/site/../../../../etc/passwd' --path-as-is)"

step "3. Other paths still go to the API backend"
why "/api/hello is a normal route to the echo backend"
check "GET /api/hello reaches the backend" echo "$(_hcurl $H /api/hello | jq -r '.pod | split("-")[0]')"

summary
