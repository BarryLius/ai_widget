#!/usr/bin/env python3
"""Snapshot, switch or merge back local Übersicht widget data."""
import argparse
from datetime import datetime, timezone
import hashlib
import json
import math
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Collectors"))
from storage import atomic_write, exclusive

SUPPORT = Path.home() / "Library/Application Support"
WIDGETS = SUPPORT / "Übersicht/widgets"
ROOT = SUPPORT / "AIWidget"
SOURCES = {"ai": "ai-usage.widget", "traffic": "traffic-usage.widget"}
TRANSFER = {"ai": (".usage-cache-codex.json",),
            "traffic": ("config.local.json", "history.json")}
PROVIDERS = ("justmysocket", "bandwagonhost", "equaldcdn")


def directory(path):
    if path.resolve() != ROOT.resolve() / path.relative_to(ROOT) or ROOT.is_symlink():
        raise ValueError("Refusing symlink inside the support directory")
    path.mkdir(mode=0o700, parents=True, exist_ok=True)
    path.chmod(0o700)
    return path


def write(path, content):
    """Create on the same volume and atomically replace, mode 0600."""
    directory(path.parent)
    atomic_write(path, content)


def encode(value):
    return json.dumps(value, ensure_ascii=False, indent=2, allow_nan=False).encode("utf-8") + b"\n"


def git(folder, *args):
    return subprocess.run(["git", "--no-optional-locks", "-C", folder, *args],
                          text=True, capture_output=True).stdout.strip()


def is_private(path):
    return path.name in {"config.local.json", "history.json"} or path.match(".usage-cache*.json") or ".claude" in path.parts


def snapshot():
    """Freeze the working trees, keeping credentials outside the source snapshot."""
    directory(ROOT)
    if (ROOT / "Baseline").exists() or (ROOT / "PrivateBaseline").exists():
        raise FileExistsError("Existing Baseline will not be replaced")
    with tempfile.TemporaryDirectory(dir=ROOT) as tmp:
        staged = Path(tmp)
        stage_snapshot(staged)
        for path in (staged / "PrivateBaseline").glob("*/*"):
            if path.name not in TRANSFER[path.parent.name] or not path.is_file():
                continue
            live = ROOT / "Data" / path.parent.name / path.name
            if not live.exists():
                write(live, path.read_bytes())
        for name in ("Baseline", "PrivateBaseline"):
            if (staged / name).is_dir():
                (staged / name).rename(ROOT / name)


def stage_snapshot(staged):
    base = staged / "Baseline"
    report = {"created": datetime.now(timezone.utc).isoformat(), "sources": {}}
    for key, name in SOURCES.items():
        folder = WIDGETS / name
        if not (folder / "fetch-usage.py").is_file():
            raise FileNotFoundError(folder)
        files = {}
        for path in sorted(folder.rglob("*")):
            rel = path.relative_to(folder)
            if ({".git", "__pycache__", ".DS_Store"} & set(rel.parts)
                    or path.suffix in {".pyc", ".tmp", ".swp", ".bak"}
                    or path.name.endswith("~") or path.is_symlink() or not path.is_file()):
                continue
            private = is_private(rel)
            data = path.read_bytes()
            if str(rel) in TRANSFER[key]:
                validate_import(rel.name, data)
            dest = (staged / "PrivateBaseline" / key if private else base / name) / rel
            write(dest, data)
            files[str(rel)] = {"private": private, "sha256": hashlib.sha256(data).hexdigest()}
        report["sources"][name] = {"revision": git(folder, "rev-parse", "HEAD"),
                                   "changes": git(folder, "status", "--porcelain"),
                                   "files": files}
    write(base / "inventory.json", encode(report))


def verify():
    """Check the frozen copies only. Live history is expected to change."""
    base = ROOT / "Baseline"
    inventory = base / "inventory.json"
    if inventory.stat().st_mode & 0o077:
        raise ValueError("Snapshot inventory has unsafe permissions")
    report = json.loads(inventory.read_bytes())
    for key, name in SOURCES.items():
        source = report["sources"][name]
        for rel, entry in source["files"].items():
            path = (ROOT / "PrivateBaseline" / key if entry["private"] else base / name) / rel
            if (path.is_symlink() or path.parent.stat().st_mode & 0o077 or path.stat().st_mode & 0o077
                    or hashlib.sha256(path.read_bytes()).hexdigest() != entry["sha256"]):
                raise ValueError(f"Snapshot changed: {rel}")
        print(f"{name}: {len(source['files'])} files, {source['revision']}")


