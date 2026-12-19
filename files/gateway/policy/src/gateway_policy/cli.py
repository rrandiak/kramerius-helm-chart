"""Operator CLI for editing gateway policy in PostgreSQL."""

from __future__ import annotations

import json
import os
import socket
import subprocess
from datetime import datetime, timedelta, timezone
from pathlib import Path
from typing import Any

import click
import yaml
from psycopg.types.json import Jsonb

from .autoban import DEFAULT_LADDER, output_decision
from .autoban import parse_ttl as parse_autoban_ttl
from .autoban import run as run_autoban
from .compile import compile_snapshot
from .importer import import_state
from .model import target, validate_policy
from .serve import main as serve_main
from .store import audit, connect, connect_autoban, migrate, transaction


def actor_for(value: str | None) -> str:
    if value:
        return value
    user = os.getenv("USER", "unknown")
    try:
        context = subprocess.run(
            ["kubectl", "config", "current-context"],
            capture_output=True,
            text=True,
            timeout=2,
            check=True,
        ).stdout.strip()
    except (OSError, subprocess.SubprocessError):
        context = socket.gethostname()
    return f"{user}@{context or socket.gethostname()}"


@click.group()
@click.version_option(package_name="gateway-policy")
@click.option("--database-url", envvar="GWCTL_DATABASE_URL")
@click.option("--actor", "actor_name")
@click.pass_context
def main(ctx: click.Context, database_url: str | None, actor_name: str | None) -> None:
    """Manage gateway policy."""
    ctx.ensure_object(dict)
    ctx.obj.update(database_url=database_url, actor=actor_for(actor_name))


def db(ctx: click.Context) -> Any:
    try:
        return connect(ctx.obj["database_url"])
    except Exception as exc:
        raise click.ClickException(str(exc)) from exc


@main.command("migrate")
@click.pass_context
def migrate_cmd(ctx: click.Context) -> None:
    """Create or upgrade the policy schema."""
    try:
        migrate(ctx.obj["database_url"])
    except Exception as exc:
        raise click.ClickException(str(exc)) from exc
    click.echo("schema ready")


def read_policy(path: str) -> dict[str, Any]:
    try:
        return validate_policy(yaml.safe_load(Path(path).read_text()) or {})
    except (OSError, yaml.YAMLError, ValueError) as exc:
        raise click.ClickException(str(exc)) from exc


def exported(conn: Any) -> dict[str, Any]:
    with conn.cursor() as cur:
        cur.execute("SELECT from_hour,to_hour FROM peak_schedule WHERE id=TRUE")
        p = cur.fetchone()
        cur.execute(
            "SELECT name,ip::text AS ip,username,headers,hdr_fp FROM profiles ORDER BY position"
        )
        profiles = [dict(x) for x in cur.fetchall()]
        cur.execute(
            "SELECT name,endpoints,profile_refs,rl_window,rl_peak,rl_off,dl_window,dl_peak,dl_off FROM rules ORDER BY position"
        )
        rules = [dict(x) for x in cur.fetchall()]
        cur.execute(
            "SELECT target_cidr::text AS target_cidr,target_fp,reason FROM allowlist ORDER BY id"
        )
        allowlist = [dict(x) for x in cur.fetchall()]
    return {
        "peak": {"from": p["from_hour"], "to": p["to_hour"]} if p else {"from": 9, "to": 17},
        "profiles": profiles,
        "rules": rules,
        "allowlist": allowlist,
    }


@main.command("export")
@click.pass_context
def export_cmd(ctx: click.Context) -> None:
    conn = db(ctx)
    try:
        click.echo(yaml.safe_dump(exported(conn), sort_keys=True), nl=False)
    finally:
        conn.close()


@main.command()
@click.option("-f", "--file", required=True)
def validate(file: str) -> None:
    read_policy(file)
    click.echo("valid")


@main.command()
@click.option("-f", "--file", required=True)
@click.pass_context
def diff(ctx: click.Context, file: str) -> None:
    desired = read_policy(file)
    conn = db(ctx)
    try:
        current = exported(conn)
        click.echo(json.dumps({"before": current, "after": desired}, sort_keys=True, indent=2))
    finally:
        conn.close()


