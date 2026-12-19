"""Helpers over rendered Helm manifests for the CI checks.

  parse   <manifest>                 exit non-zero unless every document parses as YAML
  leaks   <manifest> <marker>        exit non-zero if <marker> appears outside a kind: Secret
  extract <manifest> <dir> <key>...  write ConfigMap data entries named <key> (globs allowed)
                                     to <dir>/<configmap>/<key>
"""

import fnmatch
import pathlib
import sys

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


def main(arguments: list[str]) -> int:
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
