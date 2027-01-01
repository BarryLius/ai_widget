"""Gemini local-history and live-quota checks; no credentials are needed."""
import importlib.util
import json
import os
from pathlib import Path
import sqlite3
import tempfile
import time
import unittest
from datetime import date, datetime
from types import SimpleNamespace
from unittest.mock import patch


spec = importlib.util.spec_from_file_location("fetch_gemini_usage", Path(__file__).with_name("fetch-usage.py"))
usage = importlib.util.module_from_spec(spec)
spec.loader.exec_module(usage)


class GeminiUsageTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.chats = self.root / "tmp" / "project-a" / "chats"
        self.chats.mkdir(parents=True)
        self.account_file = self.root / "google_accounts.json"
        self.cfg = dict(usage.CONFIG["gemini"], data_dir=str(self.root),
                        account_file=str(self.account_file))
        self.today = date.today().isoformat()
        no_live_quota = patch.object(usage, "_gemini_local_snapshot", return_value=None)
        no_live_quota.start()
        self.addCleanup(no_live_quota.stop)
        no_cli = patch.object(usage.subprocess, "run", side_effect=AssertionError("Gemini history must only read local files"))
        self.cli = no_cli.start()
        self.addCleanup(no_cli.stop)

    def message(self, tokens=None, **changes):
        result = {"id": "message-a", "type": "gemini", "model": "gemini-example-pro",
                  "timestamp": self.today + "T12:00:00",
                  "tokens": {"input": 100, "output": 20, "cached": 40,
                             "thoughts": 10, "tool": 5, "total": 135}}
        if tokens is not None:
            result["tokens"] = tokens
        result.update(changes)
        return result

    def write(self, messages, name="session-a.json", **changes):
        document = {"sessionId": "session-a", "projectHash": "project-a", "messages": messages}
        document.update(changes)
        path = self.chats / name
        path.write_text(json.dumps(document), encoding="utf-8")
        return path

    def read(self):
        result = usage.gemini_result(self.cfg)
        self.cli.assert_not_called()
        json.dumps(result, allow_nan=False)
        return result

    def test_local_totals_and_models_do_not_invent_quota_or_cost(self):
        self.write([self.message(), self.message({"total": 25}, id="message-b", model="gemini-example-flash")])
        self.account_file.write_text(json.dumps({"active": "gemini@example.test", "old": ["old@example.test"]}))
        result = self.read()
        self.assertTrue(result["ok"])
        self.assertEqual(result["source"], "local")
        self.assertEqual(result["account"], "gemini@example.test")
        self.assertEqual(result["plan"], "")
        self.assertFalse(result["quotaAvailable"])
        self.assertFalse(result.get("usage"))
        self.assertEqual(len(result["series"]), 30)
        self.assertEqual(len(result["heat"]), 365)
        for period in ("today", "week", "month"):
            self.assertEqual(result["stats"][period]["tokens"], 160)
            self.assertIsNone(result["stats"][period]["cost"])
        for series in ("series", "heat"):
            self.assertTrue(all(day["cost"] is None for day in result[series]))
            models = result[series][-1]["models"]
            self.assertEqual([(m["name"], m["tokens"]) for m in models],
                             [("gemini-example-pro", 135), ("gemini-example-flash", 25)])
            self.assertTrue(all(model["cost"] is None for model in models))

    def test_authoritative_total_does_not_add_cached_or_thinking_twice(self):
        self.write([self.message()])
        self.assertEqual(self.read()["stats"]["today"]["tokens"], 135)

    def test_missing_total_uses_input_output_thoughts_and_tool_but_not_cached(self):
        self.write([self.message({"input": 100, "output": 20, "cached": 40, "thoughts": 10, "tool": 5})])
        self.assertEqual(self.read()["stats"]["today"]["tokens"], 135)

    def test_disabling_cache_reads_subtracts_cached_input_once(self):
        self.cfg["count_cache_reads"] = False
        self.write([self.message()])
        result = self.read()
        self.assertEqual(result["stats"]["today"]["tokens"], 95)
        self.assertEqual(result["series"][-1]["models"][0]["tokens"], 95)

    def test_zero_total_is_a_valid_record(self):
        self.write([self.message({"total": 0})])
        result = self.read()
        self.assertTrue(result["ok"])
        self.assertEqual(result["stats"]["today"]["tokens"], 0)

    def test_missing_history_is_unavailable_without_fabricated_stats(self):
        result = self.read()
        self.assertFalse(result["ok"])
        self.assertTrue(result.get("error"))
        self.assertFalse(result.get("stats"))
        self.assertFalse(result.get("usage"))

    def test_malformed_file_does_not_hide_valid_session(self):
        (self.chats / "session-broken.json").write_text("{incomplete")
        self.write([self.message()])
        self.assertEqual(self.read()["stats"]["today"]["tokens"], 135)

    def test_non_object_sessions_and_messages_are_ignored(self):
        (self.chats / "session-array.json").write_text("[]")
        (self.chats / "session-null.json").write_text("null")
        self.write([None, [], "invalid", self.message()])
        self.assertEqual(self.read()["stats"]["today"]["tokens"], 135)

    def test_user_and_info_messages_do_not_count_as_model_usage(self):
        self.write([self.message(), self.message(id="user", type="user"),
                    self.message(id="info", type="info")])
        self.assertEqual(self.read()["stats"]["today"]["tokens"], 135)

    def test_invalid_counters_do_not_create_usage_or_nonfinite_json(self):
        for counter in (True, -1, 0.5, "invalid", [], {}, float("nan"), float("inf"), 10 ** 400):
            with self.subTest(counter=counter):
                self.write([self.message({"input": counter, "output": 0})])
                result = self.read()
                self.assertFalse(result["ok"])
                self.assertFalse(result.get("stats"))

    def test_bad_timestamp_does_not_count_and_future_days_are_excluded(self):
        self.write([self.message(), self.message(id="bad", timestamp="not-a-date"),
                    self.message(id="future", timestamp="2099-01-01T12:00:00Z")])
        self.assertEqual(self.read()["stats"]["today"]["tokens"], 135)

    def test_calendar_periods_and_model_days_use_each_message_timestamp(self):
        class Today(date):
            @classmethod
            def today(cls):
                return cls(2026, 10, 9)

        self.write([self.message({"total": tokens}, id=day, timestamp=day + "T12:00:00")
                    for day, tokens in (("2026-09-30", 100), ("2026-10-01", 20),
                                        ("2026-10-04", 30), ("2026-10-05", 40),
                                        ("2026-10-09", 50), ("2026-10-10", 999))])
        with patch.object(usage, "date", Today):
            result = self.read()
        self.assertEqual(result["stats"]["today"]["tokens"], 50)
        self.assertEqual(result["stats"]["week"]["tokens"], 90)
        self.assertEqual(result["stats"]["month"]["tokens"], 140)
        days = {day["date"]: day for day in result["series"]}
        self.assertEqual(days["2026-09-30"]["models"][0]["tokens"], 100)
        self.assertEqual(days["2026-10-09"]["models"][0]["tokens"], 50)
        self.assertEqual(days["2026-10-08"]["tokens"], 0)

    @unittest.skipUnless(hasattr(time, "tzset"), "tzset is required to isolate local-date conversion")
    def test_offset_timestamp_is_assigned_to_the_local_day(self):
        original_tz = os.environ.get("TZ")
        try:
            os.environ["TZ"] = "UTC"
            time.tzset()
            class Today(date):
                @classmethod
                def today(cls):
                    return cls(2026, 10, 9)

            self.write([self.message(timestamp="2026-10-10T00:30:00+08:00")])
            with patch.object(usage, "date", Today):
                result = self.read()
            self.assertEqual(result["stats"]["today"]["tokens"], 135)
            self.assertEqual(result["series"][-1]["date"], "2026-10-09")
        finally:
            if original_tz is None:
                os.environ.pop("TZ", None)
            else:
                os.environ["TZ"] = original_tz
            time.tzset()

    def test_copied_session_is_counted_once_and_newest_message_wins(self):
        old = self.write([self.message({"total": 100})])
        new = self.write([self.message({"total": 150})], name="session-copy.json")
        os.utime(old, (1000, 1000))
        os.utime(new, (2000, 2000))
        self.assertEqual(self.read()["stats"]["today"]["tokens"], 150)

    def test_identical_message_ids_in_distinct_projects_are_independent(self):
        self.write([self.message({"total": 100})])
        self.write([self.message({"total": 150})], name="session-other-project.json", projectHash="project-b")
        self.assertEqual(self.read()["stats"]["today"]["tokens"], 250)

    def test_refresh_rereads_the_file_even_when_mtime_does_not_change(self):
        path = self.write([self.message({"total": 100})])
        before = path.stat()
        self.assertEqual(self.read()["stats"]["today"]["tokens"], 100)
        self.write([self.message({"total": 150})])
        os.utime(path, ns=(before.st_atime_ns, before.st_mtime_ns))
        self.assertEqual(self.read()["stats"]["today"]["tokens"], 150)

    def test_jsonl_message_updates_and_legacy_checkpoints_count_each_id_once(self):
        first = self.message({"total": 100})
        second = self.message({"total": 40}, id="message-b")
        records = [
            {"sessionId": "jsonl-session", "projectHash": "project-a"},
            self.message(tokens={}, content="content before token update"),
            first,
            {"$set": {"messages": [first, second]}},
            self.message({"total": 120}),
            {"$patch": {"id": "message-a", "content": "content-only update"}},
            {"$rewindTo": "message-a"},
        ]
        path = self.chats / "session-stream.jsonl"
        path.write_text("\n".join(json.dumps(record) for record in records) + '\n{"unfinished":', encoding="utf-8")
        result = self.read()
        self.assertEqual(result["stats"]["today"]["tokens"], 160)
        self.assertEqual(result["series"][-1]["models"][0]["tokens"], 160)

    def test_json_and_jsonl_copies_do_not_duplicate_recorded_usage(self):
        old = self.write([self.message({"total": 100})])
        new = self.chats / "session-a.jsonl"
        records = [{"sessionId": "session-a", "projectHash": "project-a"},
                   self.message({"total": 150})]
        new.write_text("\n".join(json.dumps(record) for record in records), encoding="utf-8")
        os.utime(old, (1000, 1000))
        os.utime(new, (2000, 2000))
        self.assertEqual(self.read()["stats"]["today"]["tokens"], 150)

    def test_invalid_cached_counter_cannot_create_negative_or_extra_usage(self):
        self.cfg["count_cache_reads"] = False
        for cached in (True, -1, float("inf"), 136):
            with self.subTest(cached=cached):
                self.write([self.message({"total": 135, "cached": cached})])
                self.assertFalse(self.read()["ok"])

    def test_explicit_session_root_is_used_without_scanning_the_default(self):
        self.write([self.message({"total": 100})])
        separate = self.root / "separate-history"
        separate.mkdir()
        document = {"sessionId": "separate", "projectHash": "project-a",
                    "messages": [self.message({"total": 250})]}
        (separate / "session-custom.json").write_text(json.dumps(document), encoding="utf-8")
        self.cfg["session_root"] = str(separate)
        self.assertEqual(self.read()["stats"]["today"]["tokens"], 250)

    def test_invalid_account_file_does_not_hide_usage_or_expose_auth(self):
        self.account_file.write_text(json.dumps({"active": ["invalid"], "access_token": "do-not-publish"}))
        self.write([self.message()])
        result = self.read()
        self.assertTrue(result["ok"])
        self.assertEqual(result["account"], "")
        self.assertNotIn("do-not-publish", json.dumps(result))

    def test_live_subscription_quota_is_preserved_with_local_token_history(self):
        self.write([self.message()])
        quota = {"session": {"pct": 25, "resetISO": "2099-12-01T00:00:00Z", "windowHours": 5},
                 "week": None, "source": "antigravity", "scoped": [], "opus": None}
        snapshot = {"usage": quota, "account": "gemini@example.test", "plan": "Google AI Pro"}
        with patch.object(usage, "_gemini_local_snapshot", return_value=snapshot):
            result = self.read()
        self.assertTrue(result["ok"])
        self.assertTrue(result["quotaAvailable"])
        self.assertEqual(result["usage"], quota)
        self.assertEqual(result["stats"]["today"]["tokens"], 135)
        self.assertEqual(result["account"], "gemini@example.test")
        self.assertEqual(result["plan"], "Google AI Pro")

    def test_unknown_live_identity_does_not_reuse_a_different_cli_account(self):
        self.account_file.write_text(json.dumps({"active": "cli@example.test"}))
        quota = {"session": {"pct": 25, "resetISO": "2099-12-01T00:00:00Z", "windowHours": 5}}
        snapshot = {"usage": quota, "account": "", "plan": ""}
        with patch.object(usage, "_gemini_local_snapshot", return_value=snapshot):
            result = self.read()
        self.assertTrue(result["ok"])
        self.assertEqual(result["account"], "")

    def test_missing_gemini_history_does_not_prevent_codex_result(self):
        codex_cfg = usage.CONFIG["chatgpt"]
        with patch.object(usage, "CONFIG", {"gemini": self.cfg, "chatgpt": codex_cfg}), \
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
        self.assertFalse(result["gemini"]["ok"])
        self.assertTrue(result["chatgpt"]["ok"])
        self.assertEqual(result["chatgpt"]["account"], "codex@example.test")


