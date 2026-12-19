import json
from datetime import datetime, timedelta, timezone

import pytest

from gateway_policy.compile import compile_rows
from gateway_policy.model import target, validate_policy
from gateway_policy.serve import command_response, slack_verify

pytestmark = pytest.mark.timeout(10)


def test_targets_validate_exclusive_and_canonical():
    assert target("192.0.2.3/24") == ("192.0.2.0/24", None)
    assert target(None, "A" * 32) == (None, "a" * 32)
    with pytest.raises(ValueError):
        target("192.0.2.1", "a" * 32)
    with pytest.raises(ValueError):
        target("not-cidr")
    with pytest.raises(ValueError):
        target(None, "bad")


def test_apply_yaml_rejects_unknown_fields():
    with pytest.raises(ValueError, match="unknown policy field"):
        validate_policy({"profiles": [], "surprise": True})


def test_compiler_contract_filters_bans_and_splits_targets():
    now = datetime(2026, 6, 1, tzinfo=timezone.utc)
    rows = {
        "peak": {"from": 9, "to": 17},
        "profiles": [
            {"name": "second", "position": 2, "ip": "10.0.0.0/8"},
            {"name": "first", "position": 1, "username": "alice"},
        ],
        "rules": [
            {
                "position": 1,
                "endpoints": ["/x"],
                "profile_refs": ["first", "second"],
                "rl_window": 60,
                "rl_peak": 10,
                "rl_off": 5,
                "dl_window": 3600,
                "dl_peak": 100,
                "dl_off": 50,
            }
        ],
        "bans": [
            {
                "target_cidr": "192.0.2.2/32",
                "source": "operator",
                "kind": "ban",
                "expires_at": None,
            },
            {
                "target_fp": "f" * 32,
                "source": "auto",
                "kind": "throttle",
                "expires_at": now + timedelta(days=1),
            },
            {
                "target_cidr": "192.0.2.1/32",
                "source": "auto",
                "kind": "ban",
                "expires_at": now + timedelta(days=1),
            },
            {
                "target_cidr": "198.51.100.1/32",
                "source": "operator",
                "kind": "ban",
                "revoked_at": now,
            },
            {
                "target_fp": "e" * 32,
                "source": "auto",
                "kind": "ban",
                "expires_at": now - timedelta(seconds=1),
            },
            {"target_cidr": "203.0.113.1/32", "source": "auto", "kind": "ban", "expires_at": now},
        ],
        "allowlist": [{"target_fp": "a" * 32}],
    }
    result = compile_rows(rows, now)
    assert [p["name"] for p in result["profiles"]] == ["first", "second"]
    assert result["bans"] == {
        "cidrs": [
            {
                "target": "192.0.2.1/32",
                "source": "auto",
                "kind": "ban",
                "expires_at": (now + timedelta(days=1)).isoformat().replace("+00:00", "Z"),
            },
            {"target": "192.0.2.2/32", "source": "operator", "kind": "ban", "expires_at": None},
        ],
        "fingerprints": [
            {
                "target": "f" * 32,
                "source": "auto",
                "kind": "throttle",
                "expires_at": (now + timedelta(days=1)).isoformat().replace("+00:00", "Z"),
            }
        ],
    }
    assert result["needs_username"] is True
    assert result["profile_rules"]["first"] == result["profile_rules"]["second"]
    assert result["profile_rules"]["first"][0]["pathTemplates"] == ["/x"]
    assert result["allowlist"]["fingerprints"] == ["a" * 32]
    reordered = {
        **rows,
        "profiles": rows["profiles"][::-1],
        "rules": rows["rules"][::-1],
        "bans": rows["bans"][::-1],
        "allowlist": rows["allowlist"][::-1],
    }
    assert json.dumps(result, sort_keys=True) == json.dumps(
        compile_rows(reordered, now), sort_keys=True
    )


def test_slack_signature_uses_timestamped_raw_body():
    import hashlib
    import hmac
    import time

    timestamp = str(int(time.time()))
    body = b"team_id=T1&user_id=U1&text=status"
    signature = (
        "v0="
        + hmac.new(b"secret", b"v0:" + timestamp.encode() + b":" + body, hashlib.sha256).hexdigest()
    )
    assert slack_verify("secret", timestamp, body, signature)
    assert not slack_verify("wrong", timestamp, body, signature)
    assert not slack_verify("secret", "1", body, signature)


def test_slack_team_and_user_allow_lists(monkeypatch):
    monkeypatch.setenv("SLACK_ALLOWED_TEAMS", "T1")
    monkeypatch.setenv("SLACK_ALLOWED_USERS", "U1")
    status, body = command_response({"team_id": ["T2"], "user_id": ["U1"]}, 5)
    assert status == 403
    assert body == b"team not allowed"
    status, body = command_response({"team_id": ["T1"], "user_id": ["U2"], "text": ["status"]}, 5)
    assert status == 200
    assert b'"response_type": "ephemeral"' in body
    assert b"Unauthorized" in body
