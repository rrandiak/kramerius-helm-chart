"""Database setup, schema guard, and transaction-scoped auditing."""

from __future__ import annotations

import json
import os
from collections.abc import Mapping
from contextlib import contextmanager
from importlib.resources import files
from typing import Any, Iterator

import psycopg
from psycopg.rows import dict_row
from psycopg.types.json import Jsonb

SCHEMA_VERSION = 1


def connect(url: str | None = None) -> psycopg.Connection[Any]:
    url = url or os.getenv("GWCTL_DATABASE_URL")
    if not url and not os.getenv("PGHOST"):
        raise ValueError("GWCTL_DATABASE_URL or --database-url is required")
    conn = (
        psycopg.connect(url, row_factory=dict_row) if url else psycopg.connect(row_factory=dict_row)
    )
    check_version(conn)
    # End the read transaction opened by check_version so the first mutation's
    # transaction context starts at the top level and commits on exit.
    conn.commit()
    return conn


def migrate(url: str | None = None) -> None:
    url = url or os.getenv("GWCTL_DATABASE_URL")
    if not url and not os.getenv("PGHOST"):
        raise ValueError("GWCTL_DATABASE_URL or --database-url is required")
    with psycopg.connect(url) if url else psycopg.connect() as conn:
        conn.execute(files("gateway_policy").joinpath("schema.sql").read_text())
        conn.execute(
            "INSERT INTO schema_version(version) VALUES (%s) ON CONFLICT DO NOTHING",
            (SCHEMA_VERSION,),
        )
        versions = [
            r["version"] if isinstance(r, Mapping) else r[0]
            for r in conn.execute("SELECT version FROM schema_version").fetchall()
        ]
        if versions != [SCHEMA_VERSION]:
            raise ValueError(
                f"schema version mismatch: found {versions}, expected {SCHEMA_VERSION}"
            )


def check_version(conn: Any) -> None:
    try:
        versions = [
            r["version"] if isinstance(r, Mapping) else r[0]
            for r in conn.execute("SELECT version FROM schema_version").fetchall()
        ]
    except psycopg.Error as exc:
        raise ValueError("schema not migrated; run gwctl migrate") from exc
    if versions != [SCHEMA_VERSION]:
        raise ValueError(f"schema version mismatch: found {versions}, expected {SCHEMA_VERSION}")


def json_value(value: Any) -> Any:
    return json.loads(json.dumps(value, default=str))


def audit(
    conn: Any, actor: str, action: str, objtype: str, objid: str | None, before: Any, after: Any
) -> None:
    conn.execute(
        "INSERT INTO audit(actor,action,object_type,object_id,before,after) VALUES (%s,%s,%s,%s,%s,%s)",
        (
            actor,
            action,
            objtype,
            objid,
            Jsonb(json_value(before)) if before is not None else None,
            Jsonb(json_value(after)) if after is not None else None,
        ),
    )


@contextmanager
def transaction(conn: Any) -> Iterator[Any]:
    with conn.transaction():
        yield conn
