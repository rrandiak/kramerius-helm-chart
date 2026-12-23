"""Auto-ban candidate validation, ladder selection, and transactional writes."""

from __future__ import annotations

import ipaddress
import json
import re
from datetime import datetime, timedelta, timezone
from typing import Any

from psycopg.types.json import Jsonb

DEFAULT_LADDER = ("0", "1h", "6h", "24h")
_DURATION = re.compile(r"^(0|[1-9][0-9]*[smhd])$")


def parse_ttl(value: str) -> timedelta:
    if not _DURATION.fullmatch(value):
        raise ValueError(f"invalid ladder TTL {value!r}; use 0 or a positive s/m/h/d duration")
    if value == "0":
        return timedelta(0)
    amount, unit = int(value[:-1]), value[-1]
    return timedelta(
        **{
            "s": {"seconds": amount},
            "m": {"minutes": amount},
            "h": {"hours": amount},
            "d": {"days": amount},
        }[unit]
    )


def limit_ladder(ladder: tuple[str, ...], max_ttl: str) -> tuple[str, ...]:
    """Clamp configured steps to the absolute maximum temporary decision TTL."""
    ceiling = parse_ttl(max_ttl)
    return tuple(
        "0" if parse_ttl(ttl) == timedelta(0) else (ttl if parse_ttl(ttl) <= ceiling else max_ttl)
        for ttl in ladder
    )


def private_address(target: str, target_type: str) -> bool:
    if target_type != "cidr":
        return False
    try:
        return ipaddress.ip_network(target, strict=False).is_private
    except ValueError:
        return True


def validate_candidate(candidate: dict[str, Any]) -> dict[str, Any]:
    required = {"target", "target_type", "kind", "detector", "identity", "evidence", "query"}
    missing = required - candidate.keys()
    if missing:
        raise ValueError(f"candidate missing fields: {', '.join(sorted(missing))}")
    if candidate["target_type"] not in {"cidr", "fp"}:
        raise ValueError("target_type must be cidr or fp")
    if candidate["kind"] not in {"ban", "throttle"}:
        raise ValueError("kind must be ban or throttle")
    if candidate["target_type"] == "cidr":
        try:
            target = ipaddress.ip_network(candidate["target"], strict=False)
        except ValueError as exc:
            raise ValueError("target must be a valid CIDR") from exc
        candidate = {**candidate, "target": str(target)}
    elif not re.fullmatch(r"[0-9a-fA-F]{32}", candidate["target"]):
        raise ValueError("fingerprint target must be 32 hexadecimal characters")
    if not isinstance(candidate["evidence"], dict) or not isinstance(candidate["query"], str):
        raise ValueError("evidence must be an object and query must be a string")
    rate = candidate.get("rate_per_minute")
    if rate is not None:
        if candidate["kind"] != "throttle":
            raise ValueError("rate_per_minute applies to throttle decisions only")
        if isinstance(rate, bool) or not isinstance(rate, int) or rate < 1:
            raise ValueError("rate_per_minute must be a positive integer")
    return candidate


def is_allowlisted(candidate: dict[str, Any], entries: list[dict[str, Any]]) -> bool:
    if candidate["target_type"] == "fp":
        return any(entry.get("target_fp") == candidate["target"] for entry in entries)
    target = ipaddress.ip_network(candidate["target"], strict=False)
    for entry in entries:
        cidr = entry.get("target_cidr")
        if cidr and target.subnet_of(ipaddress.ip_network(cidr, strict=False)):
            return True
    return False


def select_decisions(
    candidates: list[dict[str, Any]],
    histories: dict[tuple[str, str], list[dict[str, Any]]],
    allowlist: list[dict[str, Any]],
    active_targets: set[tuple[str, str]],
    *,
    now: datetime,
    repeat_window: timedelta,
    ladder: tuple[str, ...],
    mode: str,
    kill_switch: bool,
    max_decisions: int,
    max_active: int,
    active_auto: int,
) -> list[dict[str, Any]]:
    """Make deterministic decisions from one consistent policy-store snapshot."""
    if not ladder or ladder[0] != "0":
        raise ValueError("ladder must start with 0 (record only)")
    for ttl in ladder:
        parse_ttl(ttl)
    prepared = [validate_candidate(c) for c in candidates]
    plan: list[dict[str, Any]] = []
    would_ban = 0
    for candidate in prepared:
        key = (candidate["target_type"], candidate["target"])
        reason = None
        if private_address(candidate["target"], candidate["target_type"]):
            reason = "private address"
        elif is_allowlisted(candidate, allowlist):
            reason = "allowlisted"
        elif key in active_targets:
            reason = "active ban already exists"
        previous = [
            row for row in histories.get(key, []) if row["created_at"] >= now - repeat_window
        ]
        step = min(len(previous), len(ladder) - 1)
        ttl = parse_ttl(ladder[step])
        action = "skipped" if reason else ("record" if step == 0 else candidate["kind"])
        if action in {"ban", "throttle"}:
            would_ban += 1
        plan.append(
            {
                **candidate,
                "step": step,
                "ttl": ladder[step],
                "ttl_delta": ttl,
                "action": action,
                "reason": reason or ("first occurrence" if step == 0 else "repeat detection"),
            }
        )

    fuse_reason = None
    if would_ban > max_decisions:
        fuse_reason = "max-decisions-per-run exceeded"
    elif active_auto + would_ban > max_active:
        fuse_reason = "max-active exceeded"
    elif kill_switch:
        fuse_reason = "kill switch enabled"
    if fuse_reason:
        for item in plan:
            if item["action"] in {"ban", "throttle"}:
                item["action"] = "skipped"
                item["reason"] = fuse_reason
    if mode == "dryrun":
        for item in plan:
            if item["action"] in {"ban", "throttle"}:
                item["reason"] = "dryrun: " + item["reason"]
    return plan


