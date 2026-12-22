{{/*
Global database mode fallback (cnpg or pg).
Used as default when a role does not declare its own mode.
*/}}
{{- define "kramerius.database.mode" -}}
{{- $all := .Values.databases | default dict -}}
{{- default "cnpg" (index $all "mode") -}}
{{- end }}

{{/*
Per-role database mode: role-level mode field, falling back to the global databases.mode.
Dict keys: root, role.
Returns: "cnpg", "pg", or "external".
*/}}
{{- define "kramerius.database.roleMode" -}}
{{- $root := .root -}}
{{- $role := .role -}}
{{- $roleCfg := fromJson (include "kramerius.database.roleConfig" (dict "root" $root "role" $role)) -}}
{{- $roleMode := index $roleCfg "mode" | default "" | trim -}}
{{- if $roleMode -}}
{{- $roleMode -}}
{{- else -}}
{{- include "kramerius.database.mode" $root -}}
{{- end -}}
{{- end }}

{{/*
Database roles used for rendering DB resources and configuration sections.
Base roles: kramerius, process, users.
Cache role is enabled only in CDK mode.
Gateway role exists once the policy store is enabled, or earlier with
gateway.policyStore.database.provision so gw:state can be imported before the
gateway switches to the snapshot.
*/}}
{{/* Comma-separated role names (not JSON): Helm 4 fromJson() expects an object; arrays break iteration. */}}
{{- define "kramerius.database.roles" -}}
{{- $roles := list "kramerius" "process" "users" -}}
{{- $cdk := .Values.cdk | default dict -}}
{{- if ($cdk.enabled | default false) -}}
{{- $roles = append $roles "cache" -}}
{{- end -}}
{{- $policyStore := (.Values.gateway | default dict).policyStore | default dict -}}
{{- if or $policyStore.enabled ($policyStore.database | default dict).provision -}}
{{- $roles = append $roles "gateway" -}}
{{- end -}}
{{- join "," $roles -}}
{{- end }}

{{/*
Database role config lookup from Values.databases.<role>.
Returns JSON so callers can parse with fromJson.
*/}}
{{- define "kramerius.database.roleConfig" -}}
{{- $root := .root -}}
{{- $role := .role -}}
{{- $all := $root.Values.databases | default dict -}}
{{- $cfg := index $all $role | default dict -}}
{{- if eq $role "gateway" -}}
{{- $policyDb := (((($root.Values.gateway | default dict).policyStore | default dict).database) | default dict) -}}
{{- if $policyDb.existingSecret -}}
{{- $_ := set $cfg "existingSecret" $policyDb.existingSecret -}}
{{- end -}}
{{- end -}}
{{- toJson $cfg -}}
{{- end }}

{{/*
CNPG service host for a role, e.g. kramerius-db-rw.
*/}}
{{- define "kramerius.database.cnpgRwHost" -}}
{{- $root := .root -}}
{{- $role := .role -}}
{{- $roleCfg := fromJson (include "kramerius.database.roleConfig" (dict "root" $root "role" $role)) -}}
{{- $cnpg := index $roleCfg "cnpg" | default dict -}}
{{- $cluster := index $cnpg "cluster" | default dict -}}
{{- printf "%s-rw" (default (printf "%s-db" $role) $cluster.name) -}}
{{- end }}

{{/*
PG service name rendered by this chart for a role.
*/}}
{{- define "kramerius.database.pgServiceName" -}}
{{- printf "%s-pg" .role -}}
{{- end }}

{{/*
Database host selected by per-role deployment mode.
Fails if mode=external and external.host is not set.
*/}}
{{- define "kramerius.database.jdbcHost" -}}
{{- $root := .root -}}
{{- $role := .role -}}
{{- $mode := include "kramerius.database.roleMode" (dict "root" $root "role" $role) | trim -}}
{{- $roleCfg := fromJson (include "kramerius.database.roleConfig" (dict "root" $root "role" $role)) -}}
{{- $pg := index $roleCfg "pg" | default dict -}}
{{- $ext := index $roleCfg "external" | default dict -}}
{{- if eq $mode "external" -}}
{{- $host := index $ext "host" | default "" | trim -}}
{{- if not $host -}}
  {{- fail (printf "databases.%s: mode=external requires external.host to be set" $role) -}}
{{- end -}}
{{- $host -}}
{{- else if eq $mode "cnpg" -}}
{{ include "kramerius.database.cnpgRwHost" (dict "root" $root "role" $role) }}
{{- else -}}
{{- default (include "kramerius.database.pgServiceName" (dict "role" $role)) (index $pg "host") -}}
{{- end -}}
{{- end }}

