"""One-shot, read-only Redis migration into the PostgreSQL policy store."""

from __future__ import annotations

from datetime import datetime, timezone
from typing import Any

from psycopg.rows import dict_row
from psycopg.types.json import Jsonb

from .store import audit


def import_state(
    conn: Any,
    state: dict[str, Any],
    actor: str,
    force: bool = False,
    removed: list[dict[str, Any]] | None = None,
) -> None:
    # The cursor fixes its own row shape, whatever the caller's connection uses (see
    # compile_snapshot): the reads below look columns up by name.
    cur = conn.cursor(row_factory=dict_row)
    cur.execute(
        "SELECT (SELECT count(*) FROM profiles) AS profiles,(SELECT count(*) FROM rules) AS rules"
    )
    counts = cur.fetchone()
    nprofiles, nrules = counts["profiles"], counts["rules"]
    if (nprofiles or nrules) and not force:
        raise ValueError("import refuses non-empty profiles/rules; use --force")
    cur.execute("SELECT from_hour,to_hour FROM peak_schedule WHERE id=TRUE")
    old_peak = cur.fetchone()
    if force:
        cur.execute("DELETE FROM profiles")
        cur.execute("DELETE FROM rules")
    peak = state.get("peak") or {"from": 9, "to": 17}
    cur.execute(
        "INSERT INTO peak_schedule(id,from_hour,to_hour,updated_by) VALUES(TRUE,%s,%s,%s) ON CONFLICT(id) DO UPDATE SET from_hour=excluded.from_hour,to_hour=excluded.to_hour,updated_at=now(),updated_by=excluded.updated_by",
        (
            peak.get("from", peak.get("from_hour", 9)),
            peak.get("to", peak.get("to_hour", 17)),
            actor,
        ),
    )
    for i, p in enumerate(state.get("users", state.get("user_profiles", [])), 1):
        cur.execute(
            "INSERT INTO profiles(name,position,ip,username,headers,hdr_fp,updated_by) VALUES(%s,%s,%s,%s,%s,%s,%s)",
            (
                p["name"],
                i,
                p.get("ip"),
                p.get("username"),
                Jsonb(p.get("headers") or {}),
                p.get("hdr_fp"),
                actor,
            ),
        )
    for i, r in enumerate(state.get("rules", []), 1):
        cur.execute(
            "INSERT INTO rules(name,position,endpoints,profile_refs,rl_window,rl_peak,rl_off,dl_window,dl_peak,dl_off,updated_by) VALUES(%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s)",
            (
                r["name"],
                i,
                r.get("endpoints") or [],
                r.get("user_refs") or [],
                r.get("rl_window", 60),
                r.get("rl_peak", 100),
                r.get("rl_off", 100),
                r.get("dl_window", 3600),
                r.get("dl_peak", 1 << 30),
                r.get("dl_off", 1 << 30),
                actor,
            ),
        )
    now = datetime.now(timezone.utc)
    imported = []
    for b in state.get("bans", []):
        expiry = b.get("expires_at")
        cur.execute(
            "INSERT INTO bans(target_cidr,reason,source,created_at,created_by,expires_at) VALUES(%s,%s,'operator',%s,%s,%s) RETURNING id",
            (b["target"], b["reason"], b.get("banned_at", now.isoformat()), actor, expiry),
        )
        imported.append(cur.fetchone()["id"])
    removed_ids = []
    for b in removed or []:
        revoked = b.get("removed_at") or now.isoformat()
        cur.execute(
            "INSERT INTO bans(target_cidr,reason,source,created_at,created_by,revoked_at,revoked_by) VALUES(%s,%s,'operator',%s,%s,%s,%s) RETURNING id",
            (
                b["target"],
                b.get("reason", "imported removed ban"),
                b.get("banned_at", now.isoformat()),
                actor,
                revoked,
                b.get("removed_by", "operator"),
            ),
        )
        removed_ids.append(cur.fetchone()["id"])
    audit(
        conn,
        actor,
        "import.redis",
        "policy",
        None,
        {"peak": old_peak},
        {
            "peak": peak,
            "profiles": nprofiles,
            "rules": nrules,
            "bans": imported,
            "removed_bans": removed_ids,
            "removed_bans_missing_time_uses_import_time": bool(
                removed_ids and any(not b.get("removed_at") for b in removed or [])
            ),
        },
    )
