#!/usr/bin/env python3
"""Run small source mutations in scratch copies and report which tests catch them."""

from __future__ import annotations

import argparse
import fnmatch
import os
import pathlib
import random
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import time
from collections.abc import Callable

import yaml

ROOT = pathlib.Path(__file__).resolve().parents[2]
REPORT = ROOT / ".run/mutation/report.md"


def visible_code(line: str, language: str, in_block: bool) -> tuple[str, bool]:
    """Return code with comments blanked, and whether a template block comment continues."""
    if language == "template":
        code = []
        i = 0
        while i < len(line):
            if in_block:
                end = line.find("*/}}", i)
                if end < 0:
                    return "".join(code), True
                i = end + 4
                in_block = False
            else:
                start = line.find("{{/*", i)
                if start < 0:
                    code.append(line[i:])
                    break
                code.append(line[i:start])
                i = start + 4
                in_block = True
        return "".join(code), in_block
    if language == "yaml":
        return line.split("#", 1)[0], False
    marker = "--"
    return line.split(marker, 1)[0], False


def replacements(line: str, language: str, in_if: bool = False) -> list[tuple[str, str]]:
    changes: list[tuple[str, str]] = []

    def add(pattern: str, replacement: str | Callable[[re.Match[str]], str], flags: int = 0) -> None:
        for match in re.finditer(pattern, line, flags):
            value = replacement(match) if callable(replacement) else replacement
            changed = line[: match.start()] + value + line[match.end() :]
            if changed != line:
                changes.append((line, changed))

    pairs = {
        "lua": [(r"(?<![=~])==(?![=])", "~="), (r"~=", "=="),
                (r"(?<!<)<=(?![=])", "<"), (r"(?<![<])<(?![=])", "<="),
                (r"(?<!>)>=(?![=])", ">"), (r"(?<![>])>(?![=])", ">="),
                (r"\band\b", "or"), (r"\bor\b", "and"),
                (r"\btrue\b", "false"), (r"\bfalse\b", "true")],
        "template": [(r"\beq\b", "ne"), (r"\bne\b", "eq"), (r"\band\b", "or"),
                     (r"\bor\b", "and"), (r"\bgt\b", "ge"), (r"\bge\b", "gt"),
                     (r"\blt\b", "le"), (r"\ble\b", "lt")],
        "yaml": [],
        "sql": [(r">=", ">"), (r"<=", "<"), (r"\bAND\b", "OR"),
                (r"\bOR\b", "AND"), (r"count\(\)", "count() + 1")],
    }
    for pattern, replacement in pairs[language]:
        add(pattern, replacement, re.IGNORECASE if language == "sql" else 0)
    if language == "lua":
        add(r"\bnot\s+([A-Za-z_][\w.]*)", lambda m: m.group(1))
        add(r"(?<![\w.])\d+(?![\w.])", lambda m: str(int(m.group(0)) + 1))
        # A return inside an if body is a distinct mutant; line-level deletion
        # keeps the surrounding Lua syntax and control flow intact.
        if in_if and re.search(r"\breturn\b", line):
            changes.append((line, ""))
    if language == "template":
        add(r"\bdefault\s+([^|}\s]+)", "")
        if re.search(r"\bfail\b", line):
            changes.append((line, ""))
    return changes


def discover(groups: list[dict]) -> list[dict]:
    mutants = []
    for group in groups:
        for pattern in group["files"]:
            for path in sorted(ROOT.glob(pattern)):
                if not path.is_file():
                    continue
                rel = path.relative_to(ROOT).as_posix()
                lang = "lua" if rel.endswith(".lua") else "sql" if rel.endswith(".sql") else (
                    "template" if rel.endswith(".tpl") else "yaml"
                )
                block_comment = False
                in_if = False
                for line_no, line in enumerate(path.read_text().splitlines(keepends=True), 1):
                    code, block_comment = visible_code(line, lang, block_comment)
                    for before, after in replacements(code, lang, in_if):
                        tail = line[len(code):] if line.startswith(code) else ""
                        mutated = after + tail
                        mutants.append({
                            "group": group["name"], "file": rel, "line": line_no,
                            "original": line.rstrip("\n"), "mutated": mutated.rstrip("\n"),
                        })
                    if lang == "lua":
                        if re.search(r"\bif\b.*\bthen\b", code):
                            in_if = True
                        if re.search(r"\bend\b", code):
                            in_if = False
    # Identical textual changes at the same spot can arise from overlapping patterns.
    unique = {}
    for mutant in mutants:
        key = (mutant["group"], mutant["file"], mutant["line"], mutant["mutated"])
        unique[key] = mutant
    return list(unique.values())


def copy_repo(destination: pathlib.Path) -> None:
    shutil.copytree(
        ROOT, destination,
        ignore=shutil.ignore_patterns(".git", ".run", ".pytest_cache", "__pycache__"),
    )


