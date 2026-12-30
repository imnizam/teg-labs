#!/usr/bin/env bash
# Scenario 16 - observability: metrics, logs, traces and the Grafana dashboard.
# Sends tagged requests through the Gateway, then finds them in Prometheus,
# Tempo and Loki, and checks that every dashboard query returns live data.
set -uo pipefail
cd "$(dirname "$0")"; . ../common/lib.sh
H=obs.api-gateway.demo
RUN=obs-$RANDOM
N=monitoring

step "0. Observability stack and Envoy telemetry config"
why "Pods of the add-ons chart (Prometheus, Grafana, Tempo, Loki, Fluent Bit, OTel Collector)"
run kubectl -n $N get pods -o custom-columns=POD:.metadata.name,READY:.status.containerStatuses[0].ready
why "Telemetry section of the shared EnvoyProxy (platform component)"
run kubectl -n platform get envoyproxy eg-proxy -o jsonpath='{"tracing: "}{.spec.telemetry.tracing.provider.type}{" -> "}{.spec.telemetry.tracing.provider.backendRefs[0].name}{" sampling "}{.spec.telemetry.tracing.samplingRate}{"%\naccess log sinks: "}{.spec.telemetry.accessLog.settings[0].sinks[*].type}{"\nmetrics: prometheus, virtual-host stats="}{.spec.telemetry.metrics.enableVirtualHostStats}'
why "Reach Prometheus, Tempo, Loki and Grafana on localhost"
for s in "prometheus 19090:80" "tempo 13100:3100" "loki 13101:3100" "grafana 13000:80"; do
  set -- $s; cmd kubectl -n $N port-forward svc/$1 $2 '&'
  kubectl -n $N port-forward svc/$1 $2 >/dev/null 2>&1 & PFS="${PFS:-} $!"
done
trap 'kill $PFS 2>/dev/null' EXIT
sleep 4
PW=$(kubectl -n $N get secret grafana-admin -o jsonpath='{.data.password}' | base64 -d)
MASK_VARS="PW"
prom() { curl -s localhost:19090/api/v1/query --data-urlencode "query=$1"; }

step "1. Send tagged traffic"
why "20 requests to /anything/$RUN and 5 to /status/503?tag=$RUN"
cmd for i in 1..20: curl "https://$H/anything/$RUN"
for _ in $(seq 20); do QUIET=1 code $H /anything/$RUN >/dev/null; done
cmd for i in 1..5: curl "https://$H/status/503?tag=$RUN"
for _ in $(seq 5); do QUIET=1 code $H "/status/503?tag=$RUN" >/dev/null; done
note "a traffic generator in obs-demo also sends about 5 requests/s all the time"

step "2. Metrics (Prometheus scrapes Envoy's :19001/stats/prometheus)"
why "Both Envoy pods of the shared Gateway are scrape targets"
cmd curl -s localhost:19090/api/v1/targets "| jq '.data.activeTargets[] | select(.labels.pod|test(\"^eg-[^l]\"))'"
T=$(curl -s localhost:19090/api/v1/targets | jq -r '.data.activeTargets[] | select((.labels.pod // "")|test("^eg-[0-9a-f]+-")) | "\(.labels.pod) \(.health)"')
show "$T"
check "Envoy targets up" 2 "$(echo "$T" | grep -c ' up$')"
why "Request rate per status class for the obs-demo route"
Q='sum by (envoy_response_code_class) (rate(envoy_cluster_upstream_rq_xx{envoy_cluster_name=~"httproute/obs-demo/.*"}[1m]))'
cmd curl -s localhost:19090/api/v1/query --data-urlencode "query=$Q"
OUT=$(prom "$Q" | jq -r '.data.result[] | "\(.metric.envoy_response_code_class)xx \(.value[1] | tonumber * 100 | round / 100) req/s"' | sort)
show "$OUT"
check "2xx and 5xx series present" "2xx 5xx" "$(echo "$OUT" | grep -oE '^[25]xx' | sort -u | xargs)"
why "p95 upstream latency for the route (histogram)"
Q='histogram_quantile(0.95, sum by (le) (rate(envoy_cluster_upstream_rq_time_bucket{envoy_cluster_name=~"httproute/obs-demo/.*"}[5m])))'
P95=$(prom "$Q" | jq -r '.data.result[0].value[1] // "none"')
show "p95 = ${P95} ms"
check "latency histogram has data" yes "$([[ "$P95" != none && "$P95" != NaN ]] && echo yes || echo no)"

step "3. Traces (Envoy -> OTLP -> OTel Collector -> Tempo)"
TQL="{ span.http.url =~ \".*$RUN.*\" }"
why "Search Tempo with TraceQL for this run's requests (retried while Tempo ingests)"
cmd curl -s localhost:13100/api/search --data-urlencode "q=$TQL"
for _ in $(seq 12); do
  TR=$(curl -s -G localhost:13100/api/search --data-urlencode "q=$TQL" --data-urlencode limit=50 \
        --data-urlencode start=$(( $(date +%s) - 900 )) --data-urlencode end=$(( $(date +%s) + 60 )))
  [[ $(echo "$TR" | jq '.traces | length') -ge 20 ]] && break; sleep 5
