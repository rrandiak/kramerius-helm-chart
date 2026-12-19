# Agents (kramerius-agents)

Optional. [kramerius-agents](https://github.com/moravianlibrary/kramerius-agents) is an
MCP server with read-only tools over the public Kramerius client API (search, fulltext,
items, pages, images), plus the documents agents that call the API directly need:
`llms.txt`, an API guide, search fields, recipes, an OpenAPI spec and an Agent Skill.
It holds no state and no credentials: it calls the anonymous public API like any client
and relays OCR text only under licences the library marks `open`.

## Position in the Stack

```mermaid
flowchart TD
  A[AI agent / MCP client] -->|HTTPS| N[Ingress / Gateway API]
  N --> GW[OpenResty gateway
rate limits, logs, terms link]
  R[init container: kramerius-agents render] -->|documents + nginx includes| GW
  GW -->|/llms.txt, /agents/…, openapi.json| F[rendered files]
  GW -->|/mcp| S[kramerius-agents Service :8080]
  GW -->|everything else| PUB[kramerius-public]
  S --> D[kramerius-agents Deployment]
  D -->|client API, via the gateway Service| GW
```

The gateway pod's init container runs `kramerius-agents render` from the same image: it
writes the documents, filled for the library with the collection counted once, and the nginx
includes that serve them into a volume the gateway reads. The documents need no running
service. With `agents.mcp.enabled` the includes also send `/mcp` to the Deployment. Exact
locations win over the Kramerius route, so these paths never reach Kramerius:

| Path | Served from | Notes |
|---|---|---|
| `/llms.txt` | rendered file | Entry point for agents, with the collection counts of the render |
| `/agents/api-guide.md`, `search-fields.md`, `recipes.md`, `openapi.yaml`, `skill/kramerius/SKILL.md` | rendered files | Each with its media type; nothing else under `/agents/` |
| `/openapi.json`, `/search/api/client/v7.0/openapi.json`, `…/swagger.json` | gateway | 301 to `/agents/openapi.yaml` |
| `/mcp` | Deployment | Streamable HTTP, stateless; 60 s read timeout, 1 MB body |

A failed render only logs: the gateway then serves Kramerius without the documents rather than
not at all. `/health` and `/version` are not routed; the probes use them inside the cluster.

## Kubernetes Resources

| Resource | Name | Notes |
|---|---|---|
| Init container | `agents-render` in the gateway pod | `agents.enabled`; writes to the `agents-site` volume |
| Deployment | `kramerius-agents` | `agents.mcp.enabled`; `agents.replicas`, stateless |
| Service | `kramerius-agents` | `agents.mcp.enabled`; ClusterIP, port 8080 |

No ConfigMaps or Secrets: the configuration is environment variables, the same for both.

## Configuration

```yaml
agents:
  enabled: true
  image:
    repository: registry.example.com/kramerius-agents
    tag: "0.1.0"
  libraryName: "Moravian Library in Brno"
  webClientUrl: "https://www.digitalniknihovna.cz/mzk"

gateway:
  termsOfServiceUrl: "https://www.mzk.cz/podminky-uziti"
```

| Key | Default | Env | Description |
|---|---|---|---|
| `agents.enabled` | `false` | | The documents on the gateway (init container and includes) |
| `agents.mcp.enabled` | `true` | | The MCP Deployment and Service, and `/mcp` |
| `agents.replicas` | `2` | | Any replica answers any request |
| `agents.image.repository` | `kramerius-agents` | | No public registry yet: `make image` in kramerius-agents, then push |
| `agents.image.tag` | `0.1.0` | | |
| `agents.image.pullPolicy` | `IfNotPresent` | | |
| `agents.image.pullSecret` | `""` | | |
| `agents.libraryName` | `""` | `LIBRARY_NAME` | Required. The name agents see |
| `agents.publicUrl` | `https://<networking.api.host>` | `PUBLIC_URL` | Where the service is reached; links in its documents point here |
| `agents.krameriusApiUrl` | `<publicUrl>/search/api/client/v7.0` | `KRAMERIUS_API_URL` | In links; must end with `/api/client/v7.0` |
| `agents.krameriusUpstreamUrl` | `http://gateway-openresty.<namespace>.svc/search/api/client/v7.0` | `KRAMERIUS_UPSTREAM_URL` | Where the service and the render call Kramerius |
| `agents.webClientUrl` | `""` | `WEB_CLIENT_URL` | Required. Item links are `<url>/uuid/<pid>` |
| `agents.mcpAllowedOrigins` | `[]` | `MCP_ALLOWED_ORIGINS` | Browser Origins allowed on `/mcp`; empty allows only requests without one |
| `agents.clientToken` | `""` | `KRAMERIUS_CLIENT_TOKEN` | Secret sent as `X-Kramerius-Client-Token`; stored in the `kramerius-agents` Secret |
| `agents.existingSecret` | `""` | `KRAMERIUS_CLIENT_TOKEN` | Your own Secret with the key `client-token`, instead of `clientToken` |
| `agents.termsUrl` | `gateway.termsOfServiceUrl` | `TERMS_URL` | Terms of use the service links to; omitted when both are empty |
| `agents.resources` | 100m / 256Mi request, 512Mi limit | | The Deployment |
| `agents.render.resources` | 100m / 128Mi request, 256Mi limit | | The init container |

Missing `libraryName` or `webClientUrl`, or an API URL that does not end with
`/api/client/v7.0`, fails the render instead of a crash loop at startup.

## Notes

- **Calls pass the gateway, as their MCP client.** The service and the render call the
  gateway's Service inside the cluster: no round trip through the ingress, but the gateway's
  rate limits, bans and logs apply. Each call made for a tool call carries `X-Forwarded-For`
  with the MCP client's chain; the agents pods are in `gateway.trustedProxyCidrs` (the
  default private ranges), so the gateway limits, bans and logs each MCP client by its own
  address, not all of them by the pod's. Keep the pod network in that list.
- **Recognising the service.** Every call carries `X-Kramerius-Client-App: kramerius-agents`
  (in the logs), which anyone can send, so never give it better limits. For limits of its
  own, set `agents.clientToken` and add a profile in the management client matching the
  header `X-Kramerius-Client-Token` with that value. Kramerius may grant cluster addresses `terminal` licences; the service relays
  text only under `open` ones whatever Kramerius returns.
- **Counts are those of the render.** `llms.txt` counts the collection when the gateway pod
  starts, through the gateway Service: during a rollout the old pod answers, but on a first
  install nothing does yet, and `llms.txt` shows a neutral line until the next start.
- **Shared egress.** MCP clients such as Claude and ChatGPT call from their providers'
  shared addresses, so a strict per-IP limit on `/mcp` throttles many users at once.
- **Terms of use.** With `gateway.termsOfServiceUrl` set, the gateway adds the
  `Link: <url>; rel="terms-of-service"` header to every response and the service gets
  the same URL as `TERMS_URL`; the header is not duplicated.
- **Not the observability MCP.** `observability.mcp` is an MCP server over the
  ClickHouse telemetry, for operators; this one is for the public.
- Changing `agents.*` or the terms URL rolls the agents pods and the gateway, which
  renders the documents again.
