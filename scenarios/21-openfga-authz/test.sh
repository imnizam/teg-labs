#!/usr/bin/env bash
# Scenario 21 - Relationship-based authorization with OpenFGA (composer openfga): automated checks.
set -uo pipefail
cd "$(dirname "$0")"; . ../common/lib.sh
H=openfga.api-gateway.demo
as() { local u="$1"; shift; code $H "$@" -H "x-subject: $u"; }

PORT=18081
kubectl -n openfga port-forward svc/openfga "${PORT}:8080" >/dev/null 2>&1 & PF=$!
trap 'kill $PF 2>/dev/null' EXIT
sleep 3
STORE=$(curl -s "localhost:${PORT}/stores" | jq -r '.stores[] | select(.name=="docs") | .id' | head -1)
tuple() {  # tuple write|delete USER RELATION OBJECT
  curl -s -o /dev/null -w '%{http_code}' -H 'content-type: application/json' -X POST "localhost:${PORT}/stores/${STORE}/write" \
    -d "{\"$1s\": {\"tuple_keys\": [{\"user\": \"$2\", \"relation\": \"$3\", \"object\": \"$4\"}]}}"
}
MASK_VARS="STORE"

step "0. OpenFGA, the private Envoy cluster and the policy"
why "OpenFGA server (in-memory store, ClusterIP only)"
run kubectl -n openfga get deploy,svc openfga
why "Cluster 'openfga' added to Gateway eg's Envoy by an EnvoyPatchPolicy"
run kubectl -n platform get envoypatchpolicy openfga-cluster -o jsonpath='{"Accepted="}{.status.ancestors[0].conditions[?(@.type=="Accepted")].status}{"  Programmed="}{.status.ancestors[0].conditions[?(@.type=="Programmed")].status}'
check "patch programmed" True "$(kubectl -n platform get envoypatchpolicy openfga-cluster -o jsonpath='{.status.ancestors[0].conditions[?(@.type=="Programmed")].status}')"
why "Relationship tuples in store 'docs'"
cmd curl -X POST "localhost:${PORT}/stores/\$STORE/read" "| jq '.tuples[].key'"
show "$(curl -s -X POST -H 'content-type: application/json' "localhost:${PORT}/stores/${STORE}/read" -d '{}' | jq -r '.tuples[].key | "\(.user) \(.relation) \(.object)"' | sort)"
why "Policy on the route"
run kubectl -n openfga-demo get envoyextensionpolicy openfga-authz -o jsonpath='{.spec.dynamicModule[0].filterName}{"  cluster="}{.spec.dynamicModule[0].config.cluster}{"  Accepted="}{.status.ancestors[0].conditions[?(@.type=="Accepted")].status}'

step "1. GET needs 'viewer' (owners and editors are viewers too)"
check "carol (viewer) GET roadmap"  200 "$(as carol /documents/roadmap)"
check "bob (editor) GET roadmap"    200 "$(as bob /documents/roadmap)"
check "alice (owner) GET roadmap"   200 "$(as alice /documents/roadmap)"
note "dave has no relation to the roadmap:"
why "dave reads the roadmap"
cmd curl -H 'x-subject: dave' "https://$H/documents/roadmap"
show "$(_hcurl $H /documents/roadmap -H 'x-subject: dave' -w ' [%{http_code}]')"
check "dave GET roadmap"            403 "$(as dave /documents/roadmap)"
check "dave (owner) GET budget"     200 "$(as dave /documents/budget)"
why "No identity at all"
check "GET without x-subject"       403 "$(code $H /documents/roadmap)"

step "2. PUT needs 'editor', DELETE needs 'owner'"
check "carol (viewer) PUT roadmap"   403 "$(as carol /documents/roadmap -X PUT)"
check "bob (editor) PUT roadmap"     200 "$(as bob /documents/roadmap -X PUT)"
check "bob (editor) DELETE roadmap"  403 "$(as bob /documents/roadmap -X DELETE)"
check "alice (owner) DELETE roadmap" 200 "$(as alice /documents/roadmap -X DELETE)"

step "3. Permissions change at runtime: write a tuple, no redeploy"
why "Share the roadmap with dave as viewer"
cmd curl -X POST "localhost:${PORT}/stores/\$STORE/write" -d '{"writes": {"tuple_keys": [{"user": "user:dave", "relation": "viewer", "object": "document:roadmap"}]}}'
show "$(tuple write user:dave viewer document:roadmap)"
check "dave GET roadmap after the grant" 200 "$(as dave /documents/roadmap)"
why "Take it back"
show "$(tuple delete user:dave viewer document:roadmap)"
check "dave GET roadmap after the revoke" 403 "$(as dave /documents/roadmap)"

summary
