# Kramerius Public

The `kramerius-public` feature deploys the user-facing Kramerius 7 application
instance. It serves the public search API, IIIF image and presentation APIs,
the document viewer, and the OAI-PMH endpoint. All storage access is
read-only: this instance reads digital objects and datastreams from the shared
Akubra stores but never writes to them. Writes that do occur (session state,
process submissions, access logging) go exclusively to the PostgreSQL database
managed by the `database` feature.

The workload is designed for horizontal scaling. Replicas share the same
read-only Akubra mounts and connect to the same Solr, PostgreSQL, and
Hazelcast endpoints. Pod anti-affinity rules prevent two replicas from landing
on the same Kubernetes node, maximising availability during node maintenance.

## Position in the Stack

```mermaid
flowchart TD
  U[Internet / internal users] --> NET[networking / gateway
default route]
  NET -->|HTTP| PUB[kramerius-public
StatefulSet replicas >= 1
Tomcat 9 :8080]

  PUB --> DB[database cnpg/postgres]
  PUB --> SOLR[index-solr search/process]
  PUB --> LOCK[lock-server :5701]
  PUB --> KEY[keycloak]
  PUB --> AKU[storage-akubra objectStore + datastreamStore
RO mounts]
  PUB --> PM[process-manager]
```

## Kubernetes Resources

| Resource | Name | Notes |
|---|---|---|
| StatefulSet | `kramerius-public` | Replicas configurable, minimum 1 enforced by Helm validation |
| Service | `kramerius-public` | Headless (`clusterIP: None`), port 8080; the gateway resolves it to pick a pod |
| ServiceAccount | `kramerius-public` | Bound to StatefulSet pods |
| ConfigMap | `kramerius-public-config` | Generated `configuration.properties`, optional `server.xml` override |
| ConfigMap | `kramerius-public-logging` | Tomcat `logging.properties` |
| HorizontalPodAutoscaler | `kramerius-public` | Only with `autoscaling.enabled` |
| PodDisruptionBudget | `kramerius-public` | With autoscaling, or `replicas > 1`; `maxUnavailable: 1` |

## PVCs / Volumes

| Mount path in pod | Volume source | Access mode | Purpose |
|---|---|---|---|
| `/data/akubra/objectStore` | Akubra object store PVC | ReadOnly | Stores FOXML objects |
| `/data/akubra/datastreamStore` | Akubra datastream store PVC | ReadOnly | Stores binary datastreams |
| `/usr/local/tomcat/logs` | Tomcat logs (see below) | ReadWriteOnce per pod by default | Persisted Tomcat / app logs |
| javaagent paths | `javaagents-dir` (`storages.javaagents`) | ReadOnly | Only when `javaagents` or OTel is configured |
| any path | `extra-<name>` (`krameriusPublic.extraMounts`) | depends on backend | NFS export or existing PVC at an arbitrary path |

### Extra mounts

Every other volume above sits at a path fixed by the template or comes from a global
`storages.*` key. `extraMounts` is the escape hatch: it mounts an NFS export or an
**existing** PVC at any path in the public pods. It never creates a PVC — use
`storages.*` for chart-managed storage.

```yaml
krameriusPublic:
  extraMounts:
    - name: shared-fonts                 # volume name: extra-shared-fonts
      mountPath: /opt/fonts
      type: nfs
      nfsServer: ""                      # empty uses storages.defaultNfsServer
      nfsPath: /export/kramerius/fonts
      readOnly: true
    - name: reports
      mountPath: /data/reports
      type: pvc
      existingClaim: reports-pvc
```

Validated at render time by `kramerius.extraMounts.validate` (shared with worker groups):
`name` must be a DNS-1123 label of at most 57 chars, `mountPath` must be absolute and must
not collide with a built-in mount or a `customConfigs` mountPath, names and paths must be
unique, and `type` must be `nfs` (needs `nfsPath` plus a server) or `pvc` (needs
`existingClaim`). Changes roll the pods — `checksum/kramerius-values` hashes the whole
`krameriusPublic` block.

For **file content** rather than a volume, use `customConfigs`, which mounts inline
content from the app ConfigMap.

### Tomcat logs volume

The Tomcat logs volume can be provisioned in three ways, controlled by
`krameriusPublic.tomcatLogs.type`:

