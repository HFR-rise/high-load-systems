{{- define "admin-ui.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "admin-ui.fullname" -}}
{{- printf "%s-%s" .Release.Name (include "admin-ui.name" .) | trunc 63 | trimSuffix "-" -}}
{{- end -}}
