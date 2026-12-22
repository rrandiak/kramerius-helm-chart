# Workers

Workers are the background task execution units of Kramerius 7. Each logical worker group maps
to an independent Kubernetes StatefulSet. Groups run in parallel, can each accept different
process profile subsets, and are individually scalable. Workers pull jobs by registering their
stable per-pod DNS address with Process Manager; Process Manager then calls back into each pod
to dispatch individual tasks.

Job state (status, queue) lives in Process Manager, and workers talk to it over its HTTP API.
Their `configuration.properties` still carries the Kramerius JDBC settings from `databases.*`,
because the processes they run read and write the Kramerius database.

## Position in the Stack

```mermaid
flowchart TD
  PM[Process Manager] -->|HTTP dispatch
per-pod callback URL| WC[worker-curator
StatefulSet-0..N]
  PM -->|HTTP dispatch
per-pod callback URL| WI[worker-ingest
StatefulSet-0..N]
  PM -->|HTTP dispatch
per-pod callback URL| WO[worker-...]

  WC --> SA[storage-akubra]
  WC --> SM[storage-media]
  WI --> SI[storage-import]
  WI --> LS[lock-server]
```

## Kubernetes Resources

One set of resources is created **per worker group** defined in `workerGroups`:

| Resource | Name pattern | Notes |
|---|---|---|
| StatefulSet | `worker-<name>` | Headless; `replicas` from group config |
| Service (headless) | `worker-<name>` | `clusterIP: None`; enables stable per-pod DNS |
| ServiceAccount | `worker-<name>` | Dedicated per group |
| ConfigMap | `worker-<name>-config` | Rendered `configuration.properties`, `mail.properties`, `server.xml`, `lp.xml` |
| ConfigMap | `workers-logging` | Tomcat `logging.properties`, shared by all groups |

The headless Service is critical: it gives each pod the DNS name
`<pod>.<svc>.<namespace>.svc.cluster.local` that workers advertise back to Process Manager
for dispatch callbacks.

## PVCs / Volumes

| Mount path in pod | Volume source | Access mode | Purpose |
|---|---|---|---|
| `/usr/local/tomcat/logs` | `worker-tomcat-logs` (`tomcatLogs`) | ReadWriteOnce per pod by default | Tomcat and Catalina logs |
| `/root/.processplatform` | `worker-process-logs` (`processLogs`) | ReadWriteOnce per pod by default | Process platform log output |
| `/root/.kramerius4/lp.xml` | `worker-<name>-config` key `lp.xml` | ReadOnly | Always mounted; empty when no `lpXml` is set |
| `/root/.kramerius4/mail.properties` | `worker-<name>-config` key `mail.properties` | ReadOnly | Worker mail transport configuration |
| javaagent paths | `javaagents-dir` (`storages.javaagents`) | ReadOnly | Only when `javaagents` or OTel is configured |
| `/data/akubra/objectStore` | Akubra object store PVC | ReadWriteMany | Object storage (when process types require it) |
| `/data/akubra/datastreamStore` | Akubra datastream PVC | ReadWriteMany | Datastream storage |
| `/data/imageserver` | imageserver media PVC | ReadWriteMany | Image derivatives |
| `/data/audioserver` | audioserver media PVC | ReadWriteMany | Audio derivatives |
| `/data/pdfserver` | pdfserver media PVC | ReadWriteMany | PDF derivatives |
| `/data/import/*` | import PVC(s) | ReadWriteMany | Source ingest directories; multiple import volumes supported |
| any path | `extra-<name>` (`workerGroups[].extraMounts`) | depends on backend | Per-group NFS export or existing PVC at an arbitrary path |

Both log volumes follow `type` like the other components: `pvc` (default) is a
`volumeClaimTemplate`, one ReadWriteOnce PVC per pod; `nfs` is an inline NFS volume; and
`existingClaim` mounts an existing PVC. With `nfs` or `existingClaim` the volume is shared by
every pod of the group. Tomcat logs then go to a subdirectory named after the pod; process
logs need no subdirectory, because the process platform already writes one per pod. All other
volumes are shared across group replicas.

## Configuration

### Worker Groups

Each entry in `workerGroups` produces a full set of Kubernetes resources. The minimum viable
group only requires `name` and `replicas`.

```yaml
workerGroups:
  - name: curator
    replicas: 1
    workerLoopSleepSecs: 10
    workerLoopPrintSecs: 30
    catalinaOptsMemory: "-Xms512M -Xmx2G"
    resources:
      requests:
        cpu: 250m
        memory: 640Mi
      limits:
        cpu: 1500m
        memory: 3Gi
```