@main.command()
@click.option("-f", "--file", required=True)
@click.option("--yes", is_flag=True)
@click.pass_context
def apply(ctx: click.Context, file: str, yes: bool) -> None:
    desired = read_policy(file)
    conn = db(ctx)
    try:
        with transaction(conn):
            conn.execute("SELECT pg_advisory_xact_lock(74192310)")
            before = exported(conn)
            click.echo(json.dumps({"before": before, "after": desired}, sort_keys=True, indent=2))
            if not yes and not click.confirm("Apply this policy?"):
                raise click.Abort()
            cur = conn.cursor()
            peak = desired["peak"]
            cur.execute(
                "INSERT INTO peak_schedule(id,from_hour,to_hour,updated_by) VALUES(TRUE,%s,%s,%s) ON CONFLICT(id) DO UPDATE SET from_hour=excluded.from_hour,to_hour=excluded.to_hour,updated_at=now(),updated_by=excluded.updated_by",
                (peak.get("from", 9), peak.get("to", 17), ctx.obj["actor"]),
            )
            cur.execute("DELETE FROM profiles")
            cur.execute("DELETE FROM rules")
            cur.execute("DELETE FROM allowlist")
            for i, p in enumerate(desired["profiles"], 1):
                cur.execute(
                    "INSERT INTO profiles(name,position,ip,username,headers,hdr_fp,updated_by) VALUES(%s,%s,%s,%s,%s,%s,%s)",
                    (
                        p["name"],
                        i,
                        p.get("ip"),
                        p.get("username"),
                        Jsonb(p.get("headers") or {}),
                        p.get("hdr_fp"),
                        ctx.obj["actor"],
                    ),
                )
            for i, r in enumerate(desired["rules"], 1):
                cur.execute(
                    "INSERT INTO rules(name,position,endpoints,profile_refs,rl_window,rl_peak,rl_off,dl_window,dl_peak,dl_off,updated_by) VALUES(%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s)",
                    (
                        r["name"],
                        i,
                        r.get("endpoints") or [],
                        r.get("profile_refs") or [],
                        r.get("rl_window", 60),
                        r.get("rl_peak", 100),
                        r.get("rl_off", 100),
                        r.get("dl_window", 3600),
                        r.get("dl_peak", 1 << 30),
                        r.get("dl_off", 1 << 30),
                        ctx.obj["actor"],
                    ),
                )
            for x in desired["allowlist"]:
                cidr, fp = target(x.get("target_cidr"), x.get("target_fp"))
                cur.execute(
                    "INSERT INTO allowlist(target_cidr,target_fp,reason,created_by) VALUES(%s,%s,%s,%s)",
                    (cidr, fp, x.get("reason", ""), ctx.obj["actor"]),
                )
            after = exported(conn)
            audit(conn, ctx.obj["actor"], "policy.apply", "policy", None, before, after)
    finally:
        conn.close()


@main.command()
@click.pass_context
def snapshot(ctx: click.Context) -> None:
    conn = db(ctx)
    try:
        click.echo(json.dumps(compile_snapshot(conn), sort_keys=True, separators=(",", ":")))
    finally:
        conn.close()


@main.group()
def ban() -> None:
    """Manage ban events."""


@main.group()
def autoban() -> None:
    """Evaluate detector candidates and optionally insert automatic bans."""


@autoban.command("run")
@click.option("--mode", type=click.Choice(["dryrun", "enforce"]), required=True)
@click.option("--repeat-window", default="24h", show_default=True)
@click.option("--ladder", default=",".join(DEFAULT_LADDER), show_default=True)
@click.option("--max-ttl", default="24h", show_default=True)
@click.option("--max-decisions-per-run", type=click.IntRange(min=0), default=20, show_default=True)
@click.option("--max-active", type=click.IntRange(min=0), default=500, show_default=True)
@click.option("--kill-switch", is_flag=True)
@click.pass_context
def autoban_run(
    ctx: click.Context,
    mode: str,
    repeat_window: str,
    ladder: str,
    max_ttl: str,
    max_decisions_per_run: int,
    max_active: int,
    kill_switch: bool,
) -> None:
    """Read candidate JSON lines from stdin and emit one decision JSON line per candidate."""
    try:
        repeat = parse_autoban_ttl(repeat_window)
        if repeat <= timedelta(0):
            raise ValueError("repeat window must be positive")
        ladder_values = tuple(part.strip() for part in ladder.split(","))
        if not ladder_values or any(not part for part in ladder_values):
            raise ValueError("ladder must be a comma-separated list of durations")
        candidates = []
        for line_number, raw in enumerate(click.get_text_stream("stdin"), 1):
            if not raw.strip():
                continue
            try:
                candidate = json.loads(raw)
            except json.JSONDecodeError as exc:
                raise ValueError(f"stdin line {line_number} is not valid JSON: {exc.msg}") from exc
            if not isinstance(candidate, dict):
                raise ValueError(f"stdin line {line_number} must be a JSON object")
            candidates.append(candidate)
        conn = connect_autoban(ctx.obj["database_url"])
        try:
            decisions = run_autoban(
                conn,
                candidates,
                mode=mode,
                repeat_window=repeat,
                ladder=ladder_values,
                max_ttl=max_ttl,
                max_decisions=max_decisions_per_run,
                max_active=max_active,
                kill_switch=kill_switch,
            )
        finally:
            conn.close()
        if any("max-decisions-per-run exceeded" == d["reason"] for d in decisions):
            click.echo("FUSE max-decisions-per-run exceeded; no decisions enforced", err=True)
        if any("max-active exceeded" == d["reason"] for d in decisions):
            click.echo("FUSE max-active exceeded; no decisions enforced", err=True)
        if any("kill switch enabled" == d["reason"] for d in decisions):
            click.echo("FUSE kill switch enabled; no decisions enforced", err=True)
        for decision in decisions:
            click.echo(output_decision(decision, mode))
        counts = {
            action: sum(d["action"] == action for d in decisions)
            for action in ("record", "ban", "throttle", "skipped")
        }
        click.echo(
            f"SUMMARY total={len(decisions)} record={counts['record']} ban={counts['ban']} "
            f"throttle={counts['throttle']} skipped={counts['skipped']}",
            err=True,
        )
    except Exception as exc:
        raise click.ClickException(str(exc)) from exc


