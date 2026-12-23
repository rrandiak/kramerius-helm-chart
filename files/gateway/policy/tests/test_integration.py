from __future__ import annotations

import json
import os
import shutil
import subprocess
import threading
from datetime import datetime, timedelta, timezone

import psycopg
import pytest
import yaml
from click.testing import CliRunner
from psycopg.conninfo import conninfo_to_dict, make_conninfo

from gateway_policy.cli import main
from gateway_policy.compile import compile_snapshot
from gateway_policy.importer import import_state
from gateway_policy.store import SCHEMA_VERSION, migrate

URL = os.environ.get("GWCTL_TEST_DATABASE_URL")
AUTOBAN_URL = os.environ.get("GWCTL_AUTOBAN_TEST_URL")
pytestmark = [
    pytest.mark.skipif(not URL, reason="test-db provides Postgres"),
    pytest.mark.timeout(60),
]


@pytest.fixture
def db():
    # Reset the version row first: a test may leave a foreign version behind, and
    # migrate() refuses a database whose version it does not know.
    with psycopg.connect(URL, autocommit=True) as conn:
        conn.execute("CREATE TABLE IF NOT EXISTS schema_version (version INTEGER PRIMARY KEY)")
        conn.execute("TRUNCATE schema_version")
    migrate(URL)
    with psycopg.connect(URL, autocommit=True) as conn:
        conn.execute(
            "TRUNCATE audit,bans,allowlist,rules,profiles,peak_schedule RESTART IDENTITY CASCADE"
        )
        conn.execute(
            "INSERT INTO schema_version(version) VALUES (%s) ON CONFLICT DO NOTHING",
            (SCHEMA_VERSION,),
        )
        yield conn


def canonical(obj):
    return json.dumps(obj, sort_keys=True, separators=(",", ":"))


def test_1_export_apply_compiled_snapshot_identical(db, tmp_path):
    state = {
        "peak": {"from": 8, "to": 19},
        "users": [{"name": "x", "ip": "10.0.0.0/8"}],
        "rules": [{"name": "r", "endpoints": ["/a"], "user_refs": ["x"]}],
    }
    with db.transaction():
        import_state(db, state, "tester")
    before = compile_snapshot(db)
    runner = CliRunner()
    exported = runner.invoke(main, ["--database-url", URL, "export"])
    assert exported.exit_code == 0, exported.output
    yaml.safe_load(exported.output)
    policy_path = tmp_path / "policy.yaml"
    policy_path.write_text(exported.output)
    applied = runner.invoke(
        main,
        [
            "--database-url",
            URL,
            "--actor",
            "tester",
            "apply",
            "-f",
            str(policy_path),
            "--yes",
        ],
    )
    assert applied.exit_code == 0, applied.output
    assert canonical(before) == canonical(compile_snapshot(db))


def test_2_import_order_matches_profile_selection(db):
    fixture = {
        "peak": {"from": 9, "to": 17},
        "users": [{"name": "zebra", "ip": "10.0.0.0/8"}, {"name": "alpha", "ip": "10.1.0.0/16"}],
        "rules": [],
    }
    with db.transaction():
        import_state(db, fixture, "tester")
    profiles = compile_snapshot(db)["profiles"]

    def match(ps, ip):
        import ipaddress

        return next(
            (
                p["name"]
                for p in ps
                if p.get("ip") and ipaddress.ip_address(ip) in ipaddress.ip_network(p["ip"])
            ),
            None,
        )

    assert [p["name"] for p in profiles] == ["zebra", "alpha"]
    assert match(profiles, "10.1.2.3") == "zebra"


def serial_move_orders(initial, moves):
    outcomes = set()
    for sequence in (moves, moves[::-1]):
        order = initial[:]
        for name, position in sequence:
            order.remove(name)
            order.insert(position - 1, name)
        outcomes.add(tuple(order))
    return outcomes


