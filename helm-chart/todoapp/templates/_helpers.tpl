{{/* Keep configured names prefixed without doubling an existing chart prefix. */}}
{{- define "todoapp.prefixedName" -}}
{{- $prefix := printf "%s-" .chartName -}}
{{- if or (eq .name .chartName) (hasPrefix $prefix .name) -}}
{{- .name -}}
{{- else -}}
{{- printf "%s%s" $prefix .name -}}
{{- end -}}
{{- end -}}

{{- define "todoapp.namespace" -}}
{{- include "todoapp.prefixedName" (dict "chartName" .Chart.Name "name" (.Values.namespace | default .Chart.Name)) -}}
{{- end -}}

{{- define "todoapp.serviceAccountName" -}}
{{- include "todoapp.prefixedName" (dict "chartName" .Chart.Name "name" .Values.serviceAccount.name) -}}
{{- end -}}