done
show "$(echo "$TR" | jq -r '.traces[:3][] | "\(.traceID) \(.rootServiceName) \(.rootTraceName) \(.durationMs // 0)ms"'; echo "... $(echo "$TR" | jq '.traces | length') traces")"
check "traces found for the tagged requests" yes "$([[ $(echo "$TR" | jq '.traces | length') -ge 20 ]] && echo yes || echo "no ($(echo "$TR" | jq '.traces | length'))")"
TID=$(echo "$TR" | jq -r '.traces[0].traceID')
why "Fetch one trace: span attributes recorded by Envoy"
cmd curl -s localhost:13100/api/traces/$TID
SPAN=$(curl -s localhost:13100/api/traces/$TID | jq -c '[.batches[].scopeSpans[].spans[].attributes[] | {(.key): (.value.stringValue // .value.intValue)}] | add')
show "$(echo "$SPAN" | jq -c '{"http.method", "http.url", "http.status_code", "http.protocol", "upstream_cluster", "k8s.cluster.name"}')"
check "span carries the upstream cluster" "httproute/obs-demo/httpbin/rule/0" "$(echo "$SPAN" | jq -r '.upstream_cluster')"

step "4. Access logs (Envoy -> OTLP -> OTel Collector -> Loki)"
LQ="{exporter=\"OTLP\", service_name=\"envoy\"} | x_envoy_origin_path=\"/anything/$RUN\""
why "LogQL query for this run's requests"
cmd curl -s localhost:13101/loki/api/v1/query_range --data-urlencode "query=$LQ"
for _ in $(seq 12); do
  LG=$(curl -s -G localhost:13101/loki/api/v1/query_range --data-urlencode "query=$LQ" --data-urlencode limit=100 \
        --data-urlencode start=$(( $(date +%s) - 900 ))000000000)
  [[ $(echo "$LG" | jq '[.data.result[].values[]] | length') -ge 20 ]] && break; sleep 5
done
show "$(echo "$LG" | jq -c '.data.result[0].stream | {response_code, method, x_envoy_origin_path, protocol, duration, upstream_host, trace_id}')"
check "20 access-log entries in Loki" 20 "$(echo "$LG" | jq '[.data.result[].values[]] | length')"
why "Correlation: the trace_id in a log entry is a trace in Tempo"
LTID=$(echo "$LG" | jq -r '.data.result[0].stream.trace_id')
check "log's trace_id found in Tempo" 200 "$(curl -s -o /dev/null -w '%{http_code}' localhost:13100/api/traces/$LTID)"

step "5. Grafana: the running dashboard"
why "Dashboards provisioned in Grafana (lab dashboard + Envoy Gateway's own)"
cmd curl -s -u "admin:$PW" "localhost:13000/api/search?query="
DB=$(curl -s -u "admin:$PW" 'localhost:13000/api/search?type=dash-db' | jq -r '.[] | "\(.folderTitle) / \(.title)"')
show "$DB"
check "lab dashboard present" yes "$(echo "$DB" | grep -q 'labs / API Gateway labs' && echo yes || echo no)"
why "Data sources healthy"
for ds in prometheus tempo loki; do
  S=$(curl -s -u "admin:$PW" localhost:13000/api/datasources/uid/$ds/health | jq -r .status)
  check "$ds data source" OK "$S"
done
why "Every Prometheus panel query of the lab dashboard returns data (namespace=obs-demo)"
cmd curl -s localhost:13000/api/dashboards/uid/api-gateway-labs "| jq '.dashboard.panels[].targets[].expr'"
PANELS=$(curl -s localhost:13000/api/dashboards/uid/api-gateway-labs \
  | jq -r '.dashboard.panels[] | select(.datasource.type=="prometheus") | .title as $t | .targets[] | [$t, .expr] | @tsv' \
  | while IFS=$'\t' read -r title expr; do printf '%-46s %s series\n' "$title" "$(prom "${expr//\$namespace/obs-demo}" | jq '.data.result | length')"; done)
show "$PANELS" 12
check "Prometheus panels with data" "0 empty" "$(echo "$PANELS" | grep -c ' 0 series$') empty"
check "anonymous users can view, not edit" "200 403" "$(curl -s -o /dev/null -w '%{http_code}' localhost:13000/api/dashboards/uid/api-gateway-labs) $(curl -s -o /dev/null -w '%{http_code}' -X POST -H 'Content-Type: application/json' -d '{"dashboard":{"title":"x"}}' localhost:13000/api/dashboards/db)"
note "open it: kubectl -n monitoring port-forward svc/grafana 3000:80, then http://localhost:3000/d/api-gateway-labs"

summary
