{{/*
Expand the name of the chart.
*/}}
{{- define "besu-web3signer.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Create a default fully qualified app name.
*/}}
{{- define "besu-web3signer.fullname" -}}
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
{{- define "besu-web3signer.chart" -}}
{{- printf "%s-%s" .Chart.Name .Chart.Version | replace "+" "_" | trunc 63 | trimSuffix "-" }}
{{- end }}

{{/*
Component resource names.
*/}}
{{- define "besu-web3signer.besuName" -}}
{{- printf "%s-besu" (include "besu-web3signer.fullname" .) | trunc 63 | trimSuffix "-" }}
{{- end }}

{{- define "besu-web3signer.web3signerName" -}}
{{- printf "%s-web3signer" (include "besu-web3signer.fullname" .) | trunc 63 | trimSuffix "-" }}
{{- end }}

{{- define "besu-web3signer.web3signerSecretName" -}}
{{- if .Values.web3signer.keyStore.existingSecret }}
{{- .Values.web3signer.keyStore.existingSecret }}
{{- else }}
{{- printf "%s-keys" (include "besu-web3signer.web3signerName" .) | trunc 63 | trimSuffix "-" }}
{{- end }}
{{- end }}

{{- define "besu-web3signer.downstreamHost" -}}
{{- if .Values.web3signer.downstream.httpHost }}
{{- .Values.web3signer.downstream.httpHost }}
{{- else }}
{{- include "besu-web3signer.besuName" . }}
{{- end }}
{{- end }}

{{/*
Common labels.
*/}}
{{- define "besu-web3signer.commonLabels" -}}
helm.sh/chart: {{ include "besu-web3signer.chart" . }}
app.kubernetes.io/managed-by: {{ .Release.Service }}
app.kubernetes.io/part-of: {{ include "besu-web3signer.name" . }}
{{- with .Values.commonLabels }}
{{ toYaml . }}
{{- end }}
{{- end }}

{{/*
Besu selector & full labels.
*/}}
{{- define "besu-web3signer.besuSelectorLabels" -}}
app.kubernetes.io/name: {{ include "besu-web3signer.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/component: besu
{{- end }}

{{- define "besu-web3signer.besuLabels" -}}
{{ include "besu-web3signer.commonLabels" . }}
{{ include "besu-web3signer.besuSelectorLabels" . }}
app.kubernetes.io/version: {{ .Values.besu.image.tag | quote }}
{{- end }}

{{/*
Web3Signer selector & full labels.
*/}}
{{- define "besu-web3signer.web3signerSelectorLabels" -}}
app.kubernetes.io/name: {{ include "besu-web3signer.name" . }}
app.kubernetes.io/instance: {{ .Release.Name }}
app.kubernetes.io/component: web3signer
{{- end }}

{{- define "besu-web3signer.web3signerLabels" -}}
{{ include "besu-web3signer.commonLabels" . }}
{{ include "besu-web3signer.web3signerSelectorLabels" . }}
app.kubernetes.io/version: {{ .Values.web3signer.image.tag | quote }}
{{- end }}

{{/*
ServiceAccount name.
*/}}
{{- define "besu-web3signer.serviceAccountName" -}}
{{- if .Values.serviceAccount.create }}
{{- default (include "besu-web3signer.fullname" .) .Values.serviceAccount.name }}
{{- else }}
{{- default "default" .Values.serviceAccount.name }}
{{- end }}
{{- end }}
