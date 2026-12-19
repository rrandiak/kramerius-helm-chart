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

from gateway_policy.cli import main
from gateway_policy.compile import compile_snapshot
from gateway_policy.importer import import_state
from gateway_policy.store import SCHEMA_VERSION, migrate

URL = os.environ.get("GWCTL_TEST_DATABASE_URL")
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

    db.execute("UPDATE schema_version SET version=999")
    with pytest.raises(ValueError, match="schema version mismatch"):
        check_version(db)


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