@pytest.mark.parametrize(
    "entity,table,prefix,moves",
    [
        ("rule", "rules", "r", [("r4", 2), ("r1", 3)]),
        ("profile", "profiles", "p", [("p4", 2), ("p1", 3)]),
    ],
)
def test_3_concurrent_moves_dense_unique(db, entity, table, prefix, moves):
    initial = [f"{prefix}{i}" for i in range(1, 5)]
    with db.transaction():
        if entity == "rule":
            db.cursor().executemany(
                "INSERT INTO rules(name,position,updated_by) VALUES(%s,%s,'test')",
                [(name, i) for i, name in enumerate(initial, 1)],
            )
        else:
            db.cursor().executemany(
                "INSERT INTO profiles(name,position,ip,updated_by) VALUES(%s,%s,%s,'test')",
                [(name, i, f"192.0.2.{i}/32") for i, name in enumerate(initial, 1)],
            )
    results = []
    gwctl = shutil.which("gwctl")
    assert gwctl is not None

    def invoke_move(name, position):
        result = subprocess.run(
            [
                gwctl,
                "--database-url",
                URL,
                "--actor",
                "test",
                entity,
                "move",
                name,
                "--position",
                str(position),
            ],
            capture_output=True,
            text=True,
        )
        results.append(result)

    threads = [threading.Thread(target=invoke_move, args=move) for move in moves]
    [thread.start() for thread in threads]
    [thread.join() for thread in threads]
    assert all(result.returncode == 0 for result in results), [r.stdout + r.stderr for r in results]
    rows = db.execute(f"SELECT name,position FROM {table} ORDER BY position").fetchall()
    final = [row[0] for row in rows]
    positions = [row[1] for row in rows]
    assert positions == [1, 2, 3, 4]
    assert tuple(final) in serial_move_orders(initial, moves)


def test_7_ttl_disappears_but_remains_history(db):
    expiry = datetime.now(timezone.utc) - timedelta(seconds=1)
    with db.transaction():
        db.execute(
            "INSERT INTO bans(target_cidr,reason,source,created_by,expires_at) VALUES('192.0.2.1/32','test','operator','tester',%s)",
            (expiry,),
        )
    assert compile_snapshot(db)["bans"]["cidrs"] == []
    assert db.execute("SELECT count(*) FROM bans").fetchone()[0] == 1


def test_import_refuses_nonempty_and_each_mutation_has_audit(db):
    state = {"users": [{"name": "p", "ip": "192.0.2.0/24"}], "rules": []}
    with db.transaction():
        import_state(db, state, "tester")
    with pytest.raises(ValueError, match="non-empty"):
        import_state(db, state, "tester")
    assert db.execute("SELECT count(*) FROM audit").fetchone()[0] == 1


def test_schema_version_mismatch_is_clear(db):
    from gateway_policy.store import check_version

    check_version(db)
    db.execute("UPDATE schema_version SET version=999")
    with pytest.raises(ValueError, match="schema version mismatch"):
        check_version(db)


