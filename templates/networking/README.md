# Networking

North-south exposure for Kramerius workloads. Everything is configured under
`networking.*`. Depending on `networking.mode`, the chart renders either:

- `ingress` (the default): one Kubernetes Ingress per host, with `networking.className`;
- `gatewayApi`: one Gateway (`networking.gatewayClassName`) with an HTTPS listener per
  host, and one HTTPRoute per backend.

`networking.enabled: false` renders neither; bring your own edge.

## Hosts

| Host | Values | Backend | Rendered when |
|------|--------|---------|---------------|
| API | `networking.api` | `gateway-openresty` (all paths) | always |
| Process manager | `networking.processManager` | `process-manager` | always |
| Admin | `networking.admin` | `admin-client` | `adminClient.enabled` |
| HyperDX | `networking.hyperdx` | HyperDX | `observability.enabled` |
| Gateway manager | `networking.gatewayManager` | `gateway-management-client` (legacy) | `gateway.managementClient.enabled` |
| Slack | `networking.slack` | `gateway-policy-service`, `/slack/commands` only | `gateway.slack.enabled` |
| MCP | `networking.mcp` | `mcp-clickhouse` | `observability.mcp` is on and `networking.mcp.host` is set |

Each host takes `host`, `tlsSecretName` and `annotations`. The render fails when a
rendered host is missing its `host` or `tlsSecretName`.

kramerius-public, kramerius-curator (`gateway.curatorPathPrefix`) and the kramerius-agents
MCP endpoint (`/mcp`) have no host of their own: they are reached through the API host,
so every request to them passes the gateway's rate limits and access log. The admin
client and the process manager bypass the gateway.

`mcp-clickhouse` is ClusterIP-only unless `networking.mcp.host` is set. Once exposed, its
bearer token (`observability.mcp.authToken`) is its only protection.

## Authentication

There are no chart-level auth flags. To require authentication on a host (an OIDC
proxy, an IP allowlist), add the controller's annotations to that host's `annotations`
map, for example `nginx.ingress.kubernetes.io/auth-url` and `auth-signin` for
ingress-nginx.

## Client affinity

With ingress-nginx, `networking.api.clientAffinity` (enabled by default) adds
`nginx.ingress.kubernetes.io/upstream-hash-by` (`hashBy`, default `$remote_addr`) to the
API Ingress, so one client keeps reaching the same gateway replica. That keeps its rate
limit counters on one pod between peer syncs. The controller must see real client
addresses (`externalTrafficPolicy: Local` or PROXY protocol); otherwise all clients hash
as the load balancer's address. Check the address in the gateway access logs.

Gateway API has no standard source-IP hashing; configure your implementation's
equivalent if it has one.

This is separate from the gateway's own rendezvous hashing, which picks the
kramerius-public pod for a client.

## Example

```yaml
networking:
  enabled: true
  mode: ingress            # or gatewayApi
  className: nginx         # ingress mode
  gatewayClassName: ""     # gatewayApi mode, e.g. cilium, istio, envoy-gateway
  api:
    host: k7.example.com
    tlsSecretName: kramerius-gateway-tls
    clientAffinity:
      enabled: true
      hashBy: "$remote_addr"
    annotations:
      cert-manager.io/cluster-issuer: letsencrypt
      nginx.ingress.kubernetes.io/real-ip-header: X-Forwarded-For
  processManager:
    host: process-manager.k7.example.com
    tlsSecretName: kramerius-process-manager-tls
  admin:
    host: admin.k7.example.com
    tlsSecretName: kramerius-admin-tls
  hyperdx:
    host: hyperdx.k7.example.com
    tlsSecretName: hyperdx-tls
```

In `gatewayApi` mode, host annotations go on the HTTPRoutes, and `tlsSecretName` becomes
the listener's `certificateRefs`. Routes only attach from the release namespace.

## CDK cross-site users database

**Only relevant when `cdk.enabled` is true** and you run the **`users`** PostgreSQL in two locations with **logical replication** (or equivalent) between them.

- **Ingress / Gateway API in this chart** terminate **HTTP(S)** to Kramerius, admin, process-manager, etc. They **do not** publish PostgreSQL.
- Replication needs **east-west connectivity** between the two Postgres endpoints (typically **TCP 5432**, or TLS via a proxy / cloud provider pattern). Plan that with your **platform / network** team: VPN, VPC peering, private link, security groups, NetworkPolicies on CNPG pods if you restrict egress, and DNS or IP reachability from the **subscriber** cluster to the **publisher** (or vice versa, depending on your topology).
- **Helm values** under `networking.*` do not configure this path; **`values.cdk.yaml`** calls it out in comments next to the networking block so CDK operators do not miss it during design.
