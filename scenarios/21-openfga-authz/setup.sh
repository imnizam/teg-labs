#!/usr/bin/env bash
# Scenario 21: deploy OpenFGA, create a store, the authorization model and the
# relationship tuples, then apply the app with the store ID filled in.
# Safe to re-run: it reuses the store named "docs" if it exists.
set -euo pipefail
cd "$(dirname "$0")"
PORT="${PORT:-18084}"   # not 18080: scenario 03's test uses it

kubectl apply -f openfga.yaml >/dev/null
kubectl -n openfga rollout status deploy/openfga --timeout=180s >/dev/null
kubectl -n openfga port-forward svc/openfga "${PORT}:8080" >/dev/null 2>&1 & PF=$!
trap 'kill $PF 2>/dev/null' EXIT
for _ in $(seq 20); do curl -sf "localhost:${PORT}/healthz" >/dev/null && break; sleep 1; done
fga() { curl -sS --fail-with-body -H 'content-type: application/json' "$@"; }

STORE=$(fga "localhost:${PORT}/stores" | jq -r '.stores[] | select(.name=="docs") | .id' | head -1)
if [[ -z "${STORE}" ]]; then
  STORE=$(fga -X POST "localhost:${PORT}/stores" -d '{"name":"docs"}' | jq -r .id)
  # Model: an owner is also an editor, an editor is also a viewer.
  fga -X POST "localhost:${PORT}/stores/${STORE}/authorization-models" -d '{
    "schema_version": "1.1",
    "type_definitions": [
      {"type": "user"},
      {"type": "document",
       "relations": {
         "owner":  {"this": {}},
         "editor": {"union": {"child": [{"this": {}}, {"computedUserset": {"relation": "owner"}}]}},
         "viewer": {"union": {"child": [{"this": {}}, {"computedUserset": {"relation": "editor"}}]}}
       },
       "metadata": {"relations": {
         "owner":  {"directly_related_user_types": [{"type": "user"}]},
         "editor": {"directly_related_user_types": [{"type": "user"}]},
         "viewer": {"directly_related_user_types": [{"type": "user"}]}
       }}}
    ]}' >/dev/null
  # Who may do what: alice owns the roadmap, bob edits it, carol views it.
  # dave has no relation to it; he owns the budget.
  fga -X POST "localhost:${PORT}/stores/${STORE}/write" -d '{"writes": {"tuple_keys": [
    {"user": "user:alice", "relation": "owner",  "object": "document:roadmap"},
    {"user": "user:bob",   "relation": "editor", "object": "document:roadmap"},
    {"user": "user:carol", "relation": "viewer", "object": "document:roadmap"},
    {"user": "user:dave",  "relation": "owner",  "object": "document:budget"}
  ]}}' >/dev/null
fi
echo "OpenFGA store 'docs': ${STORE}"

kubectl apply -f platform/openfga-cluster.yaml >/dev/null
sed "s/__STORE_ID__/${STORE}/" app.yaml | kubectl apply -f -
