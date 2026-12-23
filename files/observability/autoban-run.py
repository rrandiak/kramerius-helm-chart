#!/usr/bin/env python3
"""Fetch bounded detector candidates, run gwctl, and persist the audit rows."""

import base64
import json
import os
import subprocess
import sys
from datetime import datetime, timedelta, timezone
from urllib.error import HTTPError, URLError
from urllib.parse import urlencode
from urllib.request import Request, urlopen


def clickhouse(query: str, params: dict[str, str] | None = None) -> bytes:
    host = os.environ["CH_HOST"]
    user = os.environ["CLICKHOUSE_USER"]
    password = os.environ["CLICKHOUSE_PASSWORD"]
    encoded_params = {f"param_{key}": value for key, value in (params or {}).items()}
    suffix = "?" + urlencode(encoded_params) if encoded_params else ""
    request = Request(f"http://{host}:8123/{suffix}", data=query.encode(), method="POST")
    auth = base64.b64encode(f"{user}:{password}".encode()).decode()
    request.add_header("Authorization", f"Basic {auth}")
    try:
        with urlopen(request, timeout=int(os.getenv("DETECTOR_QUERY_TIMEOUT", "60"))) as response:
            return response.read()
    except HTTPError as error:
        detail = error.read().decode(errors="replace").strip()
        raise RuntimeError(f"ClickHouse HTTP {error.code}: {detail or error.reason}") from error


def main() -> int:
    sources = [open("/autoban/auto-ban.sql", encoding="utf-8").read()]
    params = {"window_minutes": os.environ["WINDOW_MINUTES"],
              "sustained_windows": os.environ["SUSTAINED_WINDOWS"],
              "min_429": os.environ["MIN_429"], "backoff_ratio": os.environ["BACKOFF_RATIO"]}
    if os.environ.get("COHORT_ENABLED", "false").lower() == "true":
        cohort = open("/autoban/auto-ban-cohort.sql", encoding="utf-8").read()
        sources.append(cohort)
    if os.environ.get("FLEET_ENABLED", "false").lower() == "true":
        fleet = open("/autoban/auto-ban-fleet.sql", encoding="utf-8").read()
        sources.append(fleet)
    candidates = []
    for source in sources:
        # A query can begin with SQL comments and contain arbitrary quoting.
        # Hex keeps the typed String query parameter safe; the rendered SQL
        # decodes it back before persisting the exact statement in the audit.
        query_params = {**params, "query": source.encode().hex(),
            "min_ips": os.environ.get("COHORT_MIN_IPS", "200"),
            "min_asns": os.environ.get("COHORT_MIN_ASNS", "3"),
            "max_cookie_pct": os.environ.get("COHORT_MAX_COOKIE_PCT", "1"),
            "max_endpoints": os.environ.get("COHORT_MAX_ENDPOINTS", "6"),
            "max_browsing_pct": os.environ.get("COHORT_MAX_BROWSING_PCT", "20"),
            "browse_min_endpoints": os.environ.get("COHORT_BROWSE_MIN_ENDPOINTS", "4"),
            "fleet_min_ips": os.environ.get("FLEET_MIN_IPS", "300"),
            "fleet_max_cookie_pct": os.environ.get("FLEET_MAX_COOKIE_PCT", "1"),
            "fleet_max_local_pct": os.environ.get("FLEET_MAX_LOCAL_PCT", "1"),
            "fleet_local_countries": os.environ.get("FLEET_LOCAL_COUNTRIES", "CZ,SK"),
            "fleet_local_languages": os.environ.get("FLEET_LOCAL_LANGUAGES", "cs,sk"),
            "fleet_min_doc_spread": os.environ.get("FLEET_MIN_DOC_SPREAD", "0.5")}
        raw = clickhouse(source, query_params)
        candidates.extend(json.loads(line) for line in raw.splitlines() if line.strip())
    args = ["gwctl", "autoban", "run", "--mode", os.environ["AUTO_BAN_MODE"],
            "--repeat-window", os.environ["REPEAT_WINDOW"], "--ladder", os.environ["LADDER"],
            "--max-ttl", os.environ["MAX_TTL"],
            "--max-decisions-per-run", os.environ["MAX_DECISIONS"],
            "--max-active", os.environ["MAX_ACTIVE"]]
    if os.environ.get("KILL_SWITCH", "false").lower() == "true":
        args.append("--kill-switch")
    result = subprocess.run(args, input="".join(json.dumps(row) + "\n" for row in candidates),
                            capture_output=True, text=True, check=True)
    decisions = [json.loads(line) for line in result.stdout.splitlines() if line.strip()]
    if len(decisions) != len(candidates):
        raise RuntimeError("gwctl emitted a different number of decisions than candidates")
    now = datetime.now(timezone.utc)
    audit_rows = []
    for candidate, decision in zip(candidates, decisions):
        ttl = decision["ttl"]
        amount = int(ttl[:-1]) if ttl != "0" else 0
        unit = ttl[-1:] if ttl != "0" else "s"
        expiry = now + timedelta(**{"s": {"seconds": amount}, "m": {"minutes": amount},
                                     "h": {"hours": amount}, "d": {"days": amount}}[unit])
        audit_rows.append({"decided_at": now.strftime("%Y-%m-%d %H:%M:%S"),
            "expires_at": expiry.strftime("%Y-%m-%d %H:%M:%S"), "target": candidate["target"],
            "identity": candidate["identity"], "detector": candidate["detector"],
            "occurrence": decision["step"], "reason": decision["reason"],
            "evidence": json.dumps(candidate["evidence"], separators=(",", ":")),
            "query": candidate["query"], "mode": decision["mode"], "released_at": None})
    if audit_rows:
        payload = "INSERT INTO default.gw_decisions FORMAT JSONEachRow\n" + "".join(
            json.dumps(row, separators=(",", ":")) + "\n" for row in audit_rows)
        clickhouse(payload)
    for decision in decisions:
        print(json.dumps(decision, sort_keys=True))
    if result.stderr:
        print(result.stderr, file=sys.stderr, end="")
    enforced = [d for d in decisions if d["mode"] == "enforce" and d["action"] in {"ban", "throttle"}]
    fused = "FUSE " in result.stderr
    webhook = os.getenv("WEBHOOK_URL", "")
    if webhook and (enforced or fused):
        message = ("Auto-ban fuse opened; no candidate was enforced" if fused else
                   "Auto-ban enforced: " + ", ".join(d["target"] for d in enforced))
        request = Request(webhook, data=json.dumps({"text": message}).encode(),
                          headers={"Content-Type": "application/json"}, method="POST")
        with urlopen(request, timeout=10):
            pass
    return 0


if __name__ == "__main__":
    try:
        raise SystemExit(main())
    except (KeyError, URLError, subprocess.CalledProcessError, ValueError, RuntimeError) as error:
        print(f"autoban failed: {error}", file=sys.stderr)
        raise SystemExit(1)
