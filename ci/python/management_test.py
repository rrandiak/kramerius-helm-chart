"""Unit tests for files/gateway/management.py, run by ci/python-cases.sh.

Run inside the management client's own image with files/gateway mounted at /app,
because the module reads its CSS from /app at import. Redis is stubbed: these
tests cover pure logic, not storage.
"""

import sys
import types
import unittest
from datetime import datetime, timedelta, timezone

sys.modules.setdefault("redis", types.ModuleType("redis"))
sys.path.insert(0, "/app")

import management  # noqa: E402

NOW = datetime(2026, 11, 20, 6, 0, tzinfo=timezone.utc)


class BanDurationTest(unittest.TestCase):
    def test_units(self):
        self.assertEqual(management.parse_ban_duration("30m"), timedelta(minutes=30))
        self.assertEqual(management.parse_ban_duration("24h"), timedelta(hours=24))
        self.assertEqual(management.parse_ban_duration(" 7D "), timedelta(days=7))  # normalised

    def test_permanent_is_no_expiry(self):
        self.assertIsNone(management.parse_ban_duration("permanent"))

    def test_rejects_zero_and_garbage_quoting_the_input(self):
        for text in ("0h", "tomorrow", "24", ""):
            with self.assertRaisesRegex(ValueError, "Invalid ban duration"):
                management.parse_ban_duration(text)


class BanCompatibilityTest(unittest.TestCase):
    def test_ban_stored_before_expiry_existed_stays_permanent(self):
        ban = management.Ban.from_dict({"target": "192.0.2.1/32", "reason": "old"})

        self.assertIsNone(ban.expires_at)
        self.assertFalse(ban.is_expired(NOW + timedelta(days=3650)))  # never expires

    def test_removed_ban_record_without_removed_by_loads(self):
        record = management.RemovedBan(
            target="192.0.2.1/32", reason="old", banned_at="x", removed_at="y"
        )

        self.assertEqual(record.removed_by, "operator")  # all pre-expiry removals were manual


class PruneExpiredBansTest(unittest.TestCase):
    def state(self):
        return management.State(bans=[
            management.Ban("192.0.2.1/32", "permanent"),
            management.Ban("192.0.2.2/32", "expired", expires_at=(NOW - timedelta(seconds=1)).isoformat()),
            management.Ban("192.0.2.3/32", "active", expires_at=(NOW + timedelta(hours=1)).isoformat()),
        ])

    def test_moves_only_expired_bans_to_the_audit_trail(self):
        original = self.state()

        pruned = management.prune_expired_bans(original, NOW)

        self.assertEqual([b.target for b in pruned.bans], ["192.0.2.1/32", "192.0.2.3/32"])
        self.assertEqual(
            [(b.target, b.removed_by) for b in pruned.removed_bans],
            [("192.0.2.2/32", "expiry")],
        )
        self.assertEqual(len(original.bans), 3)  # input left untouched


class SlackDurationTest(unittest.TestCase):
    def test_leading_duration_is_split_from_the_reason(self):
        self.assertEqual(management._split_duration("7d scraping thumbs"), ("7d", "scraping thumbs"))

    def test_reason_without_duration_gets_the_default(self):
        self.assertEqual(
            management._split_duration("scraping thumbs"),
            (management._BAN_DEFAULT_TTL, "scraping thumbs"),
        )


class BansTabRenderTest(unittest.TestCase):
    def test_shows_expiry_permanence_and_who_removed(self):
        state = management.State(
            bans=[
                management.Ban("192.0.2.1/32", "permanent ban"),
                management.Ban("192.0.2.3/32", "temporary", expires_at="2026-11-21T06:00:00+00:00"),
            ],
            removed_bans=[management.RemovedBan(
                "192.0.2.2/32", "old", "2026-11-19T06:00:00+00:00",
                "2026-11-20T06:00:00+00:00", removed_by="expiry",
            )],
        )

        html = management._render(
            state=state, water_css="", dashboard_css="", endpoint_grouped=[],
            headers_text=management._headers_text, fmt_bytes=management._fmt_bytes,
            ban_default_ttl="24h", active_tab="bans", flash_error="", flash_ok="",
            open_index=-1, show_new_rule=False, browser_root="",
        )

        self.assertIn('datetime="2026-11-21T06:00:00+00:00"', html)  # expiry shown
        self.assertIn("<td class=\"nowrap\">permanent</td>", html)
        self.assertIn("<td>expiry</td>", html)
        self.assertIn('name="duration" value="24h"', html)  # default prefilled


if __name__ == "__main__":
    unittest.main(verbosity=2)