@ban.command("add")
@click.argument("cidr", required=False)
@click.option("--fp")
@click.option("--ttl")
@click.option("--reason", required=True)
@click.option("--kind", type=click.Choice(["ban", "throttle"]), default="ban")
@click.pass_context
def ban_add(
    ctx: click.Context, cidr: str | None, fp: str | None, ttl: str | None, reason: str, kind: str
) -> None:
    try:
        c, f = target(cidr, fp)
        expiry = None if ttl is None else datetime.now(timezone.utc) + parse_ttl(ttl)
    except ValueError as exc:
        raise click.ClickException(str(exc)) from exc
    conn = db(ctx)
    try:
        with transaction(conn):
            cur = conn.execute(
                "INSERT INTO bans(target_cidr,target_fp,reason,source,kind,created_by,expires_at) VALUES(%s,%s,%s,'operator',%s,%s,%s) RETURNING id",
                (c, f, reason, kind, ctx.obj["actor"], expiry),
            )
            row = cur.fetchone()
            audit(
                conn,
                ctx.obj["actor"],
                "ban.add",
                "ban",
                str(row["id"]),
                None,
                {"cidr": c, "fp": f, "reason": reason, "kind": kind, "expires_at": expiry},
            )
    finally:
        conn.close()


def parse_ttl(value: str) -> timedelta:
    import re

    match = re.fullmatch(r"(\d+)([smhd])", value)
    if not match or int(match[1]) < 1:
        raise ValueError("ttl must be a positive duration such as 2s, 24h")
    return timedelta(
        **{"s": "seconds", "m": "minutes", "h": "hours", "d": "days"}[match[2]],
        **{"value": int(match[1])},
    )


@ban.command("list")
@click.option("--include-expired", is_flag=True)
@click.option("--source", type=click.Choice(["operator", "auto"]))
@click.pass_context
def ban_list(ctx: click.Context, include_expired: bool, source: str | None) -> None:
    conn = db(ctx)
    try:
        sql = "SELECT * FROM bans"
        cond = []
        args = []
        if not include_expired:
            cond.append("revoked_at IS NULL AND (expires_at IS NULL OR expires_at>now())")
        if source:
            cond.append("source=%s")
            args.append(source)
        if cond:
            sql += " WHERE " + " AND ".join(cond)
        sql += " ORDER BY created_at,id"
        click.echo(
            json.dumps(
                [dict(x) for x in conn.execute(sql, args).fetchall()],
                default=str,
                sort_keys=True,
                indent=2,
            )
        )
    finally:
        conn.close()


@ban.command("history")
@click.argument("cidr", required=False)
@click.option("--fp")
@click.pass_context
def ban_history(ctx: click.Context, cidr: str | None, fp: str | None) -> None:
    c, f = target(cidr, fp)
    conn = db(ctx)
    try:
        click.echo(
            json.dumps(
                [
                    dict(x)
                    for x in conn.execute(
                        "SELECT * FROM bans WHERE target_cidr IS NOT DISTINCT FROM %s AND target_fp IS NOT DISTINCT FROM %s ORDER BY created_at,id",
                        (c, f),
                    ).fetchall()
                ],
                default=str,
                sort_keys=True,
                indent=2,
            )
        )
    finally:
        conn.close()


