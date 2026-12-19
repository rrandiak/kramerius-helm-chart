{{- define "kramerius.networkPolicies.ingressPeer" -}}
- namespaceSelector:
{{ toYaml .Values.networkPolicies.ingressController.namespaceSelector | nindent 6 }}
  {{- with .Values.networkPolicies.ingressController.podSelector }}
  podSelector:
{{ toYaml . | nindent 6 }}
  {{- end }}
{{- end }}

{{- define "kramerius.networkPolicies.enabled" -}}
{{- $np := .Values.networkPolicies | default dict -}}
{{- if $np.enabled -}}
{{- $selector := ($np.ingressController | default dict).namespaceSelector | default dict -}}
{{- if or (hasKey $selector "matchLabels") (hasKey $selector "matchExpressions") -}}
{{- if or (gt (len ($selector.matchLabels | default dict)) 0) (gt (len ($selector.matchExpressions | default list)) 0) -}}true{{- else -}}
{{- fail "networkPolicies.ingressController.namespaceSelector must not be empty when networkPolicies.enabled is true" -}}
{{- end -}}
{{- else -}}
{{- fail "networkPolicies.ingressController.namespaceSelector must not be empty when networkPolicies.enabled is true" -}}
{{- end -}}
{{- else -}}false{{- end -}}
{{- end -}}