@pytest.mark.skipif(not AUTOBAN_URL, reason="test-db provisions gateway_autoban")
def test_autoban_role_dryrun_enforce_ladder_and_privileges(db):
    candidate = {
        "target": "8.8.8.8/32",
        "target_type": "cidr",
        "kind": "ban",
        "detector": "auto-ban",
        "identity": "crawler",
        "evidence": {"rejected_429": 120},
        "query": "SELECT 1",
    }
    with db.transaction():
        db.execute(
            "INSERT INTO bans(target_cidr,reason,source,created_by,expires_at) "
            "VALUES('8.8.8.8/32','expired history','auto','autoban',now()-interval '1 minute')"
        )

    before = db.execute("SELECT count(*) FROM bans").fetchone()[0]
    dryrun = CliRunner().invoke(
        main,
        ["--database-url", AUTOBAN_URL, "autoban", "run", "--mode", "dryrun"],
        input=json.dumps(candidate) + "\n",
    )
    assert dryrun.exit_code == 0, dryrun.output
    dry_line = json.loads(next(line for line in dryrun.output.splitlines() if line.startswith("{")))
    assert dry_line["action"] == "ban" and dry_line["mode"] == "dryrun"
    assert db.execute("SELECT count(*) FROM bans").fetchone()[0] == before

    for expected_step, expected_ttl in ((1, timedelta(hours=1)), (2, timedelta(hours=6))):
        enforced = CliRunner().invoke(
            main,
            ["--database-url", AUTOBAN_URL, "autoban", "run", "--mode", "enforce"],
            input=json.dumps(candidate) + "\n",
        )
        assert enforced.exit_code == 0, enforced.output
        line = json.loads(
            next(line for line in enforced.output.splitlines() if line.startswith("{"))
        )
        assert line["action"] == "ban" and line["step"] == expected_step
        row = db.execute(
            "SELECT extract(epoch from (expires_at-created_at)) FROM bans WHERE source='auto' "
            "AND target_cidr='8.8.8.8/32' AND expires_at>now() ORDER BY id DESC LIMIT 1"
        ).fetchone()
        assert abs(float(row[0]) - expected_ttl.total_seconds()) < 2
        if expected_step == 1:
            db.execute(
                "UPDATE bans SET expires_at=now()-interval '1 second' "
                "WHERE source='auto' AND target_cidr='8.8.8.8/32' AND expires_at>now()"
            )

    assert db.execute("SELECT count(*) FROM audit WHERE actor='autoban'").fetchone()[0] == 2
    with psycopg.connect(AUTOBAN_URL, autocommit=True) as restricted:
        assert restricted.execute("SELECT count(*) FROM bans").fetchone()[0] >= 3
        assert restricted.execute("SELECT count(*) FROM allowlist").fetchone()[0] == 0
        for statement in (
            "UPDATE bans SET reason='nope'",
            "DELETE FROM bans",
            "SELECT * FROM rules",
        ):
            with pytest.raises(psycopg.errors.InsufficientPrivilege):
                restricted.execute(statement)


@pytest.mark.skipif(not AUTOBAN_URL, reason="test-db provisions gateway_autoban")
def test_enforce_records_the_first_occurrence_so_the_next_one_bans(db):
    # No seeded history: the record that enforce writes itself must start the ladder.
    target = "d" * 32
    candidate = {
        "target": target,
        "target_type": "fp",
        "kind": "ban",
        "detector": "foreign-fleet",
        "identity": target,
        "evidence": {"ips": "17000"},
        "query": "SELECT 1",
    }

    def enforce():
        result = CliRunner().invoke(
            main,
            ["--database-url", AUTOBAN_URL, "autoban", "run", "--mode", "enforce"],
            input=json.dumps(candidate) + "\n",
        )
        assert result.exit_code == 0, result.output
        return json.loads(next(line for line in result.output.splitlines() if line.startswith("{")))

    first = enforce()
    assert (first["action"], first["step"]) == ("record", 0)
    assert compile_snapshot(db)["bans"]["fingerprints"] == []
    assert (
        db.execute(
            "SELECT count(*) FROM audit WHERE actor='autoban' AND action='ban.record'"
        ).fetchone()[0]
        == 1
    )

    second = enforce()
    assert (second["action"], second["step"], second["ttl"]) == ("ban", 1, "1h")
    assert [b["target"] for b in compile_snapshot(db)["bans"]["fingerprints"]] == [target]


