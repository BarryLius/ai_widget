#!/usr/bin/env python3
"""Read only the two widgets' public layout keys from Übersicht's WebKit storage."""
from pathlib import Path
import json
import math
import sqlite3

from migrate import ROOT, write, encode


def extract(connection):
    layouts = {}
    for name, providers in {"ai": ["claude", "chatgpt", "gemini"],
                            "traffic": ["justmysocket", "bandwagonhost", "equaldcdn"]}.items():
        def read(key):
            result = connection.execute("SELECT value FROM ItemTable WHERE key=?",
                                        (name + "-usage-" + key,)).fetchone()
            if result:
                raw = result[0]
                return raw.decode("utf-16-le") if isinstance(raw, bytes) else raw
        pos = json.loads(read("widget-pos") or "{}")
        cards = {}
        for provider in providers:
            expanded = read("chart-" + provider)
            mode = read("chartmode-" + provider)
            if expanded is not None or mode is not None:
                cards[provider] = {"open": expanded == "1", "mode": "heat" if mode == "heat" else "bar"}
        layout = {"state": {"cards": cards}}
        if isinstance(pos, dict) and all(isinstance(pos.get(k), (float, int)) and math.isfinite(pos[k])
                                         for k in ("left", "top")):
            layout.update(left=pos["left"], top=pos["top"])
        if cards or "left" in layout:
            layouts[name] = layout
    return layouts


if __name__ == "__main__":
    webkit = Path.home() / "Library/WebKit/tracesOf.Uebersicht/WebsiteData"
    for path in sorted(webkit.rglob("localstorage.sqlite3"), key=lambda f: -f.stat().st_mtime):
        try:
            with sqlite3.connect(path.as_uri() + "?mode=ro", uri=True) as database:
                state = extract(database)
        except (sqlite3.Error, ValueError, UnicodeError):
            continue
        if state:
            write(ROOT / "LegacyLayout.json", encode(state))
            print("Layout imported:", ", ".join(sorted(state)))
            break
    else:
        raise SystemExit("No readable Übersicht layout found. Native defaults will be used.")
