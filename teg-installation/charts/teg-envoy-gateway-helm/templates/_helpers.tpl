{{/*
Expand the name of the chart.
*/}}
{{- define "teg.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Create a default fully qualified app name.
We truncate at 63 chars because some Kubernetes name fields are limited to this (by the DNS naming spec).
If release name contains chart name it will be used as a full name.
*/}}
{{- define "teg.fullname" -}}
{{- if .Values.fullnameOverride }}
{{- .Values.fullnameOverride | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- $name := default .Chart.Name .Values.nameOverride }}
{{- if contains $name .Release.Name }}
{{- .Release.Name | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- printf "%s-%s" .Release.Name $name | trunc 63 | trimSuffix "-" }}
{{- end }}
{{- end }}
{{- end }}

{{/*
Create chart name and version as used by the chart label.
*/}}
{{- define "teg.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Common labels
*/}}
{{- define "teg.labels" -}}
helm.sh/chart: {{ include "teg.chart" . }}
{{ include "teg.selectorLabels" . }}
{{- if .Chart.AppVersion }}
app.kubernetes.io/version: {{ .Chart.AppVersion | quote }}
{{- end }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
{{- with .Values.commonLabels }}
{{ toYaml . }}
{{- end }}
{{- end }}

{{/*
Selector labels
*/}}
{{- define "teg.selectorLabels" -}}
app.kubernetes.io/name: {{ include "teg.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
{{- end }}

{{/*
Create the name of the service account to use
*/}}
{{- define "teg.serviceAccountName" -}}
{{- if .Values.serviceAccount.create }}
{{- default (include "teg.fullname" .) .Values.serviceAccount.name }}
{{- else }}
{{- default "default" .Values.serviceAccount.name }}
{{- end }}
{{- end }}

{{/*
fullname for redis deployment and service
*/}}
{{- define "redis.fullname" -}}
{{- if .Values.redis.fullnameOverride }}
{{- .Values.redis.fullnameOverride | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- $name := default "redis" .Values.redis.nameOverride }}
{{- if contains $name .Release.Name }}
{{- .Release.Name | trunc 63 | trimSuffix "-" }}
{{- else }}
{{- printf "%s-%s" .Release.Name $name | trunc 63 | trimSuffix "-" }}
{{- end }}
{{- end }}
{{- end }}

{{- define "envoy-configuration" -}}
apiVersion: gateway.envoyproxy.io/v1alpha1
kind: EnvoyProxy
metadata:
  name: teg-envoy-proxy
  namespace: '{{ .Release.Namespace }}'
  labels:
  {{- include "teg.labels" . | nindent 4 }}
spec:
  mergeType: StrategicMerge
  provider:
    type: Kubernetes
{{- end }}

{{- /*
The data-plane settings this chart configures fleet-wide, restated on the GatewayClass's own
EnvoyProxy so the resource shows what its proxies actually run. Derived from the fleet-wide keys
rather than hardcoded, so those keys stay the single place to set them: change
`gateway-helm.global.images.envoyProxy.image` or `gateway-helm.config.envoyGateway.envoyProxy`
and this follows. `config.envoyProxy` is merged over this and wins, for a teg-class-only override.
*/}}
{{- define "envoy-configuration-fleet-defaults" -}}
{{- $eg := index .Values "gateway-helm" | default dict -}}
{{- with dig "config" "envoyGateway" "envoyProxy" "logging" dict $eg }}
logging:
  {{- toYaml . | nindent 2 }}
{{- end }}
{{- /* Helm resolves the subchart's globals by letting this chart's own `global` win over
`gateway-helm.global`; reproduce that, then hand the result to the subchart's own resolver so the
image is put together exactly as the subchart does it -- `global.imageRegistry` applied, tag
defaulted. Computing it here instead would drift from the subchart the moment either changes. */ -}}
{{- $globals := merge (deepCopy (.Values.global | default dict)) (deepCopy ($eg.global | default dict)) }}
{{- if dig "images" "envoyProxy" "image" "" $globals }}
provider:
  type: Kubernetes
  kubernetes:
    envoyDeployment:
      container:
        image: {{ include "eg.envoyProxy.image" (dict "Values" (dict "global" $globals)) }}
{{- end }}
{{- end }}
