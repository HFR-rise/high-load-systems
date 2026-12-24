{{- define "suggestion-index.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "suggestion-index.fullname" -}}
{{- printf "%s-%s" .Release.Name (include "suggestion-index.name" .) | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "suggestion-index.headless" -}}
{{- printf "%s-headless" (include "suggestion-index.fullname" .) | trunc 63 | trimSuffix "-" -}}
{{- end -}}
