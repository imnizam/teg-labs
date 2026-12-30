#!/usr/bin/env python3
"""Generates api-gateway-labs.json, the Grafana dashboard of scenario 16.

Run from anywhere:  python3 scenarios/16-observability/dashboards/generate.py
Data source UIDs (prometheus, tempo, loki) are fixed in ../addons-values.yaml.
"""
import json
import os

P = {"type": "prometheus", "uid": "prometheus"}
L = {"type": "loki", "uid": "loki"}
T = {"type": "tempo", "uid": "tempo"}
R = 'envoy_cluster_name=~"httproute/$namespace/.*"'   # upstream clusters of the selected namespace
HTTPS = 'envoy_http_conn_manager_prefix=~"https.*"'


def ts(pid, title, x, y, w, h, targets, unit="reqps", stack=False):
    return {
        "id": pid, "type": "timeseries", "title": title, "datasource": P,
        "gridPos": {"x": x, "y": y, "w": w, "h": h},
        "fieldConfig": {"defaults": {"unit": unit, "custom": {
            "fillOpacity": 15 if stack else 5,
            "stacking": {"mode": "normal" if stack else "none"}}}, "overrides": []},
        "options": {"legend": {"displayMode": "table", "placement": "right", "calcs": ["lastNotNull"]},
                    "tooltip": {"mode": "multi"}},
        "targets": [dict(t, datasource=P, refId=chr(65 + i)) for i, t in enumerate(targets)],
    }


def stat(pid, title, x, expr, unit, steps):
    return {
        "id": pid, "type": "stat", "title": title, "datasource": P,
        "gridPos": {"x": x, "y": 0, "w": 4, "h": 4},
        "fieldConfig": {"defaults": {"unit": unit, "color": {"mode": "thresholds"},
                                     "thresholds": {"mode": "absolute", "steps": steps}}, "overrides": []},
        "options": {"reduceOptions": {"calcs": ["lastNotNull"]}, "colorMode": "background", "graphMode": "area"},
        "targets": [{"expr": expr, "refId": "A", "datasource": P}],
    }


def color(c, v=None):
    return {"color": c, "value": v}


LOG_LINE = ('{{.response_code}} {{.method}} {{._authority}}{{.x_envoy_origin_path}} {{.duration}}ms '
            '{{.protocol}} upstream={{.upstream_host}} trace_id={{.trace_id}}')

panels = [
    stat(1, "Requests / s", 0, f"sum(rate(envoy_cluster_upstream_rq_total{{{R}}}[1m]))", "reqps", [color("blue")]),
    stat(2, "5xx ratio", 4,
         f'sum(rate(envoy_cluster_upstream_rq_xx{{{R},envoy_response_code_class="5"}}[5m]))'
         f" / sum(rate(envoy_cluster_upstream_rq_total{{{R}}}[5m]))",
         "percentunit", [color("green"), color("orange", 0.05), color("red", 0.2)]),
    stat(3, "p95 latency", 8,
         f"histogram_quantile(0.95, sum by (le) (rate(envoy_cluster_upstream_rq_time_bucket{{{R}}}[5m])))",
         "ms", [color("green"), color("orange", 250), color("red", 1000)]),
    stat(4, "Active client connections", 12, f"sum(envoy_http_downstream_cx_active{{{HTTPS}}})", "short", [color("blue")]),
    stat(5, "Healthy endpoints", 16,
         f"max(sum by (pod) (envoy_cluster_membership_healthy{{{R}}}))", "short", [color("red"), color("green", 1)]),
    stat(6, "Envoy replicas up", 20, 'count(envoy_server_live{pod=~"eg-.*"} == 1)', "short",
         [color("red"), color("green", 2)]),
    ts(7, "Requests / s by route (all namespaces)", 0, 4, 12, 8,
       [{"expr": 'sum by (envoy_cluster_name) (rate(envoy_cluster_upstream_rq_total{envoy_cluster_name=~"httproute/.*"}[1m]))',
         "legendFormat": "{{envoy_cluster_name}}"}]),
    ts(8, "Responses by status class ($namespace)", 12, 4, 12, 8,
       [{"expr": f"sum by (envoy_response_code_class) (rate(envoy_cluster_upstream_rq_xx{{{R}}}[1m]))",
         "legendFormat": "{{envoy_response_code_class}}xx"}], stack=True),
    ts(9, "Upstream latency percentiles ($namespace)", 0, 12, 12, 8,
       [{"expr": f"histogram_quantile({q}, sum by (le) (rate(envoy_cluster_upstream_rq_time_bucket{{{R}}}[5m])))",
         "legendFormat": f"p{int(q * 100)}"} for q in (0.5, 0.95, 0.99)], unit="ms"),
    ts(10, "Requests / s per Envoy pod", 12, 12, 12, 8,
       [{"expr": f"sum by (pod) (rate(envoy_http_downstream_rq_total{{{HTTPS}}}[1m]))", "legendFormat": "{{pod}}"}]),
    {
        "id": 11, "type": "logs", "datasource": L,
        "title": "Access log (Loki, via OpenTelemetry): open a line, then follow the trace_id link",
        "gridPos": {"x": 0, "y": 20, "w": 24, "h": 10},
        "options": {"showTime": True, "wrapLogMessage": False, "sortOrder": "Descending", "enableLogDetails": True},
        "targets": [{"refId": "A", "datasource": L,
                     "expr": '{exporter="OTLP", service_name="envoy"} | route_name=~"httproute/$namespace/.*"'
                             f' | line_format "{LOG_LINE}"'}],
    },
    {
        "id": 12, "type": "table", "datasource": T, "title": "Recent traces (Tempo): click a trace ID",
        "gridPos": {"x": 0, "y": 30, "w": 24, "h": 9},
        "targets": [{"refId": "A", "datasource": T, "queryType": "traceql", "limit": 20, "tableType": "traces",
                     "query": '{ resource.service.name = "eg.platform" && span.http.url =~ ".*$host.*" }'}],
    },
]

dashboard = {
    "uid": "api-gateway-labs",
    "title": "API Gateway labs (Envoy Gateway)",
    "tags": ["envoy-gateway", "labs"],
    "timezone": "browser",
    "schemaVersion": 39,
    "refresh": "10s",
    "time": {"from": "now-30m", "to": "now"},
    "templating": {"list": [
        {"name": "namespace", "label": "Route namespace", "type": "custom",
         "query": "obs-demo,tls-demo,routing-demo,jwt-demo,oidc-demo,lb-demo,.*",
         "current": {"text": "obs-demo", "value": "obs-demo"}},
        {"name": "host", "label": "Host (traces)", "type": "textbox", "query": "obs.api-gateway.demo",
         "current": {"text": "obs.api-gateway.demo", "value": "obs.api-gateway.demo"}},
    ]},
    "panels": panels,
}

out = os.path.join(os.path.dirname(os.path.abspath(__file__)), "api-gateway-labs.json")
with open(out, "w") as f:
    json.dump(dashboard, f, indent=1)
print(f"wrote {out}")