@pytest.mark.skipif(not AUTOBAN_URL, reason="test-db provisions gateway_autoban")
def test_autoban_cli_emits_json_per_candidate_and_fuses_without_writes(db):
    candidates = []
    for address in ("8.8.8.8", "1.1.1.1"):
        candidates.append(
            {
                "target": f"{address}/32",
                "target_type": "cidr",
                "kind": "ban",
                "detector": "auto-ban",
                "identity": "crawler",
                "evidence": {"429": 120},
                "query": "SELECT 1",
            }
        )
    with db.transaction():
        for item in candidates:
            db.execute(
                "INSERT INTO bans(target_cidr,reason,source,created_by,expires_at) "
                "VALUES(%s,'expired history','auto','autoban',now()-interval '1 minute')",
                (item["target"],),
            )
    before = db.execute("SELECT count(*) FROM bans").fetchone()[0]
    result = CliRunner().invoke(
        main,
        [
            "--database-url",
            AUTOBAN_URL,
            "autoban",
            "run",
            "--mode",
            "enforce",
            "--max-decisions-per-run",
            "1",
        ],
        input="".join(json.dumps(item) + "\n" for item in candidates),
    )
    assert result.exit_code == 0, result.output
    lines = [line for line in result.output.splitlines() if line.startswith("{")]
    assert len(lines) == 2
    assert all(json.loads(line)["action"] == "skipped" for line in lines)
    assert "FUSE max-decisions-per-run exceeded" in result.output
    assert db.execute("SELECT count(*) FROM bans").fetchone()[0] == before


@pytest.mark.skipif(not AUTOBAN_URL, reason="test-db provisions gateway_autoban")
def test_enforced_throttle_stores_its_rate_and_the_snapshot_carries_it(db):
    target = "c" * 32
    candidate = {
        "target": target,
        "target_type": "fp",
        "kind": "throttle",
        "detector": "fp-surge",
        "identity": target,
        "evidence": {"ips": "800"},
        "query": "SELECT 1",
        "rate_per_minute": 75,
    }
    with db.transaction():
        # One earlier record, so this run is a repeat and acts instead of recording.
        db.execute(
            "INSERT INTO bans(target_fp,reason,source,kind,created_by,expires_at) "
            "VALUES(%s,'history','auto','throttle','autoban',now()-interval '1 minute')",
            (target,),
        )
    result = CliRunner().invoke(
        main,
        ["--database-url", AUTOBAN_URL, "autoban", "run", "--mode", "enforce"],
        input=json.dumps(candidate) + "\n",
    )

    assert result.exit_code == 0, result.output
    assert json.loads(result.output.splitlines()[0])["rate_per_minute"] == 75
    stored = db.execute(
        "SELECT rate_per_minute FROM bans WHERE target_fp=%s AND expires_at > now()", (target,)
    ).fetchone()[0]
    assert stored == 75
    fingerprints = compile_snapshot(db)["bans"]["fingerprints"]
    assert [b["rate_per_minute"] for b in fingerprints if b["target"] == target] == [75]


def test_compile_is_independent_of_the_connection_row_factory(db):
    """The publisher compiles through store.connect() (dict_row); the result must be the
    same as through a tuple-row connection, with real values, not column names."""
    from psycopg.rows import dict_row

    with db.transaction():
        db.execute(
            "INSERT INTO rules(name,position,endpoints,rl_window,rl_peak,rl_off,updated_by)"
            " VALUES ('r',1,'{/x}',60,10,5,'test')"
        )
        db.execute(
            "INSERT INTO bans(target_cidr,reason,source,created_by)"
            " VALUES ('192.0.2.1/32','t','operator','test')"
        )
    # The row factory store.connect() uses, without its schema-version check (an
    # earlier test leaves an extra version row behind).
    with psycopg.connect(URL, row_factory=dict_row) as dict_conn:
        via_dict = compile_snapshot(dict_conn)
    assert via_dict == compile_snapshot(db)
    assert via_dict["bans"]["cidrs"][0]["target"] == "192.0.2.1/32"
    assert via_dict["global_rules"][0]["windowSeconds"] == 60


