{{- define "mysql.namespace" -}}
{{- $name := .Values.namespace | default .Chart.Name -}}
{{- $prefix := printf "%s-" .Chart.Name -}}
{{- if or (eq $name .Chart.Name) (hasPrefix $prefix $name) -}}
{{- $name -}}
{{- else -}}
{{- printf "%s%s" $prefix $name -}}
{{- end -}}
{{- end -}}