@ban.command("revoke")
@click.argument("cidr", required=False)
@click.option("--fp")
@click.option("--reason", required=True)
@click.pass_context
def ban_revoke(ctx: click.Context, cidr: str | None, fp: str | None, reason: str) -> None:
    c, f = target(cidr, fp)
    conn = db(ctx)
    try:
        with transaction(conn):
            conn.execute(
                "SELECT id FROM bans WHERE target_cidr IS NOT DISTINCT FROM %s AND target_fp IS NOT DISTINCT FROM %s AND revoked_at IS NULL FOR UPDATE",
                (c, f),
            )
            before = [
                dict(x)
                for x in conn.execute(
                    "SELECT * FROM bans WHERE target_cidr IS NOT DISTINCT FROM %s AND target_fp IS NOT DISTINCT FROM %s AND revoked_at IS NULL",
                    (c, f),
                ).fetchall()
            ]
            conn.execute(
                "UPDATE bans SET revoked_at=now(),revoked_by=%s WHERE target_cidr IS NOT DISTINCT FROM %s AND target_fp IS NOT DISTINCT FROM %s AND revoked_at IS NULL",
                (ctx.obj["actor"], c, f),
            )
            audit(
                conn,
                ctx.obj["actor"],
                "ban.revoke",
                "ban",
                str(before[0]["id"]) if before else None,
                before,
                {"reason": reason},
            )
    finally:
        conn.close()


@main.group()
def allow() -> None:
    """Manage allowlist targets."""


@allow.command("add")
@click.argument("cidr", required=False)
@click.option("--fp")
@click.option("--reason", required=True)
@click.pass_context
def allow_add(ctx: click.Context, cidr: str | None, fp: str | None, reason: str) -> None:
    c, f = target(cidr, fp)
    conn = db(ctx)
    try:
        with transaction(conn):
            cur = conn.execute(
                "INSERT INTO allowlist(target_cidr,target_fp,reason,created_by) VALUES(%s,%s,%s,%s) RETURNING id",
                (c, f, reason, ctx.obj["actor"]),
            )
            audit(
                conn,
                ctx.obj["actor"],
                "allow.add",
                "allowlist",
                str(cur.fetchone()["id"]),
                None,
                {"cidr": c, "fp": f, "reason": reason},
            )
    finally:
        conn.close()


@allow.command("list")
@click.pass_context
def allow_list(ctx: click.Context) -> None:
    conn = db(ctx)
    try:
        click.echo(
            json.dumps(
                [dict(x) for x in conn.execute("SELECT * FROM allowlist ORDER BY id").fetchall()],
                default=str,
                indent=2,
                sort_keys=True,
            )
        )
    finally:
        conn.close()


@allow.command("remove")
@click.argument("cidr", required=False)
@click.option("--fp")
@click.pass_context
def allow_remove(ctx: click.Context, cidr: str | None, fp: str | None) -> None:
    c, f = target(cidr, fp)
    conn = db(ctx)
    try:
        with transaction(conn):
            before = conn.execute(
                "DELETE FROM allowlist WHERE target_cidr IS NOT DISTINCT FROM %s AND target_fp IS NOT DISTINCT FROM %s RETURNING *",
                (c, f),
            ).fetchone()
            audit(
                conn,
                ctx.obj["actor"],
                "allow.remove",
                "allowlist",
                str(before["id"]) if before else None,
                before,
                None,
            )
    finally:
        conn.close()


@main.group()
def rule() -> None:
    """Manage ordered rules."""


@main.group()
def profile() -> None:
    """Manage ordered profiles."""