def run_mutant(mutant: dict, group: dict, index: int) -> tuple[str, str]:
    with tempfile.TemporaryDirectory(prefix=f"mutant-{index}-", dir=ROOT / ".run/mutation") as temp:
        scratch = pathlib.Path(temp) / "repo"
        copy_repo(scratch)
        target = scratch / mutant["file"]
        lines = target.read_text().splitlines(keepends=True)
        old = lines[mutant["line"] - 1]
        # Replace only the specific source line, preserving its newline.
        newline = "\n" if old.endswith("\n") else ""
        lines[mutant["line"] - 1] = mutant["mutated"] + newline
        target.write_text("".join(lines))
        start = time.monotonic()
        try:
            # MUTATION_WRAP prefixes each mutant's test, e.g. a lock wrapper, so a
            # long run shares the machine's test lock mutant by mutant instead of
            # holding it for the whole run.
            command = group["test"]
            wrap = os.environ.get("MUTATION_WRAP", "").strip()
            if wrap:
                command = f"{wrap} bash -c {shlex.quote(command)}"
            result = subprocess.run(
                ["bash", "-lc", command], cwd=scratch,
                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
                timeout=int(group["timeout"]), check=False,
            )
        except subprocess.TimeoutExpired as exc:
            output = (exc.stdout or "")
            if isinstance(output, bytes):
                output = output.decode(errors="replace")
            return "timed-out", output[-3000:]
        status = "survived" if result.returncode == 0 else "killed"
        return status, f"{time.monotonic() - start:.1f}s; exit {result.returncode}\n{result.stdout[-3000:]}"


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--group")
    parser.add_argument("--file")
    parser.add_argument("--max", type=int, default=0, help="random sample size; 0 means all")
    parser.add_argument("--seed", type=int, default=1)
    parser.add_argument("--list", action="store_true")
    parser.add_argument("--jobs", type=int, default=1)
    args = parser.parse_args()
    if args.jobs != 1:
        parser.error("--jobs is fixed at 1 because tests share container resources")
    groups = yaml.safe_load((ROOT / "ci/mutation/targets.yaml").read_text())
    if args.group:
        groups = [g for g in groups if g["name"] == args.group]
        if not groups:
            parser.error(f"unknown group: {args.group}")
    all_mutants = discover(groups)
    if args.file:
        all_mutants = [m for m in all_mutants if fnmatch.fnmatch(m["file"], args.file)]
    rng = random.Random(args.seed)
    if args.max > 0 and len(all_mutants) > args.max:
        all_mutants = rng.sample(all_mutants, args.max)
    if args.list:
        try:
            for m in all_mutants:
                print(f"{m['group']} {m['file']}:{m['line']} | {m['original'].strip()} => {m['mutated'].strip()}")
        except BrokenPipeError:
            sys.stdout = open(os.devnull, "w")
            return 0
        return 0

    (ROOT / ".run/mutation").mkdir(parents=True, exist_ok=True)
    by_name = {g["name"]: g for g in groups}
    results = []
    for idx, mutant in enumerate(all_mutants, 1):
        status, detail = run_mutant(mutant, by_name[mutant["group"]], idx)
        mutant["status"], mutant["detail"] = status, detail
        results.append(mutant)
        print(f"{status:9} {idx}/{len(all_mutants)} {mutant['file']}:{mutant['line']}", flush=True)

    group_reports: dict[str, str] = {}
    for group_name in dict.fromkeys(m["group"] for m in results):
        group_items = [m for m in results if m["group"] == group_name]
        lines = [f"## {group_name}", "", f"Mutants run: {len(group_items)}",
                  f"Killed: {sum(m['status']=='killed' for m in group_items)}; "
                  f"survived: {sum(m['status']=='survived' for m in group_items)}; "
                  f"timed-out: {sum(m['status']=='timed-out' for m in group_items)}", ""]
        for file in sorted({m["file"] for m in group_items}):
            items = [m for m in group_items if m["file"] == file]
            lines.append(f"- `{file}`: {sum(m['status']=='killed' for m in items)} killed, "
                         f"{sum(m['status']=='survived' for m in items)} survived, "
                         f"{sum(m['status']=='timed-out' for m in items)} timed out")
        survivors = [m for m in group_items if m["status"] == "survived"]
        if survivors:
            lines += ["", "Survivors:", ""]
            for m in survivors:
                lines += [f"- `{m['file']}:{m['line']}`", f"  - Original: `{m['original'].strip()}`",
                          f"  - Mutated: `{m['mutated'].strip()}`",
                          f"  - Test to kill: add an assertion for this branch using inputs where the original and mutated expressions produce different results."]
        lines.append("")
        group_reports[group_name] = "\n".join(lines)
    REPORT.parent.mkdir(parents=True, exist_ok=True)
    for group_name, content in group_reports.items():
        (REPORT.parent / f"report.{group_name}.md").write_text(content)
    existing = []
    for path in sorted(REPORT.parent.glob("report.*.md")):
        if path == REPORT:
            continue
        existing.append(path.read_text().strip())
    combined = ["# Mutation report", "", f"Seed: {args.seed}", ""] + existing
    REPORT.write_text("\n\n".join(combined) + "\n")
    print(f"Report: {REPORT.relative_to(ROOT)}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