{{/*
Database port selected by per-role deployment mode.
*/}}
{{- define "kramerius.database.jdbcPort" -}}
{{- $root := .root -}}
{{- $role := .role -}}
{{- $mode := include "kramerius.database.roleMode" (dict "root" $root "role" $role) | trim -}}
{{- $roleCfg := fromJson (include "kramerius.database.roleConfig" (dict "root" $root "role" $role)) -}}
{{- $pg := index $roleCfg "pg" | default dict -}}
{{- $ext := index $roleCfg "external" | default dict -}}
{{- if eq $mode "cnpg" -}}
5432
{{- else if eq $mode "external" -}}
{{- default 5432 (index $ext "port") -}}
{{- else -}}
{{- default 5432 (index $pg "port") -}}
{{- end -}}
{{- end }}

{{/*
Database JDBC URL for a role.
*/}}
{{- define "kramerius.database.jdbcUrl" -}}
{{- $root := .root -}}
{{- $role := .role -}}
{{- $roleCfg := fromJson (include "kramerius.database.roleConfig" (dict "root" $root "role" $role)) -}}
{{- $jdbc := $roleCfg.jdbc | default dict -}}
{{- $base := printf "jdbc:postgresql://%s:%v/%s" (include "kramerius.database.jdbcHost" (dict "root" $root "role" $role)) (include "kramerius.database.jdbcPort" (dict "root" $root "role" $role)) (default $role $jdbc.database) -}}
{{- if $jdbc.params -}}
{{- printf "%s?%s" $base $jdbc.params -}}
{{- else -}}
{{- $base -}}
{{- end -}}
{{- end }}

{{/*
Database section for configuration.properties.
Contains primary JDBC settings (kramerius), users JDBC settings, and optional
CDK cache JDBC settings.
*/}}
{{- define "kramerius.configurationProperties.databaseSection" -}}
{{- $root := . -}}
{{- $props := dict }}

{{- $_ := set $props "jdbcUrl" (include "kramerius.database.jdbcUrl" (dict "root" $root "role" "kramerius")) }}
{{- $krameriusCfg := fromJson (include "kramerius.database.roleConfig" (dict "root" $root "role" "kramerius")) }}
{{- $krameriusJdbc := $krameriusCfg.jdbc | default dict }}
{{- $_ := set $props "jdbcUserName" (default "kramerius" $krameriusJdbc.username) }}
{{- if $krameriusJdbc.password }}
{{- $_ := set $props "jdbcUserPass" $krameriusJdbc.password }}
{{- end }}

{{- $_ := set $props "userJdbcUrl" (include "kramerius.database.jdbcUrl" (dict "root" $root "role" "users")) }}
{{- $usersCfg := fromJson (include "kramerius.database.roleConfig" (dict "root" $root "role" "users")) }}
{{- $usersJdbc := $usersCfg.jdbc | default dict }}
{{- $_ := set $props "userJdbcUserName" (default "users" $usersJdbc.username) }}
{{- if $usersJdbc.password }}
{{- $_ := set $props "userJdbcUserPass" $usersJdbc.password }}
{{- end }}

{{- $cdk := $root.Values.cdk | default dict }}
{{- if ($cdk.enabled | default false) }}
{{- $_ := set $props "cdk.cache.jdbcUrl" (include "kramerius.database.jdbcUrl" (dict "root" $root "role" "cache")) }}
{{- $cacheCfg := fromJson (include "kramerius.database.roleConfig" (dict "root" $root "role" "cache")) }}
{{- $cacheJdbc := $cacheCfg.jdbc | default dict }}
{{- $_ := set $props "cdk.cache.jdbcUserName" (default "cache" $cacheJdbc.username) }}
{{- if $cacheJdbc.password }}
{{- $_ := set $props "cdk.cache.jdbcUserPass" $cacheJdbc.password }}
{{- end }}
{{- end }}

{{- include "kramerius.configurationProperties.section" (dict "title" "Postgresql" "map" $props) }}
{{- end }}

{{/*
Per-role secret name.
Priority: existingSecret > cnpg cluster secret name > pg secret name.
In cnpg mode the name must match the CNPG bootstrap secret.
*/}}
{{- define "kramerius.database.secretName" -}}
{{- $root := .root -}}
{{- $role := .role -}}
{{- $roleCfg := fromJson (include "kramerius.database.roleConfig" (dict "root" $root "role" $role)) -}}
{{- $existingSecret := index $roleCfg "existingSecret" | default "" | trim -}}
{{- if $existingSecret -}}
{{- $existingSecret -}}
{{- else -}}
{{- $mode := include "kramerius.database.roleMode" (dict "root" $root "role" $role) | trim -}}
{{- $cnpg := index $roleCfg "cnpg" | default dict -}}
{{- $cluster := index $cnpg "cluster" | default dict -}}
{{- if eq $mode "cnpg" -}}
{{- printf "%s-secret" (default (printf "%s-db" $role) (index $cluster "name")) -}}
{{- else -}}
{{- printf "%s-pg-secret" $role -}}
{{- end -}}
{{- end -}}
{{- end }}