def run(
    conn: Any,
    candidates: list[dict[str, Any]],
    *,
    mode: str = "dryrun",
    repeat_window: timedelta = timedelta(hours=24),
    ladder: tuple[str, ...] = DEFAULT_LADDER,
    max_ttl: str = "24h",
    max_decisions: int = 20,
    max_active: int = 500,
    kill_switch: bool = False,
    now: datetime | None = None,
) -> list[dict[str, Any]]:
    """Evaluate candidates and, in enforce mode, insert records and bans atomically."""
    if mode not in {"dryrun", "enforce"}:
        raise ValueError("mode must be dryrun or enforce")
    ladder = limit_ladder(ladder, max_ttl)
    now = now or datetime.now(timezone.utc)
    with conn.transaction():
        # Serialize decider runs so the fuses and occurrence numbers cannot race.
        conn.execute("SELECT pg_advisory_xact_lock(74192311)")
        allowlist = [
            dict(row)
            for row in conn.execute(
                "SELECT target_cidr::text AS target_cidr,target_fp FROM allowlist"
            ).fetchall()
        ]
        histories: dict[tuple[str, str], list[dict[str, Any]]] = {}
        active_targets: set[tuple[str, str]] = set()
        rows = conn.execute(
            "SELECT target_cidr::text AS target_cidr,target_fp,created_at,expires_at,revoked_at "
            "FROM bans WHERE source='auto'"
        ).fetchall()
        active_auto = 0
        for row in rows:
            row = dict(row)
            target_type = "fp" if row["target_fp"] else "cidr"
            target = row["target_fp"] or row["target_cidr"]
            histories.setdefault((target_type, target), []).append(row)
            if row["revoked_at"] is None and (row["expires_at"] is None or row["expires_at"] > now):
                active_auto += 1
        active_rows = conn.execute(
            "SELECT target_cidr::text AS target_cidr,target_fp FROM bans "
            "WHERE revoked_at IS NULL AND (expires_at IS NULL OR expires_at>%s)",
            (now,),
        ).fetchall()
        for row in active_rows:
            row = dict(row)
            active_targets.add(
                ("fp", row["target_fp"]) if row["target_fp"] else ("cidr", row["target_cidr"])
            )

        plan = select_decisions(
            candidates,
            histories,
            allowlist,
            active_targets,
            now=now,
            repeat_window=repeat_window,
            ladder=ladder,
            mode=mode,
            kill_switch=kill_switch,
            max_decisions=max_decisions,
            max_active=max_active,
            active_auto=active_auto,
        )
        if mode == "enforce":
            for item in plan:
                if item["action"] not in {"record", "ban", "throttle"}:
                    continue
                # A record (step 0, TTL 0) is stored already expired: it never reaches the
                # snapshot, but it is the history that moves the next detection up the ladder.
                expiry = now + item["ttl_delta"]
                target_cidr = item["target"] if item["target_type"] == "cidr" else None
                target_fp = item["target"] if item["target_type"] == "fp" else None
                if item["action"] == "record":
                    reason = (
                        f"Auto-ban detector {item['detector']} recorded {item['identity']}"
                        " (first occurrence, not enforced)"
                    )
                else:
                    reason = f"Auto-ban detector {item['detector']} for {item['identity']}"
                inserted = conn.execute(
                    "INSERT INTO bans(target_cidr,target_fp,reason,source,kind,detector,evidence,"
                    "created_by,expires_at,rate_per_minute) "
                    "VALUES(%s,%s,%s,'auto',%s,%s,%s,'autoban',%s,%s) RETURNING id",
                    (
                        target_cidr,
                        target_fp,
                        reason,
                        item["kind"],
                        item["detector"],
                        Jsonb(item["evidence"]),
                        expiry,
                        item.get("rate_per_minute"),
                    ),
                ).fetchone()
                audit = {
                    "target": item["target"],
                    "target_type": item["target_type"],
                    "detector": item["detector"],
                    "identity": item["identity"],
                    "step": item["step"],
                    "ttl": item["ttl"],
                    "evidence": item["evidence"],
                    "query": item["query"],
                    "mode": mode,
                    "expires_at": expiry.isoformat(),
                    "rate_per_minute": item.get("rate_per_minute"),
                }
                conn.execute(
                    "INSERT INTO audit(actor,action,object_type,object_id,after) "
                    "VALUES('autoban',%s,'ban',%s,%s)",
                    (
                        "ban.record" if item["action"] == "record" else "ban.add",
                        str(inserted["id"]),
                        Jsonb(audit),
                    ),
                )
    return plan


def output_decision(item: dict[str, Any], mode: str) -> str:
    return json.dumps(
        {
            "target": item["target"],
            "step": item["step"],
            "action": item["action"],
            "reason": item["reason"],
            "ttl": item["ttl"],
            "mode": mode,
            "rate_per_minute": item.get("rate_per_minute"),
        },
        sort_keys=True,
    )
