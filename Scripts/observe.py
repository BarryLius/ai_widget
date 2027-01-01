#!/usr/bin/env python3
"""Passively observe a running app. Never launch or restart any widget or collector."""
import argparse
from datetime import datetime
import json
import os
from pathlib import Path
import statistics
import time

from measure import descendants, usage


def records(path):
    if not path or not path.is_file():
        return []
    samples = []
    for line in path.read_text().splitlines():
        try:
            samples.append(json.loads(line))
        except ValueError:
            # The live sampler can be midway through the last record.
            continue
    return samples


def heading(label, samples):
    if not samples:
        return f"| {label} | 等待 | — | — | — | — |"
    end = samples[-1]
    idle = [row["footprintMiB"] for row in samples if not row["children"] and row["seconds"] >= 300]
    typical = f"{statistics.median(idle):.1f}" if idle else "等待 5 分钟"
    return (f"| {label} | {end['seconds'] / 60:.2f} | {typical} | {end['peakMiB']:.1f} | "
            f"{end['cpuPercent']:.2f}% | {end['interruptWakeups']} |")


def report(folder, legacy, status, trend):
    native = records(folder / "native.jsonl")
    old = records(legacy)
    lines = [
        "# AIWidget 本机观察", "",
        f"{status}。更新时间为 {datetime.now().isoformat(timespec='seconds')}。", "",
        "## 35 分钟对照", "",
        "| 进程组 | 已采样分钟 | 常驻中位 MiB | 采样峰值 MiB | 全程平均 CPU | 中断唤醒 |",
        "| --- | ---: | ---: | ---: | ---: | ---: |",
        heading("Übersicht", old), heading("AIWidget", native), "",
        "按 PID 读取物理内存。常驻中位数仅统计运行五分钟以后且无活动子进程的记录。"
        "峰值包含采样时正在运行的子进程，短峰可能未捕获。CPU 以单核 100% 计，包含已退出且被回收的子进程。"
        "全程平均包括数据采集和交互，不能直接与空闲目标比较。原生应用首次启动还可能等待文件访问授权。", "",
        "## 24 小时进程观察", "",
        "每 30 秒读取一次进程计数和主进程 Footprint。退出或切换进程后停止，不会自动重启。"
        "抽样无法证明从未出现瞬时重复任务，需结合并发回归测试和更高频的采样。", ""
    ]
    if trend:
        lines.extend([f"已观察 {trend[-1]['seconds'] / 3600:.2f} 小时。"
                      f"最多同时观察到 {max(row['children'] for row in trend)} 个子进程。", "",
                      "| 小时段 | 采样数 | 无子进程时主进程中位 MiB | 主进程最大 MiB |",
                      "| --- | ---: | ---: | ---: |"])
        for hour in range(int(trend[-1]["seconds"] // 3600) + 1):
            rows = [row for row in trend if int(row["seconds"] // 3600) == hour]
            if not rows:
                continue
            idle = [r["appMiB"] for r in rows if not r["children"]]
            mid = f"{statistics.median(idle):.1f}" if idle else "—"
            lines.append(f"| {hour}–{hour + 1} | {len(rows)} | {mid} | {max(r['appMiB'] for r in rows):.1f} |")
    tmp = folder / "observation.md.tmp"
    tmp.write_text("\n".join(lines) + "\n")
    tmp.replace(folder / "observation.md")


def observe(pid, folder, legacy, duration):
    os.umask(0o077)
    folder.mkdir(exist_ok=True, parents=True)
    first = usage(pid)
    if not first:
        raise SystemExit("Process not running")
    start = time.monotonic()
    trend = []
    with (folder / "trend.jsonl").open("x") as out:
        while True:
            current = usage(pid)
            if not current or current[3] != first[3]:
                report(folder, legacy, "进程已退出，观察提前结束", trend)
                return
            elapsed = time.monotonic() - start
            row = dict(seconds=round(elapsed, 2), children=len(descendants([pid])),
                       appMiB=round(current[2] / 1048576, 2))
            trend.append(row)
            print(json.dumps(row), file=out, flush=True)
            done = elapsed >= duration
            report(folder, legacy, "本次观察结束" if done else "正在采样", trend)
            if done:
                break
            time.sleep(min(30, duration - elapsed))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("pid", type=int)
    parser.add_argument("folder", type=Path)
    parser.add_argument("--legacy", type=Path)
    parser.add_argument("--seconds", type=int, default=86400)
    args = parser.parse_args()
    observe(args.pid, args.folder, args.legacy, args.seconds)
