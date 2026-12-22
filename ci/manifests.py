"""Helpers over rendered Helm manifests for the CI checks.

  parse   <manifest>                 exit non-zero unless every document parses as YAML
  leaks   <manifest> <marker>        exit non-zero if <marker> appears outside a kind: Secret
  mounts  <manifest>                 exit non-zero if a volumeMount names no volume of its pod
  extract <manifest> <dir> <key>...  write ConfigMap data entries named <key> (globs allowed)
                                     to <dir>/<configmap>/<key>
"""

import fnmatch
import pathlib
import sys
import argparse

import yaml


def load_documents(manifest: pathlib.Path) -> list[dict]:
    with manifest.open() as stream:
        return [document for document in yaml.safe_load_all(stream) if document]


def extract(manifest: pathlib.Path, target: pathlib.Path, patterns: list[str]) -> int:
    written = 0
    for document in load_documents(manifest):
        if document.get("kind") != "ConfigMap":
            continue

        name = document["metadata"]["name"]
        for key, value in (document.get("data") or {}).items():
            if not any(fnmatch.fnmatch(key, pattern) for pattern in patterns):
                continue

            path = target / name / key
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(value)
            written += 1

    return written


def leaks(manifest: pathlib.Path, marker: str) -> list[str]:
    return [
        f"{document.get('kind')}/{document['metadata']['name']}"
        for document in load_documents(manifest)
        if document.get("kind") != "Secret" and marker in yaml.safe_dump(document)
    ]


def dangling_mounts(manifest: pathlib.Path) -> list[str]:
    """Mounts with no matching pod volume or volumeClaimTemplate.

    Helm renders these without complaint; the API server rejects the pod.
    """
    dangling = []
    for document in load_documents(manifest):
        spec = document.get("spec") or {}
        if document.get("kind") == "CronJob":
            spec = ((spec.get("jobTemplate") or {}).get("spec") or {})
        pod_spec = (spec.get("template") or {}).get("spec")
        if not pod_spec:
            continue

        volumes = {volume["name"] for volume in pod_spec.get("volumes") or []}
        volumes |= {claim["metadata"]["name"] for claim in spec.get("volumeClaimTemplates") or []}
        containers = (pod_spec.get("containers") or []) + (pod_spec.get("initContainers") or [])
        for container in containers:
            for mount in container.get("volumeMounts") or []:
                if mount["name"] not in volumes:
                    dangling.append(
                        f"{document['kind']}/{document['metadata']['name']} "
                        f"container {container['name']} mounts {mount['name']}"
                    )

    return dangling


