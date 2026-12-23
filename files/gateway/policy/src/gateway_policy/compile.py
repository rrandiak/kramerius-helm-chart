"""Compile PostgreSQL policy to the gateway snapshot contract.

The dict has peak, active bans in ``bans: {cidrs: [...], fingerprints: [...]}``; each
ban has ``target``, ``source``, ``kind``, and ``expires_at`` (UTC ISO 8601 or null),
and a throttle with its own rate also ``rate_per_minute``, sorted by target. It also has ordered profiles, global_rules, profile_rules,
needs_username, and allowlist split into CIDR and fingerprint lists. Rule/profile list
order is database position order; sorted-key JSON is the canonical serialization.
"""

from __future__ import annotations

from datetime import datetime, timezone
from typing import Any

from psycopg.rows import dict_row


def compile_rows(rows: dict[str, Any], now: datetime | None = None) -> dict[str, Any]:
    now = now or datetime.now(timezone.utc)
    bans_cidr: list[dict[str, Any]] = []
    bans_fp: list[dict[str, Any]] = []
    for ban in rows.get("bans", []):
        expiry = ban.get("expires_at")
        if ban.get("revoked_at") is not None or (expiry is not None and expiry <= now):
            continue
        expiry_text = (
            expiry.astimezone(timezone.utc).isoformat().replace("+00:00", "Z") if expiry else None
        )
        entry = {
            "target": ban.get("target_fp") or ban["target_cidr"],
            "source": ban["source"],
            "kind": ban["kind"],
            "expires_at": expiry_text,
        }
        # Omitted when unset, so snapshots of policies without rates stay byte-identical.
        if ban.get("rate_per_minute") is not None:
            entry["rate_per_minute"] = ban["rate_per_minute"]
        (bans_fp if ban.get("target_fp") else bans_cidr).append(entry)
    profiles = [
        {k: p[k] for k in ("name", "ip", "username", "headers", "hdr_fp") if p.get(k) is not None}
        for p in sorted(rows.get("profiles", []), key=lambda x: x["position"])
    ]
    global_rules: list[dict[str, Any]] = []
    profile_rules: dict[str, list[dict[str, Any]]] = {}
    for r in sorted(rows.get("rules", []), key=lambda x: x["position"]):
        lr = {
            "pathTemplates": r.get("endpoints", []),
            "windowSeconds": r["rl_window"],
            "peakMaxRequests": r["rl_peak"],
            "offPeakMaxRequests": r["rl_off"],
            "dlWindowSeconds": r["dl_window"],
            "peakMaxBytes": r["dl_peak"],
            "offPeakMaxBytes": r["dl_off"],
        }
        if not r.get("profile_refs"):
            global_rules.append(lr)
        else:
            for name in r["profile_refs"]:
                profile_rules.setdefault(name, []).append(lr)
    allow_cidr = sorted(
        x.get("target_cidr") for x in rows.get("allowlist", []) if x.get("target_cidr")
    )
    allow_fp = sorted(x.get("target_fp") for x in rows.get("allowlist", []) if x.get("target_fp"))
    return {
        "peak": rows.get("peak", {"from": 9, "to": 17}),
        "bans": {
            "cidrs": sorted(bans_cidr, key=lambda x: x["target"]),
            "fingerprints": sorted(bans_fp, key=lambda x: x["target"]),
        },
        "profiles": profiles,
        "global_rules": global_rules,
        "profile_rules": profile_rules,
        "needs_username": any(bool(p.get("username")) for p in profiles),
        "allowlist": {"cidrs": allow_cidr, "fingerprints": allow_fp},
    }


def compile_snapshot(conn: Any) -> dict[str, Any]:
    # The cursor fixes its own row shape: the caller's connection may use any row
    # factory (store.connect() uses dict_row, where iterating a row yields its keys).
    with conn.cursor(row_factory=dict_row) as cur:
        cur.execute("SELECT from_hour,to_hour FROM peak_schedule WHERE id=TRUE")
        peakrow = cur.fetchone()
        rows: dict[str, Any] = {
            "peak": {
                "from": peakrow["from_hour"],
                "to": peakrow["to_hour"],
            }
            if peakrow
            else {"from": 9, "to": 17}
        }
        queries = {
            "profiles": "SELECT name,position,ip::text,username,headers,hdr_fp FROM profiles ORDER BY position",
            "rules": "SELECT name,position,endpoints,profile_refs,rl_window,rl_peak,rl_off,dl_window,dl_peak,dl_off FROM rules ORDER BY position",
            "bans": "SELECT target_cidr::text AS target_cidr,target_fp,source,kind,expires_at,revoked_at,rate_per_minute FROM bans",
            "allowlist": "SELECT target_cidr::text AS target_cidr,target_fp FROM allowlist",
        }
        for table, query in queries.items():
            cur.execute(query)
            rows[table] = [dict(row) for row in cur.fetchall()]
        return compile_rows(rows)
