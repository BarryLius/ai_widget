"""Regression checks for calendar totals and Codex subscription snapshots."""
import importlib.util
import json
import os
from pathlib import Path
import tempfile
import unittest
from datetime import date, datetime, timezone
from types import SimpleNamespace
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("fetch_usage", Path(__file__).with_name("fetch-usage.py"))
usage = importlib.util.module_from_spec(spec)
spec.loader.exec_module(usage)


class CalendarTests(unittest.TestCase):
    def test_previous_month_is_not_reused(self):
        result = usage.parse_ccusage_codex_monthly(
            {"monthly": [{"month": "1999-12", "totalTokens": 99_000_000}]}, usage.CONFIG["chatgpt"])
        self.assertEqual(result["used"], 0)

    def test_calendar_buckets_keep_rolling_chart(self):
        class Today(date):
            @classmethod
            def today(cls):
                return cls(2026, 10, 9)
        daily = [{"date": d, "totalTokens": t, "costUSD": t / 100}
                 for d, t in [("2026-09-30", 100), ("2026-10-01", 20),
                              ("2026-10-04", 30), ("2026-10-05", 40),
                              ("2026-10-09", 50), ("2026-10-10", 999)]]
        with patch.object(usage, "date", Today), patch.object(usage.subprocess, "run", return_value=SimpleNamespace(stdout=json.dumps({"daily": daily}))):
            result = usage.fetch_stats(usage.CONFIG["chatgpt"])
        self.assertEqual(result["buckets"]["month"]["tokens"], 140)
        self.assertEqual(result["buckets"]["week"]["tokens"], 90)
        self.assertEqual(result["buckets"]["today"]["tokens"], 50)
        self.assertEqual(len(result["series"]), 30)


class SnapshotTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.now = datetime.now(timezone.utc).timestamp()

    def write(self, name, age, limits):
        event = {"type": "event_msg", "timestamp": datetime.fromtimestamp(self.now - age, timezone.utc).isoformat(),
                 "payload": {"type": "token_count", "rate_limits": limits}}
        path = Path(self.tmp.name, name + ".jsonl")
        path.write_text(json.dumps(event) + "\n")
        os.utime(path, (self.now, self.now))

    def window(self, minutes, pct=2, reset=None):
        return {"window_minutes": minutes, "used_percent": pct, "resets_at": self.now + 3600 if reset is None else reset}

    def read(self):
        return usage._codex_usage_local(self.tmp.name, self.now)

    def test_weekly_primary_is_not_session(self):
        self.write("new", 1, {"limit_id": "codex", "primary": self.window(10080)})
        result = self.read()
        self.assertIsNone(result["session"])
        self.assertEqual(result["week"]["pct"], 2)

    def test_choose_latest_timestamp_and_do_not_merge_plans(self):
        self.write("old", 60, {"primary": self.window(300, 90), "secondary": self.window(10080, 31)})
        self.write("new", 1, {"primary": self.window(10080)})
        self.assertIsNone(self.read()["session"])
        self.assertEqual(self.read()["week"]["pct"], 2)

    def test_null_latest_invalidates_old_snapshot(self):
        self.write("old", 7200, {"primary": self.window(300)})
        self.write("new", 3600, None)
        self.assertIsNone(self.read())

    def test_idle_quota_remains_until_actual_reset(self):
        self.write("idle", 3600, {"primary": self.window(10080, 8)})
        path = Path(self.tmp.name, "idle.jsonl")
        os.utime(path, (self.now - 3600, self.now - 3600))
        result = self.read()
        self.assertEqual(result["week"]["pct"], 8)
        self.assertIsNone(result["session"])

    def test_idle_session_remains_until_actual_reset(self):
        self.write("idle", 3600, {"primary": self.window(300, 24)})
        self.assertEqual(self.read()["session"]["pct"], 24)

    def test_stale_or_future_snapshot_unavailable(self):
        self.write("old", usage.CODEX_USAGE_MAX_AGE + 1, {"primary": self.window(300)})
        self.write("future", -60, {"primary": self.window(300)})
        self.assertIsNone(self.read())

    def test_other_pool_does_not_override_codex(self):
        self.write("codex", 10, {"primary": self.window(300, 12)})
        self.write("premium", 1, {"limit_id": "premium", "primary": self.window(300, 99)})
        self.assertEqual(self.read()["session"]["pct"], 12)

    def test_expired_window_does_not_claim_zero_usage(self):
        for reset in (self.now - 1, self.now):
            with self.subTest(reset=reset):
                self.write("expired", 3600, {"primary": self.window(300, 100, reset),
                                            "secondary": self.window(10080, 30)})
                self.assertIsNone(self.read()["session"])
                self.assertEqual(self.read()["week"]["pct"], 30)

    def test_auth_change_invalidates_previous_account_snapshot(self):
        self.write("before-login", 60, {"primary": self.window(300)})
        home = Path(self.tmp.name, "home")
        sessions = home / "sessions"
        sessions.mkdir(parents=True)
        Path(self.tmp.name, "before-login.jsonl").rename(sessions / "before-login.jsonl")
        auth = home / "auth.json"
        auth.write_text("{}")
        os.utime(auth, (self.now, self.now))
        with patch.dict(os.environ, {"CODEX_HOME": str(home)}):
            self.assertEqual(usage._codex_home(), str(home))
            self.assertIsNone(usage._codex_usage_local(now=self.now))


class CacheTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.cache = Path(self.tmp.name, "quota.json")
        self.live = {"session": None,
                     "week": {"pct": 8, "resetISO": "2000-01-01T00:00:00+00:00", "windowHours": 168},
                     "planType": "plus", "source": "local", "updatedAt": "1999-12-31T23:00:00+00:00"}
        for target, value in (("CODEX_USAGE_CACHE", str(self.cache)),):
            patcher = patch.object(usage, target, value)
            patcher.start()
            self.addCleanup(patcher.stop)
        self.identity = patch.object(usage, "_codex_cache_identity", return_value="account-a")
        self.identity_mock = self.identity.start()
        self.addCleanup(self.identity.stop)
        self.plan = patch.object(usage, "_codex_plan", return_value=usage._CODEX_PLAN["plus"])
        self.plan.start()
        self.addCleanup(self.plan.stop)

    def read(self, current):
        with patch.object(usage, "_codex_usage_local", return_value=current):
            return usage._codex_usage_cached()

    def test_successful_read_persists_quota(self):
        self.assertEqual(self.read(self.live), self.live)
        self.assertEqual(json.loads(self.cache.read_text()),
                         {"account": "account-a", "usage": self.live})

    def test_missing_or_expired_local_quota_keeps_persistent_value(self):
        self.read(self.live)
        original = self.cache.read_bytes()
        for missing in (None, {}, {"session": None, "week": None, "planType": "plus"}):
            with self.subTest(missing=missing):
                restored = self.read(missing)
                self.assertEqual(restored, dict(self.live, cached=True))
                self.assertEqual(self.cache.read_bytes(), original)

    def test_new_valid_value_replaces_saved_quota(self):
        self.read(self.live)
        newer = dict(self.live, week=dict(self.live["week"], pct=12))
        self.assertEqual(self.read(newer), newer)
        self.assertEqual(self.read(None)["week"]["pct"], 12)

    def test_new_weekly_only_result_does_not_revive_old_session(self):
        self.read(dict(self.live, session={"pct": 24, "windowHours": 5}))
        self.assertIsNone(self.read(self.live)["session"])
        self.assertIsNone(self.read(None)["session"])

    def test_account_mismatch_does_not_reuse_previous_quota(self):
        self.read(self.live)
        self.identity_mock.return_value = "account-b"
        self.assertIsNone(self.read(None))

    def test_corrupt_cache_does_not_block_live_quota(self):
        self.cache.write_text("{invalid-json")
        self.assertIsNone(self.read(None))
        self.assertEqual(self.read(self.live), self.live)
        self.assertEqual(self.read(None)["week"]["pct"], 8)

    def test_cache_write_failure_still_returns_live_quota(self):
        with patch.object(usage.os, "replace", side_effect=PermissionError("read-only cache")):
            self.assertEqual(self.read(self.live), self.live)
        self.assertEqual(list(Path(self.tmp.name).iterdir()), [])

    def test_cache_cleanup_failure_still_returns_live_quota(self):
        with patch.object(usage.os, "replace", side_effect=PermissionError("read-only cache")), \
                patch.object(usage.os, "unlink", side_effect=PermissionError("cleanup denied")):
            self.assertEqual(self.read(self.live), self.live)

    def test_local_read_error_uses_saved_quota(self):
        self.read(self.live)
        with patch.object(usage, "_codex_usage_local", side_effect=OSError("logs unavailable")):
            self.assertEqual(usage._codex_usage_cached(), dict(self.live, cached=True))


class ClaudeAccountTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.account_file = Path(self.tmp.name, "claude_code_account.json")
        self.cfg = dict(usage.CONFIG["claude"], account_file=str(self.account_file))
        self.snapshot = {
            "generated_at": "2026-10-09T12:00:00+08:00",
            "account": {"emailAddress": "snapshot@example.test"},
            "subscription": {"plan": "Claude Max 20x"},
            "plan_limits": {"windows": [
                {"label": "5-hour limit", "percentUsed": 25,
                 "resetsAt": "2026-10-09T15:00:00+08:00"},
                {"label": "Weekly · all models", "percentUsed": 9,
                 "resetsAt": "2026-10-12T12:00:00+08:00"},
            ]},
        }
        self.write(self.snapshot)
        self.no_cli = patch.object(usage.subprocess, "run", side_effect=AssertionError("Claude must only read the account file"))
        self.cli = self.no_cli.start()
        self.addCleanup(self.no_cli.stop)

    def write(self, snapshot):
        self.account_file.write_text(json.dumps(snapshot), encoding="utf-8")

    def read(self):
        result = usage.claude_result(self.cfg)
        self.cli.assert_not_called()
        return result

    def test_file_supplies_account_plan_and_subscription_windows(self):
        result = self.read()
        self.assertTrue(result["ok"])
        self.assertEqual(result["account"], "snapshot@example.test")
        self.assertEqual(result["plan"], "Claude Max 20x")
        self.assertEqual(result["source"], "file")
        self.assertEqual(result["unit"], "Mtok")
        self.assertEqual(result["usage"]["source"], "file")
        self.assertEqual(result["usage"]["updatedAt"], self.snapshot["generated_at"])
        for key, pct, hours, reset in [
            ("session", 25, 5, "2026-10-09T15:00:00+08:00"),
            ("week", 9, 168, "2026-10-12T12:00:00+08:00"),
        ]:
            with self.subTest(window=key):
                window = result["usage"][key]
                self.assertEqual(window["pct"], pct)
                self.assertEqual(window["windowHours"], hours)
                self.assertEqual(window["resetISO"], reset)

    def test_zero_percent_is_a_valid_quota(self):
        for window in self.snapshot["plan_limits"]["windows"]:
            window["percentUsed"] = 0
        self.write(self.snapshot)
        result = self.read()
        self.assertTrue(result["ok"])
        self.assertEqual(result["usage"]["session"]["pct"], 0)
        self.assertEqual(result["usage"]["week"]["pct"], 0)

    def test_refresh_reads_changed_content_even_when_mtime_is_unchanged(self):
        self.assertEqual(self.read()["usage"]["session"]["pct"], 25)
        before = self.account_file.stat()
        self.snapshot["plan_limits"]["windows"][0]["percentUsed"] = 26
        self.snapshot["account"]["emailAddress"] = "updated@example.test"
        self.write(self.snapshot)
        os.utime(self.account_file, ns=(before.st_atime_ns, before.st_mtime_ns))
        result = self.read()
        self.assertEqual(result["usage"]["session"]["pct"], 26)
        self.assertEqual(result["account"], "updated@example.test")

    def test_model_quota_does_not_override_all_models_quota(self):
        self.snapshot["plan_limits"]["windows"].append({
            "label": "Weekly · Sonnet", "percentUsed": 85,
            "resetsAt": "2026-10-12T12:00:00+08:00",
        })
        self.write(self.snapshot)
        self.assertEqual(self.read()["usage"]["week"]["pct"], 9)

    def test_model_quota_is_not_reported_as_overall_weekly_quota(self):
        self.snapshot["plan_limits"]["windows"][1]["label"] = "Weekly · Sonnet"
        self.write(self.snapshot)
        result = self.read()
        self.assertTrue(result["ok"])
        self.assertIsNone(result["usage"].get("week"))
        self.assertEqual(result["usage"]["session"]["pct"], 25)

    def test_missing_daily_data_does_not_invent_zero_token_history(self):
        result = self.read()
        self.assertTrue(result["ok"])
        for key in ("stats", "series", "heat"):
            self.assertFalse(result.get(key), key)

    def test_missing_file_does_not_fall_back_to_cli_or_saved_snapshot(self):
        self.assertTrue(self.read()["ok"])
        self.account_file.unlink()
        result = self.read()
        self.assertFalse(result["ok"])
        self.assertTrue(result.get("error"))
        self.assertFalse(result.get("usage"))

    def test_invalid_json_is_reported_without_cli_fallback(self):
        self.account_file.write_text("{invalid json", encoding="utf-8")
        result = self.read()
        self.assertFalse(result["ok"])
        self.assertTrue(result.get("error"))

    def test_non_object_json_is_reported_without_crashing(self):
        for value in (None, [], "not an account", 42):
            with self.subTest(value=value):
                self.write(value)
                result = self.read()
                self.assertFalse(result["ok"])
                self.assertTrue(result.get("error"))

    def test_malformed_nested_fields_do_not_invent_quota_or_history(self):
        for value in (None, [], "invalid", 42):
            with self.subTest(value=value):
                self.write({"account": value, "subscription": value,
                            "plan_limits": {"windows": value},
                            "local_usage": {"by_day": value}})
                result = self.read()
                self.assertFalse(result["ok"])
                self.assertTrue(result.get("error"))
                self.assertEqual(result["account"], "")
                self.assertEqual(result["plan"], "")
                self.assertIsNone(result["usage"].get("session"))
                self.assertIsNone(result["usage"].get("week"))
                self.assertFalse(result.get("stats"))

    def test_invalid_percentages_do_not_become_valid_zero_usage(self):
        for value in (None, True, -1, 101, "invalid", float("nan"), float("inf")):
            with self.subTest(value=value):
                for window in self.snapshot["plan_limits"]["windows"]:
                    window["percentUsed"] = value
                self.write(self.snapshot)
                result = self.read()
                self.assertFalse(result["ok"])
                self.assertIsNone(result["usage"].get("session"))
                self.assertIsNone(result["usage"].get("week"))
                json.dumps(result, allow_nan=False)

    def test_empty_or_malformed_sections_report_unavailable_quota(self):
        snapshots = [{}] + [
            {"plan_limits": value, "local_usage": value}
            for value in (None, [], "invalid", 42)
        ]
        for snapshot in snapshots:
            with self.subTest(snapshot=snapshot):
                self.write(snapshot)
                result = self.read()
                self.assertFalse(result["ok"])
                self.assertTrue(result.get("error"))
                self.assertFalse(result.get("stats"))
                self.assertIsNone(result["usage"].get("session"))
                self.assertIsNone(result["usage"].get("week"))

    def test_invalid_resets_do_not_become_valid_quota_windows(self):
        for reset in (None, True, 42, "", "invalid", "2026-10-09T15:00:00"):
            with self.subTest(reset=reset):
                for window in self.snapshot["plan_limits"]["windows"]:
                    window["resetsAt"] = reset
                self.write(self.snapshot)
                result = self.read()
                self.assertFalse(result["ok"])
                self.assertIsNone(result["usage"].get("session"))
                self.assertIsNone(result["usage"].get("week"))

    def test_expired_file_snapshot_preserves_recorded_usage(self):
        class Later(datetime):
            @classmethod
            def now(cls, tz=None):
                return cls(2030, 1, 1, tzinfo=tz)

        with patch.object(usage, "datetime", Later):
            result = self.read()
        self.assertTrue(result["ok"])
        self.assertEqual(result["usage"]["session"]["pct"], 25)
        self.assertEqual(result["usage"]["week"]["pct"], 9)
        self.assertEqual(result["usage"]["updatedAt"], self.snapshot["generated_at"])

    def test_file_permission_failure_is_reported_without_cli_fallback(self):
        with patch("builtins.open", side_effect=PermissionError("account file denied")):
            result = self.read()
        self.assertFalse(result["ok"])
        self.assertTrue(result.get("error"))

    def test_calendar_totals_exclude_previous_period_and_future_days(self):
        class Today(date):
            @classmethod
            def today(cls):
                return cls(2026, 10, 9)

        self.snapshot["local_usage"] = {"by_day": {
            day: {"input_tokens": tokens, "output_tokens": 0,
                  "cache_creation_input_tokens": 0, "cache_read_input_tokens": 0}
            for day, tokens in [("2026-09-30", 100), ("2026-10-01", 20),
                                ("2026-10-04", 30), ("2026-10-05", 40),
                                ("2026-10-09", 50), ("2026-10-10", 999)]
        }}
        self.write(self.snapshot)
        with patch.object(usage, "date", Today):
            result = self.read()
        for bucket, expected in (("today", 50), ("week", 90), ("month", 140)):
            with self.subTest(bucket=bucket):
                stats = result["stats"][bucket]
                self.assertEqual(stats["tokens"], expected)
                self.assertIsNone(stats["cost"])
                self.assertEqual(stats["limit_tokens"], self.cfg["stats_limits"][bucket]["tokens"])
                self.assertEqual(stats["limit_cost"], self.cfg["stats_limits"][bucket]["cost"])
        self.assertEqual(len(result["series"]), 30)
        self.assertEqual(len(result["heat"]), 365)
        self.assertEqual(result["series"][-1]["date"], "2026-10-09")
        self.assertEqual(result["series"][-1]["tokens"], 50)
        self.assertIsNone(result["series"][-1]["cost"])
        self.assertNotIn("2026-10-10", [day["date"] for day in result["heat"]])

    def test_cache_read_setting_controls_token_totals(self):
        self.snapshot["local_usage"] = {"by_day": {
            date.today().isoformat(): {
                "input_tokens": 100, "output_tokens": 200,
                "cache_creation_input_tokens": 300, "cache_read_input_tokens": 400,
            }
        }}
        self.write(self.snapshot)
        for include_cache_reads, expected in ((True, 1000), (False, 600)):
            with self.subTest(include_cache_reads=include_cache_reads):
                self.cfg["count_cache_reads"] = include_cache_reads
                result = self.read()
                self.assertEqual(result["stats"]["today"]["tokens"], expected)
                self.assertEqual(result["series"][-1]["tokens"], expected)

    def test_daily_models_stay_with_their_day_and_sort_by_tokens(self):
        today = date.today().isoformat()
        yesterday = date.fromordinal(date.today().toordinal() - 1).isoformat()
        self.snapshot["local_usage"] = {
            "by_day": {today: {"input_tokens": 1000}, yesterday: {"input_tokens": 2000}},
            "by_day_by_model": {
                today: {"claude-small": {"input_tokens": 300}, "claude-large": {"input_tokens": 700}},
                yesterday: {"claude-previous": {"input_tokens": 2000}},
            },
            "by_model": {"not-a-daily-model": {"input_tokens": 99_000_000}},
        }
        self.write(self.snapshot)
        result = self.read()
        for key in ("series", "heat"):
            with self.subTest(history=key):
                days = {day["date"]: day for day in result[key]}
                self.assertEqual(days[today]["models"], [
                    {"name": "claude-large", "tokens": 700, "cost": None},
                    {"name": "claude-small", "tokens": 300, "cost": None},
                ])
                self.assertEqual(days[yesterday]["models"], [
                    {"name": "claude-previous", "tokens": 2000, "cost": None},
                ])
                self.assertEqual(days[today]["tokens"], 1000)
                self.assertIsNone(days[today]["cost"])

    def test_daily_model_cache_reads_follow_same_setting_as_day_totals(self):
        today = date.today().isoformat()
        counters = {"input_tokens": 100, "output_tokens": 200,
                    "cache_creation_input_tokens": 300, "cache_read_input_tokens": 400,
                    "assistant_turns": 99}
        self.snapshot["local_usage"] = {
            "by_day": {today: counters},
            "by_day_by_model": {today: {"claude-example": counters}},
        }
        self.write(self.snapshot)
        for include_cache_reads, expected in ((True, 1000), (False, 600)):
            with self.subTest(include_cache_reads=include_cache_reads):
                self.cfg["count_cache_reads"] = include_cache_reads
                result = self.read()
                for key in ("series", "heat"):
                    self.assertEqual(result[key][-1]["models"], [
                        {"name": "claude-example", "tokens": expected, "cost": None},
                    ])
                self.assertEqual(result["stats"]["today"]["tokens"], expected)

    def test_invalid_model_counters_are_skipped_without_changing_day_total(self):
        today = date.today().isoformat()
        models = {"valid-model": {"input_tokens": 100}}
        for name, value in [
            ("null", None), ("array", []), ("text", "invalid"),
            ("negative", {"input_tokens": -1}), ("boolean", {"input_tokens": True}),
            ("fractional", {"input_tokens": 1.5}), ("overflow", {"input_tokens": 10 ** 400}),
            ("nan", {"input_tokens": float("nan")}),
            ("infinite-sum", {"input_tokens": 1e308, "output_tokens": 1e308}),
        ]:
            models[name] = value
        self.snapshot["local_usage"] = {
            "by_day": {today: {"input_tokens": 777}},
            "by_day_by_model": {today: models},
        }
        self.write(self.snapshot)
        result = self.read()
        self.assertTrue(result["ok"])
        self.assertEqual(result["stats"]["today"]["tokens"], 777)
        for key in ("series", "heat"):
            self.assertEqual(result[key][-1]["tokens"], 777)
            self.assertEqual(result[key][-1]["models"], [
                {"name": "valid-model", "tokens": 100, "cost": None},
            ])
        json.dumps(result, allow_nan=False)

    def test_missing_daily_model_source_does_not_reuse_all_time_models(self):
        today = date.today().isoformat()
        for value in (None, [], "invalid", {today: []}):
            with self.subTest(source=value):
                self.snapshot["local_usage"] = {
                    "by_day": {today: {"input_tokens": 500}},
                    "by_model": {"all-time-model": {"input_tokens": 9000}},
                }
                if value is not None:
                    self.snapshot["local_usage"]["by_day_by_model"] = value
                self.write(self.snapshot)
                result = self.read()
                self.assertEqual(result["stats"]["today"]["tokens"], 500)
                self.assertEqual(result["series"][-1]["models"], [])
                self.assertEqual(result["heat"][-1]["models"], [])

    def test_estimated_daily_and_model_costs_preserve_source_precision(self):
        today = date.today().isoformat()
        self.snapshot["local_usage"] = {
            "by_day": {today: {"input_tokens": 1000}},
            "by_day_by_model": {today: {
                "claude-large": {"input_tokens": 600},
                "claude-small": {"input_tokens": 300},
                "claude-unpriced": {"input_tokens": 100},
            }},
        }
        self.snapshot["estimated_cost"] = {
            "note": "Estimated from exported usage and published prices.",
            "by_day": {today: 1.23456789},
            "by_day_by_model": {today: {"claude-large": 0.98765432, "claude-small": 0.24691357}},
            "by_model": {"claude-large": 99.99, "claude-small": 88.88, "claude-unpriced": 77.77},
            "total_usd": 43.6401, "unpriced_models": ["claude-unpriced"],
        }
        self.snapshot["pricing"] = {"models": {"claude-large": {"input": 999999}}}
        self.write(self.snapshot)
        result = self.read()
        self.assertTrue(result["costEstimated"])
        self.assertIn(self.snapshot["estimated_cost"]["note"], result["costNote"])
        self.assertIn("claude-unpriced", result["costNote"])
        self.assertEqual(result["stats"]["today"]["cost"], 1.23456789)
        for key in ("series", "heat"):
            self.assertEqual(result[key][-1]["cost"], 1.23456789)
            self.assertEqual(result[key][-1]["models"], [
                {"name": "claude-large", "tokens": 600, "cost": 0.98765432},
                {"name": "claude-small", "tokens": 300, "cost": 0.24691357},
                {"name": "claude-unpriced", "tokens": 100, "cost": None},
            ])

    def test_estimated_cost_calendar_buckets_only_sum_valid_usage_days(self):
        class Today(date):
            @classmethod
            def today(cls):
                return cls(2026, 10, 9)

        self.snapshot["local_usage"] = {"by_day": {
            day: {"input_tokens": tokens}
            for day, tokens in [("2026-09-30", 100), ("2026-10-01", 20),
                                ("2026-10-02", -1), ("2026-10-04", 30),
                                ("2026-10-05", 40), ("2026-10-09", 50), ("2026-10-10", 999)]
        }}
        self.snapshot["estimated_cost"] = {
            "by_day": {"2026-09-30": 99, "2026-10-01": 0.1111, "2026-10-02": 999,
                       "2026-10-03": 5000, "2026-10-04": 0.2222, "2026-10-05": 0.3333,
                       "2026-10-09": 0.4444, "2026-10-10": 999},
            "total_usd": 999999,
        }
        self.write(self.snapshot)
        with patch.object(usage, "date", Today):
            result = self.read()
        for bucket, expected in (("today", 0.4444), ("week", 0.7777), ("month", 1.1110)):
            with self.subTest(bucket=bucket):
                self.assertAlmostEqual(result["stats"][bucket]["cost"], expected, places=10)
        self.assertEqual(result["stats"]["month"]["tokens"], 140)

    def test_partial_estimated_cost_marks_only_affected_periods_unknown(self):
        class Today(date):
            @classmethod
            def today(cls):
                return cls(2026, 10, 9)

        for missing_day, week_cost, month_cost in [
            ("2026-10-08", None, None),
            ("2026-10-04", 2.5, None),
            ("2026-09-30", 2.5, 2.5),
        ]:
            with self.subTest(missing_day=missing_day):
                self.snapshot["local_usage"] = {"by_day": {
                    "2026-10-09": {"input_tokens": 100}, missing_day: {"input_tokens": 200},
                }}
                self.snapshot["estimated_cost"] = {"by_day": {"2026-10-09": 2.5}, "total_usd": 99}
                self.write(self.snapshot)
                with patch.object(usage, "date", Today):
                    result = self.read()
                self.assertEqual(result["stats"]["today"]["cost"], 2.5)
                self.assertEqual(result["stats"]["week"]["cost"], week_cost)
                self.assertEqual(result["stats"]["month"]["cost"], month_cost)
                for key in ("series", "heat"):
                    days = {day["date"]: day for day in result[key]}
                    self.assertIsNone(days[missing_day]["cost"])

    def test_zero_estimated_cost_remains_valid_for_day_and_model(self):
        today = date.today().isoformat()
        self.snapshot["local_usage"] = {
            "by_day": {today: {"input_tokens": 100}},
            "by_day_by_model": {today: {"claude-example": {"input_tokens": 100}}},
        }
        self.snapshot["estimated_cost"] = {
            "by_day": {today: 0}, "by_day_by_model": {today: {"claude-example": 0}},
            "total_usd": 99,
        }
        self.write(self.snapshot)
        result = self.read()
        for bucket in ("today", "week", "month"):
            self.assertEqual(result["stats"][bucket]["cost"], 0)
        for key in ("series", "heat"):
            self.assertEqual(result[key][-1]["cost"], 0)
            self.assertEqual(result[key][-1]["models"][0]["cost"], 0)

    def test_invalid_estimated_cost_is_unknown_without_losing_token_data(self):
        today = date.today().isoformat()
        self.snapshot["local_usage"] = {
            "by_day": {today: {"input_tokens": 100}},
            "by_day_by_model": {today: {"claude-example": {"input_tokens": 100}}},
        }
        for value in (None, True, -1, "invalid", [], {}, float("nan"), float("inf"), 10 ** 400):
            with self.subTest(value=value):
                self.snapshot["estimated_cost"] = {
                    "by_day": {today: value}, "by_day_by_model": {today: {"claude-example": value}},
                    "total_usd": 99,
                }
                self.write(self.snapshot)
                result = self.read()
                self.assertTrue(result["ok"])
                self.assertEqual(result["stats"]["today"]["tokens"], 100)
                for bucket in ("today", "week", "month"):
                    self.assertIsNone(result["stats"][bucket]["cost"])
                for key in ("series", "heat"):
                    self.assertIsNone(result[key][-1]["cost"])
                    self.assertIsNone(result[key][-1]["models"][0]["cost"])
                json.dumps(result, allow_nan=False)

    def test_cost_refresh_uses_file_values_independently_of_token_cache_setting(self):
        today = date.today().isoformat()
        counters = {"input_tokens": 100, "cache_read_input_tokens": 900}
        self.snapshot["local_usage"] = {
            "by_day": {today: counters}, "by_day_by_model": {today: {"claude-example": counters}},
        }
        self.snapshot["estimated_cost"] = {
            "by_day": {today: 1.2345}, "by_day_by_model": {today: {"claude-example": 1.2345}},
        }
        self.write(self.snapshot)
        for cache_reads, tokens in ((True, 1000), (False, 100)):
            with self.subTest(cache_reads=cache_reads):
                self.cfg["count_cache_reads"] = cache_reads
                result = self.read()
                self.assertEqual(result["stats"]["today"]["tokens"], tokens)
                self.assertEqual(result["stats"]["today"]["cost"], 1.2345)
                self.assertEqual(result["series"][-1]["models"][0]["cost"], 1.2345)
        self.snapshot["estimated_cost"]["by_day"][today] = 2.3456
        self.snapshot["estimated_cost"]["by_day_by_model"][today]["claude-example"] = 2.3456
        self.write(self.snapshot)
        result = self.read()
        self.assertEqual(result["stats"]["today"]["cost"], 2.3456)
        self.assertEqual(result["series"][-1]["models"][0]["cost"], 2.3456)
        self.assertEqual(result["heat"][-1]["cost"], 2.3456)

    def test_main_uses_file_provider_without_any_claude_subprocess(self):
        with patch.object(usage, "CONFIG", {"claude": self.cfg}), patch("builtins.print") as printed:
            usage.main()
        self.cli.assert_not_called()
        result = json.loads(printed.call_args.args[0])["claude"]
        self.assertTrue(result["ok"])
        self.assertEqual(result["account"], "snapshot@example.test")
        self.assertEqual(result["usage"]["week"]["pct"], 9)

    def test_bad_claude_file_does_not_prevent_codex_result(self):
        self.account_file.write_text("{invalid json", encoding="utf-8")
        codex_cfg = usage.CONFIG["chatgpt"]
        with patch.object(usage, "CONFIG", {"claude": self.cfg, "chatgpt": codex_cfg}), \
                patch.object(usage, "provider_result", return_value={"ok": True, "unit": "Mtok"}) as provider, \
                patch.object(usage, "read_account", return_value="codex@example.test"), \
                patch.object(usage, "read_plan", return_value="Plus $20"), \
                patch.object(usage, "fetch_stats", return_value=None), \
                patch.object(usage, "_codex_usage_cached", return_value=None), \
                patch("builtins.print") as printed:
            usage.main()
        self.cli.assert_not_called()
        provider.assert_called_once_with(codex_cfg)
        result = json.loads(printed.call_args.args[0])
        self.assertFalse(result["claude"]["ok"])
        self.assertTrue(result["claude"].get("error"))
        self.assertTrue(result["chatgpt"]["ok"])
        self.assertEqual(result["chatgpt"]["account"], "codex@example.test")


if __name__ == "__main__":
    unittest.main()