### Image Override per Group

By default all groups use `workersDefaults.image`. Override per group with:

```yaml
workerGroups:
  - name: ingest
    replicas: 2
    image:
      repository: ceskaexpedice/curator-worker
      tag: "7.2.5"
      pullPolicy: Always
```

### Profile Subset

`profilesSubset` restricts which process types a group will accept. Leave it empty (or unset)
to accept all types. Use comma-separated profile names to limit a group.

```yaml
workerGroups:
  - name: ingest
    replicas: 2
    profilesSubset: "import,new_indexer_index_object"
```

This is the primary mechanism for workload specialisation: dedicate one group to heavy import
jobs and another to fast re-index tasks.

### Javaagent and OTel

Each group supports zero-to-many javaagents (`workersDefaults.javaagents` and the group's
own). The JARs come from the shared `javaagents` storage. OpenTelemetry settings are taken
from `observability.otel.workersDefault` (with optional per-group `otel` override).

The chart assembles `CATALINA_OPTS` as `catalinaOptsMemory` + javaagent flags +
`catalinaOptsExtra`; `catalinaOptsOverride` replaces it entirely. `env.CATALINA_OPTS` is
**ignored**, so set the heap in `catalinaOptsMemory`. OTel flags go to
`JAVA_TOOL_OPTIONS` instead, because plugin jobs run in child JVMs that the worker starts
with plain `java`: they ignore `CATALINA_OPTS` but inherit the environment.

```yaml
workerGroups:
  - name: curator
    catalinaOptsMemory: "-Xms1G -Xmx4G"
    catalinaOptsExtra: "-Dcustom.worker.flag=true"
```

### Configuration Properties Extra

Append arbitrary `key=value` lines to the rendered `configuration.properties` ConfigMap entry.

```yaml
workerGroups:
  - name: curator
    config:
      configurationPropertiesExtra: |
        some.custom.flag=true
```

### Worker-specific configuration.properties map

Use `workersDefaults.configuration` for shared worker-only keys,
and `workerGroups[].configuration` to override/extend by group.
Both are key-value maps (not raw string blocks).

### mail.properties

Define default mail settings in `workersDefaults.mail` and optionally
override per group with `workerGroups[].mail`. The resulting file is mounted
at `/root/.kramerius4/mail.properties`. Values are key-value maps (not raw string blocks).

### server.xml and lp.xml Overrides

Group values win; when they are empty, `workersDefaults.config.serverXml` and
`workersDefaults.config.lpXml` are used. `server.xml` is mounted only when non-empty, so an
empty value keeps the image's file. `lp.xml` is **always** mounted, as an empty file when
both values are empty, so it replaces any `lp.xml` the image might ship.
`lpXml` configures the Logs Platform XML descriptor specific to Kramerius process logging.

```yaml
workerGroups:
  - name: curator
    config:
      serverXml: ""    # empty keeps the image's server.xml
      lpXml: ""        # empty mounts an empty lp.xml
```

### Extra Mounts per Group

Every other worker volume is either at a path fixed by the template or comes from a global
`storages.*` key, so it appears in **all** groups. `extraMounts` is the per-group escape hatch:
it mounts an NFS export or an existing PVC at any path in that group's pods only.

```yaml
workersDefaults:
  extraMounts: []          # optional; prepended to every group's list

workerGroups:
  - name: public
    replicas: 1
    image:
      repository: ceskaexpedice/public-worker
      tag: "7.2.5"
    extraMounts:
      - name: dochub-permanent                       # volume name: extra-dochub-permanent
        mountPath: /root/.kramerius4/docs/permanent
        type: nfs
        nfsServer: ""                                # empty uses storages.defaultNfsServer
        nfsPath: /export/kramerius/docs/permanent
        readOnly: false
      - name: dochub-user-out
        mountPath: /root/.kramerius4/docs/user-out
        type: nfs
        nfsPath: /export/kramerius/docs/user-out
      - name: fonts
        mountPath: /root/.kramerius4/fonts
        type: nfs
        nfsPath: /export/kramerius/fonts
        readOnly: true
      - name: legacy
        mountPath: /data/legacy
        type: pvc
        existingClaim: some-existing-pvc
```

