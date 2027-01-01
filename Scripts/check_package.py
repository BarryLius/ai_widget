#!/usr/bin/env python3
"""Smoke-test the signed app's disposable workers against its packaged fixtures."""
from concurrent.futures import ThreadPoolExecutor
import json
from pathlib import Path
import subprocess
import sys


def load(path):
    return json.loads(path.read_bytes())


def check_widget(app, widget):
    root = app / "Contents/Resources/Widgets"
    folder = root / widget
    manifest = load(folder / "manifest.json")
    files = [{"name": f.name, "code": f.read_text()} for f in (root / "common.js", folder / manifest["entry"])]
    sample = load(folder / "sample.json")
    cards = [key for key, card in sample.items() if isinstance(card, dict) and "ok" in card]
    assert len(cards) == 3
    state = {"cards": {card: {"open": True, "mode": "bar"} for card in cards}}
    largest = 0
    # Exercise all 96 scheduled timestamps of one day without network or clock changes.
    for step in range(96):
        mode = "heat" if step % 2 else "bar"
        for chosen in state["cards"].values():
            chosen["mode"] = mode
        now = sample["ts"] * 1000 + step * manifest["refreshSeconds"] * 1000
        context = dict(now=now, theme="dark" if step % 4 < 2 else "light", sample=False,
                       loading=False, width=manifest["width"], error="")
        request = dict(files=files, payload=dict(state=state, data=sample, context=context))
        raw = subprocess.check_output([app / "Contents/MacOS/AIWidget", "--js-worker"],
                                      input=json.dumps(request).encode(), timeout=3)
        largest = max(largest, len(raw))
        response = json.loads(raw)
        assert response.get("state") == state and not response.get("action"), (widget, step)
        stack = [response["tree"]]
        charts = []
        while stack:
            node = stack.pop()
            stack.extend(node.get("children", []))
            if node["type"] in ("barChart", "heatmap"):
                charts.append(len(node["points"]))
        assert charts == [365 if mode == "heat" else 30] * 3, charts
    print(widget, "96 simulated intervals, max JSON bytes", largest)


def main(app):
    subprocess.run(["codesign", "--verify", "--strict", app], check=True)
    with ThreadPoolExecutor(max_workers=2) as pool:
        tasks = [pool.submit(check_widget, app, name) for name in ("ai", "traffic")]
        for task in tasks:
            task.result()


if __name__ == "__main__":
    main(Path(sys.argv[1] if len(sys.argv) > 1 else ".build/AIWidget.app").resolve())