# CloudNativePG bootstraps the gateway database with a non-superuser owner and creates
# gateway_autoban itself, as a managed role. The tests above all run as the superuser.
CNPG_OWNER = "cnpg_owner"
CNPG_DATABASE = "cnpg_gateway"


def as_user(user: str, password: str, dbname: str) -> str:
    params = conninfo_to_dict(URL)
    params.update(user=user, password=password, dbname=dbname)
    return make_conninfo(**params)


def drop_autoban_role(superuser: psycopg.Connection) -> None:
    if not superuser.execute("SELECT 1 FROM pg_roles WHERE rolname = 'gateway_autoban'").fetchone():
        return
    databases = [
        row[0]
        for row in superuser.execute(
            "SELECT datname FROM pg_database WHERE datallowconn AND datname <> 'template1'"
        )
    ]
    for dbname in databases:
        with psycopg.connect(as_user("postgres", "test", dbname), autocommit=True) as conn:
            conn.execute("DROP OWNED BY gateway_autoban")
    superuser.execute("DROP ROLE gateway_autoban")


@pytest.fixture
def cnpg_owner():
    """A database owned by a non-superuser and no gateway_autoban role, as CNPG bootstraps it.
    Yields a superuser connection playing the CNPG operator. The `db` fixture re-creates
    the role for the tests that need it."""
    with psycopg.connect(URL, autocommit=True) as superuser:
        drop_autoban_role(superuser)
        superuser.execute(f"DROP DATABASE IF EXISTS {CNPG_DATABASE}")
        superuser.execute(f"DROP ROLE IF EXISTS {CNPG_OWNER}")
        superuser.execute(f"CREATE ROLE {CNPG_OWNER} LOGIN PASSWORD 'owner-test'")
        superuser.execute(f"CREATE DATABASE {CNPG_DATABASE} OWNER {CNPG_OWNER}")
        yield superuser
        drop_autoban_role(superuser)
        superuser.execute(f"DROP DATABASE {CNPG_DATABASE}")
        superuser.execute(f"DROP ROLE {CNPG_OWNER}")


def test_cnpg_owner_without_the_role_fails_clearly_and_changes_nothing(cnpg_owner):
    with pytest.raises(RuntimeError, match="gateway_autoban does not exist"):
        migrate(as_user(CNPG_OWNER, "owner-test", CNPG_DATABASE))

    with psycopg.connect(as_user(CNPG_OWNER, "owner-test", CNPG_DATABASE)) as conn:
        assert (
            conn.execute("SELECT to_regclass('public.bans')").fetchone()[0] is None
        )  # rolled back


def test_cnpg_owner_migrates_with_the_managed_role_and_keeps_its_password(cnpg_owner, monkeypatch):
    cnpg_owner.execute("CREATE ROLE gateway_autoban LOGIN NOINHERIT PASSWORD 'set-by-cnpg'")
    monkeypatch.setenv("GWCTL_AUTOBAN_PASSWORD", "not-this-one")

    migrate(as_user(CNPG_OWNER, "owner-test", CNPG_DATABASE))

    with psycopg.connect(as_user("gateway_autoban", "set-by-cnpg", CNPG_DATABASE)) as autoban:
        assert autoban.execute("SELECT version FROM schema_version").fetchone()[0] == SCHEMA_VERSION
        with pytest.raises(psycopg.errors.InsufficientPrivilege):
            autoban.execute("DELETE FROM bans")  # INSERT only, as on the superuser path


@pytest.mark.parametrize(
    "attributes, reported",
    [("CREATEDB NOINHERIT", "rolcreatedb"), ("", "rolinherit")],
)
def test_cnpg_owner_refuses_an_overprivileged_role(cnpg_owner, attributes, reported):
    cnpg_owner.execute(f"CREATE ROLE gateway_autoban NOLOGIN {attributes}")

    with pytest.raises(RuntimeError, match=reported):
        migrate(as_user(CNPG_OWNER, "owner-test", CNPG_DATABASE))