def valid_reading(row):
    if not isinstance(row, dict):
        return False
    t, u = row.get("t"), row.get("u")
    return (type(t) is int and 0 < t <= int(time.time()) and type(u) in (int, float)
            and 0 <= u < 2**64 and math.isfinite(u))


def merge(old, new, since):
    """Keep all old entries. Only import valid, post-cutover, unseen readings."""
    if not isinstance(old, dict) or not isinstance(new, dict):
        raise ValueError("Invalid history")
    combined = dict(old)
    count = 0
    for key in PROVIDERS:
        prior = old.get(key, [])
        candidates = new.get(key, [])
        if (not isinstance(prior, list) or not isinstance(candidates, list)
                or not all(valid_reading(row) for row in prior)):
            raise ValueError("Invalid history")
        seen = {r["t"] for r in prior}
        rows = list(prior)
        for row in candidates:
            if valid_reading(row) and row["t"] >= since and row["t"] not in seen:
                rows.append({"t": row["t"], "u": row["u"]})
                count += 1
                seen.add(row["t"])
        if len(rows) != len(prior):
            combined[key] = sorted(rows, key=lambda x: x["t"])
    return combined, count


def backup_folder():
    return directory(ROOT / "Backups" / str(time.time_ns()))


def validate_import(filename, content):
    parsed = json.loads(content)
    if not isinstance(parsed, dict):
        raise ValueError(f"Invalid {filename}")
    if filename == "history.json":
        merge(parsed, {}, 0)


def sync(apply):
    """After pausing both apps, import the final legacy files into Data."""
    marker = ROOT / "Cutover.json"
    if marker.exists():
        raise ValueError("Already switched. Sync would overwrite new readings.")
    planned = {}
    for key, filenames in TRANSFER.items():
        for filename in filenames:
            source = WIDGETS / SOURCES[key] / filename
            if source.is_symlink() or source.parent.is_symlink():
                raise ValueError("Refusing to import symlink")
            if not source.exists() and key == "ai":
                continue
            content = source.read_bytes()
            validate_import(filename, content)
            planned[Path(key) / filename] = content
    print("Legacy → native:", ", ".join(str(name) for name in planned))
    if not apply:
        return
    backup = backup_folder()
    for rel in planned:
        target = ROOT / "Data" / rel
        if target.is_symlink():
            raise ValueError("Refusing to replace symlink")
        if target.exists():
            write(backup / rel, target.read_bytes())
    for rel, original in planned.items():
        source = WIDGETS / SOURCES[rel.parent.name] / rel.name
        if source.read_bytes() != original:
            raise RuntimeError("Legacy files changed. Stop Übersicht and try again.")
    display = ROOT / "Data/traffic/last-display.json"
    if display.is_file():
        display.replace(directory(backup / "traffic") / display.name)
    for rel, contents in planned.items():
        write(ROOT / "Data" / rel, contents)
    write(marker, encode({"since": int(time.time()), "backup": backup.name}))


def rollback(apply):
    marker = ROOT / "Cutover.json"
    since = json.loads(marker.read_bytes())["since"]
    target = WIDGETS / SOURCES["traffic"] / "history.json"
    if target.is_symlink() or target.parent.is_symlink():
        raise ValueError("Refusing to update symlink")
    original = target.read_bytes()
    native = ROOT / "Data/traffic/history.json"
    merged, count = merge(json.loads(original), json.loads(native.read_bytes()), since)
    print(f"Native → legacy: {count} new readings")
    if not apply:
        return
    backup = backup_folder()
    write(backup / "traffic/history.json", original)
    if target.read_bytes() != original:
        raise RuntimeError("Legacy history changed. Stop Übersicht and try again.")
    if count:
        atomic_write(target, encode(merged))
    marker.replace(backup / marker.name)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=["snapshot", "verify", "sync", "rollback"])
    parser.add_argument("--apply", action="store_true",
                        help="Commit sync/rollback. Stop both apps first.")
    args = parser.parse_args()
    os.umask(0o077)
    if args.action == "verify":
        verify()
        return
    directory(ROOT)
    with exclusive(ROOT / "Data/ai"), exclusive(ROOT / "Data/traffic"):
        if args.action == "snapshot":
            snapshot()
            verify()
        else:
            if not args.apply:
                print("Preview only. No readings or credentials will be changed.")
            (sync if args.action == "sync" else rollback)(args.apply)


if __name__ == "__main__":
    try:
        main()
    except BlockingIOError:
        raise SystemExit("Collector busy. Stop AIWidget and retry.")
    except (OSError, ValueError, TypeError, KeyError, RuntimeError) as error:
        raise SystemExit(f"Migration failed: {error}")
