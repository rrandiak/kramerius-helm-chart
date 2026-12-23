{{/*
Gateway shared labels for selectors.
*/}}
{{- define "kramerius.gateway.matchLabels" -}}
app.kubernetes.io/name: gateway
app.kubernetes.io/component: gateway
{{- end }}

{{- define "kramerius.gateway.autoBanSecretName" -}}
{{- (((.Values.gateway | default dict).autoBan | default dict).existingSecret | default "") | trim | default "gateway-autoban" -}}
{{- end }}

{{/*
The basic-auth Secret CNPG sets the gateway_autoban password from: a managed role's
passwordSecret needs `username` and `password`, the app Secret has only `password`,
and a Secret's type cannot change in place. existingSecret serves both when set.
*/}}
{{- define "kramerius.gateway.autoBanLoginSecretName" -}}
{{- (((.Values.gateway | default dict).autoBan | default dict).existingSecret | default "") | trim | default "gateway-autoban-login" -}}
{{- end }}

{{/*
Management client (FastAPI) labels.
*/}}
{{- define "kramerius.gateway.management.matchLabels" -}}
app.kubernetes.io/name: gateway-management
app.kubernetes.io/component: gateway-management
{{- end }}

{{/*
Render 429 template file with placeholder substitutions.
Supported placeholders:
  __ERROR429_INFO__
*/}}
{{- define "kramerius.gateway.render429Template" -}}
{{- $src := .source -}}
{{- $content := .root.Files.Get $src -}}
{{- $info := .root.Values.gateway.error429Info | default "" -}}
{{- $out := replace "__ERROR429_INFO__" $info $content -}}
{{- $out -}}
{{- end }}

{{/*
True if gateway.caching is enabled and at least one rule uses proxy_cache (needs disk cache path).
*/}}
{{- define "kramerius.gateway.cachingDiskEnabled" -}}
{{- $c := .Values.gateway.caching | default dict -}}
{{- if not ($c.enabled | default false) -}}false{{- else -}}
{{- $any := false -}}
{{- range $c.rules | default list -}}
{{- if eq (.cacheType | default "proxy_cache") "proxy_cache" -}}{{- $any = true -}}{{- end -}}
{{- end -}}
{{- $any | toString -}}
{{- end -}}
{{- end }}

{{/*
 Lua module ratelimit_config — GCRA bursts, polling, peer sync, Redis and user resolution settings.
Consumed by gateway_config.lua, ratelimiter.lua and peer_sync.lua.
*/}}
{{- define "kramerius.gateway.rateLimitConfigLua" -}}
{{- $rl := .Values.gateway.rateLimiting | default dict -}}
{{- $ur := .Values.gateway.userResolution | default dict -}}
{{- $rd := .Values.gateway.redis | default dict -}}
{{- $ps := .Values.gateway.policyStore | default dict -}}
{{- $ab := .Values.gateway.autoBan | default dict -}}
{{- $throttle := $ab.throttle | default dict -}}
return {
  policy_store = {{ $ps.enabled | default false }},
  auto_ban = { throttle = {
    max_requests = {{ $throttle.maxRequests | default 30 }},
    window_seconds = {{ $throttle.windowSeconds | default 60 }},
  } },
  rl_burst  = {{ $rl.rlBurst | default 0.5 }},
  dl_burst  = {{ $rl.dlBurst | default 0.5 }},
  poll_secs = {{ .Values.gateway.pollIntervalSeconds | default 5 }},
  peer_sync = {
    service = "gateway-openresty-peers.{{ .Values.namespace }}.svc.cluster.local",
    sync_interval_seconds = {{ (.Values.gateway.peerSync | default dict).syncIntervalSeconds | default 2 }},
    peer_refresh_seconds = {{ (.Values.gateway.peerSync | default dict).peerRefreshSeconds | default 5 }},
    max_batch_keys = {{ (.Values.gateway.peerSync | default dict).maxBatchKeys | default 5000 }},
    max_pending_keys = {{ (.Values.gateway.peerSync | default dict).maxPendingKeys | default 20000 }},
  },
  redis = {
    host     = "gateway-redis.{{ .Values.namespace }}.svc.cluster.local",
    port     = 6379,
    password = {{ $rd.password | default "" | quote }},
  },
  user_resolution = {
    enabled   = {{ $ur.enabled | default false }},
    cache_ttl = {{ $ur.cacheTtlSeconds | default 300 }},
    url       = "http://kramerius-public.{{ .Values.namespace }}.svc.cluster.local:8080/search/api/client/v7.0/user",
    -- The hostname above is resolved by gateway_common, not by nginx's resolver: cosocket DNS is
    -- bounded by resolver_timeout (30s by default), not by tcpsock:settimeout().
    timeouts = {
      dns_timeout_ms    = {{ $ur.dnsTimeoutMs | default 3000 }},
      dns_retrans       = {{ $ur.dnsRetrans | default 2 }},
      dns_cache_secs    = {{ $ur.dnsCacheSeconds | default 30 }},
      socket_timeout_ms = {{ $ur.socketTimeoutMs | default 3000 }},
    },
  },
  -- Sources whose CDK-TOKEN-PARAMETERS reader IP is used for rate limiting.
  trusted_proxy_cidrs = {
    {{- range .Values.gateway.trustedProxyCidrs | default list }}
    {{ . | quote }},
    {{- end }}
  },
  -- Headers left out of the access log's header_names and hdr_fp.
  access_log = {
    fingerprint_ignore = {
      {{- range (.Values.gateway.accessLog | default dict).fingerprintIgnoreHeaders | default list }}
      {{ . | lower | quote }},
      {{- end }}
    },
  },
  session_affinity = {
    {{- $sa := .Values.gateway.sessionAffinity | default dict }}
    {{- /* hasKey, not `default true`: default treats an explicit false as unset. */}}
    enabled          = {{ ternary $sa.enabled true (hasKey $sa "enabled") }},
    refresh_interval = {{ $sa.refreshIntervalSeconds | default 5 }},
    backends = {
      { name = "public",  dns_name = "kramerius-public.{{ .Values.namespace }}.svc.cluster.local",  port = 8080, fallback = "http://kramerius-public.{{ .Values.namespace }}.svc.cluster.local:8080" },
      { name = "curator", dns_name = "kramerius-curator.{{ .Values.namespace }}.svc.cluster.local", port = 8080, fallback = "http://kramerius-curator.{{ .Values.namespace }}.svc.cluster.local:8080" },
    },
  },
}
{{- end }}

