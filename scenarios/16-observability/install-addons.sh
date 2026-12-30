#!/usr/bin/env bash
# Install the observability stack for scenario 16 in namespace "monitoring",
# using Envoy Gateway's add-ons Helm chart (same version as Envoy Gateway):
#   Prometheus  scrapes Envoy and Envoy Gateway metrics
#   Grafana     with Envoy Gateway's dashboards and Prometheus/Tempo/Loki data sources
#   Tempo       traces             Loki + Fluent Bit   logs
#   OpenTelemetry Collector        receives OTLP traces and access logs from Envoy
# Nothing is exposed outside the cluster (see addons-values.yaml). Safe to re-run.
set -euo pipefail
cd "$(dirname "$0")"
EG_VERSION="${EG_VERSION:-v1.10.1}"
NS=monitoring

kubectl create namespace ${NS} --dry-run=client -o yaml | kubectl apply -f - >/dev/null
# Random Grafana admin password, kept across re-runs.
PW=$(kubectl -n ${NS} get secret grafana-admin -o jsonpath='{.data.password}' 2>/dev/null | base64 -d 2>/dev/null || true)
[[ -n "${PW}" ]] || PW=$(openssl rand -hex 12)
kubectl -n ${NS} create secret generic grafana-admin --from-literal=password="${PW}" --dry-run=client -o yaml | kubectl apply -f - >/dev/null

# The lab's own dashboard (mounted by Grafana, see addons-values.yaml).
kubectl -n ${NS} create configmap grafana-dashboards-labs --from-file=dashboards/api-gateway-labs.json \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null

helm upgrade --install eg-addons oci://docker.io/envoyproxy/gateway-addons-helm --version "${EG_VERSION}" \
  -n ${NS} -f addons-values.yaml \
  --set grafana.adminPassword="${PW}" --set grafana.env.GF_SECURITY_ADMIN_PASSWORD="${PW}" \
  --wait --timeout 10m

# Let the platform's EnvoyProxy (namespace platform) send telemetry to the
# collector Service in this namespace.
cat <<YAML | kubectl apply -f - >/dev/null
apiVersion: gateway.networking.k8s.io/v1beta1
kind: ReferenceGrant
metadata:
  name: envoy-telemetry
  namespace: ${NS}
spec:
  from:
    - {group: gateway.envoyproxy.io, kind: EnvoyProxy, namespace: platform}
  to:
    - {group: "", kind: Service, name: otel-collector}
YAML

kubectl -n ${NS} get pods
echo
echo "Grafana:  kubectl -n ${NS} port-forward svc/grafana 3000:80"
echo "          http://localhost:3000/d/api-gateway-labs   (lab dashboard; Envoy Gateway's own are in folder envoy-gateway)"
echo "          admin password: kubectl -n ${NS} get secret grafana-admin -o jsonpath='{.data.password}' | base64 -d"
