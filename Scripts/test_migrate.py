"""Run the entire handover in synthetic directories. No user files or network."""
import json
from pathlib import Path
import tempfile
import time
import unittest
from unittest.mock import patch

import migrate


class HandoverTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name) / "native"
        self.widgets = Path(temp.name) / "legacy"
        for p in (patch.object(migrate, "ROOT", self.root), patch.object(migrate, "WIDGETS", self.widgets),
                  patch.object(migrate, "git", return_value="sha"), patch("builtins.print")):
            p.start()
            self.addCleanup(p.stop)
        for name in migrate.SOURCES.values():
            folder = self.widgets / name
            folder.mkdir(parents=True)
            for f in ["fetch-usage.py", ".git/HEAD", "__pycache__/temp.pyc", ".DS_Store", "extra.svg"]:
                (folder / f).parent.mkdir(parents=True, exist_ok=True)
                (folder / f).write_bytes(b"demo")
        flow = self.widgets / "traffic-usage.widget"
        self.config = flow / "config.local.json"
        self.config.write_text('{"justmysocket":{"url":"mock"}}')
        self.history = flow / "history.json"
        self.history.write_text('{"justmysocket":[{"t":101,"u":100.0}]}')
        self.cache = self.widgets / "ai-usage.widget/.usage-cache-codex.json"
        self.cache.write_text('{"account":"mock"}')
        self.copy = self.root / "Data/traffic/history.json"
        migrate.snapshot()

    def test_immutable_and_private_snapshot(self):
        migrate.verify()
        paths = [p.name for p in (self.root / "Baseline").rglob("*") if p.is_file()]
        self.assertEqual(sorted(paths), sorted(["fetch-usage.py", "extra.svg"] * 2 + ["inventory.json"]))
        for f in self.root.rglob("*"):
            if f.is_file():
                self.assertEqual(f.stat().st_mode & 0o777, 0o600)
        self.assertEqual(self.copy.read_bytes(), self.history.read_bytes())
        with self.assertRaises(FileExistsError):
            migrate.snapshot()

    def test_sync_and_rollback_dry_runs_then_commit(self):
        original = self.copy.read_bytes()
        self.config.write_text('{"updated":true}')
        self.cache.write_text('{"account":"other"}')
        self.history.write_text('{"justmysocket":[{"t":201,"u":5.0}]}')
        before = self.history.read_bytes()
        display = self.copy.parent / "last-display.json"
        display.write_bytes(b"{}")
        migrate.sync(False)
        self.assertTrue(display.exists())
        self.assertEqual(self.copy.read_bytes(), original)
        migrate.sync(True)
        self.assertFalse(display.exists())
        self.assertEqual(len(list((self.root / "Backups").rglob(display.name))), 1)
        self.assertEqual(self.copy.read_bytes(), before)
        self.assertEqual((self.copy.parent / self.config.name).read_bytes(), self.config.read_bytes())
        self.assertEqual((self.root / "Data/ai" / self.cache.name).read_bytes(), self.cache.read_bytes())
        with self.assertRaises(ValueError):
            migrate.sync(True)
        marker = self.root / "Cutover.json"
        since = json.loads(marker.read_bytes())["since"]
        self.copy.write_bytes(migrate.encode({"justmysocket": [
            {"t": 100, "u": 98}, {"t": since, "u": 10}, {"t": since, "u": 13}],
            "equaldcdn": [{"t": since, "u": 0}]}))
        migrate.rollback(False)
        self.assertEqual(self.history.read_bytes(), before)
        migrate.rollback(True)
        self.assertFalse(marker.exists())
        self.assertEqual(json.loads(self.history.read_bytes()), {
            "justmysocket": [{"t": 201, "u": 5}, {"t": since, "u": 10}],
            "equaldcdn": [{"t": since, "u": 0}]})
        backups = [p.read_bytes() for p in (self.root / "Backups").rglob("history.json")]
        self.assertCountEqual(backups, [original, before])
        migrate.verify()

    def test_merge_preserves_existing_values_and_rejects_invalid_or_future_rows(self):
        old = {"justmysocket": [{"t": 3, "u": 9}], "other": {"v": 1}}
        new = {"justmysocket": [{"t": 3, "u": 10}, {"t": 4, "u": 20}, {"t": 5, "u": -1},
                                {"t": 6, "u": float("inf")}, {"t": 7, "u": False}, None,
                                {"t": int(time.time()) + 3600, "u": 3}]}
        merged, count = migrate.merge(old, new, 2)
        self.assertEqual(count, 1)
        self.assertEqual(merged, {"justmysocket": [{"t": 3, "u": 9}, {"t": 4, "u": 20}],
                                  "other": {"v": 1}})
        self.assertEqual(migrate.merge(merged, new, 2), (merged, 0))

    def test_invalid_legacy_history_cannot_overwrite_valid_copy(self):
        before = self.copy.read_bytes()
        self.history.write_bytes(b"{bad")
        with self.assertRaises(ValueError):
            migrate.sync(True)
        self.assertEqual(self.copy.read_bytes(), before)
        self.assertFalse((self.root / "Cutover.json").exists())

    def test_invalid_rows_refuse_switch_and_leave_no_partial_snapshot(self):
        self.history.write_text('{"justmysocket":[{"t":100,"u":-8}]}')
        with self.assertRaises(ValueError):
            migrate.sync(True)
        with patch.object(migrate, "ROOT", self.root / "second"):
            with self.assertRaises(ValueError):
                migrate.snapshot()
            self.assertFalse((migrate.ROOT / "Baseline").exists())
            self.assertFalse((migrate.ROOT / "Data").exists())

    def test_symlink_must_not_redirect_migration_writes(self):
        elsewhere = self.widgets / "unrelated"
        elsewhere.mkdir()
        (self.root / "Backups").symlink_to(elsewhere, target_is_directory=True)
        with self.assertRaises(ValueError):
            migrate.sync(True)
        self.assertFalse(list(elsewhere.iterdir()))


if __name__ == "__main__":
    unittest.main()
