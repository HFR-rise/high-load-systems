{{- define "reindex-worker.name" -}}
{{- default .Chart.Name .Values.nameOverride | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "reindex-worker.fullname" -}}
{{- printf "%s-%s" .Release.Name (include "reindex-worker.name" .) | trunc 63 | trimSuffix "-" -}}
{{- end -}}
