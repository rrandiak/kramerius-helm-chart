"""Database setup, schema guard, and transaction-scoped auditing."""

from __future__ import annotations

import json
import os
from collections.abc import Mapping
from contextlib import contextmanager
from importlib.resources import files
from typing import Any, Iterator

import psycopg
from psycopg import sql
from psycopg.rows import dict_row
from psycopg.types.json import Jsonb

SCHEMA_VERSION = 2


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
        versions = [
            r["version"] if isinstance(r, Mapping) else r[0]
            for r in conn.execute("SELECT version FROM schema_version").fetchall()
        ]
        if not versions:
            conn.execute("INSERT INTO schema_version(version) VALUES (%s)", (SCHEMA_VERSION,))
        elif versions == [SCHEMA_VERSION - 1]:
            conn.execute("UPDATE schema_version SET version=%s", (SCHEMA_VERSION,))
        elif versions != [SCHEMA_VERSION]:
            raise ValueError(
                f"schema version mismatch: found {versions}, expected {SCHEMA_VERSION}"
            )
        migrate_autoban_role(conn)


# Attributes the restricted writer must not have; each is a pg_roles column.
AUTOBAN_FORBIDDEN_ATTRIBUTES = (
    "rolsuper",
    "rolcreatedb",
    "rolcreaterole",
    "rolreplication",
    "rolbypassrls",
    "rolinherit",
)


def migrate_autoban_role(conn: Any) -> None:
    """Provision the detector login with only the policy writes it needs.

    Only a superuser may create the role or set its attributes: PostgreSQL 16+
    refuses even NOSUPERUSER from anyone else. On CloudNativePG the database owner
    is never a superuser, so the chart declares the role as a CNPG managed role
    (attributes and password) and this function only checks it and grants table
    privileges, which the owner may do.
    """
    is_superuser = conn.execute(
        "SELECT rolsuper FROM pg_roles WHERE rolname = current_user"
    ).fetchone()[0]
    role = conn.execute(
        sql.SQL("SELECT {} FROM pg_roles WHERE rolname = 'gateway_autoban'").format(
            sql.SQL(", ").join(map(sql.Identifier, AUTOBAN_FORBIDDEN_ATTRIBUTES))
        )
    ).fetchone()
    if is_superuser:
        provision_autoban_role(conn, exists=role is not None)
    elif role is None:
        raise RuntimeError(
            "role gateway_autoban does not exist and the current user is not a superuser, "
            "so it cannot create it. On CloudNativePG the chart creates it as a managed role "
            "of the gateway database; elsewhere create it as a superuser: "
            "CREATE ROLE gateway_autoban NOLOGIN NOINHERIT"
        )
    else:
        unsafe = [name for name, value in zip(AUTOBAN_FORBIDDEN_ATTRIBUTES, role) if value]
        if unsafe:
            raise RuntimeError(
                f"role gateway_autoban has {', '.join(unsafe)}; it must be a plain NOINHERIT "
                "login. Fix it as a superuser, or in the CNPG managed role."
            )

    conn.execute("GRANT USAGE ON SCHEMA public TO gateway_autoban")
    conn.execute("REVOKE ALL PRIVILEGES ON ALL TABLES IN SCHEMA public FROM gateway_autoban")
    conn.execute("REVOKE ALL PRIVILEGES ON ALL SEQUENCES IN SCHEMA public FROM gateway_autoban")
    # schema_version too: the automated writer must refuse a schema it does not know,
    # like every other client.
    conn.execute("GRANT SELECT ON bans,allowlist,schema_version TO gateway_autoban")
    conn.execute("GRANT INSERT ON bans,audit TO gateway_autoban")
    conn.execute("GRANT USAGE ON SEQUENCE bans_id_seq,audit_id_seq TO gateway_autoban")


def provision_autoban_role(conn: Any, exists: bool) -> None:
    """Create the role and pin its attributes and password; superusers only."""
    password = os.getenv("GWCTL_AUTOBAN_PASSWORD")
    if not exists:
        conn.execute(
            sql.SQL(
                "CREATE ROLE {} NOLOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION"
            ).format(sql.Identifier("gateway_autoban"))
        )
    conn.execute(
        "ALTER ROLE gateway_autoban NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOINHERIT"
    )
    if password:
        conn.execute(
            sql.SQL("ALTER ROLE gateway_autoban LOGIN PASSWORD {}").format(sql.Literal(password))
        )


def connect_autoban(url: str | None = None) -> psycopg.Connection[Any]:
    """Connect as the restricted writer, with the same schema-version guard as connect()."""
    url = url or os.getenv("GWCTL_DATABASE_URL")
    if not url and not os.getenv("PGHOST"):
        raise ValueError("GWCTL_DATABASE_URL or --database-url is required")
    conn = (
        psycopg.connect(url, row_factory=dict_row) if url else psycopg.connect(row_factory=dict_row)
    )
    check_version(conn)
    conn.commit()
    return conn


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