| `type` value | Behaviour |
|---|---|
| `pvc` (default) | A `volumeClaimTemplate`: each pod gets its own ReadWriteOnce PVC (`storageClass`, `size`) |
| `nfs` | An inline NFS volume (`nfsServer`, default `storages.defaultNfsServer`, + `nfsPath`); no PV or PVC is created |
| `existingClaim` | Mounts the existing PVC `existingClaim`; each pod writes to a subdirectory named after the pod. Needs ReadWriteMany for more than one replica |

Any other `type`, or `existingClaim` without a name, fails the render.

```yaml
krameriusPublic:
  tomcatLogs:
    type: pvc           # or "nfs" / "existingClaim"
    storageClass: nfs
    size: 5Gi
    # For type: nfs:
    # nfsServer: "nas.example.com"
    # nfsPath: "/exports/kramerius/public/logs"
    # For type: existingClaim:
    # existingClaim: "my-existing-logs-pvc"
```

## Configuration

### Replica count

Helm enforces `replicas >= 1` with a `fail` guard. Setting `replicas: 0` will
cause `helm install` / `helm upgrade` to abort with an error.

```yaml
krameriusPublic:
  replicas: 2   # scale out for production
```

### Horizontal autoscaling

Autoscaling is optional and disabled by default. When enabled, an
`autoscaling/v2` HPA scales the public StatefulSet using **CPU only**; JVM
memory is committed at startup and does not provide a useful demand signal.
The target is a percentage of `resources.requests.cpu`, not the CPU limit.
Keep the current CPU request until you have measured a normal week of
steady-state use. Compare `v_jvm_health` with per-container CPU usage, for
example `rate(container_cpu_usage_seconds_total{container="kramerius-public"}[5m])`,
over that period. Use the steady-state figure to tune `requests.cpu` and the
target rather than guessing.

New JVM replicas take minutes to JIT-compile and warm their caches. The default
behavior adds at most one pod every 120 seconds and waits 15 minutes before
scaling down, so HPA is a cushion for sustained load, not a spike absorber.
The readiness probe is required while autoscaling is enabled: it keeps a cold
replica out of the Service until the application is ready.

The existing default `affinity.type: hard` spreads replicas across distinct
nodes, which also caps the schedulable replica count at the node count. HPA
cannot detect that cap; extra replicas remain Pending. Use `affinity.type:
soft` for elastic scaling, or set `allowHardAffinity: true` only when
`maxReplicas` is compatible with the available nodes. With autoscaling on,
StatefulSet `replicas` is omitted so Helm does not reset the count on upgrade.
The chart renders a PDB with `maxUnavailable: 1` while autoscaling is on or
when fixed `replicas` is greater than one.

| Value | Default | Purpose |
|---|---:|---|
| `autoscaling.enabled` | `false` | Render the HPA and delegate replica count to Kubernetes |
| `autoscaling.minReplicas` / `maxReplicas` | `2` / `4` | HPA bounds; hard affinity requires the maximum to fit available nodes |
| `autoscaling.targetCPUUtilizationPercentage` | `70` | Average CPU target as a percentage of `resources.requests.cpu` |
| `autoscaling.allowHardAffinity` | `false` | Acknowledge the node-count cap when autoscaling with hard affinity |
| `autoscaling.behavior` | see values | Scale-up and scale-down stabilization and rate limits |

```yaml
krameriusPublic:
  autoscaling:
    enabled: true
    minReplicas: 2
    maxReplicas: 4
    targetCPUUtilizationPercentage: 70
    allowHardAffinity: false
```

### Image

```yaml
krameriusPublic:
  image:
    repository: ceskaexpedice/kramerius
    tag: "7.2.5"
    pullPolicy: Always
```

Pin `tag` to an immutable digest in production environments to make
rollbacks predictable.

### JVM and Tomcat tuning

Base JVM memory flags are set via `catalinaOptsMemory`. Allocate at least
4 GiB heap for production workloads. The `TOMCAT_PASSWORD` env variable
sets the Tomcat Manager password. It is required: the render fails when it is
empty or `changeme`.

```yaml
krameriusPublic:
  catalinaOptsMemory: "-Xms4g -Xmx8g"
  env:
    TOMCAT_PASSWORD: "<generate: openssl rand -hex 16>"
```

### Java agents and OTel

Multiple Java agents are supported. OTel settings are configured under
`observability.otel.krameriusPublic`. The final `CATALINA_OPTS` is assembled
by the chart: `catalinaOptsMemory` + javaagent flags + OTEL flags + `catalinaOptsExtra`.

```yaml
krameriusPublic:
  catalinaOptsExtra: "-Dcustom.public.flag=true"
```

