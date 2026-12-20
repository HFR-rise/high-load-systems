{{- define "click-consumer.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "click-consumer.fullname" -}}
{{- printf "%s-%s" .Release.Name (include "click-consumer.name" .) | trunc 63 | trimSuffix "-" -}}
{{- end -}}
