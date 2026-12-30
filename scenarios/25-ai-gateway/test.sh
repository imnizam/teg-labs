#!/usr/bin/env bash
# Scenario 25 - AI gateway (composer llm-proxy): model routing, token metrics, token budget.
set -uo pipefail
cd "$(dirname "$0")"; . ../common/lib.sh
H=ai.api-gateway.demo
KEY="team-$(date +%s)"          # own token bucket for this run
# chat MODEL TEXT [curl args] - POST a chat completion
chat() { _hcurl $H /v1/chat/completions -X POST -H 'content-type: application/json' -H "x-api-key: ${KEY}" \
  -d "{\"model\":\"$1\",\"messages\":[{\"role\":\"user\",\"content\":\"$2\"}]}" "${@:3}"; }
served_by() { chat "$1" "$2" -D - -o /dev/null | tr -d '\r' | awk -F': ' 'tolower($1)=="x-served-by"{print $2}'; }

# Envoy stats of every replica of Gateway eg, summed
mapfile -t PODS < <(kubectl -n platform get pods -l gateway.envoyproxy.io/owning-gateway-name=eg -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}')
for i in "${!PODS[@]}"; do kubectl -n platform port-forward "pod/${PODS[$i]}" "$((19020 + i)):19000" >/dev/null 2>&1 & done
trap 'kill $(jobs -p) 2>/dev/null' EXIT
sleep 3
stat_sum() { local t=0 v i; for i in "${!PODS[@]}"; do v=$(curl -s --max-time 5 "localhost:$((19020 + i))/stats?filter=$1" | awk -F': ' '{s+=$2} END{print s+0}'); t=$((t + v)); done; echo $t; }

step "0. Policies accepted"
require_module composer
why "llm-proxy on the route"
run kubectl -n ai-demo get envoyextensionpolicy llm-proxy -o jsonpath='{.spec.dynamicModule[0].filterName}{"  model header="}{.spec.dynamicModule[0].config.llm_model_header}{"  Accepted="}{.status.ancestors[0].conditions[?(@.type=="Accepted")].status}'
why "Token budget: response cost taken from llm-proxy's metadata"
run kubectl -n ai-demo get backendtrafficpolicy token-budget -o jsonpath='{"limit "}{.spec.rateLimit.global.rules[0].limit.requests}{" per "}{.spec.rateLimit.global.rules[0].limit.unit}{", cost from "}{.spec.rateLimit.global.rules[0].cost.response.metadata.namespace}{"/"}{.spec.rateLimit.global.rules[0].cost.response.metadata.key}{"  Accepted="}{.status.ancestors[0].conditions[?(@.type=="Accepted")].status}'

# The budget is a fixed one-minute window from :00; steps 1-3 must run in the same one.
sec=$((10#$(date +%S))); (( sec > 30 )) && { note "waiting $((61 - sec)) s for the next one-minute window"; sleep $((61 - sec)); }

step "1. Model routing: the model in the JSON body picks the backend"
why "A chat completion for smart-model"
cmd curl -X POST -H 'content-type: application/json' -H "x-api-key: ${KEY}" -d '{"model":"smart-model","messages":[{"role":"user","content":"hello there"}]}' "https://$H/v1/chat/completions"
show "$(chat smart-model 'hello there' | jq -c '{model, reply: .choices[0].message.content, usage}')"
check "smart-model -> smart backend" smart "$(served_by smart-model 'hello there')"
check "fast-model -> fast backend"   fast  "$(served_by fast-model 'hello there')"
check "any other model -> fast (default rule)" fast "$(served_by some-other-model 'hello there')"

step "2. Token usage in Envoy's metrics (per kind and model)"
B=$(stat_sum 'llm_proxy_total_tokens.kind.openai.model.smart-model$')
why "One more smart-model request: 3 prompt words + 20 completion = 23 tokens"
show "$(chat smart-model 'one two three' | jq -c .usage)"
sleep 1
A=$(stat_sum 'llm_proxy_total_tokens.kind.openai.model.smart-model$')
why "Envoy counter llm_proxy_total_tokens for smart-model, all replicas"
cmd curl -s "localhost:19000/stats?filter=llm_proxy" '# on each Envoy replica'
show "$(curl -s "localhost:19020/stats?filter=llm_proxy_.*smart-model" | head -4)"
check "total_tokens counter grew by 23" 23 "$((A - B))"

step "3. Token budget: 200 tokens per minute per API key"
note "the budget is counted per route rule (per backend here): steps 1-2 charged 2 x 22 = 44 tokens"
note "to ${KEY} on the fast-model rule; each next request costs 30 (10 prompt words + 20)"
why "Requests of 30 tokens until the budget is spent"
R=""; for _ in $(seq 8); do R+="$(chat fast-model 'one two three four five six seven eight nine ten' -o /dev/null -w '%{http_code}') "; done
show "$R"
check "budget runs out: last request limited" 429 "$(echo $R | awk '{print $NF}')"
check "6 allowed (44 + 5 x 30 = 194 < 200, the 6th takes it to 224)" 6 "$(echo $R | tr ' ' '\n' | grep -c 200)"
why "Another API key has its own budget"
check "other key still allowed" 200 "$(KEY="other-$(date +%s)" chat fast-model hi -o /dev/null -w '%{http_code}')"

summary
