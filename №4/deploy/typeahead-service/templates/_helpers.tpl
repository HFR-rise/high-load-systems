{{- define "typeahead-service.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "typeahead-service.fullname" -}}
{{- printf "%s-%s" .Release.Name (include "typeahead-service.name" .) | trunc 63 | trimSuffix "-" -}}
{{- end -}}
