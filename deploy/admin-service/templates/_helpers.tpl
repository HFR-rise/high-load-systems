{{- define "admin-service.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "admin-service.fullname" -}}
{{- printf "%s-%s" .Release.Name (include "admin-service.name" .) | trunc 63 | trimSuffix "-" -}}
{{- end -}}