def select(manifest: pathlib.Path, target: pathlib.Path, maintenance: bool) -> int:
    """Select observability resources and the unlabelled objects they reference.

    The label is the ownership boundary for this smoke install. Dependencies
    are discovered from pod specs so a Secret or ConfigMap can be renamed in
    the chart without maintaining a second hand-written resource list here.
    """
    documents = load_documents(manifest)
    by_identity = {}
    index_by_identity = {}
    for index, document in enumerate(documents):
        metadata = document.get("metadata") or {}
        identity = (document.get("kind"), metadata.get("namespace"), metadata.get("name"))
        by_identity[identity] = document
        index_by_identity[identity] = index

    selected = set()
    pending = []
    for index, document in enumerate(documents):
        metadata = document.get("metadata") or {}
        labels = metadata.get("labels") or {}
        if labels.get("app.kubernetes.io/component") == "observability":
            if document.get("kind") == "Job" and metadata.get("name") == "clickhouse-maintenance" and not maintenance:
                continue
            selected.add(index)
            pending.append(document)

    while pending:
        document = pending.pop()
        spec = document.get("spec") or {}
        if document.get("kind") == "CronJob":
            spec = ((spec.get("jobTemplate") or {}).get("spec") or {})
        pod_spec = spec.get("template", {}).get("spec", {})
        if not pod_spec and document.get("kind") in {"Pod", "Job"}:
            pod_spec = spec.get("template", {}).get("spec", {}) if document.get("kind") == "Job" else spec

        references = []
        if pod_spec.get("serviceAccountName"):
            references.append(("ServiceAccount", pod_spec["serviceAccountName"]))
        for volume in pod_spec.get("volumes", []) or []:
            for ref_type in ("configMap", "secret", "persistentVolumeClaim"):
                ref = volume.get(ref_type) or {}
                name = ref.get("name") or ref.get("claimName")
                if name:
                    kind = {"configMap": "ConfigMap", "secret": "Secret", "persistentVolumeClaim": "PersistentVolumeClaim"}[ref_type]
                    references.append((kind, name))
        for image_secret in pod_spec.get("imagePullSecrets", []) or []:
            if image_secret.get("name"):
                references.append(("Secret", image_secret["name"]))
        containers = (pod_spec.get("containers") or []) + (pod_spec.get("initContainers") or [])
        for container in containers:
            for source in (container.get("envFrom") or []):
                for ref_type in ("configMapRef", "secretRef"):
                    ref = source.get(ref_type) or {}
                    if ref.get("name"):
                        references.append(("ConfigMap" if ref_type == "configMapRef" else "Secret", ref["name"]))
            for env in (container.get("env") or []):
                value_from = env.get("valueFrom") or {}
                for ref_type in ("configMapKeyRef", "secretKeyRef"):
                    ref = value_from.get(ref_type) or {}
                    if ref.get("name"):
                        references.append(("ConfigMap" if ref_type == "configMapKeyRef" else "Secret", ref["name"]))

        namespace = (document.get("metadata") or {}).get("namespace")
        for kind, name in references:
            identity = (kind, namespace, name)
            dependency = by_identity.get(identity)
            if dependency is None:
                # An omitted namespace means the API server's default namespace,
                # which is the namespace of the referencing pod for this chart.
                identity = (kind, None, name)
                dependency = by_identity.get(identity)
            if dependency is None:
                continue
            index = index_by_identity[identity]
            if index not in selected:
                selected.add(index)
                pending.append(dependency)

    output = [document for index, document in enumerate(documents) if index in selected]
    if maintenance:
        output = [document for document in output if document.get("kind") == "Job" and (document.get("metadata") or {}).get("name") == "clickhouse-maintenance"]
        if not output:
            raise ValueError("clickhouse-maintenance Job was not rendered")
    target.parent.mkdir(parents=True, exist_ok=True)
    with target.open("w") as stream:
        yaml.safe_dump_all(output, stream, sort_keys=False)
    return len(output)


def main(arguments: list[str]) -> int:
    if arguments and arguments[0] == "select":
        parser = argparse.ArgumentParser()
        parser.add_argument("command")
        parser.add_argument("manifest", type=pathlib.Path)
        parser.add_argument("target", type=pathlib.Path)
        parser.add_argument("--maintenance", action="store_true")
        args = parser.parse_args(arguments)
        count = select(args.manifest, args.target, args.maintenance)
        print(f"selected {count} resource(s) -> {args.target}")
        return 0

    command, manifest = arguments[0], pathlib.Path(arguments[1])
    if command == "parse":
        try:
            load_documents(manifest)
        except yaml.YAMLError as error:
            print(f"{manifest}: {error}", file=sys.stderr)
            return 1
        return 0

    if command == "leaks":
        leaked = leaks(manifest, arguments[2])
        for resource in leaked:
            print(f"{manifest}: credential outside a Secret in {resource}", file=sys.stderr)
        return 1 if leaked else 0

    if command == "mounts":
        dangling = dangling_mounts(manifest)
        for mount in dangling:
            print(f"{manifest}: {mount}, which is not a volume of that pod", file=sys.stderr)
        return 1 if dangling else 0

    if command == "extract":
        written = extract(manifest, pathlib.Path(arguments[2]), arguments[3:])
        if written == 0:
            print(f"{manifest}: no ConfigMap key matched {arguments[3:]}", file=sys.stderr)
            return 1
        return 0

    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
