# 25 – AI gateway: model routing, token metrics, token budgets

`ai.api-gateway.demo` fronts two OpenAI-compatible "LLM" backends. The Gateway reads the requests and responses:
it **routes by the model named in the JSON body**, records **token usage** in Envoy's metrics, and enforces a **budget of tokens per minute** per API key (not of requests) with TEG's global rate limiter.

TEG feature: the `llm-proxy` filter of TEG's built-in `composer` module, with TEG's Redis-backed rate limiter ([05](../05-global-ratelimit)).
The backends are a 30-line mock of the Chat Completions API ([`app.yaml`](app.yaml)), so no API key or external service is needed.

## Tested with

| Component | Version |
|-----------|---------|
| TEG | Tetrate Enterprise Gateway for Envoy v1.10.1.3, enterprise edition (chart `teg-envoy-gateway-helm` v1.10.1, Envoy Gateway v1.10.1 inside) |
| Envoy proxy | v1.40.2 (TEG image `envoy:distroless-v1.10.1.1`) |
| Extension | composer filter `llm-proxy` (built into the TEG Envoy image) |
| Backends | mock OpenAI Chat Completions server, `python:3.13-alpine` |
| Kubernetes | Amazon EKS v1.37 |
| Tested on | 2026-12-30: **7/7 checks passed** |

## What it shows

| Request | Result |
|---------|--------|
| `"model": "smart-model"` | answered by backend `smart` (`x-served-by: smart`) |
| `"model": "fast-model"` or any other model | answered by backend `fast` (default rule) |
| one smart-model request of 3 prompt words (23 tokens) | Envoy counter `llm_proxy_total_tokens{kind=openai, model=smart-model}` grows by 23 |
| 30-token requests on one API key | allowed until the key's 200-token budget is spent, then **429**; another key still gets 200 |

## How it works

```
POST /v1/chat/completions {"model":"smart-model",...}
   │
   ▼ llm-proxy: model → header x-ai-model, clear route cache
   │ HTTPRoute rule: header x-ai-model = smart-model → llm-smart, otherwise llm-fast
   ▼
 backend ── response {"usage": {"total_tokens": 23}} ──► llm-proxy: metadata io.builtonenvoy.llm-proxy/total_tokens
                                                         stats  dynamicmodulescustom.llm_proxy_*{kind,model}
                                                         rate limiter: charge 23 tokens to x-api-key's bucket
```

1. **Model routing.** `llm_model_header: x-ai-model` copies the request's `model` into a header, and `clear_route_cache: true` makes Envoy choose the route again, so an ordinary HTTPRoute header match sends each model to its backend.
2. **Token metrics.** For OpenAI (`/v1/chat/completions`) and Anthropic (`/v1/messages`) traffic, the filter reads `usage` from the response and adds counters `llm_proxy_request_total`, `llm_proxy_input_tokens`, `llm_proxy_output_tokens`, `llm_proxy_total_tokens` (tagged `kind` and `model`), plus time-to-first-token and time-per-output-token histograms. Prometheus scrapes them with Envoy's other stats ([16](../16-observability)).
3. **Token budget.** The BackendTrafficPolicy rule selects a bucket per `x-api-key` (`type: Distinct`), charges nothing on the request (`cost.request: 0`), and charges the response's `total_tokens` from the filter's metadata (`cost.response.from: Metadata`).

## Files

| File | Purpose |
|------|---------|
| [`app.yaml`](app.yaml) | Namespace `ai-demo`, mock LLM (ConfigMap + 2 Deployments), HTTPRoute with model rules, `llm-proxy` policy, token budget |
| [`test.sh`](test.sh) | Automated checks (reads Envoy stats from every replica) |

## Prerequisites

TEG enterprise edition with its rate limiter (`envoy-ratelimit`, `teg-redis`) and the platform build.

## Deploy

```bash
kubectl apply -f scenarios/25-ai-gateway/app.yaml
kubectl -n ai-demo rollout status deploy/llm-fast && kubectl -n ai-demo rollout status deploy/llm-smart
```

## Test

```bash
./scenarios/25-ai-gateway/test.sh
```

By hand:

```bash
GW=$(kubectl -n platform get gateway eg -o jsonpath='{.status.addresses[0].value}')
curl -s --cacert scenarios/00-quickstart/certs/ca.crt --connect-to ai.api-gateway.demo:443:$GW:443 \
  -H 'content-type: application/json' -H 'x-api-key: team-a' \
  -d '{"model":"smart-model","messages":[{"role":"user","content":"hello"}]}' \
  https://ai.api-gateway.demo/v1/chat/completions | jq .
```

