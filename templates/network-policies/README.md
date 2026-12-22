# Network policies

When `networkPolicies.enabled` is true, ingress is restricted for the chart's
ClickHouse, gateway Redis, HyperDX MongoDB and enabled MCP services. ClickHouse
accepts the gateway (Vector), OTEL collector, HyperDX, mcp-clickhouse and
clickhouse-maintenance, plus, when each is enabled, blackbox-vector,
clickhouse-backup, the deploy-marker Job, the detection CronJob and the autoban
CronJob. Redis accepts the gateway and, when enabled, the management client or
the gateway policy service. MongoDB accepts HyperDX. HyperDX UI
and mcp-clickhouse accept the configured ingress controller; kramerius-agents
MCP also accepts the gateway.

| Value | Default | Description |
|---|---|---|
| `networkPolicies.enabled` | `false` | Render ingress-only policies for supported workloads. |
| `networkPolicies.ingressController.namespaceSelector` | `{}` | Required when enabled; identifies ingress controller namespace(s). |
| `networkPolicies.ingressController.podSelector` | `{}` | Optional selector to narrow ingress controller pods. |

Configure the ingress controller selector; an empty namespace selector fails
rendering rather than permitting every namespace:

```yaml
networkPolicies:
  enabled: true
  ingressController:
    namespaceSelector:
      matchLabels:
        kubernetes.io/metadata.name: ingress-nginx
    podSelector: {} # optionally narrow to controller pods
```

These are ingress-only policies. They do not affect egress or DNS. They do not
protect Kramerius, Solr or CNPG. CNPG's operator and PostgreSQL replication
need their own carefully scoped rules; they are outside this feature.

After enabling, check from a permitted and an unpermitted pod with
`kubectl exec <pod> -- nc -z <service> <port>`.
