"""Offline checks for the Overview JSON, history and collector boundaries."""
from datetime import date, datetime
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
from urllib.error import URLError


SCRIPT = Path(__file__).with_name("fetch-usage.py")
spec = importlib.util.spec_from_file_location("traffic", SCRIPT)
traffic = importlib.util.module_from_spec(spec)
spec.loader.exec_module(traffic)
import storage


class CalendarTests(unittest.TestCase):
    def test_cycle_crosses_year_and_leap_month(self):
        self.assertEqual(traffic.cycle_window("2027-01-03T11:10:00"),
                         (date(2026, 12, 3), date(2027, 1, 2)))
        self.assertEqual(traffic.cycle_window("2028-03-31"),
                         (date(2028, 2, 29), date(2028, 3, 30)))
        self.assertEqual(traffic.cycle_window(""), (None, None))

    def test_reset_today_and_missing_day_clamp(self):
        class Today(date):
            @classmethod
            def today(cls):
                return cls(2027, 2, 28)
        with patch.object(traffic, "date", Today):
            self.assertEqual(traffic.next_reset_from_day(28), "2027-02-28")
            self.assertEqual(traffic.next_reset_from_day(31), "2027-02-28")
            self.assertEqual(traffic.next_reset_from_day(27), "2027-03-27")

    def test_reset_and_unordered_samples(self):
        rows = [{"t": datetime.fromisoformat(iso).timestamp(), "u": u} for iso, u in [
            ("2027-01-01T01:00", 8), ("2026-12-30T11:00", 100),
            ("2026-12-31T11:00", 190), ("2027-01-01T00:00", 2)]]
        series = traffic.build_series(rows, "2027-01-02", start_iso="2026-12-30")
        self.assertEqual([d["b"] for d in series], [0, 90, 8, 0])

    def test_clock_rollback_cannot_insert_old_or_duplicate_readings(self):
        hist = {}
        for t, u in [(50, 100), (60, 200), (55, 1), (60, 201)]:
            traffic.record_history(hist, "test", u, t)
        self.assertEqual(hist["test"], [{"t": 50, "u": 100}, {"t": 60, "u": 201}])

    def test_retention_and_downsampling(self):
        now = int(datetime(2027, 1, 1, 12).timestamp())
        rows = [{"t": now - d * 86400 + i, "u": i}
                for d in (367, 366, 34, 33, 1) for i in (1, 2)]
        self.assertEqual([r["u"] for r in traffic.prune_history(rows, now)], [2, 2, 1, 2, 1, 2])


class ProviderTests(unittest.TestCase):
    def test_billing_unit_and_multiplier(self):
        response = {"plan_monthly_data": 10_000_000_000, "data_counter": 600_000_000,
                    "monthly_data_multiplier": 2, "data_next_reset": 1900000000}
        with patch.object(traffic, "http_json", return_value=response):
            result = traffic.parse_bandwagonhost({"api_key": "test", "veid": "100"})
        self.assertEqual([result[k] for k in ("usedGB", "remainGB", "totalGB", "usedB", "ratio")],
                         [1.2, 8.8, 10, 1_200_000_000, 0.12])

    def test_equal_decimal_and_legacy_units(self):
        response = {"success": True, "user": {"traffic_limit": 100 * 1024**3,
                    "used_traffic": 1024**3, "purchase_time": "2026-10-15 16:35:00",
                    "expire_time": "2027-03-02 16:35:00"}}
        with patch.object(traffic, "http_json", return_value=response):
            cfg = dict(traffic.CONFIG["equaldcdn"], cookie="PHPSESSID=placeholder")
            result = traffic.parse_equaldcdn(cfg)
            self.assertEqual(result["totalGB"], 107)
            self.assertEqual(traffic.parse_equaldcdn(dict(cfg, base=1024**3))["totalGB"], 100)
            _, end = traffic.cycle_window(result["resetISO"])
            self.assertEqual(len(traffic.build_series([], end.isoformat(),
                                                      start_iso=result["cycleStartISO"])), 138)

    def test_zero_is_valid_but_missing_or_bad_fields_are_not(self):
        cfg = {"url": "https://usage.example.test"}
        for value in (None, False, "unknown", -1, "NaN", "Infinity", 0):
            with self.subTest(value=value), patch.object(traffic, "http_json", return_value={
                    "bw_counter_b": value, "monthly_bw_limit_b": 10**9}):
                result = traffic.parse_justmysocks(cfg)
                self.assertEqual(result["ok"], type(value) is int and value == 0)

    def test_failure_does_not_reveal_request_url_or_remote_message(self):
        cfg = dict(traffic.CONFIG["bandwagonhost"], api_key="test-secret", veid="2")
        for kwargs in ({"side_effect": URLError("test-secret")}, {"side_effect": ValueError("test-secret")},
                       {"return_value": {"error": 1, "message": "test-secret"}}):
            with patch.object(traffic, "http_json", **kwargs):
                result = traffic.provider_result(cfg)
                self.assertFalse(result["ok"])
                self.assertNotIn("test-secret", json.dumps(result))

    def test_does_not_send_credentials_over_plaintext(self):
        with patch.object(traffic._HTTP, "open") as send, self.assertRaises(ValueError):
            traffic.http_json("http://usage.example.test")
        send.assert_not_called()


class PersistenceTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.folder = Path(temp.name)
        self.history = self.folder / "history.json"
        for key, value in (("DATA_DIR", self.folder), ("HIST_PATH", self.history)):
            p = patch.object(traffic, key, value)
            p.start()
            self.addCleanup(p.stop)

    def test_outage_preserves_last_timestamp_and_all_other_providers(self):
        yesterday = int(datetime.now().timestamp()) - 86400
        traffic.save_history({"justmysocket": [{"t": yesterday, "u": 12}]})
        def fetch(cfg):
            if cfg["parser"] == "justmysocks":
                return traffic.err("offline")
            return traffic.ok(0, 10**9, "")
        with patch.object(traffic, "provider_result", side_effect=fetch), patch("builtins.print") as output:
            traffic.main()
        result = json.loads(output.call_args.args[0])
        self.assertEqual(result["justmysocket"]["lastSuccessTs"], yesterday)
        self.assertFalse(result["justmysocket"]["ok"])
        self.assertEqual(traffic.load_history()["justmysocket"], [{"t": yesterday, "u": 12}])
        for name in ("bandwagonhost", "equaldcdn"):
            self.assertTrue(result[name]["ok"])
            self.assertEqual(len(result[name]["recent"]), 30)
            self.assertEqual(len(result[name]["heat"]), 365)
            self.assertEqual(result[name]["ratio"], 0.0)

    def test_interrupted_write_preserves_original_and_removes_temp_file(self):
        traffic.save_history({"original": []})
        with patch.object(os, "replace", side_effect=OSError), self.assertRaises(OSError):
            traffic.save_history({"new": []})
        self.assertEqual(list(self.folder.iterdir()), [self.history])
        self.assertEqual(traffic.load_history(), {"original": []})
        self.assertEqual(self.history.stat().st_mode & 0o777, 0o600)

    def test_corrupt_json_never_overwrites_history(self):
        self.history.write_bytes(b'{"invalid"')
        with self.assertRaises(ValueError):
            traffic.main()
        self.assertEqual(self.history.read_bytes(), b'{"invalid"')

    def test_second_process_fails_before_accessing_providers(self):
        with storage.exclusive(self.folder):
            out = subprocess.check_output([sys.executable, "-B", SCRIPT],
                                          env=dict(os.environ, AIWIDGET_DATA_DIR=str(self.folder)),
                                          timeout=5)
        self.assertIn("已有采集", json.loads(out)["fatal"])
        self.assertFalse(self.history.exists())


if __name__ == "__main__":
    unittest.main()
