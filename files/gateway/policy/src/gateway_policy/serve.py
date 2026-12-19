"""Small Slack endpoint and Redis snapshot publisher.

The stdlib HTTP server is sufficient here: the service has one fixed endpoint,
one health check, and one publisher thread. Keeping it dependency-free also
keeps the policy image's runtime surface small.
"""

from __future__ import annotations

import hashlib
import hmac
import json
import os
import re
import threading
import time
from datetime import datetime, timedelta, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import parse_qs

import redis

from .compile import compile_snapshot
from .model import target
from .store import audit, connect, migrate, transaction


class Publisher:
    def __init__(self) -> None:
        self.interval = max(1, int(os.getenv("PUBLISH_INTERVAL_SECONDS", "5")))
        self.database_url = os.getenv("GWCTL_DATABASE_URL")
        self.redis_url = os.getenv("GWCTL_REDIS_URL")
        if not self.database_url and not os.getenv("PGHOST"):
            raise ValueError("GWCTL_DATABASE_URL is required")
        if not self.redis_url:
            raise ValueError("GWCTL_REDIS_URL is required")
        self.client = redis.Redis.from_url(
            self.redis_url, password=os.getenv("REDIS_PASSWORD") or None, decode_responses=True
        )
        self.digest: str | None = None
        self.last_publish: float | None = None
        self.last_error: str | None = None

    def publish(self, force: bool = False) -> bool:
        conn = connect(self.database_url)
        try:
            payload = json.dumps(compile_snapshot(conn), sort_keys=True, separators=(",", ":"))
        finally:
            conn.close()
        digest = hashlib.sha256(payload.encode()).hexdigest()
        stored = self.client.get("gw:snapshot:hash")
        present = self.client.exists("gw:snapshot")
        if not force and present and digest == (stored or self.digest):
            self.digest = digest
            self.last_publish = time.time()
            self.last_error = None
            return False
        with self.client.pipeline() as pipe:
            pipe.set("gw:snapshot", payload)
            pipe.set("gw:snapshot:hash", digest)
            pipe.incr("gw:snapshot:version")
            pipe.execute()
        self.digest = digest
        self.last_publish = time.time()
        self.last_error = None
        return True

    def run(self) -> None:
        while True:
            try:
                self.publish()
            except Exception as exc:  # readiness exposes the failure; retry next interval
                self.last_error = str(exc)
            time.sleep(self.interval)


def slack_verify(signing: str, timestamp: str, body: bytes, signature: str) -> bool:
    if not signing or not timestamp or not signature:
        return False
    try:
        if abs(int(time.time()) - int(timestamp)) > 300:
            return False
    except ValueError:
        return False
    base = b"v0:" + timestamp.encode() + b":" + body
    expected = "v0=" + hmac.new(signing.encode(), base, hashlib.sha256).hexdigest()
    return hmac.compare_digest(expected, signature)


def slack_response(text: str, ephemeral: bool = False) -> bytes:
    return json.dumps(
        {"response_type": "ephemeral" if ephemeral else "in_channel", "text": text}
    ).encode()


