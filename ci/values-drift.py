"""Fails when a key documented in templates/*/values.part.yaml is missing from values.yaml.

The part files document each component's values next to its templates; values.yaml
is what Helm actually reads. They are synced by hand, so a key that exists only in
a part file looks configurable in the docs and silently does nothing.
"""

import pathlib
import sys

import yaml

CHART_ROOT = pathlib.Path(__file__).resolve().parent.parent


def leaf_paths(node, prefix=()):
    if isinstance(node, dict) and node:
        for key, value in node.items():
            yield from leaf_paths(value, prefix + (key,))
        return

    yield prefix


def contains(values: dict, path: tuple) -> bool:
    node = values
    for key in path:
        if not isinstance(node, dict) or key not in node:
            return False
        node = node[key]
    return True


def main() -> int:
    values = yaml.safe_load((CHART_ROOT / "values.yaml").read_text())
    missing = []
    for part in sorted(CHART_ROOT.glob("templates/*/values.part.yaml")):
        documented = yaml.safe_load(part.read_text()) or {}
        for path in leaf_paths(documented):
            if not contains(values, path):
                missing.append(f"{part.relative_to(CHART_ROOT)}: {'.'.join(map(str, path))}")

    for line in missing:
        print(f"FAIL not in values.yaml: {line}")
    return 1 if missing else 0


if __name__ == "__main__":
    sys.exit(main())
