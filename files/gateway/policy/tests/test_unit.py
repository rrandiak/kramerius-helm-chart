import json
from datetime import datetime, timedelta, timezone

import pytest

from gateway_policy.autoban import DEFAULT_LADDER, limit_ladder, parse_ttl, select_decisions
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


def _candidate(target="8.8.8.8/32", target_type="cidr"):
    return {
        "target": target,
        "target_type": target_type,
        "kind": "ban",
        "detector": "auto-ban",
        "identity": "crawler",
        "evidence": {"rejected_429": 120},
        "query": "SELECT 1",
    }


def _select(candidate, histories=None, allowlist=None, active=None, **options):
    now = datetime(2026, 6, 1, tzinfo=timezone.utc)
    config = {
        "now": now,
        "repeat_window": timedelta(hours=24),
        "ladder": DEFAULT_LADDER,
        "mode": "enforce",
        "kill_switch": False,
        "max_decisions": 20,
        "max_active": 500,
        "active_auto": 0,
    }
    config.update(options)
    return select_decisions(
        [candidate],
        histories or {},
        allowlist or [],
        active or set(),
        **config,
    )[0]


def test_autoban_ladder_selects_steps_and_ttls_with_repeating_last_step():
    now = datetime(2026, 6, 1, tzinfo=timezone.utc)
    candidate = _candidate()
    assert _select(candidate)["action"] == "record"
    history = {("cidr", candidate["target"]): [{"created_at": now}] * 3}
    fourth = _select(candidate, histories=history)
    assert fourth["step"] == 3
    assert fourth["ttl"] == "24h"
    assert parse_ttl(fourth["ttl"]) == timedelta(hours=24)
    assert (
        _select(candidate, histories={("cidr", candidate["target"]): [{"created_at": now}] * 5})[
            "step"
        ]
        == 3
    )


def test_autoban_ladder_is_clamped_to_maximum_ttl():
    assert limit_ladder(("0", "1h", "6h", "7d"), "24h") == ("0", "1h", "6h", "24h")


def test_autoban_repeat_window_includes_boundary_and_excludes_older_history():
    now = datetime(2026, 6, 1, tzinfo=timezone.utc)
    key = ("cidr", "8.8.8.8/32")
    boundary = {key: [{"created_at": now - timedelta(hours=24)}]}
    outside = {key: [{"created_at": now - timedelta(hours=24, microseconds=1)}]}
    assert _select(_candidate(), histories=boundary)["step"] == 1
    assert _select(_candidate(), histories=outside)["step"] == 0


def test_autoban_fuses_skip_all_escalations():
    now = datetime(2026, 6, 1, tzinfo=timezone.utc)
    candidates = [_candidate("8.8.8.8/32"), _candidate("1.1.1.1/32")]
    history = {
        (candidate["target_type"], candidate["target"]): [{"created_at": now}]
        for candidate in candidates
    }
    fused = select_decisions(
        candidates,
        history,
        [],
        set(),
        now=now,
        repeat_window=timedelta(hours=24),
        ladder=DEFAULT_LADDER,
        mode="enforce",
        kill_switch=False,
        max_decisions=1,
        max_active=500,
        active_auto=0,
    )
    assert [row["action"] for row in fused] == ["skipped", "skipped"]
    assert all(row["reason"] == "max-decisions-per-run exceeded" for row in fused)
    active_fused = _select(candidates[0], histories=history, max_active=1, active_auto=1)
    assert active_fused["action"] == "skipped"
    assert active_fused["reason"] == "max-active exceeded"


def test_autoban_kill_switch_allowlist_and_active_target():
    now = datetime(2026, 6, 1, tzinfo=timezone.utc)
    key = ("cidr", "8.8.8.8/32")
    history = {key: [{"created_at": now}]}
    assert (
        _select(_candidate(), histories=history, kill_switch=True)["reason"]
        == "kill switch enabled"
    )
    assert (
        _select(_candidate(), allowlist=[{"target_cidr": "8.8.8.0/24"}])["reason"] == "allowlisted"
    )
    assert _select(_candidate(), active={key})["reason"] == "active ban already exists"
    fp = "a" * 32
    assert _select(_candidate(fp, "fp"), allowlist=[{"target_fp": fp}])["reason"] == "allowlisted"


def test_autoban_excludes_private_addresses_and_accepts_fingerprint():
    assert _select(_candidate("10.0.0.1/32"))["reason"] == "private address"
    assert _select(_candidate("fd00::/64"))["reason"] == "private address"
    assert _select(_candidate("b" * 32, "fp"))["action"] == "record"


def test_autoban_rate_applies_to_throttles_only_and_must_be_a_positive_integer():
    throttle = {**_candidate("b" * 32, "fp"), "kind": "throttle", "rate_per_minute": 90}
    assert _select(throttle)["rate_per_minute"] == 90  # carried into the plan
    with pytest.raises(ValueError, match="throttle decisions only"):
        _select({**_candidate(), "rate_per_minute": 90})
    for bad in (0, -5, 1.5, "90", True):
        with pytest.raises(ValueError, match="positive integer"):
            _select({**throttle, "rate_per_minute": bad})


def test_compiler_carries_a_throttle_rate_and_omits_an_unset_one():
    now = datetime(2026, 6, 1, tzinfo=timezone.utc)
    later = now + timedelta(hours=1)
    rows = {
        "bans": [
            {
                "target_fp": "f" * 32,
                "source": "auto",
                "kind": "throttle",
                "expires_at": later,
                "rate_per_minute": 90,
            },
            {
                "target_cidr": "192.0.2.0/24",
                "source": "auto",
                "kind": "throttle",
                "expires_at": later,
                "rate_per_minute": None,
            },
        ],
    }
    bans = compile_rows(rows, now)["bans"]
    assert bans["fingerprints"][0]["rate_per_minute"] == 90
    assert "rate_per_minute" not in bans["cidrs"][0]  # older snapshots stay byte-identical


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