### application configuration

`configuration.properties` is generated from the union of:
- Solr endpoints from `solrConfig.*`
- Database section from `databases.*`
- Keycloak / auth settings from `auth.keycloak.*`
- Process Manager host (chart-computed)
- Lock-server section from `hazelcast.*`
- CDK section from `cdk` (if enabled)
- Commons section from `krameriusCommon`
- Akubra section from `akubraConfig.*` (if enabled)
- Import section from `storages.imports.*`
- Media section from `convert.*`
- Any additional lines from `configurationPropertiesExtra`

```yaml
krameriusPublic:
  serverXml: |
    # Optional full replacement for Tomcat server.xml.
    # (preferred key; config.serverXml kept for backward compatibility)
    <Server port="8005" shutdown="SHUTDOWN"></Server>
  config:
    configurationPropertiesExtra: |
      # Freeform key=value lines appended verbatim to configuration.properties
      some.custom.property=value
    serverXml: ""  # legacy location, still supported
```

### Probes

Both probes take a standard Kubernetes probe object and are omitted when empty.
The chart default is a readiness probe only; there is no liveness probe, because on
a JVM under GC pressure it turns a slow pod into a restart loop. Add one only after
watching the readiness signal in production. Set `readinessProbe: null` to disable
it (not allowed with autoscaling).

```yaml
krameriusPublic:
  livenessProbe: {}
  readinessProbe:
    httpGet:
      path: /search/api/client/v7.0/info
      port: tomcat
    initialDelaySeconds: 30
    periodSeconds: 10
    timeoutSeconds: 5
    failureThreshold: 6
```

### Environment variable summary

| Variable | Source | Purpose |
|---|---|---|
| `CATALINA_OPTS` | values/helpers | JVM heap, per-app javaagent flags, and optional OTEL flags; `catalinaOptsOverride` replaces it entirely |
| `TOMCAT_PASSWORD` | values | Tomcat Manager web UI password |
| `PROCESS_MANAGER_URL` | chart (auto) | HTTP URL of the process-manager service |
| `HAZELCAST_SERVER_ADDRESSES` | chart (auto) | `hazelcast.<namespace>.svc.cluster.local:5701` |
| `TZ` | chart | Timezone; defaults to `Europe/Prague` |

## Resource Requests / Limits

The memory limit must comfortably exceed the JVM `-Xmx` value to leave room
for Metaspace, thread stacks, and native libraries (typically +2–3 GiB over
`-Xmx`).

| | Request | Limit |
|---|---|---|
| CPU | 500m | 2000m |
| Memory | 6Gi | 11Gi |

To override:

```yaml
krameriusPublic:
  resources:
    requests:
      cpu: "500m"
      memory: 6Gi
    limits:
      cpu: "2000m"
      memory: 11Gi
```

`requests.cpu` is also the denominator for HPA utilization. Measure first as
described in [Horizontal autoscaling](#horizontal-autoscaling); the chart does
not raise the request automatically.

## Dependencies

| Component | Protocol | Purpose |
|---|---|---|
| `database` (cnpg) | PostgreSQL (TCP 5432) | Session state, process submissions, access logs |
| `index-solr` | HTTP | Full-text search, processing index, monitoring |
| `lock-server` | Hazelcast TCP 5701 | Distributed locking for coordinated operations |
| `keycloak` | HTTP (OIDC) | Authentication and authorisation token validation |
| `process-manager` | HTTP | Process submission and status polling |
| `storage-akubra` | PVC mount (RO) | Object and datastream binary storage |
| `networking` / gateway | HTTP | Inbound request routing |

## Notes

- Akubra mounts are always `ReadOnly` for the public instance. The chart will
  not render a writable Akubra mount regardless of the storage feature
  configuration.
- With the default `tomcatLogs.type: pvc` every replica gets its own log PVC, so
  scaling out needs no ReadWriteMany storage. Only `existingClaim` shares one PVC.
- Pod anti-affinity is configurable via `krameriusPublic.affinity.type`
  (`hard`/`soft`) and defaults to `hard` in `values.yaml`.
- `keycloak.json` is mounted from the `kramerius-keycloak` ConfigMap produced
  by the `keycloak` feature. Ensure that feature is enabled and
  configured before deploying the public instance.
- The IIIF image server workload (image-server / Cantaloupe) is a separate
  deployment. Kramerius Public delegates IIIF Image API tile serving to it;
  see the `storage-media` feature for details.
