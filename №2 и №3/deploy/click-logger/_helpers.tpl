{{- define "click-logger.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "click-logger.fullname" -}}
{{- printf "%s-%s" .Release.Name (include "click-logger.name" .) | trunc 63 | trimSuffix "-" -}}
{{- end -}}