class GeminiQuotaTests(unittest.TestCase):
    def response(self, session=0.82, week=0.86):
        return {"response": {"groups": [
            {"displayName": "Gemini Models", "buckets": [
                {"bucketId": "gemini-weekly", "window": "weekly", "remainingFraction": week,
                 "resetTime": "2099-12-01T04:56:45Z"},
                {"bucketId": "gemini-5h", "window": "5h", "remainingFraction": session,
                 "resetTime": "2099-11-25T18:25:57Z"},
            ]},
            {"displayName": "Claude and GPT models", "buckets": [
                {"bucketId": "3p-weekly", "window": "weekly", "remainingFraction": 0.01,
                 "resetTime": "2099-12-01T04:56:45Z"},
                {"bucketId": "3p-5h", "window": "5h", "remainingFraction": 0.02,
                 "resetTime": "2099-11-25T18:25:57Z"},
            ]},
        ]}}

    def test_remaining_fractions_become_used_percentages_with_recorded_resets(self):
        quota = usage._gemini_quota(self.response())
        self.assertAlmostEqual(quota["session"]["pct"], 18)
        self.assertAlmostEqual(quota["week"]["pct"], 14)
        self.assertEqual(quota["session"]["windowHours"], 5)
        self.assertEqual(quota["week"]["windowHours"], 168)
        self.assertEqual(quota["session"]["resetISO"], "2099-11-25T18:25:57Z")
        self.assertEqual(quota["week"]["resetISO"], "2099-12-01T04:56:45Z")

    def test_remaining_zero_and_one_are_valid_not_missing(self):
        quota = usage._gemini_quota(self.response(session=0, week=1))
        self.assertEqual(quota["session"]["pct"], 100)
        self.assertEqual(quota["week"]["pct"], 0)

    def test_third_party_buckets_are_not_used_for_gemini(self):
        response = self.response()
        response["response"]["groups"].pop(0)
        self.assertFalse(usage._gemini_quota(response))

    def test_disabled_window_is_unavailable_instead_of_exhausted(self):
        response = self.response(session=0)
        response["response"]["groups"][0]["buckets"][1]["disabled"] = True
        quota = usage._gemini_quota(response)
        self.assertFalse(quota.get("session"))
        self.assertAlmostEqual(quota["week"]["pct"], 14)

    def test_invalid_fraction_does_not_hide_the_other_valid_window(self):
        for fraction in (None, True, False, -0.1, 1.1, "invalid", [], {}, float("nan"), float("inf")):
            with self.subTest(fraction=fraction):
                quota = usage._gemini_quota(self.response(session=fraction))
                self.assertFalse(quota.get("session"))
                self.assertAlmostEqual(quota["week"]["pct"], 14)
                json.dumps(quota, allow_nan=False)

    def test_invalid_naive_or_expired_reset_does_not_create_a_quota(self):
        for reset in (None, True, [], {}, "invalid", "2099-12-01T04:56:45", "1999-12-01T04:56:45Z"):
            with self.subTest(reset=reset):
                response = self.response()
                for bucket in response["response"]["groups"][0]["buckets"]:
                    bucket["resetTime"] = reset
                self.assertFalse(usage._gemini_quota(response))

    def test_malformed_quota_sections_are_unavailable(self):
        for response in (None, [], {}, {"response": None}, {"response": {"groups": "invalid"}},
                         {"response": {"groups": [None, [], {"buckets": None}]}}):
            with self.subTest(response=response):
                self.assertFalse(usage._gemini_quota(response))

    def test_non_string_bucket_ids_are_ignored_without_losing_valid_quota(self):
        for bucket_id in ([], {}, None, True):
            with self.subTest(bucket_id=bucket_id):
                response = self.response()
                response["response"]["groups"][0]["buckets"][0]["bucketId"] = bucket_id
                quota = usage._gemini_quota(response)
                self.assertFalse(quota.get("week"))
                self.assertAlmostEqual(quota["session"]["pct"], 18)

    def test_no_running_local_service_does_not_issue_requests(self):
        with patch.object(usage, "_gemini_ports", return_value=[]), \
                patch.object(usage, "_gemini_rpc") as rpc:
            self.assertIsNone(usage._gemini_local_snapshot())
        rpc.assert_not_called()

    def test_local_service_failures_do_not_raise_or_invent_quota(self):
        for error in (OSError("offline"), ValueError("bad JSON")):
            with self.subTest(error=error), \
                    patch.object(usage, "_gemini_ports", return_value=[12345]), \
                    patch.object(usage, "_gemini_rpc", side_effect=error):
                self.assertIsNone(usage._gemini_local_snapshot())

    def test_live_quota_does_not_require_local_cli_history(self):
        with tempfile.TemporaryDirectory() as root:
            cfg = dict(usage.CONFIG["gemini"], data_dir=root)
            quota = usage._gemini_quota(self.response())
            snapshot = {"usage": quota, "account": "gemini@example.test", "plan": "Google AI Pro"}
            with patch.object(usage, "_gemini_local_snapshot", return_value=snapshot):
                result = usage.gemini_result(cfg)
            self.assertTrue(result["ok"])
            self.assertTrue(result["quotaAvailable"])
            self.assertEqual(result["usage"], quota)
            self.assertEqual(result["account"], "gemini@example.test")
            self.assertEqual(result["plan"], "Google AI Pro")
            self.assertFalse(result.get("stats"))

    def test_snapshot_uses_account_and_tier_from_the_same_quota_service(self):
        responses = [self.response(), {"userStatus": {
            "email": "gemini@example.test", "userTier": {"name": "Google AI Pro"},
            "planStatus": {"planInfo": {"planName": "Pro"}},
        }}]
        with patch.object(usage, "_gemini_ports", return_value=[12345]), \
                patch.object(usage, "_gemini_rpc", side_effect=responses) as rpc:
            snapshot = usage._gemini_local_snapshot()
        self.assertEqual(snapshot["account"], "gemini@example.test")
        self.assertEqual(snapshot["plan"], "Google AI Pro")
        self.assertEqual(rpc.call_args_list[0].args, (12345, "RetrieveUserQuotaSummary"))
        self.assertEqual(rpc.call_args_list[1].args, (12345, "GetUserStatus"))

    def test_optional_account_failure_keeps_valid_quota(self):
        with patch.object(usage, "_gemini_ports", return_value=[12345]), \
                patch.object(usage, "_gemini_rpc", side_effect=[self.response(), OSError("status unavailable")]):
            snapshot = usage._gemini_local_snapshot()
        self.assertAlmostEqual(snapshot["usage"]["session"]["pct"], 18)
        self.assertEqual(snapshot["account"], "")
        self.assertEqual(snapshot["plan"], "")

    def test_distinct_running_accounts_require_an_explicit_selector(self):
        responses = [self.response(), {"userStatus": {"email": "first@example.test"}},
                     self.response(), {"userStatus": {"email": "second@example.test"}}]
        with patch.object(usage, "_gemini_ports", return_value=[12345, 23456]), \
                patch.object(usage, "_gemini_rpc", side_effect=responses):
            snapshot = usage._gemini_local_snapshot()
        self.assertFalse(snapshot.get("usage"))
        self.assertIn("antigravity_account", snapshot["error"])

    def test_explicit_selector_chooses_the_matching_account_and_quota(self):
        responses = [self.response(session=0.9), {"userStatus": {"email": "first@example.test"}},
                     self.response(session=0.5), {"userStatus": {"email": "second@example.test"}}]
        with patch.object(usage, "_gemini_ports", return_value=[12345, 23456]), \
                patch.object(usage, "_gemini_rpc", side_effect=responses):
            snapshot = usage._gemini_local_snapshot("SECOND@example.test")
        self.assertEqual(snapshot["account"], "second@example.test")
        self.assertEqual(snapshot["usage"]["session"]["pct"], 50)

    def test_multiple_services_for_the_same_account_use_the_first_snapshot(self):
        responses = [self.response(session=0.9), {"userStatus": {"email": "same@example.test"}},
                     self.response(session=0.5), {"userStatus": {"email": "same@example.test"}}]
        with patch.object(usage, "_gemini_ports", return_value=[12345, 23456]), \
                patch.object(usage, "_gemini_rpc", side_effect=responses):
            snapshot = usage._gemini_local_snapshot()
        self.assertEqual(snapshot["account"], "same@example.test")
        self.assertEqual(snapshot["usage"]["session"]["pct"], 10)

    def test_unidentified_service_does_not_hide_a_verified_accounts_weekly_quota(self):
        for known_first in (True, False):
            for status in ({}, {"userStatus": {}}, OSError("status unavailable")):
                with self.subTest(known_first=known_first, status=status):
                    verified = [self.response(week=0.37),
                                {"userStatus": {"email": "same@example.test"}}]
                    unknown = [self.response(session=0.01, week=0.99), status]
                    responses = verified + unknown if known_first else unknown + verified
                    with patch.object(usage, "_gemini_ports", return_value=[12345, 23456]), \
                            patch.object(usage, "_gemini_rpc", side_effect=responses):
                        snapshot = usage._gemini_local_snapshot()
                    self.assertEqual(snapshot["account"], "same@example.test")
                    expected = usage._gemini_quota(verified[0])
                    for window in ("session", "week"):
                        self.assertEqual(snapshot["usage"][window], expected[window])

    def test_explicit_selector_does_not_fall_back_to_an_unidentified_service(self):
        responses = [self.response(), {},
                     self.response(), {"userStatus": {"email": "other@example.test"}}]
        with patch.object(usage, "_gemini_ports", return_value=[12345, 23456]), \
                patch.object(usage, "_gemini_rpc", side_effect=responses):
            self.assertIsNone(usage._gemini_local_snapshot("selected@example.test"))

    def test_incomplete_scan_does_not_assume_the_verified_account_is_unique(self):
        responses = [self.response(), {"userStatus": {"email": "same@example.test"}}]
        with patch.object(usage, "_gemini_ports", return_value=[12345, 23456]), \
                patch.object(usage, "_gemini_rpc", side_effect=responses), \
                patch.object(usage.time, "monotonic", side_effect=[0, 0, 5]):
            snapshot = usage._gemini_local_snapshot()
        self.assertFalse(snapshot.get("usage"))
        self.assertIn("超时", snapshot["error"])

    def test_unidentified_services_without_a_verified_account_remain_ambiguous(self):
        responses = [self.response(), {}, self.response(), {}]
        with patch.object(usage, "_gemini_ports", return_value=[12345, 23456]), \
                patch.object(usage, "_gemini_rpc", side_effect=responses):
            snapshot = usage._gemini_local_snapshot()
        self.assertFalse(snapshot.get("usage"))
        self.assertIn("antigravity_account", snapshot["error"])

    def test_unidentified_service_does_not_mask_two_distinct_verified_accounts(self):
        responses = [self.response(), {},
                     self.response(), {"userStatus": {"email": "first@example.test"}},
                     self.response(), {"userStatus": {"email": "second@example.test"}}]
        with patch.object(usage, "_gemini_ports", return_value=[12345, 23456, 34567]), \
                patch.object(usage, "_gemini_rpc", side_effect=responses):
            snapshot = usage._gemini_local_snapshot()
        self.assertFalse(snapshot.get("usage"))
        self.assertIn("antigravity_account", snapshot["error"])

    def test_process_discovery_only_uses_loopback_listeners(self):
        outputs = [SimpleNamespace(stdout="101 /app/agy\n102 /app/unrelated\n103 /app/agy\n"),
                   SimpleNamespace(stdout="p101\nn127.0.0.1:12345\nn*:23456\np103\nn[::1]:34567\nn192.168.1.2:45678\n")]
        with patch.object(usage.subprocess, "run", side_effect=outputs):
            self.assertEqual(usage._gemini_ports(), [34567, 12345])


