"""Validated policy values shared by import, YAML apply, and database writes."""

from __future__ import annotations

import ipaddress
import re
from typing import Any

FP_RE = re.compile(r"^[0-9a-fA-F]{32}$")
POLICY_KEYS = {"peak", "profiles", "rules", "allowlist"}


def target(value: Any = None, fingerprint: Any = None) -> tuple[str | None, str | None]:
    if (value is None) == (fingerprint is None):
        raise ValueError("exactly one of target_cidr and target_fp is required")
    if value is not None:
        try:
            return str(ipaddress.ip_network(value, strict=False)), None
        except (ValueError, TypeError):
            raise ValueError(f"invalid CIDR: {value!r}") from None
    if not isinstance(fingerprint, str) or not FP_RE.fullmatch(fingerprint):
        raise ValueError("target_fp must be 32 hexadecimal characters")
    return None, fingerprint.lower()


def validate_policy(data: Any) -> dict[str, Any]:
    if not isinstance(data, dict):
        raise ValueError("policy must be a mapping")
    unknown = set(data) - POLICY_KEYS
    if unknown:
        raise ValueError(f"unknown policy field(s): {', '.join(sorted(unknown))}")
    result = {
        "peak": data.get("peak", {"from": 9, "to": 17}),
        "profiles": data.get("profiles", []),
        "rules": data.get("rules", []),
        "allowlist": data.get("allowlist", []),
    }
    for key in ("profiles", "rules", "allowlist"):
        if not isinstance(result[key], list):
            raise ValueError(f"{key} must be a list")
    for p in result["profiles"]:
        if not isinstance(p, dict) or set(p) - {"name", "ip", "username", "headers", "hdr_fp"}:
            raise ValueError("profile has unknown fields or is not a mapping")
        if not p.get("name") or not any(p.get(k) for k in ("ip", "username", "headers", "hdr_fp")):
            raise ValueError("profile requires name and at least one match field")
        if p.get("ip"):
            target(p["ip"], None)
        if p.get("hdr_fp") and not FP_RE.fullmatch(p["hdr_fp"]):
            raise ValueError("hdr_fp must be 32 hexadecimal characters")
    for rule in result["rules"]:
        allowed = {
            "name",
            "endpoints",
            "profile_refs",
            "rl_window",
            "rl_peak",
            "rl_off",
            "dl_window",
            "dl_peak",
            "dl_off",
        }
        if not isinstance(rule, dict) or set(rule) - allowed or not rule.get("name"):
            raise ValueError("rule has unknown fields or is missing name")
    peak = result["peak"]
    if not isinstance(peak, dict) or set(peak) - {"from", "to"}:
        raise ValueError("peak has unknown fields")
    if not all(
        isinstance(peak.get(k, d), int) and 0 <= peak.get(k, d) <= 23
        for k, d in (("from", 9), ("to", 17))
    ) or peak.get("from", 9) == peak.get("to", 17):
        raise ValueError("peak hours must be distinct integers from 0 to 23")
    return result