def move_impl(
    ctx: click.Context,
    table: str,
    name: str,
    before: str | None,
    after: str | None,
    position: int | None,
) -> None:
    conn = db(ctx)
    try:
        with transaction(conn):
            # Serialize complete reorder operations before reading positions. Row
            # locks alone can leave a concurrent command with a stale order snapshot.
            conn.execute(f"LOCK TABLE {table} IN SHARE ROW EXCLUSIVE MODE")
            rows = conn.execute(
                f"SELECT id,name,position FROM {table} ORDER BY position FOR UPDATE"
            ).fetchall()
            ordered = [dict(x) for x in rows]
            before_order = [{"name": x["name"], "position": x["position"]} for x in ordered]
            item = next((x for x in ordered if x["name"] == name), None)
            if item is None:
                raise click.ClickException(f"{name!r} not found")
            ordered.remove(item)
            if before or after:
                anchor = next(
                    (i for i, x in enumerate(ordered) if x["name"] == (before or after)), None
                )
                if anchor is None:
                    raise click.ClickException("move reference not found")
                idx = anchor if before else anchor + 1
            elif position is not None:
                idx = max(0, min(position - 1, len(ordered)))
            else:
                raise click.ClickException("specify --before, --after, or --position")
            ordered.insert(idx, item)
            # Temporary negative positions avoid the unique constraint during dense renumbering.
            conn.execute(f"UPDATE {table} SET position=-position-1000000000")
            for i, row in enumerate(ordered, 1):
                conn.execute(
                    f"UPDATE {table} SET position=%s,updated_by=%s,updated_at=now() WHERE id=%s",
                    (i, ctx.obj["actor"], row["id"]),
                )
            audit(
                conn,
                ctx.obj["actor"],
                table[:-1] + ".move",
                table,
                item["id"],
                before_order,
                [{"name": x["name"], "position": i} for i, x in enumerate(ordered, 1)],
            )
    finally:
        conn.close()


def add_move_options(command: Any, entity: str) -> Any:
    @command.command("move")
    @click.argument("name")
    @click.option("--before")
    @click.option("--after")
    @click.option("--position", type=int)
    @click.pass_context
    def move(
        ctx: click.Context, name: str, before: str | None, after: str | None, position: int | None
    ) -> None:
        move_impl(ctx, "rules" if entity == "rule" else "profiles", name, before, after, position)

    return command


add_move_options(rule, "rule")
add_move_options(profile, "profile")


@main.command()
@click.option("--force", is_flag=True, required=True)
@click.pass_context
def publish(ctx: click.Context, force: bool) -> None:
    import redis

    url = os.getenv("GWCTL_REDIS_URL")
    if not url:
        raise click.ClickException("GWCTL_REDIS_URL is required")
    conn = db(ctx)
    try:
        payload = json.dumps(compile_snapshot(conn), sort_keys=True, separators=(",", ":"))
    finally:
        conn.close()
    try:
        client = redis.Redis.from_url(url, decode_responses=True)
        with client.pipeline() as pipe:
            pipe.set("gw:snapshot", payload)
            pipe.incr("gw:snapshot:version")
            pipe.execute()
        click.echo("published")
    except Exception as exc:
        raise click.ClickException(str(exc)) from exc


@main.command()
@click.pass_context
def status(ctx: click.Context) -> None:
    import redis

    url = os.getenv("GWCTL_REDIS_URL")
    if not url:
        raise click.ClickException("GWCTL_REDIS_URL is required")
    conn = db(ctx)
    try:
        counts = {
            t: conn.execute(f"SELECT count(*) AS count FROM {t}").fetchone()["count"]
            for t in ("profiles", "rules", "bans", "allowlist")
        }
        current = json.dumps(compile_snapshot(conn), sort_keys=True, separators=(",", ":"))
    finally:
        conn.close()
    try:
        client = redis.Redis.from_url(url, decode_responses=True)
        ver = client.get("gw:snapshot:version")
        snap = client.get("gw:snapshot")
        click.echo(
            json.dumps(
                {
                    "snapshot_version": ver,
                    "published": snap is not None,
                    "publisher_lag": snap is None or snap != current,
                    "counts": counts,
                },
                sort_keys=True,
            )
        )
    except Exception as exc:
        raise click.ClickException(str(exc)) from exc


@main.command("import")
@click.option("--from-redis", is_flag=True, required=True)
@click.option("--force", is_flag=True)
@click.pass_context
def import_cmd(ctx: click.Context, from_redis: bool, force: bool) -> None:
    import redis

    url = os.getenv("GWCTL_REDIS_URL")
    if not url:
        raise click.ClickException("GWCTL_REDIS_URL is required")
    client = redis.Redis.from_url(url, decode_responses=True)
    raw = client.get("gw:state")
    if not raw:
        raise click.ClickException("Redis key gw:state is empty")
    state = json.loads(raw)
    removed = json.loads(client.get("gw:removed_bans") or "[]")
    conn = db(ctx)
    try:
        with transaction(conn):
            import_state(conn, state, ctx.obj["actor"], force, removed)
    except Exception as exc:
        raise click.ClickException(str(exc)) from exc
    finally:
        conn.close()


@main.command()
def serve() -> None:
    """Reserved for the publisher/Slack service, implemented by the chart integration."""
    serve_main()