{{/*
Lua module cache_config — consumed by response_cache.lua (always present; may be enabled=false).
*/}}
{{- define "kramerius.gateway.cacheConfigLua" -}}
{{- $c := .Values.gateway.caching | default dict -}}
{{- $rules := $c.rules | default list -}}
return {
  enabled = {{ $c.enabled | default false }},
  methods = {
{{- $mets := $c.methods | default (list "GET" "HEAD") -}}
{{- range $i, $m := $mets }}{{ if $i }}, {{ end }}{{ $m | quote }}{{- end }}
  },
  memory = { maxEntryBytes = {{ ($c.memory | default dict).maxEntryBytes | default 2097152 | int }} },
  rules = {
{{- range $i, $r := $rules }}
    {
      pathTemplates = {
{{- range $j, $p := $r.pathTemplates | default list }}
        {{ $p | quote }}{{ if lt (add1 $j) (len ($r.pathTemplates | default list)) }},{{ end }}
{{- end }}
      },
      cacheType = {{ $r.cacheType | default "proxy_cache" | quote }},
      ttl = {{ $r.ttl | int }},
      minHits = {{ $r.minHits | default 2 | int }},
      shared = {{ $r.shared | default false }},
{{- if eq ($r.cacheType | default "proxy_cache") "proxy_cache" }}
      namedLocation = {{ printf "@gw_cache_%d" $i | quote }},
{{- end }}
    }{{ if lt (add1 $i) (len $rules) }},{{ end }}
{{- end }}
  }
}
{{- end }}

{{/*
Fails on gateway values that look like rate-limit configuration but were never
read by any template or Lua module. Rules live in Redis gw:state; a value here
would leave an operator believing rate limiting was configured.
*/}}
{{- define "kramerius.gateway.rejectRemovedValues" -}}
{{- range $key := list "rateLimits" "downloadLimits" "rateLimitWhitelist" -}}
{{- if hasKey $.Values.gateway $key -}}
{{- fail (printf "gateway.%s was removed: it never configured anything. Rate-limit rules, quotas and bans live in Redis gw:state and are managed through the gateway management client; delete the key from your values." $key) -}}
{{- end -}}
{{- end -}}
{{- end }}

{{/*
The access log's extra_headers JSON object: one "<name>":"$http_<name>" pair
per gateway.accessLog.extraHeaders entry, "{}" when there are none. Names are
lower-cased; credentials are refused, since the log is readable
through HyperDX and the MCP server.
*/}}
{{- define "kramerius.gateway.accessLogExtraHeaders" -}}
{{- $refused := list "authorization" "proxy-authorization" "cookie" "cdk-token-parameters" "x-kramerius-client-token" -}}
{{- $pairs := list -}}
{{- range $raw := (.Values.gateway.accessLog | default dict).extraHeaders | default list -}}
{{- $name := lower $raw -}}
{{- if not (regexMatch "^[a-z0-9][a-z0-9-]*$" $name) -}}
{{- fail (printf "gateway.accessLog.extraHeaders: %q is not a header name (letters, digits and dashes)" $raw) -}}
{{- end -}}
{{- if has $name $refused -}}
{{- fail (printf "gateway.accessLog.extraHeaders: %q carries credentials and is never logged" $name) -}}
{{- end -}}
{{- $pairs = append $pairs (printf "\"%s\":\"$http_%s\"" $name (replace "-" "_" $name)) -}}
{{- end -}}
{{- printf "{%s}" (join "," $pairs) -}}
{{- end }}