def command_response(data: dict[str, list[str]], interval: int) -> tuple[int, bytes]:
    team = data.get("team_id", [""])[0]
    user = data.get("user_id", [""])[0]
    teams = {x for x in os.getenv("SLACK_ALLOWED_TEAMS", "").split(",") if x}
    users = {x for x in os.getenv("SLACK_ALLOWED_USERS", "").split(",") if x}
    if teams and team not in teams:
        return 403, b"team not allowed"
    if users and user not in users:
        return 200, slack_response("Unauthorized", True)
    parts = data.get("text", [""])[0].strip().split(None, 2)
    sub = parts[0].lower() if parts else "status"
    actor = f"slack:{team}/{user}"
    if sub == "status":
        try:
            conn = connect()
            try:
                counts = {
                    t: conn.execute(f"SELECT count(*) AS n FROM {t}").fetchone()["n"]
                    for t in ("profiles", "rules", "bans", "allowlist")
                }
                version = redis.Redis.from_url(
                    os.environ["GWCTL_REDIS_URL"],
                    password=os.getenv("REDIS_PASSWORD") or None,
                    decode_responses=True,
                ).get("gw:snapshot:version")
            finally:
                conn.close()
            return 200, slack_response(
                f"Policy service healthy; snapshot version {version or 'not published'}, counts {counts}"
            )
        except Exception as exc:
            return 200, slack_response(f"Status unavailable: {exc}", True)
    if sub not in {"ban", "unban"} or len(parts) < 2:
        return 200, slack_response(
            "Commands: `ban <CIDR> [duration] <reason>`, `unban <CIDR>`, `status`", True
        )
    try:
        cidr, _ = target(parts[1], None)
        conn = connect()
        try:
            with transaction(conn):
                if sub == "ban":
                    duration, _, reason = (parts[2] if len(parts) > 2 else "").partition(" ")
                    ttl = os.getenv("BAN_DEFAULT_TTL", "24h")
                    if duration == "permanent":
                        ttl = duration
                    elif re.fullmatch(r"\d+[smhd]", duration):
                        ttl = duration
                    else:
                        reason = (duration + " " + reason).strip()
                    if ttl == "permanent":
                        expiry = None
                    else:
                        if not re.fullmatch(r"\d+[smhd]", ttl):
                            raise ValueError("BAN_DEFAULT_TTL must be a duration or permanent")
                        amount, unit = int(ttl[:-1]), ttl[-1:]
                        seconds = amount * {"s": 1, "m": 60, "h": 3600, "d": 86400}[unit]
                        expiry = datetime.now(timezone.utc) + timedelta(seconds=seconds)
                    existing = conn.execute(
                        "SELECT id FROM bans WHERE target_cidr=%s AND revoked_at IS NULL AND (expires_at IS NULL OR expires_at>now())",
                        (cidr,),
                    ).fetchone()
                    if existing:
                        raise ValueError(f"`{cidr}` already banned")
                    cur = conn.execute(
                        "INSERT INTO bans(target_cidr,reason,source,kind,created_by,expires_at) VALUES(%s,%s,'operator','ban',%s,%s) RETURNING id",
                        (cidr, reason or "banned via Slack", actor, expiry),
                    )
                    audit(
                        conn,
                        actor,
                        "ban.add",
                        "ban",
                        str(cur.fetchone()["id"]),
                        None,
                        {"cidr": cidr, "reason": reason},
                    )
                else:
                    rows = conn.execute(
                        "UPDATE bans SET revoked_at=now(),revoked_by=%s WHERE target_cidr=%s AND revoked_at IS NULL RETURNING id",
                        (actor, cidr),
                    ).fetchall()
                    audit(
                        conn,
                        actor,
                        "ban.revoke",
                        "ban",
                        str(rows[0]["id"]) if rows else None,
                        rows,
                        {"target": cidr},
                    )
        finally:
            conn.close()
        return 200, slack_response(("Banned " if sub == "ban" else "Unbanned ") + f"`{cidr}`")
    except Exception as exc:
        return 200, slack_response(str(exc), True)


def make_handler(publisher: Publisher) -> type[BaseHTTPRequestHandler]:
    class Handler(BaseHTTPRequestHandler):
        def log_message(self, fmt: str, *args: object) -> None:
            print(fmt % args, flush=True)

        def do_GET(self) -> None:
            healthy = (
                publisher.last_publish is not None
                and time.time() - publisher.last_publish <= 3 * publisher.interval
                and publisher.last_error is None
            )
            if healthy:
                try:
                    publisher.client.ping()
                    with connect(publisher.database_url) as conn:
                        conn.execute("SELECT 1")
                except Exception:
                    healthy = False
            self.send_response(200 if healthy else 503)
            self.end_headers()
            self.wfile.write(b"ok\n" if healthy else b"unready\n")

        def do_POST(self) -> None:
            if self.path != "/slack/commands":
                self.send_error(404)
                return
            body = self.rfile.read(int(self.headers.get("Content-Length", "0")))
            signing = os.getenv("SLACK_SIGNING_SECRET", "").strip()
            ts = self.headers.get("x-slack-request-timestamp", "")
            sig = self.headers.get("x-slack-signature", "")
            if not signing:
                self.send_error(503, "SLACK_SIGNING_SECRET not set")
                return
            if not slack_verify(signing, ts, body, sig):
                self.send_error(401, "invalid signature")
                return
            status, response = command_response(parse_qs(body.decode()), publisher.interval)
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(response)))
            self.end_headers()
            self.wfile.write(response)

    return Handler


def main() -> None:
    migrate()
    publisher = Publisher()
    threading.Thread(target=publisher.run, daemon=True).start()
    ThreadingHTTPServer(
        ("0.0.0.0", int(os.getenv("PORT", "8080"))), make_handler(publisher)
    ).serve_forever()
