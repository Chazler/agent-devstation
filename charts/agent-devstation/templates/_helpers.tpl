{{- define "agent-devstation.fullname" -}}
{{- .Release.Name | trunc 63 | trimSuffix "-" -}}
{{- end -}}

{{- define "agent-devstation.selectorLabels" -}}
app.kubernetes.io/name: agent-devstation
app.kubernetes.io/instance: {{ .Release.Name | quote }}
{{- end -}}

{{- define "agent-devstation.labels" -}}
{{ include "agent-devstation.selectorLabels" . }}
app.kubernetes.io/managed-by: {{ .Release.Service | quote }}
helm.sh/chart: {{ printf "%s-%s" .Chart.Name .Chart.Version | quote }}
{{- end -}}

{{- define "agent-devstation.claimName" -}}
{{- if .claim.existingClaim -}}
{{- .claim.existingClaim -}}
{{- else -}}
{{- printf "%s-%s" (include "agent-devstation.fullname" .root | trunc 51 | trimSuffix "-") .name -}}
{{- end -}}
{{- end -}}
