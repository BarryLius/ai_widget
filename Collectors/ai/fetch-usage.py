#!/usr/bin/env python3
# -*- coding: utf-8 -*-
# ============================================================
#  ai-usage.widget / fetch-usage.py
#  Claude Code: 本地账户 JSON 快照(额度、账户、套餐、每日 token)。
#  Codex: ccusage 本地日志统计 + 本地订阅额度快照。
#  Gemini CLI: 本地会话 JSON / JSONL 的 token 统计。
# ============================================================

import base64
import glob
import hashlib
import http.client
import json
import math
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import threading
from queue import Queue, Empty
import time
from datetime import date, datetime, timedelta, timezone
from urllib.parse import quote

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from storage import data_directory, run_collector, save_json

DATA_DIR = data_directory("ai")
TIMEOUT = 120
SNAPSHOT_TIMEOUT = 15
CCUSAGE_VERSION = "20.1.8"
SUBPROC_ENV = {k: os.environ[k] for k in ("HOME", "CODEX_HOME", "LANG", "TZ", "TMPDIR")
               if k in os.environ}
SUBPROC_ENV["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"


def ccusage_command():
    """Run the installed CLI without an npm update or a pricing download."""
    package_dirs = [Path("/opt/homebrew/lib/node_modules/ccusage")]
    package_dirs.extend(sorted((Path.home() / ".npm/_npx").glob("*/node_modules/ccusage")))
    for root in package_dirs:
        try:
            meta = json.loads((root / "package.json").read_bytes())
            entry = root / "src/cli.js"
            if (meta.get("name") == "ccusage" and meta.get("version") == CCUSAGE_VERSION
                    and entry.is_file()):
                return ["/opt/homebrew/bin/node", str(entry)]
        except (OSError, ValueError, AttributeError):
            pass
    # Permit an existing pinned npx installation only. Never fetch @latest.
    return ["/opt/homebrew/bin/npx", "--offline", "--yes=false", "ccusage@" + CCUSAGE_VERSION]


CCUSAGE = ccusage_command()

CONFIG = {
    "claude": {
        "label": "Claude Code",
        "account_url": "https://claude.ai/settings/profile",
        "account_file": "~/Downloads/claude_useage/claude_code_account.json",
        "metric": "tokens",
        "count_cache_reads": True,
        # 多粒度"参考额度"(非官方,用于算剩余/百分比)。
        "stats_limits": {
            "today": {"tokens": 600_000_000, "cost": 30},
            "week":  {"tokens": 3_000_000_000, "cost": 200},
            "month": {"tokens": 12_000_000_000, "cost": 800},
        },
    },
    "chatgpt": {
        "label": "Codex",
        "plan": "Plus $20",        # 回退值:动态识别失败时用(见 read_plan)
        "account_url": "https://chatgpt.com/#settings/Account",  # 点账户名跳转
        # monthly 仅提供本月本地 token 账;订阅窗口额度另外读 rate_limits。
        "command": CCUSAGE + ["codex", "monthly", "--json", "--offline"],
        "parser": "ccusage_codex_monthly",
        "metric": "tokens",
        "cost_limit": 20.0,
        "token_limit": 1_000_000_000,
        "count_cache_reads": True,
        "stats": {
            "command": CCUSAGE + ["codex", "daily", "--json", "--offline"],
            "date_field": "date",
            "tokens_field": "totalTokens",
            "cost_field": "costUSD",   # codex 用 costUSD,不是 totalCost
        },
        "stats_limits": {
            "today": {"tokens": 60_000_000, "cost": 1},
            "week":  {"tokens": 300_000_000, "cost": 5},
            "month": {"tokens": 1_000_000_000, "cost": 20},
        },
    },
    "gemini": {
        "label": "Gemini",
        "account_url": "https://myaccount.google.com/",
        "data_dir": "~/.gemini",
        "metric": "tokens",
        "count_cache_reads": True,
        # 本地 token 总量不是官方请求额度;不设置虚构的百分比或费用。
        # 多个 agy 账户同时运行时可用 antigravity_account 指定邮箱。
    },
}


def load_config():
    path = DATA_DIR / "config.local.json"
    if not path.is_file():
        return
    config = json.loads(path.read_bytes())
    for name, fields in {"claude": ("account_file",),
                         "gemini": ("data_dir", "antigravity_account")}.items():
        override = config.get(name)
        if isinstance(override, dict):
            CONFIG[name].update({k: override[k] for k in fields if isinstance(override.get(k), str)})
    if _object(config.get("gemini")).get("enabled") is False:
        CONFIG.pop("gemini", None)


# ---------- 运行命令 ----------
def run_cmd(argv):
    res = subprocess.run(argv, capture_output=True, text=True,
                         timeout=TIMEOUT, env=SUBPROC_ENV)
    out = (res.stdout or "").strip()
    if not out or getattr(res, "returncode", 0) != 0:
        raise RuntimeError("ccusage unavailable")
    i = out.find("{")            # 容错:跳过可能的前导噪声
    if i > 0:
        out = out[i:]
    return json.loads(out)


# ---------- Claude: 每次刷新读取同一份账户快照,不启动 CLI 或复用旧缓存 ----------
def _object(value):
    return value if isinstance(value, dict) else {}


def _claude_windows(snapshot):
    result = {"session": None, "week": None, "opus": None, "scoped": [],
              "source": "file", "updatedAt": snapshot.get("generated_at")}
    windows = _object(snapshot.get("plan_limits")).get("windows")
    for item in windows if isinstance(windows, list) else []:
        if not isinstance(item, dict):
            continue
        label = item.get("label")
        pct = to_num(item.get("percentUsed"))
        reset = item.get("resetsAt")
        if (not isinstance(label, str) or pct is None or not 0 <= pct <= 100
                or not math.isfinite(pct) or not isinstance(reset, str)):
            continue
        try:
            if datetime.fromisoformat(reset.replace("Z", "+00:00")).tzinfo is None:
                continue
        except ValueError:
            continue
        label = label.strip()
        normalized = label.casefold()
        window = {"pct": pct, "resetISO": reset, "windowHours": 168}
        if normalized == "5-hour limit":
            window["windowHours"] = 5
            result["session"] = window
        elif normalized == "weekly · all models":
            result["week"] = window
        elif normalized.startswith("weekly · "):
            model = label.split("·", 1)[1].strip()
            if model:
                result["scoped"].append(dict(window, name=model))
    result["opus"] = result["scoped"][0] if result["scoped"] else None
    return result


def cost_value(value):
    value = to_num(value)
    try:
        return value if value is not None and value >= 0 and math.isfinite(value) else None
    except OverflowError:
        return None


def money(value):
    return round(value, 2) if value is not None else None


def _claude_stats(snapshot, cfg):
    by_day = _object(snapshot.get("local_usage")).get("by_day")
    if not isinstance(by_day, dict):
        return None
    keys = ["input_tokens", "output_tokens", "cache_creation_input_tokens"]
    if cfg.get("count_cache_reads", True):
        keys.append("cache_read_input_tokens")

    def token_count(counters):
        if not isinstance(counters, dict):
            return None
        counts = [to_num(counters.get(key, 0)) for key in keys]
        try:
            if any(n is None or not math.isfinite(n) or n < 0 or n != int(n) for n in counts):
                return None
            total = sum(counts)
            return int(total) if math.isfinite(total) else None
        except OverflowError:
            return None

    estimated = _object(snapshot.get("estimated_cost"))
    day_costs = _object(estimated.get("by_day"))
    model_costs = _object(estimated.get("by_day_by_model"))
    has_costs = isinstance(estimated.get("by_day"), dict)
    daily = []
    models_by_day = {}
    model_days = _object(_object(snapshot.get("local_usage")).get("by_day_by_model"))
    for day, counters in by_day.items():
        total = token_count(counters)
        if total is None:
            continue
        daily.append({"date": day, "totalTokens": total})
        models = []
        for name, model_counters in _object(model_days.get(day)).items():
            tokens = token_count(model_counters)
            if tokens is not None:
                cost = cost_value(_object(model_costs.get(day)).get(name))
                models.append({"name": name, "tokens": tokens, "cost": cost})
        models_by_day[day] = sorted(models, key=lambda model: model["tokens"], reverse=True)
    stats = summarize_daily(daily, {})
    # 使用文件已有的每日/API 等价估算费用,不拿全量价格分摊或替代订阅账单。
    for record in stats["series"] + stats["heat"]:
        day = record["date"]
        record["cost"] = (cost_value(day_costs.get(day)) if day in models_by_day
                          else 0.0 if has_costs else None)
        record["models"] = models_by_day.get(day, [])
    today = date.today()
    starts = {"today": today, "week": today - timedelta(days=today.weekday()),
              "month": today.replace(day=1)}
    for key, start in starts.items():
        costs = [record["cost"] for record in stats["heat"]
                 if start.isoformat() <= record["date"] <= today.isoformat()]
        try:
            total = math.fsum(costs) if all(cost is not None for cost in costs) else None
            stats["buckets"][key]["cost"] = total
        except OverflowError:
            stats["buckets"][key]["cost"] = None
    return stats


def claude_result(cfg):
    result = err("文件中暂无有效额度", "Mtok")
    result.update(label=cfg.get("label", "Claude Code"), plan="", account="",
                  accountUrl=cfg.get("account_url", ""), source="file",
                  ts=int(datetime.now().timestamp()))
    try:
        with open(os.path.expanduser(cfg["account_file"]), encoding="utf-8") as f:
            snapshot = json.load(f)
    except PermissionError:
        result["error"] = "无权读取 Claude 快照，请检查文件访问权限"
        return result
    except FileNotFoundError:
        result["error"] = "找不到 Claude 账户文件"
        return result
    except (ValueError, UnicodeError):
        result["error"] = "Claude 账户文件不是有效 JSON"
        return result
    except (OSError, KeyError, TypeError):
        result["error"] = "无法读取 Claude 账户文件"
        return result
    if not isinstance(snapshot, dict):
        result["error"] = "Claude 账户文件格式错误"
        return result
    account = _object(snapshot.get("account")).get("emailAddress")
    plan = _object(snapshot.get("subscription")).get("plan")
    result["account"] = account if isinstance(account, str) else ""
    result["plan"] = plan if isinstance(plan, str) else ""
    if isinstance(snapshot.get("estimated_cost"), dict):
        result["costEstimated"] = True
        note = snapshot["estimated_cost"].get("note")
        result["costNote"] = note if isinstance(note, str) else "API-equivalent estimated cost"
        unpriced = snapshot["estimated_cost"].get("unpriced_models")
        if isinstance(unpriced, list) and unpriced:
            names = ", ".join(name for name in unpriced if isinstance(name, str))
            result["costNote"] += " Partial estimate; unpriced models: " + names
    result["usage"] = _claude_windows(snapshot)
    if any(result["usage"][key] for key in ("session", "week", "scoped")):
        result["ok"] = True
        result.pop("error", None)
    stats = _claude_stats(snapshot, cfg)
    if stats is not None:
        attach_stats(result, stats, cfg)
    return result


# ---------- Gemini CLI: 只读本地会话,不启动 CLI 或读取 OAuth 凭据 ----------
def _gemini_tokens(tokens, cfg):
    if not isinstance(tokens, dict):
        return None

    def counter(value):
        value = to_num(value)
        try:
            return (int(value) if value is not None and math.isfinite(value)
                    and value >= 0 and value == int(value) else None)
        except (OverflowError, ValueError):
            return None

    total = counter(tokens.get("total"))
    if total is None:
        keys = ("input", "output", "thoughts", "tool")
        if not any(key in tokens for key in keys):
            return None
        parts = [counter(tokens.get(key, 0)) for key in keys]
        if any(part is None for part in parts):
            return None
        total = sum(parts)
        if counter(total) is None:
            return None
    # cached 是 input 的子集,不能再次加到 total 上。
    if not cfg.get("count_cache_reads", True):
        cached = counter(tokens.get("cached", 0))
        if cached is None or cached > total:
            return None
        total -= cached
    return total


def _gemini_session(path):
    """Read token-bearing records, including repeated JSONL message updates.

    Rewinding a chat does not refund its already consumed tokens. Content-only
    patches and rewinds therefore do not remove usage from the local tally.
    """
    with open(path, encoding="utf-8") as f:
        if path.endswith(".json"):
            snapshot = json.load(f)
            if not isinstance(snapshot, dict):
                return {}, []
            messages = snapshot.get("messages")
            return snapshot, messages if isinstance(messages, list) else []
        metadata, messages = {}, []
        for line in f:
            try:
                record = json.loads(line)
            except ValueError:
                continue  # The CLI may still be appending the last line.
            if not isinstance(record, dict):
                continue
            if "sessionId" in record:
                metadata.update(record)
            update = record.get("$set")
            if isinstance(update, dict):
                metadata.update({k: v for k, v in update.items() if k != "messages"})
                if isinstance(update.get("messages"), list):
                    messages.extend(update["messages"])
            if record.get("type") == "gemini":
                messages.append(record)
        return metadata, messages


def _gemini_quota(response):
    """Map only Gemini's official subscription buckets, excluding other models."""
    groups = _object(_object(response).get("response")).get("groups")
    result = {"session": None, "week": None, "opus": None, "scoped": [],
              "source": "antigravity", "updatedAt": datetime.now(timezone.utc).isoformat()}
    for group in groups if isinstance(groups, list) else []:
        buckets = _object(group).get("buckets")
        for bucket in buckets if isinstance(buckets, list) else []:
            bucket = _object(bucket)
            if bucket.get("disabled") is True:
                continue
            bucket_id = bucket.get("bucketId")
            if not isinstance(bucket_id, str):
                continue
            key = {"gemini-5h": "session", "gemini-weekly": "week"}.get(bucket_id)
            fraction = to_num(bucket.get("remainingFraction"))
            reset = bucket.get("resetTime")
            try:
                if (key is None or fraction is None or not math.isfinite(fraction)
                        or not 0 <= fraction <= 1 or not isinstance(reset, str)):
                    continue
                dt = datetime.fromisoformat(reset.replace("Z", "+00:00"))
                if dt.tzinfo is None or dt <= datetime.now(timezone.utc):
                    continue
            except (ValueError, TypeError, OverflowError):
                continue
            result[key] = {"pct": round((1 - fraction) * 100, 4), "resetISO": reset,
                           "windowHours": 5 if key == "session" else 168}
    return result if result["session"] or result["week"] else None


def _gemini_ports():
    """Discover the installed Google agent's HTTP RPC ports without reading args."""
    try:
        processes = subprocess.run(["/bin/ps", "-axo", "pid=,comm="],
                                   capture_output=True, text=True, errors="replace", timeout=2, env=SUBPROC_ENV)
        pids = []
        for line in processes.stdout.splitlines():
            parts = line.strip().split(None, 1)
            if (len(parts) == 2 and parts[0].isdigit()
                    and os.path.basename(parts[1]) in ("agy", "language_server_macos_arm", "language_server_macos")):
                pids.append(parts[0])
        if not pids:
            return []
        sockets = subprocess.run(["/usr/sbin/lsof", "-nP", "-a", "-p", ",".join(pids[-8:]),
                                  "-iTCP", "-sTCP:LISTEN", "-Fn"],
                                 capture_output=True, text=True, errors="replace", timeout=2, env=SUBPROC_ENV)
        ports = []
        pid = 0
        for line in sockets.stdout.splitlines():
            if line.startswith("p") and line[1:].isdigit():
                pid = int(line[1:])
            if line.startswith(("n127.0.0.1:", "n[::1]:")):
                value = line.rsplit(":", 1)[-1]
                if value.isdigit() and 0 < int(value) <= 65535:
                    ports.append((pid, int(value)))
        # 最新启动的 agent 优先;保留每个进程内的端口顺序。
        ordered = sorted(ports, key=lambda item: item[0], reverse=True)
        return list(dict.fromkeys(port for _, port in ordered))[:8]
    except (OSError, subprocess.SubprocessError):
        return []


def _gemini_rpc(port, method):
    connection = http.client.HTTPConnection("127.0.0.1", port, timeout=0.7)
    try:
        connection.request("POST", "/exa.language_server_pb.LanguageServerService/" + method,
                           body="{}", headers={"Content-Type": "application/json",
                                               "Connect-Protocol-Version": "1"})
        response = connection.getresponse()
        if response.status != 200:
            return None
        return json.loads(response.read(512 * 1024))
    finally:
        connection.close()


def _gemini_local_snapshot(account=None):
    deadline = time.monotonic() + 4
    snapshots = []
    incomplete = False
    for port in _gemini_ports():
        if time.monotonic() >= deadline:
            incomplete = True
            break
        try:
            quota = _gemini_quota(_gemini_rpc(port, "RetrieveUserQuotaSummary"))
        except (OSError, ValueError, http.client.HTTPException):
            continue
        if not quota:
            continue
        snapshot = {"usage": quota, "account": "", "plan": ""}
        try:
            status = _object(_object(_gemini_rpc(port, "GetUserStatus")).get("userStatus"))
            email = status.get("email")
            plan = (_object(status.get("userTier")).get("name")
                    or _object(_object(status.get("planStatus")).get("planInfo")).get("planName"))
            if isinstance(email, str):
                snapshot["account"] = email[:320]
            if isinstance(plan, str):
                snapshot["plan"] = plan[:80]
        except (OSError, ValueError, http.client.HTTPException):
            pass
        snapshots.append(snapshot)
    if isinstance(account, str) and account:
        return next((snapshot for snapshot in snapshots
                     if snapshot["account"].casefold() == account.casefold()), None)
    if incomplete:
        return {"error": "Gemini 额度读取超时"}
    # A status request can fail while its quota request succeeds. Prefer a
    # verified service and keep its own quota; never assign an unknown
    # service's quota to the identified account.
    verified = [snapshot for snapshot in snapshots if snapshot["account"]]
    accounts = {snapshot["account"].casefold() for snapshot in verified}
    if len(accounts) > 1 or (not verified and len(snapshots) > 1):
        return {"error": "多个 Gemini 账户运行中，请配置 antigravity_account"}
    candidates = verified or snapshots
    return candidates[0] if candidates else None


def _protobuf_varint(data, offset):
    value = 0
    for shift in range(0, 70, 7):
        if offset >= len(data):
            raise ValueError("truncated protobuf")
        byte = data[offset]
        offset += 1
        if shift == 63 and byte > 1:
            raise ValueError("invalid protobuf integer")
        value |= (byte & 127) << shift
        if byte < 128:
            return value, offset
    raise ValueError("invalid protobuf integer")


def _protobuf_fields(data):
    """Decode only the wire fields needed by Antigravity's local usage metadata."""
    if not isinstance(data, bytes) or len(data) > 16 * 1024 * 1024:
        raise ValueError("invalid protobuf metadata")
    fields, offset = {}, 0
    while offset < len(data):
        tag, offset = _protobuf_varint(data, offset)
        number, wire = tag >> 3, tag & 7
        if not 0 < number < 2 ** 29:
            raise ValueError("invalid protobuf field")
        if wire == 0:
            value, offset = _protobuf_varint(data, offset)
        elif wire in (1, 2, 5):
            if wire == 2:
                size, offset = _protobuf_varint(data, offset)
            else:
                size = 8 if wire == 1 else 4
            end = offset + size
            if end > len(data):
                raise ValueError("truncated protobuf field")
            value, offset = data[offset:end], end
        else:
            raise ValueError("unsupported protobuf field")
        fields.setdefault(number, []).append(value)
    return fields


def _protobuf_one(fields, number, default=None):
    return fields.get(number, [default])[-1]


def _gemini_antigravity_history(cfg):
    """Read device-local Gemini usage, never chat contents or claimed account totals.

    Installed Antigravity schema: CortexStepMetadata.created_at=1,
    model_usage=9, source_trajectory_step_info=20. ModelUsageStats has
    input/output/cache_write/cache_read=2/3/4/5; thinking/response=9/10
    are breakdowns of output, not extra tokens. Model labels come from the
    same database's CortexStepGeneratorMetadata.chat_model=1 (response_model
    =19, model_display_name=21), because numeric model IDs are placeholders.
    """
    data_dir = os.path.expanduser(cfg.get("data_dir", "~/.gemini"))
    roots = cfg.get("antigravity_dirs")
    if not isinstance(roots, list):
        roots = [os.path.join(data_dir, name)
                 for name in ("antigravity", "antigravity-cli", "antigravity-ide")]
    files = []
    for root in roots:
        if not isinstance(root, str):
            continue
        for path in glob.iglob(os.path.join(os.path.expanduser(root), "conversations", "*.db")):
            try:
                files.append((os.path.getmtime(path), path))
            except OSError:
                continue
    records = {}
    for _, path in sorted(files):
        connection = None
        try:
            connection = sqlite3.connect("file:" + quote(os.path.abspath(path)) + "?mode=ro",
                                         uri=True, timeout=0.2)
            connection.execute("BEGIN")  # One consistent read snapshot, including WAL data.
            identity = connection.execute("SELECT trajectory_id, cascade_id FROM trajectory_meta LIMIT 1").fetchone()
            trajectory = next((value for value in identity or () if isinstance(value, str) and value),
                              os.path.basename(path))
            by_step, by_model = {}, {}
            for _, blob in connection.execute("SELECT idx, data FROM gen_metadata ORDER BY idx"):
                try:
                    generation = _protobuf_fields(blob)
                    model = _protobuf_fields(_protobuf_one(generation, 1, b""))
                    response = _protobuf_one(model, 19, b"").decode("utf-8")
                    is_gemini = response.casefold().split("/")[-1].startswith("gemini-")
                    label = ((_protobuf_one(model, 21, b"").decode("utf-8") or response)[:120]
                             if is_gemini else None)
                    model_usage = _protobuf_fields(_protobuf_one(model, 4, b""))
                    model_id = _protobuf_one(model_usage, 1, _protobuf_one(model, 3))
                    if is_gemini and isinstance(model_id, int):
                        by_model[model_id] = label
                    for indices in generation.get(2, []):
                        if isinstance(indices, int):
                            by_step[indices] = label
                        else:
                            offset = 0
                            while offset < len(indices):
                                index, offset = _protobuf_varint(indices, offset)
                                by_step[index] = label
                except (ValueError, UnicodeError, AttributeError):
                    continue
            # Only planner responses carry billable model usage. Do not count
            # metadata repeated on tool/user steps, or read step_payload prompts.
            for index, blob in connection.execute("SELECT idx, metadata FROM steps WHERE step_type = 15 ORDER BY idx"):
                try:
                    metadata = _protobuf_fields(blob)
                    usage = _protobuf_fields(_protobuf_one(metadata, 9, b""))
                    provider = _protobuf_one(usage, 6)
                    if provider not in (None, 24):  # API_PROVIDER_GOOGLE_GEMINI
                        continue
                    model_id = _protobuf_one(usage, 1, _protobuf_one(metadata, 11))
                    label = by_step[index] if index in by_step else by_model.get(model_id)
                    if not label or not any(key in usage for key in (2, 3, 4, 5)):
                        continue
                    keys = (2, 3, 4, 5) if cfg.get("count_cache_reads", True) else (2, 3, 4)
                    counters = [_protobuf_one(usage, key, 0) for key in keys]
                    if not all(isinstance(value, int) for value in counters):
                        continue
                    timestamp = _protobuf_fields(_protobuf_one(metadata, 1, b""))
                    seconds = _protobuf_one(timestamp, 1)
                    nanos = _protobuf_one(timestamp, 2, 0)
                    if not isinstance(seconds, int) or not isinstance(nanos, int) or not 0 <= nanos < 1e9:
                        continue
                    day = datetime.fromtimestamp(seconds, timezone.utc).astimezone().date()
                    if day > date.today():
                        continue
                    message_id = next((value for key in (7, 12, 11)
                                       if isinstance(value := _protobuf_one(usage, key), bytes) and value), None)
                    if message_id:
                        record_id = "message:" + hashlib.sha256(message_id).hexdigest()
                    else:
                        source = _protobuf_fields(_protobuf_one(metadata, 20, b""))
                        origin = _protobuf_one(source, 1)
                        origin_index = _protobuf_one(source, 2, 0)
                        if isinstance(origin, bytes) and origin and isinstance(origin_index, int):
                            record_id = "step:" + origin.decode("utf-8") + ":" + str(origin_index)
                        else:
                            record_id = "step:" + trajectory + ":" + str(index)
                    records[record_id] = {"id": record_id, "date": day.isoformat(),
                                          "tokens": sum(counters), "model": label}
                except (ValueError, TypeError, UnicodeError, OverflowError, OSError):
                    continue
        except (sqlite3.Error, OSError, ValueError):
            continue
        finally:
            if connection is not None:
                connection.close()
    return list(records.values())


def _gemini_attach_history(result, messages, cfg, source):
    if not messages:
        return result
    daily = {}
    for day, tokens, model in messages.values():
        record = daily.setdefault(day, {"date": day, "totalTokens": 0, "models": {}})
        record["totalTokens"] += tokens
        models = record["models"]
        models[model] = models.get(model, 0) + tokens
    stats = summarize_daily([{"date": record["date"], "totalTokens": record["totalTokens"]}
                             for record in daily.values()], {})
    # 本地会话只有 token,费用未知必须保留 None,不能显示为 $0。
    for record in stats["series"] + stats["heat"]:
        record["cost"] = None
        models = daily.get(record["date"], {}).get("models", {})
        record["models"] = [{"name": name, "tokens": tokens, "cost": None}
                            for name, tokens in sorted(models.items(), key=lambda item: item[1], reverse=True)]
    for bucket in stats["buckets"].values():
        bucket["cost"] = None
    attach_stats(result, stats, cfg)
    name = "Antigravity" if source == "antigravity" else "Gemini CLI"
    result.update(ok=True, used=round(stats["buckets"]["month"]["tokens"] / 1e6, 2),
                  statsSource=source, statsScope="device", historyStart=min(daily),
                  historyNote="本机 " + name + " 历史 · 非账户账单 · 费用未提供")
    if not result.get("quotaAvailable"):
        result["note"] = name + " 本地 Gemini token 统计 · 非订阅额度"
        if source == "antigravity":
            result["account"] = ""  # A legacy CLI login cannot identify these device-local records.
        if result.get("quotaWarning"):
            result["note"] += " · " + result["quotaWarning"]
    result.pop("error", None)
    return result


def gemini_result(cfg):
    result = err("暂无 Gemini CLI 本地用量", "Mtok")
    result.update(label=cfg.get("label", "Gemini"), plan="", account="",
                  accountUrl=cfg.get("account_url", ""), source="local",
                  quotaAvailable=False, note="Gemini CLI 本地 token 统计 · 非订阅额度",
                  ts=int(datetime.now().timestamp()))
    data_dir = os.path.expanduser(cfg.get("data_dir", "~/.gemini"))
    try:
        account_file = os.path.expanduser(cfg.get("account_file") or
                                         os.path.join(data_dir, "google_accounts.json"))
        with open(account_file, encoding="utf-8") as f:
            account = _object(json.load(f)).get("active")
        if isinstance(account, str):
            result["account"] = account
    except (OSError, ValueError, TypeError):
        pass

    snapshot = _gemini_local_snapshot(cfg.get("antigravity_account"))
    if snapshot and snapshot.get("usage"):
        result.update(ok=True, usage=snapshot["usage"], source="antigravity",
                      quotaAvailable=True, account=snapshot.get("account", ""),
                      plan=snapshot.get("plan", ""), note="Gemini 订阅额度 · Antigravity")
        result.pop("error", None)
    elif snapshot and snapshot.get("error"):
        result["error"] = snapshot["error"]
        result["quotaWarning"] = snapshot["error"]

    history = _gemini_antigravity_history(cfg)
    if history:
        messages = {record["id"]: (record["date"], record["tokens"], record["model"])
                    for record in history}
        return _gemini_attach_history(result, messages, cfg, "antigravity")

    root = os.path.expanduser(cfg.get("session_root") or os.path.join(data_dir, "tmp"))
    files = []
    for suffix in ("json", "jsonl"):
        for path in glob.iglob(os.path.join(root, "**", "session-*." + suffix), recursive=True):
            try:
                files.append((os.path.getmtime(path), path))
            except OSError:
                continue
    messages = {}
    for _, path in sorted(files):
        try:
            metadata, records = _gemini_session(path)
        except (OSError, ValueError, UnicodeError):
            continue
        project = metadata.get("projectHash")
        project = project if isinstance(project, str) else ""
        session = metadata.get("sessionId")
        session = session if isinstance(session, str) and session else os.path.realpath(path)
        for index, record in enumerate(records):
            if not isinstance(record, dict) or record.get("type") != "gemini":
                continue
            tokens = _gemini_tokens(record.get("tokens"), cfg)
            if tokens is None:
                continue
            timestamp = record.get("timestamp")
            if not isinstance(timestamp, str):
                continue
            try:
                day = datetime.fromisoformat(timestamp.replace("Z", "+00:00")).astimezone().date()
            except (ValueError, OverflowError, OSError):
                continue
            if day > date.today():
                continue
            message_id = record.get("id")
            identity = ((project, message_id) if isinstance(message_id, str) and message_id
                        else (project, session, index))
            model = record.get("model")
            messages[identity] = (day.isoformat(), tokens,
                                  model if isinstance(model, str) and model else "Gemini")
    return _gemini_attach_history(result, messages, cfg, "gemini-cli")


def _codex_home():
    return os.path.expanduser(os.environ.get("CODEX_HOME", "~/.codex"))


CODEX_USAGE_MAX_AGE = 7 * 24 * 60 * 60
CODEX_USAGE_CACHE = DATA_DIR / ".usage-cache-codex.json"


def _codex_cache_identity():
    """Stable account fingerprint; token refresh must not invalidate cached quota."""
    try:
        with open(os.path.join(_codex_home(), "auth.json"), encoding="utf-8") as f:
            tokens = (json.load(f).get("tokens") or {})
        claims = _jwt_claims(tokens.get("id_token") or "")
        account = tokens.get("account_id") or claims.get("sub") or claims.get("email")
        if account:
            key = json.dumps([os.path.realpath(_codex_home()), account, claims.get("sub"), _codex_plan()])
            return hashlib.sha256(key.encode()).hexdigest()
    except (OSError, ValueError, TypeError, AttributeError):
        pass
    return None


def _codex_usage_cached():
    identity = _codex_cache_identity()
    if not identity:
        # Logs can outlive a login. Do not show another user's subscription.
        return None
    try:
        current = _codex_usage_local()
    except (OSError, ValueError):
        current = None
    if identity != _codex_cache_identity():
        # A switch during log scanning must not associate a quota with the wrong user.
        return None
    plan = _CODEX_PLAN.get((current or {}).get("planType"))
    if current and plan and plan != _codex_plan():
        current = None
    if current and (current.get("session") or current.get("week")):
        try:
            save_json(CODEX_USAGE_CACHE, {"account": identity, "usage": current})
        except OSError:
            pass
        return current
    try:
        with open(CODEX_USAGE_CACHE, encoding="utf-8") as f:
            cached = json.load(f)
        saved = cached.get("usage")
        if (cached.get("account") == identity and isinstance(saved, dict)
                and (saved.get("session") or saved.get("week"))):
            return dict(saved, cached=True)
    except (OSError, ValueError, TypeError, AttributeError):
        pass
    return None


def _codex_usage_local(log_root=None, now=None):
    """Read the latest known quota until its actual window resets.

    A primary window can be weekly. Never treat monthly token totals as a
    session quota, or combine windows from snapshots of different accounts/plans.
    """
    now = datetime.now(timezone.utc).timestamp() if now is None else now
    root = log_root or os.path.join(_codex_home(), "sessions")
    auth_updated = 0
    if log_root is None:
        try:
            auth_updated = os.path.getmtime(os.path.join(os.path.dirname(root), "auth.json"))
        except OSError:
            pass
    candidates = []
    for path in glob.iglob(os.path.join(root, "**", "*.jsonl"), recursive=True):
        try:
            mtime = os.path.getmtime(path)
        except OSError:
            continue
        if mtime >= now - CODEX_USAGE_MAX_AGE:
            candidates.append((mtime, path))
    newest = None
    for _, path in sorted(candidates, reverse=True)[:32]:
        try:
            with open(path, "rb") as f:
                f.seek(max(0, os.path.getsize(path) - 2 * 1024 * 1024))
                lines = f.readlines()
        except OSError:
            continue
        for line in reversed(lines):
            try:
                event = json.loads(line)
                payload = event.get("payload") or {}
                if event.get("type") != "event_msg" or payload.get("type") != "token_count" or "rate_limits" not in payload:
                    continue
                rl = payload.get("rate_limits")
                if rl is not None and (not isinstance(rl, dict) or rl.get("limit_id") not in (None, "codex")):
                    continue
                timestamp = datetime.fromisoformat(event["timestamp"].replace("Z", "+00:00")).timestamp()
                if not 0 <= now - timestamp <= CODEX_USAGE_MAX_AGE or timestamp < auth_updated:
                    continue
                if newest is None or timestamp > newest[0]:
                    newest = (timestamp, rl)
            except (ValueError, TypeError, KeyError, AttributeError):
                continue
    if newest is None:
        return None
    timestamp, rl = newest
    if rl is None:
        return None
    out = {"session": None, "week": None, "opus": None, "scoped": [],
           "source": "local", "updatedAt": datetime.fromtimestamp(timestamp, timezone.utc).isoformat(),
           "planType": rl.get("plan_type")}
    for window in (rl.get("primary"), rl.get("secondary")):
        if not isinstance(window, dict):
            continue
        pct = to_num(window.get("used_percent"))
        minutes = to_num(window.get("window_minutes"))
        reset = to_num(window.get("resets_at"))
        key = {300: "session", 10080: "week"}.get(minutes)
        if (key is None or pct is None or not math.isfinite(pct) or not 0 <= pct <= 100
                or reset is None or not math.isfinite(reset) or reset <= now):
            continue
        try:
            reset_iso = datetime.fromtimestamp(reset, timezone.utc).isoformat()
        except (ValueError, OverflowError, OSError):
            continue
        out[key] = {"pct": pct, "resetISO": reset_iso, "windowHours": minutes / 60}
    return out


# ---------- 通用取值工具(parser=paths 用) ----------
def dig(obj, path):
    if not path:
        return None
    cur = obj
    for part in path.split("."):
        if part == "":
            continue
        if isinstance(cur, list):
            try:
                cur = cur[int(part)]
            except (ValueError, IndexError):
                return None
        elif isinstance(cur, dict):
            cur = cur.get(part)
            if cur is None:
                return None
        else:
            return None
    return cur


def to_num(v):
    if isinstance(v, bool):
        return None
    if isinstance(v, (int, float)):
        return v
    if isinstance(v, str):
        try:
            return float(v) if "." in v else int(v)
        except ValueError:
            return None
    return None


def normalize_reset(v):
    if v is None:
        return ""
    if isinstance(v, (int, float)):
        sec = v / 1000.0 if v > 1e12 else float(v)
        try:
            return datetime.fromtimestamp(sec).isoformat(timespec="seconds")
        except Exception:
            return ""
    return v if isinstance(v, str) else ""


def ok(used, limit, used_raw, limit_raw, unit, reset, alt=None):
    ratio = min(used_raw / limit_raw, 1.0) if limit_raw and limit_raw > 0 else 0.0
    d = {"ok": True, "used": used, "limit": limit,
         "ratio": round(ratio, 4), "unit": unit, "resetISO": reset or ""}
    if alt is not None:
        d["alt"] = alt
    return d


def err(msg, unit=""):
    return {"ok": False, "used": 0, "limit": 0, "ratio": 0.0,
            "unit": unit, "resetISO": "", "error": msg}


# ---------- 解析:ccusage blocks --json ----------
def parse_ccusage_blocks(j, cfg):
    blocks = j.get("blocks") or []
    blk = next((b for b in blocks if b.get("isActive")), None)
    if blk is None and blocks:
        blk = blocks[-1]
    metric = cfg.get("metric", "cost")
    cost_lim = float(cfg.get("cost_limit", 0) or 0)
    tok_lim = float(cfg.get("token_limit", 0) or 0)

    if blk is None:
        used_cost, used_tok, reset = 0.0, 0.0, ""
    else:
        used_cost = float(to_num(blk.get("costUSD", 0)) or 0.0)
        tc = blk.get("tokenCounts", {}) or {}
        keys = ["inputTokens", "outputTokens", "cacheCreationInputTokens"]
        if cfg.get("count_cache_reads", True):
            keys.append("cacheReadInputTokens")
        used_tok = float(sum((to_num(tc.get(k, 0)) or 0) for k in keys))
        reset = blk.get("endTime", "") or ""

    if metric == "tokens":
        alt = {"used": round(used_cost, 2), "unit": "USD"}
        return ok(round(used_tok / 1e6, 2), round(tok_lim / 1e6, 2),
                  used_tok, tok_lim, "Mtok", reset, alt)
    alt = {"used": round(used_tok / 1e6, 2), "unit": "Mtok"}
    return ok(round(used_cost, 2), round(cost_lim, 2),
              used_cost, cost_lim, "USD", reset, alt)


# ---------- 解析:通用路径 ----------
def parse_paths(j, cfg):
    paths = cfg.get("paths", {}) or {}
    unit = cfg.get("unit", "")
    used = to_num(dig(j, paths.get("used", "")))
    limit = to_num(dig(j, paths.get("limit", "")))
    if used is None or limit is None:
        return err("解析路径未命中,检查 paths/响应结构", unit)
    reset = normalize_reset(dig(j, paths.get("reset", "")))
    return ok(used, limit, used, limit, unit, reset)


# ---------- 解析:ccusage codex monthly --json ----------
# 只取本月那条;本月尚无记录时必须为零,不能复用上个月。
# reset 仅表示自然月统计边界,不是订阅额度重置。
def parse_ccusage_codex_monthly(j, cfg):
    months = j.get("monthly")
    if not isinstance(months, list):
        return err("未取得月度统计数据")
    metric = cfg.get("metric", "cost")
    cost_lim = float(cfg.get("cost_limit", 0) or 0)
    tok_lim = float(cfg.get("token_limit", 0) or 0)

    now = datetime.now()
    if now.month == 12:
        reset_dt = datetime(now.year + 1, 1, 1)
    else:
        reset_dt = datetime(now.year, now.month + 1, 1)
    reset = reset_dt.isoformat(timespec="seconds")

    tag = now.strftime("%Y-%m")
    blk = next((m for m in months if m.get("month") == tag), None)
    if blk is None:
        used_cost, used_tok = 0.0, 0.0
    else:
        used_cost = cost_value(blk.get("costUSD"))
        # codex 的字段:cachedInputTokens(缓存读) + inputTokens + outputTokens,
        # totalTokens 已含缓存读;关掉就只算 input+output。
        if cfg.get("count_cache_reads", True):
            used_tok = to_num(blk.get("totalTokens"))
            if used_tok is None or not math.isfinite(used_tok) or used_tok < 0:
                return err("未取得月度 token 数据", "Mtok")
        else:
            used_tok = float(
                (to_num(blk.get("inputTokens", 0)) or 0)
                + (to_num(blk.get("outputTokens", 0)) or 0)
            )

    if metric == "tokens":
        alt = {"used": money(used_cost), "unit": "USD"}
        return ok(round(used_tok / 1e6, 2), round(tok_lim / 1e6, 2),
                  used_tok, tok_lim, "Mtok", reset, alt)
    if used_cost is None:
        return err("费用未知", "USD")
    alt = {"used": round(used_tok / 1e6, 2), "unit": "Mtok"}
    return ok(round(used_cost, 2), round(cost_lim, 2),
              used_cost, cost_lim, "USD", reset, alt)


PARSERS = {
    "ccusage_blocks": parse_ccusage_blocks,
    "ccusage_codex_monthly": parse_ccusage_codex_monthly,
    "paths": parse_paths,
}


def provider_result(cfg):
    argv = cfg.get("command") or []
    if not argv:
        return err("未配置 command")
    try:
        j = run_cmd(argv)
    except FileNotFoundError:
        return err("找不到 Homebrew Node 或 npx")
    except subprocess.TimeoutExpired:
        return err("ccusage 本地统计超时")
    except json.JSONDecodeError:
        return err("命令输出非 JSON(确认带了 --json)")
    except Exception:
        return err("无法运行本地 ccusage " + CCUSAGE_VERSION)
    parser = PARSERS.get(cfg.get("parser", "ccusage_blocks"), parse_ccusage_blocks)
    try:
        return parser(j, cfg)
    except Exception:
        return err("ccusage 数据解析失败")


# ---------- 多粒度统计:今日/本周/本月 ----------
# 调一次 ccusage <agent> daily --json,Python 聚合三档。
# Claude 用 totalCost,Codex 用 costUSD —— 字段名通过 cfg["stats"] 指定。
def fetch_stats(cfg):
    stats_cfg = (cfg or {}).get("stats") or {}
    cmd = stats_cfg.get("command") or []
    if not cmd:
        return None
    try:
        j = run_cmd(cmd)
        if isinstance(j.get("daily"), list):
            return summarize_daily(j["daily"], cfg)
    except Exception:
        pass
    return None


def summarize_daily(daily, cfg):
    stats_cfg = (cfg or {}).get("stats") or {}
    date_f = stats_cfg.get("date_field", "date")
    tok_f = stats_cfg.get("tokens_field", "totalTokens")
    cost_f = stats_cfg.get("cost_field", "totalCost")
    ccr = cfg.get("count_cache_reads", True)
    today = date.today()
    week_start = today - timedelta(days=today.weekday())  # 自然周,周一起
    month_start = today.replace(day=1)                   # 自然月
    chart_start = today - timedelta(days=29)             # 图表仍保留近 30 天

    periods = {"today": today, "week": week_start, "month": month_start}
    buckets = {k: [0, 0.0] for k in periods}
    per_day = {}  # ISO date -> {tokens, cost, models}
    for d in daily:
        try:
            dt = date.fromisoformat((d.get(date_f) or "")[:10])
        except ValueError:
            continue
        tokens = int(to_num(d.get(tok_f, 0)) or 0)
        cost = cost_value(d.get(cost_f))

        def _mtok(mv):
            t = ((to_num(mv.get("inputTokens", 0)) or 0)
                 + (to_num(mv.get("outputTokens", 0)) or 0)
                 + (to_num(mv.get("cacheCreationTokens", 0)) or 0))
            if ccr:
                t += (to_num(mv.get("cacheReadTokens", 0)) or 0)
            return int(t)

        models = []
        mb = d.get("modelBreakdowns")
        if isinstance(mb, list) and mb:
            # Claude 形态:list[{modelName, cost, inputTokens, …}],单模型成本直接给。
            for m in mb:
                mcost = cost_value(m.get("cost", m.get("costUSD")))
                models.append({"name": m.get("modelName") or "?",
                               "cost": money(mcost), "tokens": _mtok(m)})
        elif isinstance(d.get("models"), dict):
            # Codex 形态:dict{modelName: {inputTokens, …}},接口不给单模型成本,
            # 按 token 占比把当日总成本(cost)摊到各模型,单模型时即等于当日全额。
            tmp = [(nm, _mtok(mv or {})) for nm, mv in d["models"].items()]
            tot = sum(t for _, t in tmp)
            for nm, mtok in tmp:
                mcost = cost * mtok / tot if cost is not None and tot > 0 else None
                models.append({"name": nm, "cost": money(mcost), "tokens": mtok})
        models.sort(key=lambda x: x["cost"] or 0, reverse=True)
        per_day[dt.isoformat()] = {"tokens": tokens, "cost": cost, "models": models}
        for period, start in periods.items():
            if start <= dt <= today:
                bucket = buckets[period]
                bucket[0] += tokens
                bucket[1] = bucket[1] + cost if bucket[1] is not None and cost is not None else None

    # 近 30 / 365 天逐日序列，缺失日期补 0，已有用量但未知费用保留 None。
    def build_series(start):
        out = []
        cur = start
        while cur <= today:
            iso = cur.isoformat()
            rec = per_day.get(iso) or {"tokens": 0, "cost": 0.0, "models": []}
            out.append({"date": iso, "tokens": int(rec["tokens"]),
                        "cost": money(rec["cost"]), "models": rec.get("models") or []})
            cur += timedelta(days=1)
        return out

    # 热力图用:近一年(365 天)逐日序列,空缺补 0。
    year_start = today - timedelta(days=364)

    return {
        "buckets": {k: {"tokens": int(v[0]), "cost": money(v[1])}
                    for k, v in buckets.items()},
        "series": build_series(chart_start),
        "heat": build_series(year_start),
    }


# ---------- 当前登录账户(本地配置,只读) ----------
def _jwt_claims(idt):
    try:
        seg = idt.split(".")[1]
        seg += "=" * (-len(seg) % 4)
        return json.loads(base64.urlsafe_b64decode(seg))
    except Exception:
        return {}


def _jwt_email(idt):
    return _jwt_claims(idt).get("email") or ""


def read_account(name):
    try:
        if name == "chatgpt":
            p = os.path.join(_codex_home(), "auth.json")
            with open(p, encoding="utf-8") as f:
                d = json.load(f)
            return _jwt_email((d.get("tokens") or {}).get("id_token") or "")
    except Exception:
        return ""
    return ""


# ---------- 套餐 badge(本地凭据动态识别,取不到回退 CONFIG.plan) ----------
# 档位由本地凭据给,$ 金额是套餐固有面价(接口不返回),按档位映射。
_CODEX_PLAN = {
    "free": "Free", "plus": "Plus $20", "pro": "Pro $200",
    "team": "Team", "business": "Business", "enterprise": "Enterprise", "edu": "Edu",
}


def _codex_plan():
    """从 id_token 的 chatgpt_plan_type(plus/pro/free…)识别档位。"""
    try:
        with open(os.path.join(_codex_home(), "auth.json"), encoding="utf-8") as f:
            claims = _jwt_claims((json.load(f).get("tokens") or {}).get("id_token") or "")
        auth = claims.get("https://api.openai.com/auth") or {}
        pt = (auth.get("chatgpt_plan_type") or "").lower()
        return _CODEX_PLAN.get(pt, pt.capitalize() if pt else "")
    except Exception:
        return ""


def read_plan(name):
    try:
        if name == "chatgpt":
            return _codex_plan()
    except Exception:
        return ""
    return ""


def attach_stats(result, stats, cfg):
    buckets = stats.get("buckets") or {}
    lims = cfg.get("stats_limits") or {}
    for key, value in buckets.items():
        limit = lims.get(key) or {}
        value["limit_tokens"] = int(limit.get("tokens", 0) or 0)
        value["limit_cost"] = float(limit.get("cost", 0) or 0)
    result["stats"] = buckets
    result["series"] = stats.get("series") or []
    result["heat"] = stats.get("heat") or []


def collect(name, cfg):
    if name == "claude":
        return claude_result(cfg)
    if name == "gemini":
        return gemini_result(cfg)

    identity = _codex_cache_identity()
    result = provider_result(cfg)
    result.update(label=cfg.get("label", name), plan=read_plan(name) or (cfg.get("plan", "") if identity else ""),
                  account=read_account(name), accountUrl=cfg.get("account_url", ""),
                  ts=int(datetime.now().timestamp()))
    stats = fetch_stats(cfg)
    if stats:
        attach_stats(result, stats, cfg)
    # The subscription snapshot is independent of ccusage token statistics.
    usage = _codex_usage_cached()
    if identity != _codex_cache_identity():
        return dict(err("采集期间账户已切换，请刷新", "Mtok"),
                    label=cfg.get("label", name), ts=result["ts"])
    snapshot_plan = _CODEX_PLAN.get((usage or {}).get("planType"))
    if usage and (not snapshot_plan or snapshot_plan == result["plan"]):
        result["usage"] = usage
    return result


def safe_collect(name, cfg, timestamp):
    try:
        result = collect(name, cfg)
        json.dumps(result, allow_nan=False)
        return result
    except Exception:
        return dict(err("本地用量数据不可用", "Mtok"), label=cfg.get("label", name), ts=timestamp)


def main():
    load_config()
    now = datetime.now()
    out = {"asOf": now.strftime("%H:%M"), "date": "%d月%d日" % (now.month, now.day),
           "ts": int(now.timestamp())}
    # macOS may suspend open() while waiting for Downloads permission. A read-only
    # snapshot should not block the other accounts or keep this CLI alive forever.
    snapshot = Queue(maxsize=1)
    deadline = time.monotonic() + SNAPSHOT_TIMEOUT
    if "claude" in CONFIG:
        def read_snapshot():
            snapshot.put(safe_collect("claude", CONFIG["claude"], out["ts"]))
        threading.Thread(target=read_snapshot, daemon=True).start()
    for name, cfg in CONFIG.items():
        if name != "claude":
            out[name] = safe_collect(name, cfg, out["ts"])
    if "claude" in CONFIG:
        try:
            out["claude"] = snapshot.get(timeout=max(0, deadline - time.monotonic()))
        except Empty:
            out["claude"] = dict(err("等待读取 Claude 快照，授权后请刷新", "Mtok"),
                                 label=CONFIG["claude"].get("label", "Claude Code"), ts=out["ts"])
    print(json.dumps(out, ensure_ascii=False, allow_nan=False))


if __name__ == "__main__":
    run_collector(DATA_DIR, main)
