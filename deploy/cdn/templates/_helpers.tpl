{{- define "cdn.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "cdn.fullname" -}}
{{- printf "%s-%s" .Release.Name (include "cdn.name" .) | trunc 63 | trimSuffix "-" -}}
{{- end -}}