class GeminiAntigravityHistoryTests(unittest.TestCase):
    """Fixtures use the installed agent's SQLite and protobuf field layout."""

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.cfg = dict(usage.CONFIG["gemini"], data_dir=str(self.root))
        self.today = date.today().isoformat()
        no_live_quota = patch.object(usage, "_gemini_local_snapshot", return_value=None)
        no_live_quota.start()
        self.addCleanup(no_live_quota.stop)

    @staticmethod
    def varint(value):
        out = bytearray()
        while value > 127:
            out.append((value & 127) | 128)
            value >>= 7
        out.append(value)
        return bytes(out)

    @classmethod
    def number(cls, field, value):
        return cls.varint(field << 3) + cls.varint(value)

    @classmethod
    def blob(cls, field, value):
        if isinstance(value, str):
            value = value.encode("utf-8")
        return cls.varint((field << 3) | 2) + cls.varint(len(value)) + value

    def step(self, idx=0, day=None, model="gemini-3.8-flash-n", display="Gemini 3.8 Flash",
             message_id="message-a", counters=None, step_type=15, source=None):
        # CortexStepMetadata.1=Timestamp; .9=ModelUsageStats. Thinking and
        # response counts are a decomposition of output, not extra tokens.
        counters = counters if counters is not None else {2: 100, 3: 20, 4: 10, 5: 40, 9: 7, 10: 13}
        # Current IDs are placeholders. Model identity comes from gen_metadata;
        # provider 24 is the installed agent's GOOGLE_GEMINI provider enum.
        fields = {1: 1318, 6: 24}
        fields.update(counters)
        count_bytes = b"".join(self.number(field, value) for field, value in fields.items())
        if message_id:
            count_bytes += self.blob(7, message_id)
        stamp = datetime.fromisoformat((day or self.today) + "T12:00:00").timestamp()
        metadata = (self.blob(1, self.number(1, int(stamp))) + self.blob(9, count_bytes)
                    + self.number(11, 1318))
        if source:
            metadata += self.blob(20, self.blob(1, source[0]) + self.number(2, source[1]))
        # SingleModelGenerationMetadata.1=ChatModelMetadata; .2=packed step
        # indices; ChatModelMetadata.19=response_model and .21=display name.
        chat_model = (self.blob(4, self.number(1, 1318))
                      + self.blob(19, model) + self.blob(21, display))
        generation = self.blob(1, chat_model) + self.blob(2, self.varint(idx))
        return idx, step_type, metadata, generation

    def database(self, rows, app="antigravity-cli", filename="conversation-a.db", trajectory="trajectory-a"):
        folder = self.root / app / "conversations"
        folder.mkdir(parents=True, exist_ok=True)
        path = folder / filename
        con = sqlite3.connect(path)
        con.execute("CREATE TABLE trajectory_meta (trajectory_id TEXT, cascade_id TEXT, trajectory_type INTEGER, source INTEGER)")
        con.execute("INSERT INTO trajectory_meta VALUES (?, ?, 0, 0)", (trajectory, "cascade-" + trajectory))
        con.execute("CREATE TABLE steps (idx INTEGER PRIMARY KEY, step_type INTEGER, metadata BLOB)")
        con.execute("CREATE TABLE gen_metadata (idx INTEGER PRIMARY KEY, data BLOB, size INTEGER)")
        for idx, step_type, metadata, generation in rows:
            con.execute("INSERT INTO steps VALUES (?, ?, ?)", (idx, step_type, metadata))
            if generation is not None:
                con.execute("INSERT INTO gen_metadata VALUES (?, ?, ?)", (idx, generation, len(generation)))
        con.commit()
        con.close()
        return path

    def read(self):
        result = usage.gemini_result(self.cfg)
        json.dumps(result, allow_nan=False)
        return result

    def test_installed_sqlite_metadata_supplies_daily_tokens_and_unknown_costs(self):
        path = self.database([self.step()])
        before = path.read_bytes()
        result = self.read()
        self.assertTrue(result["ok"])
        self.assertEqual(result["statsSource"], "antigravity")
        self.assertEqual(result["statsScope"], "device")
        self.assertTrue(result["historyNote"])
        self.assertEqual(result["stats"]["today"]["tokens"], 170)
        self.assertIsNone(result["stats"]["today"]["cost"])
        self.assertEqual(result["series"][-1]["models"][0]["tokens"], 170)
        self.assertIn("Gemini", result["series"][-1]["models"][0]["name"])
        self.assertIsNone(result["series"][-1]["models"][0]["cost"])
        self.assertEqual(path.read_bytes(), before)

    def test_cache_reads_can_be_excluded_without_adding_thoughts_twice(self):
        self.database([self.step()])
        self.cfg["count_cache_reads"] = False
        self.assertEqual(self.read()["stats"]["today"]["tokens"], 130)

    def test_cache_larger_than_input_is_separate_usage_in_antigravity(self):
        self.database([self.step(counters={2: 3595, 3: 443, 4: 0, 5: 12473, 9: 289, 10: 154})])
        self.assertEqual(self.read()["stats"]["today"]["tokens"], 16511)

    def test_known_non_google_provider_is_not_labeled_gemini(self):
        self.database([self.step(counters={2: 100, 3: 20, 6: 1})])
        self.assertFalse(self.read().get("stats"))

    def test_third_party_models_and_non_assistant_steps_are_excluded(self):
        self.database([
            self.step(),
            self.step(idx=1, message_id="claude", model="claude-sonnet-4-6", display="Claude Sonnet 4.6"),
            self.step(idx=2, message_id="user", step_type=1),
            self.step(idx=3, message_id="unknown", model="unidentified", display="Unknown Model"),
        ])
        result = self.read()
        self.assertEqual(result["stats"]["today"]["tokens"], 170)
        self.assertEqual(len(result["series"][-1]["models"]), 1)

    def test_message_dates_control_calendar_buckets_and_model_details(self):
        class Today(date):
            @classmethod
            def today(cls):
                return cls(2026, 10, 9)

        rows = [self.step(idx=idx, day=day, message_id=day, counters={2: tokens})
                for idx, (day, tokens) in enumerate((("2026-09-30", 100), ("2026-10-01", 20),
                                                    ("2026-10-04", 30), ("2026-10-05", 40),
                                                    ("2026-10-09", 50), ("2026-10-10", 999)))]
        self.database(rows)
        with patch.object(usage, "date", Today):
            result = self.read()
        self.assertEqual(result["stats"]["today"]["tokens"], 50)
        self.assertEqual(result["stats"]["week"]["tokens"], 90)
        self.assertEqual(result["stats"]["month"]["tokens"], 140)
        by_day = {day["date"]: day for day in result["series"]}
        self.assertEqual(by_day["2026-09-30"]["models"][0]["tokens"], 100)
        self.assertEqual(by_day["2026-10-08"]["models"], [])

    def test_each_days_model_breakdown_comes_from_its_generation_metadata(self):
        self.database([
            self.step(idx=0, message_id="flash", counters={2: 100}),
            self.step(idx=1, message_id="carbon", counters={2: 250},
                      model="gemini-4-carbon", display="Gemini 4 Carbon"),
        ])
        result = self.read()
        models = result["series"][-1]["models"]
        self.assertEqual(sorted(model["tokens"] for model in models), [100, 250])
        self.assertTrue(all(model["cost"] is None for model in models))
        self.assertEqual(result["stats"]["today"]["tokens"], 350)

    def test_device_history_is_labeled_separately_from_live_account_quota(self):
        self.database([self.step()])
        snapshot = {"account": "live@example.test", "plan": "Google AI Pro", "usage": {
            "session": {"pct": 25, "resetISO": "2099-12-01T00:00:00Z", "windowHours": 5},
        }}
        with patch.object(usage, "_gemini_local_snapshot", return_value=snapshot):
            result = self.read()
        self.assertEqual(result["account"], "live@example.test")
        self.assertEqual(result["statsScope"], "device")
        self.assertEqual(result["statsSource"], "antigravity")
        self.assertTrue(result["historyNote"])
        self.assertEqual(result["stats"]["today"]["tokens"], 170)
        self.assertEqual(result["usage"], snapshot["usage"])

    def test_device_history_does_not_borrow_a_legacy_cli_login_identity(self):
        self.database([self.step()])
        (self.root / "google_accounts.json").write_text(json.dumps({"active": "legacy@example.test"}))
        result = self.read()
        self.assertEqual(result["account"], "")
        self.assertEqual(result["statsScope"], "device")
        self.assertIn("Antigravity", result["note"])

    def test_ambiguous_live_accounts_keep_history_and_expose_quota_warning(self):
        self.database([self.step()])
        warning = "多个 Gemini 账户运行中，请配置 antigravity_account"
        with patch.object(usage, "_gemini_local_snapshot", return_value={"error": warning}):
            result = self.read()
        self.assertTrue(result["ok"])
        self.assertEqual(result["stats"]["today"]["tokens"], 170)
        self.assertFalse(result["quotaAvailable"])
        self.assertFalse(result.get("usage"))
        self.assertEqual(result["quotaWarning"], warning)
        self.assertIn(warning, result["note"])

    def test_migrated_message_in_two_app_directories_is_not_counted_twice(self):
        self.database([self.step()], app="antigravity")
        self.database([self.step()], app="antigravity-cli")
        self.assertEqual(self.read()["stats"]["today"]["tokens"], 170)

    def test_different_messages_in_desktop_and_cli_roots_are_combined(self):
        self.database([self.step()], app="antigravity")
        self.database([self.step(message_id="other-message")], app="antigravity-cli", trajectory="other")
        self.assertEqual(self.read()["stats"]["today"]["tokens"], 340)

    def test_source_trajectory_identity_deduplicates_copies_without_message_id(self):
        source = ("original-trajectory", 9)
        self.database([self.step(message_id="", source=source)], app="antigravity", trajectory="first")
        self.database([self.step(message_id="", source=source)], app="antigravity-cli", trajectory="second")
        self.assertEqual(self.read()["stats"]["today"]["tokens"], 170)

    def test_omitted_source_step_index_uses_protobuf_default_zero_for_dedup(self):
        idx, step_type, metadata, generation = self.step(message_id="")
        metadata += self.blob(20, self.blob(1, "original-first-step"))
        row = (idx, step_type, metadata, generation)
        self.database([row], app="antigravity", trajectory="first-copy")
        self.database([row], app="antigravity-cli", trajectory="second-copy")
        self.assertEqual(self.read()["stats"]["today"]["tokens"], 170)

    def test_corrupt_database_and_malformed_step_do_not_hide_valid_history(self):
        valid = self.step()
        self.database([valid, (1, 15, b"\x0a\xff", valid[3])])
        (self.root / "antigravity-cli" / "conversations" / "broken.db").write_bytes(b"not sqlite")
        self.assertEqual(self.read()["stats"]["today"]["tokens"], 170)

    def test_empty_and_third_party_history_do_not_invent_daily_trends(self):
        self.database([self.step(model="claude-sonnet-4-6", display="Claude Sonnet 4.6")])
        result = self.read()
        self.assertFalse(result["ok"])
        self.assertFalse(result.get("stats"))

    def test_antigravity_history_takes_precedence_over_legacy_cli_copies(self):
        self.database([self.step()])
        chats = self.root / "tmp" / "project" / "chats"
        chats.mkdir(parents=True)
        document = {"sessionId": "legacy", "projectHash": "project", "messages": [
            {"id": "legacy", "type": "gemini", "model": "gemini-example",
             "timestamp": self.today + "T12:00:00", "tokens": {"total": 999}},
        ]}
        (chats / "session-legacy.json").write_text(json.dumps(document), encoding="utf-8")
        self.assertEqual(self.read()["stats"]["today"]["tokens"], 170)

    def test_custom_history_roots_are_isolated_from_default_app_data(self):
        self.database([self.step()])
        self.database([self.step(message_id="custom", counters={2: 250})], app="custom-agent")
        self.cfg["antigravity_dirs"] = [str(self.root / "custom-agent")]
        self.assertEqual(self.read()["stats"]["today"]["tokens"], 250)


if __name__ == "__main__":
    unittest.main()
