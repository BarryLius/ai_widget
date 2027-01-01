"""Native collector checks independent of the imported suite."""
from datetime import date
import importlib.util
import json
from pathlib import Path
import tempfile
import threading
import unittest
from unittest.mock import patch


spec = importlib.util.spec_from_file_location("native_ai", Path(__file__).with_name("fetch-usage.py"))
ai = importlib.util.module_from_spec(spec)
spec.loader.exec_module(ai)


class NativeAITests(unittest.TestCase):
    def test_unavailable_price_is_unknown_but_free_usage_is_zero(self):
        for cost in (None, -1, 0, 1.25):
            expected = None if cost in (None, -1) else cost
            with self.subTest(cost=cost):
                today = date.today().isoformat()
                cfg = ai.CONFIG["chatgpt"]
                daily = {"date": today, "totalTokens": 2000, "costUSD": cost,
                         "models": {"test": {"inputTokens": 2000}}}
                result = ai.summarize_daily([daily], cfg)
                self.assertEqual(result["series"][-1]["cost"], expected)
                self.assertEqual(result["heat"][-1]["models"][0]["cost"], expected)
                self.assertEqual(result["buckets"]["month"]["cost"], expected)
                month = ai.parse_ccusage_codex_monthly({"monthly": [dict(daily, month=today[:7])]}, cfg)
                self.assertEqual(month["alt"]["used"], expected)

    def test_failed_provider_is_isolated_and_diagnostics_are_sanitized(self):
        with patch.object(ai, "CONFIG", {"claude": {}, "gemini": {}}), \
                patch.object(ai, "load_config"), patch.object(ai, "claude_result", side_effect=ValueError("secret")), \
                patch.object(ai, "gemini_result", return_value={"ok": True}), patch("builtins.print") as output:
            ai.main()
        payload = json.loads(output.call_args.args[0])
        self.assertFalse(payload["claude"]["ok"])
        self.assertTrue(payload["gemini"]["ok"])
        self.assertNotIn("secret", output.call_args.args[0])
        with patch.object(ai, "run_cmd", side_effect=RuntimeError("secret")):
            self.assertNotIn("secret", ai.provider_result(ai.CONFIG["chatgpt"])["error"])

    def test_pending_file_permission_does_not_block_other_cards(self):
        release = threading.Event()
        def await_consent(_cfg):
            release.wait(3)
            return {"ok": True}
        with patch.object(ai, "CONFIG", {"claude": {}, "gemini": {}}), \
                patch.object(ai, "load_config"), patch.object(ai, "SNAPSHOT_TIMEOUT", .025), \
                patch.object(ai, "claude_result", side_effect=await_consent), \
                patch.object(ai, "gemini_result", return_value={"ok": True}), patch("builtins.print") as output:
            try:
                ai.main()
            finally:
                release.set()
        payload = json.loads(output.call_args.args[0])
        self.assertFalse(payload["claude"]["ok"])
        self.assertIn("授权", payload["claude"]["error"])
        self.assertTrue(payload["gemini"]["ok"])

    def test_config_can_disable_gemini_but_cannot_install_a_command(self):
        with tempfile.TemporaryDirectory() as tmp, patch.object(ai, "DATA_DIR", Path(tmp)), \
                patch.dict(ai.CONFIG):
            cfg = {"gemini": {"enabled": False}, "chatgpt": {"command": ["test"]}}
            (Path(tmp) / "config.local.json").write_text(json.dumps(cfg))
            ai.load_config()
            self.assertNotIn("gemini", ai.CONFIG)
            command = ai.CONFIG["chatgpt"]["command"]
            self.assertIn("--offline", command)
            self.assertNotIn("test", command)
            self.assertNotIn("-y", command)

    def test_account_switch_during_scan_must_not_cache_other_accounts_quota(self):
        with tempfile.TemporaryDirectory() as tmp, \
                patch.object(ai, "CODEX_USAGE_CACHE", Path(tmp) / "quota.json"), \
                patch.object(ai, "_codex_cache_identity", side_effect=["a", "b"]), \
                patch.object(ai, "_codex_usage_local", return_value={"week": {"pct": 5}}):
            self.assertIsNone(ai._codex_usage_cached())
            self.assertFalse(ai.CODEX_USAGE_CACHE.exists())

    def test_logged_out_session_does_not_reuse_local_subscription(self):
        with patch.object(ai, "_codex_cache_identity", return_value=None), \
                patch.object(ai, "_codex_usage_local") as local:
            self.assertIsNone(ai._codex_usage_cached())
            local.assert_not_called()

    def test_account_switch_during_statistics_discards_mixed_result(self):
        with patch.object(ai, "_codex_cache_identity", side_effect=["a", "b"]), \
                patch.object(ai, "provider_result", return_value={"ok": True}), \
                patch.object(ai, "read_plan", return_value="Plus $20"), \
                patch.object(ai, "read_account", return_value="first@example.test"), \
                patch.object(ai, "fetch_stats", return_value=None), \
                patch.object(ai, "_codex_usage_cached", return_value={"week": {"pct": 5}}):
            result = ai.collect("chatgpt", ai.CONFIG["chatgpt"])
        self.assertFalse(result["ok"])
        self.assertNotIn("usage", result)
        self.assertNotIn("account", result)


if __name__ == "__main__":
    unittest.main()
