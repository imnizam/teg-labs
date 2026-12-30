#!/usr/bin/env bash
# Scenario 06 - header manipulation: automated checks.
set -uo pipefail
cd "$(dirname "$0")"; . ../common/lib.sh
H=headers.api-gateway.demo
# reqh NAME [curl args] -> value(s) of request header NAME as the backend received it
#   (go-httpbin /headers echoes the request headers it got)
reqh() { local n="$1"; shift; hcurl $H /headers "$@" | jq -r --arg n "$n" '.headers[$n] // ["<absent>"] | join(",")'; }
# resph NAME -> value of response header NAME in $RESP (headers the client received)
resph() { echo "$RESP" | awk -v n="$(echo "$1" | tr A-Z a-z)" -F': ' 'tolower($1)==n{print $2; f=1} END{if(!f) print "<absent>"}'; }

step "1. Request headers (what the backend receives)"
note "all headers the backend received for a request carrying X-Gateway, X-Tenant, X-Debug, X-Internal-Token, X-Custom:"
why "Send headers that the policy adds, sets and removes; show what arrives"
ALL=$(hcurl $H /headers -H 'X-Gateway: client' -H 'X-Tenant: evil-corp' -H 'X-Debug: true' -H 'X-Internal-Token: s3cr3t' -H 'X-Custom: hello')
show "$(echo "$ALL" | jq -r '.headers | to_entries[] | select(.key|test("^X-(Gateway|Tenant|Debug|Internal|Custom)")) | "\(.key): \(.value|join(","))"')"
why "No X-Gateway from the client: the gateway adds it"
check "add: X-Gateway added"                        envoy-gateway "$(reqh X-Gateway)"
why "Client sends X-Gateway: the gateway appends its own value"
check "add: client's X-Gateway kept, gateway's appended" "client,envoy-gateway" "$(reqh X-Gateway -H 'X-Gateway: client')"
why "No X-Tenant from the client: the gateway sets it"
check "set: X-Tenant added when missing"            acme "$(reqh X-Tenant)"
why "Client sends a fake X-Tenant"
check "set: client's X-Tenant overwritten"          acme "$(reqh X-Tenant -H 'X-Tenant: evil-corp')"
why "Client sends X-Debug"
check "remove: X-Debug stripped"                    "<absent>" "$(reqh X-Debug -H 'X-Debug: true')"
why "Client sends X-Internal-Token"
check "remove: X-Internal-Token stripped"           "<absent>" "$(reqh X-Internal-Token -H 'X-Internal-Token: s3cr3t')"
why "An unrelated client header"
check "other client headers pass through"           hello "$(reqh X-Custom -H 'X-Custom: hello')"

step "2. Response headers (what the client receives)"
# go-httpbin /response-headers?K=V makes the backend send header K: V
Q='X-Powered-By=PHP%2F5.6&X-Backend-Version=1.4.2&X-Frame-Options=SAMEORIGIN&X-App=demo'
note "the backend sends X-Powered-By, X-Backend-Version, X-Frame-Options: SAMEORIGIN, X-App; the client receives:"
why "Make the backend send these response headers; show what the client gets"
RESP=$(hcurl $H "/response-headers?$Q" -o /dev/null -D - | tr -d '\r')
show "$(echo "$RESP" | grep -iE '^(HTTP/|x-|strict-transport)')" 10
check "add: Strict-Transport-Security added" "max-age=31536000; includeSubDomains" "$(resph Strict-Transport-Security)"
check "set: backend's X-Frame-Options overwritten" DENY "$(resph X-Frame-Options)"
check "remove: X-Powered-By hidden"        "<absent>" "$(resph X-Powered-By)"
check "remove: X-Backend-Version hidden"   "<absent>" "$(resph X-Backend-Version)"
check "other backend headers pass through" demo "$(resph X-App)"

summary
