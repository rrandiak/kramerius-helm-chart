{{/*
Selector and pod template labels for kramerius-agents (Deployment + Service).
*/}}
{{- define "kramerius.agents.matchLabels" -}}
app.kubernetes.io/name: kramerius-agents
app.kubernetes.io/component: agents
{{- end }}

{{/*
PUBLIC_URL: agents.publicUrl, else the API host, https when it has a TLS secret.
*/}}
{{- define "kramerius.agents.publicUrl" -}}
{{- $a := .Values.agents -}}
{{- if ($a.publicUrl | default "") | trim -}}
{{- $a.publicUrl | trim | trimSuffix "/" -}}
{{- else -}}
{{- $api := (.Values.networking | default dict).api | default dict -}}
{{- $scheme := ternary "https" "http" (ne (($api.tlsSecretName | default "") | trim) "") -}}
{{- printf "%s://%s" $scheme ($api.host | default "") -}}
{{- end -}}
{{- end }}

{{/*
Environment of the service (kramerius-agents .env.example). Fails the render on what the
service would refuse at startup, so a broken value shows here instead of in a crash loop.
*/}}
{{- define "kramerius.agents.env" -}}
{{- $a := .Values.agents -}}
{{- if not (($a.libraryName | default "") | trim) -}}{{- fail "agents.libraryName is required when agents.enabled is true" -}}{{- end -}}
{{- if not (($a.webClientUrl | default "") | trim) -}}{{- fail "agents.webClientUrl is required when agents.enabled is true" -}}{{- end -}}
{{- $public := include "kramerius.agents.publicUrl" . -}}
{{- $api := ($a.krameriusApiUrl | default "") | trim | default (printf "%s/search/api/client/v7.0" $public) -}}
{{- if not (hasSuffix "/api/client/v7.0" $api) -}}{{- fail (printf "agents.krameriusApiUrl must end with /api/client/v7.0, got %s" $api) -}}{{- end -}}
{{- $upstream := ($a.krameriusUpstreamUrl | default "") | trim | default (printf "http://gateway-openresty.%s.svc/search/api/client/v7.0" .Values.namespace) -}}
{{- if not (hasSuffix "/api/client/v7.0" $upstream) -}}{{- fail (printf "agents.krameriusUpstreamUrl must end with /api/client/v7.0, got %s" $upstream) -}}{{- end -}}
{{- $terms := ($a.termsUrl | default "") | trim | default (.Values.gateway.termsOfServiceUrl | default "") -}}
- name: LIBRARY_NAME
  value: {{ $a.libraryName | quote }}
- name: PUBLIC_URL
  value: {{ $public | quote }}
- name: KRAMERIUS_API_URL
  value: {{ $api | quote }}
- name: KRAMERIUS_UPSTREAM_URL
  value: {{ $upstream | quote }}
- name: WEB_CLIENT_URL
  value: {{ $a.webClientUrl | quote }}
- name: MCP_ALLOWED_ORIGINS
  value: {{ join "," ($a.mcpAllowedOrigins | default list) | quote }}
{{- if $terms }}
- name: TERMS_URL
  value: {{ $terms | quote }}
{{- end }}
{{- if include "kramerius.agents.tokenSecretName" . }}
- name: KRAMERIUS_CLIENT_TOKEN
  valueFrom:
    secretKeyRef:
      name: {{ include "kramerius.agents.tokenSecretName" . }}
      key: client-token
{{- end }}
{{- end }}

{{/*
The Secret holding KRAMERIUS_CLIENT_TOKEN (key client-token): agents.existingSecret, else the
chart's own when agents.clientToken is set, else none.
*/}}
{{- define "kramerius.agents.tokenSecretName" -}}
{{- $a := .Values.agents -}}
{{- if ($a.existingSecret | default "") | trim -}}
{{- $a.existingSecret | trim -}}
{{- else if ($a.clientToken | default "") | trim -}}
kramerius-agents
{{- end -}}
{{- end }}

{{/*
Checksum for the pod template: the values and the environment they produce.
*/}}
{{- define "kramerius.checksum.agentsPod" -}}
{{- mustToJson (dict "agents" (omit .Values.agents "replicas") "env" (include "kramerius.agents.env" .)) | sha256sum -}}
{{- end }}

{{/*
The gateway's init container: `render` writes the agent documents and the nginx includes into the
volume the gateway serves them from, with /mcp to the service when it runs. A failed render must
not keep the API down, so it only logs; the gateway then serves Kramerius without the documents.
*/}}
{{- define "kramerius.agents.renderContainer" -}}
{{- $dir := "/etc/nginx/kramerius-agents" -}}
{{- $mcp := ternary (printf "http://kramerius-agents.%s.svc:8080" .Values.namespace) "" (.Values.agents.mcp.enabled | default false) -}}
{{- /* The gateway's Lua adds the terms link to every response; the includes must not repeat it. */ -}}
{{- $link := ternary "--without-terms-link" "" (ne (.Values.gateway.termsOfServiceUrl | default "") "") -}}
- name: agents-render
  image: {{ .Values.agents.image.repository }}:{{ .Values.agents.image.tag }}
  imagePullPolicy: {{ .Values.agents.image.pullPolicy | default "IfNotPresent" }}
  command:
    - sh
    - -c
    - java -jar /app/kramerius-agents.jar render {{ $dir }} {{ $dir }} {{ $mcp }} {{ $link }} || echo "kramerius-agents render failed; the gateway serves without the agent documents"
  env:
    {{- include "kramerius.agents.env" . | nindent 4 }}
  securityContext:
    runAsNonRoot: true
  volumeMounts:
    - name: agents-site
      mountPath: {{ $dir }}
  resources:
    {{- toYaml .Values.agents.render.resources | nindent 4 }}
{{- end }}

{{/*
What the gateway's render depends on, for the gateway pod checksum.
*/}}
{{- define "kramerius.agents.renderChecksum" -}}
{{- if .Values.agents.enabled -}}
{{- mustToJson (dict "image" .Values.agents.image "mcp" .Values.agents.mcp "env" (include "kramerius.agents.env" .) "token" (.Values.agents.clientToken | default "")) | sha256sum -}}
{{- end -}}
{{- end }}