## Results

Recorded on 2026-12-30 on TEG with `./scenarios/25-ai-gateway/test.sh`. `$GW` is the Gateway's load balancer address.

```
0. Policies accepted

    # Which dynamic modules does TEG load into every Envoy (fleet config)?
    $ kubectl -n envoy-gateway-system get configmap envoy-gateway-config | grep -A6 dynamicModules
    | composer 

    # llm-proxy on the route
    $ kubectl -n ai-demo get envoyextensionpolicy llm-proxy -o 'jsonpath={.spec.dynamicModule[0].filterName}{"  model header="}{.spec.dynamicModule[0].config.llm_model_header}{"  Accepted="}{.status.ancestors[0].conditions[?(@.type=="Accepted")].status}'
    | llm-proxy  model header=x-ai-model  Accepted=True

    # Token budget: response cost taken from llm-proxy's metadata
    $ kubectl -n ai-demo get backendtrafficpolicy token-budget -o 'jsonpath={"limit "}{.spec.rateLimit.global.rules[0].limit.requests}{" per "}{.spec.rateLimit.global.rules[0].limit.unit}{", cost from "}{.spec.rateLimit.global.rules[0].cost.response.metadata.namespace}{"/"}{.spec.rateLimit.global.rules[0].cost.response.metadata.key}{"  Accepted="}{.status.ancestors[0].conditions[?(@.type=="Accepted")].status}'
    | limit 200 per Minute, cost from io.builtonenvoy.llm-proxy/total_tokens  Accepted=True

    # waiting 14 s for the next one-minute window

1. Model routing: the model in the JSON body picks the backend

    # A chat completion for smart-model
    $ curl -X POST -H "content-type: application/json" -H "x-api-key: team-1798616620" -d '{"model":"smart-model","messages":[{"role":"user","content":"hello there"}]}' https://ai.api-gateway.demo/v1/chat/completions
    | {"model":"smart-model","reply":"Hello from smart","usage":{"prompt_tokens":2,"completion_tokens":20,"total_tokens":22}}
  PASS smart-model -> smart backend (got smart)
  PASS fast-model -> fast backend (got fast)
  PASS any other model -> fast (default rule) (got fast)

2. Token usage in Envoy's metrics (per kind and model)
    | {"prompt_tokens":3,"completion_tokens":20,"total_tokens":23}

    # Envoy counter llm_proxy_total_tokens for smart-model, all replicas
    $ curl -s "localhost:19000/stats?filter=llm_proxy" "# on each Envoy replica"
    | dynamicmodulescustom.llm_proxy_input_tokens.kind.openai.model.smart-model: 11
    | dynamicmodulescustom.llm_proxy_output_tokens.kind.openai.model.smart-model: 100
    | dynamicmodulescustom.llm_proxy_request_total.kind.openai.model.smart-model: 5
    | dynamicmodulescustom.llm_proxy_total_tokens.kind.openai.model.smart-model: 111
  PASS total_tokens counter grew by 23 (got 23)

3. Token budget: 200 tokens per minute per API key

    # the budget is counted per route rule (per backend here): steps 1-2 charged 2 x 22 = 44 tokens

    # to team-1798616620 on the fast-model rule; each next request costs 30 (10 prompt words + 20)
    | 200 200 200 200 200 200 429 429 
  PASS budget runs out: last request limited (got 429)
  PASS 6 allowed (44 + 5 x 30 = 194 < 200, the 6th takes it to 224) (got 6)
  PASS other key still allowed (got 200)

7 passed, 0 failed
```

## Notes

- **The budget is counted per route rule too.** Envoy Gateway's rate-limit descriptors include the route rule, so each model rule has its own 200-token budget per key (found while testing: the first version expected a shared budget). For one budget across models, send them through one rule and route with a different mechanism.
- **The request that crosses the budget is served.** Its cost is only known from the response, so the bucket can end above the limit (224 of 200 in the test); the next request gets 429.
- **Fixed one-minute windows**, like [05](../05-global-ratelimit): the test waits for a fresh window so a run doesn't straddle the boundary.
- **Content safety.** TEG's composer also has `azure-content-safety` and `bedrock-guardrails` (prompt-injection and harmful-content checks). They need an Azure Content Safety resource or an AWS Bedrock guardrail and credentials, so they aren't part of this lab.
- **Real providers:** point the routes at the provider with an Envoy Gateway `Backend` resource and TLS, and keep the provider's API key at the Gateway rather than in every client.

## Clean up

```bash
kubectl delete -f scenarios/25-ai-gateway/app.yaml
```