| Field | Required | Notes |
|---|---|---|
| `name` | yes | DNS-1123 label, max 57 chars; unique within the group; volume is named `extra-<name>` |
| `mountPath` | yes | Absolute path; must not collide with a built-in mount or another entry in the same group |
| `type` | yes | `nfs` — inline NFS volume; `pvc` — mounts `existingClaim` |
| `nfsServer` | no (`nfs`) | Empty falls back to `storages.defaultNfsServer`; render fails if both are empty |
| `nfsPath` | yes (`nfs`) | Export path on the NFS server |
| `existingClaim` | yes (`pvc`) | This feature never creates PVs/PVCs — use `storages.*` for chart-managed claims |
| `readOnly` | no | Mount-level flag, default `false` |

`type: pvc` deliberately takes an existing claim only; chart-managed PV/PVC pairs belong in
`storages.*`, which avoids per-group duplicates of the same cluster-scoped PV.

The example above is the DocHub case: `dochub.storage.permanent` and `dochub.storage.user`
default to `${sys:user.home}/.kramerius4/docs/{permanent,user-out}`, so mounting at those exact
paths needs no `configuration.properties` change. Paths under `/root/.kramerius4` nest inside the
config-dir `emptyDir` — kubelet mounts the parent first, the same way the built-in
`configuration.properties` subPath mount already works.

Changes to `extraMounts` roll the group's pods automatically: `kramerius.checksum.workerPod`
hashes the whole group.

### Tomcat Logs

`workersDefaults.tomcatLogs` applies to every group unless the group sets its own
`tomcatLogs`. With `type: pvc`, each StatefulSet has its own `volumeClaimTemplates`
entry, so PVCs are per pod and scoped per group.

```yaml
workersDefaults:
  tomcatLogs:
    type: pvc
    storageClass: nfs
    size: 5Gi
    existingClaim: ""
    nfsServer: ""
    nfsPath: ""
```

### Process Logs

`workersDefaults.processLogs` (or a group's own `processLogs`) is mounted at
`/root/.processplatform`. With the default `type: pvc` every pod gets its own PVC; with
`nfs` or `existingClaim` all pods of the group share the volume, each writing to its own
subdirectory.

```yaml
workersDefaults:
  processLogs:
    type: pvc
    storageClass: nfs
    size: 5Gi
    existingClaim: ""
    nfsServer: ""
    nfsPath: ""
```

## Resource Requests / Limits

`workersDefaults.resources`, deep-merged with the group's own `resources` (the group wins).

| | Request | Limit |
|---|---|---|
| CPU | 250m | 1500m |
| Memory | 640Mi | 3Gi |

Adjust memory limit in tandem with the `-Xmx` in `catalinaOptsMemory`. Import-heavy groups may require
larger CPU limits during peak ingest.

## Dependencies

| Component | Protocol | Purpose |
|---|---|---|
| `process-manager` | HTTP | Job dispatch and callback; workers register their pod URL |
| `lock-server` | Hazelcast TCP 5701 | Distributed lock for operations that must not run concurrently |
| `database` | PostgreSQL | Kramerius database, used by the processes the worker runs |
| `storage-akubra` | filesystem (PVC) | Object and datastream storage access |
| `storage-import` | filesystem (PVC) | Source material for ingest processes |
| `storage-media` | filesystem (PVC) | Image/audio/PDF derivative storage |
| `keycloak` | config | Keycloak section in worker `configuration.properties` |

## Notes

- **Headless Service is mandatory.** Without a headless Service the stable per-pod DNS name
  (`<pod>.<svc>.<ns>.svc.cluster.local`) is not resolvable. Process Manager uses this address
  for dispatch callbacks. Removing or patching the headless Service will break job delivery.
- **WORKER_BASE_URL is auto-generated.** The Helm template derives each pod's callback URL from
  the pod name and the headless Service DNS, so you do not set it manually.
- **Multiple import volumes.** The chart supports mounting more than one import PVC per worker
  group. Each import volume maps to a distinct path under `/data/import/*`.
- **extraMounts is per group.** Unlike `storages.*` volumes (global, mounted in every group),
  `extraMounts` entries appear only in the groups that declare them. NFS entries are inline
  volumes — no PV, no PVC, nothing cluster-scoped to clean up on release deletion.
- **Profile subsets and replicas are independent knobs.** You can have a single-replica group
  for serial imports and a 3-replica group for parallel re-indexing, each with different profile
  subsets, using the same worker image.
- **Shared log volumes need ReadWriteMany.** Only with `existingClaim` on more than one pod;
  the default per-pod PVCs work with any storage class.
