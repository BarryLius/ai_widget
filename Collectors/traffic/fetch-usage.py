#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Traffic Usage. Credentials and history live in AIWIDGET_DATA_DIR."""
from concurrent.futures import ThreadPoolExecutor
import http.client
import json
import math
from pathlib import Path
import sys
import ssl
import time
import urllib.error
import urllib.parse
import urllib.request
from datetime import datetime, date, timedelta

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from storage import data_directory, run_collector, save_json

DATA_DIR = data_directory("traffic")
TIMEOUT = 30
HTTP_RETRIES = 2        # KiwiVM 用 chunked 编码,偶发提前断流(IncompleteRead),需重试
GB = 1000 ** 3  # 厂商按 1000 进制显示(500GB / 1181GB)

CONFIG = {
    "justmysocket": {
        "label": "JustMySocket",
        "brand": "Just My Socks",
        "parser": "justmysocks",
        # 整条粘贴(含 service 和 id 参数),填到 config.local.json(见下):
        "url": "https://justmysocksN.net/members/getbwcounter.php?service=SERVICE_ID&id=YOUR_ID",
    },
    "bandwagonhost": {
        "label": "BandwagonHost",
        "brand": "BandwagonHOST",
        "parser": "bandwagonhost",
        "veid": "YOUR_VEID",
        "api_key": "YOUR_API_KEY",
    },
    "equaldcdn": {
        "label": "EqualDCDN",
        "brand": "Equal DCDN",
        "parser": "equaldcdn",
        "url": "https://equaldcdn.com/use/api.php?action=get_user_info",
        # ⚠ 这站没有 API key,只认浏览器登录态的 PHPSESSID。cookie 过期后卡片会显示
        # 「会话过期」,到 https://equaldcdn.com/use/dashboard 重新登录,从开发者工具
        # 里复制新的 PHPSESSID 填回来(或写进 config.local.json,不动本文件)。
        "cookie": "PHPSESSID=YOUR_PHPSESSID",
        # 默认十进制。将本地 base 改为 1073741824 可恢复旧版 GiB 换算。
        "base": GB,
    },
}

def load_config():
    path = DATA_DIR / "config.local.json"
    if path.is_file():
        config = json.loads(path.read_bytes())
        for name, fields in {"justmysocket": ("url",), "bandwagonhost": ("veid", "api_key"),
                             "equaldcdn": ("cookie", "base")}.items():
            override = config.get(name)
            if isinstance(override, dict):
                CONFIG[name].update({key: override[key] for key in fields if key in override})


class NoRedirect(urllib.request.HTTPRedirectHandler):
    # Credentials in the query string or Cookie must never follow redirects.
    def redirect_request(self, *args):
        return None


_HTTP = urllib.request.build_opener(NoRedirect)


def http_json(url, cookie=None, data=None, extra_headers=None):
    # 部分服务端(KiwiVM)用 chunked 传输且偶发提前断流,导致 IncompleteRead /
    # 截断的 JSON。这里对「断流 / 网络抖动 / JSON 截断」做有限次重试,拿到完整响应为止。
    if urllib.parse.urlsplit(url).scheme != "https":
        raise ValueError("HTTPS required")
    headers = {
        "User-Agent": "Mozilla/5.0 (Macintosh; AIWidget)",
        "Accept": "application/json, */*",
        "Accept-Encoding": "identity",   # 不要压缩,降低 chunked 截断概率
        "Connection": "close",
    }
    if cookie:
        headers["Cookie"] = cookie
    if data is not None:
        headers["Content-Type"] = "application/json"
    if extra_headers:
        headers.update(extra_headers)
    last = None
    for attempt in range(HTTP_RETRIES):
        try:
            req = urllib.request.Request(url, data=data, headers=headers)
            with _HTTP.open(req, timeout=TIMEOUT) as resp:
                raw = resp.read(2 * 1024 * 1024).decode("utf-8", "replace").strip()
            i = raw.find("{")
            if i > 0:
                raw = raw[i:]
            return json.loads(raw)
        except (http.client.IncompleteRead, http.client.HTTPException,
                urllib.error.URLError, ssl.SSLError, OSError,
                json.JSONDecodeError) as e:
            if isinstance(e, urllib.error.HTTPError) and e.code < 500:
                raise
            last = e
            if attempt < HTTP_RETRIES - 1:
                time.sleep(0.4 * (attempt + 1))   # 轻微退避
    raise last


def to_num(v, default=0):
    try:
        if isinstance(v, bool):
            return default
        n = float(v)
        return n if math.isfinite(n) else default
    except (TypeError, ValueError, OverflowError):
        return default


def ok(used_b, total_b, reset_iso, sub="", base=GB, cycle_start_iso=""):
    """base:该服务商显示流量用的进制。
    cycle_start_iso:已知计费周期起点时给出(否则由 resetISO 倒推一个月)。"""
    if (used_b is None or used_b < 0 or total_b is None or total_b <= 0
            or not math.isfinite(used_b) or base not in (GB, 1024**3)):
        return err("流量读数缺失或无效")
    remain_b = max(total_b - used_b, 0)
    ratio = (used_b / total_b) if total_b > 0 else 0.0
    return {
        "ok": True,
        "cycleStartISO": cycle_start_iso,
        "usedGB": round(used_b / base, 1),
        "totalGB": round(total_b / base),
        "remainGB": round(remain_b / base, 1),
        "ratio": round(min(ratio, 1.0), 4),
        "resetISO": reset_iso or "",
        "sub": sub,
        "usedB": int(used_b),
    }


def err(msg):
    return {"ok": False, "error": msg[:160], "usedGB": 0, "totalGB": 0,
            "remainGB": 0, "ratio": 0.0, "resetISO": "", "sub": ""}


def next_reset_from_day(day_of_month):
    """根据『每月几号重置』推下一次重置日期(本月该号已过则下月;若就是今天,当天算作重置日,
    不推到下月——之前用 <= 会把"今天正好是重置日"也当成"已过",错误跳到下月)。"""
    try:
        day = int(day_of_month)
    except (TypeError, ValueError):
        return ""
    today = date.today()
    y, m = today.year, today.month
    # 防止 day 超出当月天数
    def clamp(yy, mm, dd):
        nxt_m = mm % 12 + 1
        nxt_y = yy + (1 if mm == 12 else 0)
        last = (date(nxt_y, nxt_m, 1) - timedelta(days=1)).day
        return date(yy, mm, min(dd, last))
    candidate = clamp(y, m, day)
    if candidate < today:
        m2 = m % 12 + 1
        y2 = y + (1 if m == 12 else 0)
        candidate = clamp(y2, m2, day)
    return candidate.isoformat()


# ---------- JustMySocks ----------
def parse_justmysocks(cfg):
    url = cfg.get("url", "")
    if not url or "SERVICE_ID" in url or "YOUR_ID" in url:
        return err("未配置 url(后台 Service Info 复制完整链接)")
    j = http_json(url)
    total_b = to_num(j.get("monthly_bw_limit_b"), None)
    used_b = to_num(j.get("bw_counter_b"), None)
    reset_iso = next_reset_from_day(j.get("bw_reset_day_of_month"))
    return ok(used_b, total_b, reset_iso, sub="")


# ---------- BandwagonHost (KiwiVM) ----------
def parse_bandwagonhost(cfg):
    veid = str(cfg.get("veid", "")).strip()
    key = str(cfg.get("api_key", "")).strip()
    if not veid or not key or veid == "YOUR_VEID" or key == "YOUR_API_KEY":
        return err("未配置 veid / api_key(KiwiVM → API)")
    url = ("https://api.64clouds.com/v1/getServiceInfo?veid=%s&api_key=%s"
           % (urllib.parse.quote(veid), urllib.parse.quote(key)))
    j = http_json(url)
    if to_num(j.get("error"), 0) != 0:
        return err("API 错误，请检查账户和配置")
    total_b = to_num(j.get("plan_monthly_data"), None)
    mult = to_num(j.get("monthly_data_multiplier"), 1) or 1
    counter = to_num(j.get("data_counter"), None)
    used_b = counter * mult if counter is not None else None
    ts = to_num(j.get("data_next_reset"))
    reset_iso = ""
    if ts > 0:
        try:
            reset_iso = datetime.fromtimestamp(ts).isoformat(timespec="seconds")
        except Exception:
            reset_iso = ""
    loc = (j.get("node_location") or "").strip()
    plan = (j.get("plan") or "").strip()
    sub = " · ".join([s for s in (loc, plan) if s])
    return ok(used_b, total_b, reset_iso, sub=sub)


# ---------- EqualDCDN ----------
def parse_equaldcdn(cfg):
    url = cfg.get("url", "")
    cookie = cfg.get("cookie", "")
    if not url or not cookie or "PHPSESSID=" not in cookie or "YOUR_PHPSESSID" in cookie:
        return err("未配置 cookie(dashboard 登录后复制 PHPSESSID)")
    # 这站按同源校验放行:缺 Origin/Referer 会直接返回 dashboard 的 HTML 而不是 JSON
    # (于是外层只能报「返回非 JSON」)。UA 无所谓,这两个头必须带。
    j = http_json(url, cookie=cookie, data=b"{}", extra_headers={
        "Origin": "https://equaldcdn.com",
        "Referer": "https://equaldcdn.com/use/dashboard?view=Share",
    })
    if not j.get("success"):
        return err("会话过期,请重新登录后更新 PHPSESSID")
    u = j.get("user") or {}
    total_b = to_num(u.get("traffic_limit"), None)
    used_b = to_num(u.get("used_traffic"), None)
    # 这站不是「每月几号重置」,而是套餐到期即结束;拿到期时间当下一次重置。
    reset_iso = str(u.get("expire_time") or "").strip().replace(" ", "T")
    start_iso = str(u.get("purchase_time") or "").strip().replace(" ", "T")
    return ok(used_b, total_b, reset_iso, sub=(u.get("package_name") or "").strip(),
              base=cfg.get("base", GB), cycle_start_iso=start_iso)


PARSERS = {
    "justmysocks": parse_justmysocks,
    "bandwagonhost": parse_bandwagonhost,
    "equaldcdn": parse_equaldcdn,
}


def provider_result(cfg):
    fn = PARSERS.get(cfg.get("parser", ""))
    if not fn:
        return err("未知 parser")
    try:
        return fn(cfg)
    except urllib.error.HTTPError as error:
        return err(f"服务异常 (HTTP {error.code})")
    except (urllib.error.URLError, OSError):
        return err("网络错误，请检查连接")
    except (http.client.IncompleteRead, http.client.HTTPException):
        return err("响应不完整,稍后重试")
    except json.JSONDecodeError:
        return err("返回非 JSON(检查链接/凭据)")
    except Exception:
        return err("流量数据解析失败")


# ---------- 本地快照历史(接口无每日数据,自行记录、按天求差) ----------
HIST_PATH = DATA_DIR / "history.json"
HIST_KEEP_DAYS = 366   # 留满一年,供热力图按天铺开(随运行逐步填满)
SERIES_DAYS = 30       # 柱状图窗口
HEAT_DAYS = 365        # 热力图窗口(近一年)


def load_history():
    # A missing file is fine. Malformed history must never be replaced by {}.
    try:
        h = json.loads(HIST_PATH.read_bytes())
    except FileNotFoundError:
        return {}
    if not isinstance(h, dict):
        raise ValueError("Invalid history")
    return h


def save_history(h):
    save_json(HIST_PATH, h)


def cycle_window(reset_iso):
    """由『下次重置日』推出当前计费周期 [start, end](end = 重置日前一天)。
    接口给的 resetISO 是「下一次」重置的日期,若直接拿它当窗口末日,窗口就整体落在
    未来:重置日刚过时(如重置日 17 号、今天 18 号)30 天窗口是 [明天, 下次重置],
    今天连同本周期已过的天数全被挤出窗口,柱状图整片空白。"""
    try:
        nxt = date.fromisoformat(str(reset_iso)[:10])
    except (TypeError, ValueError):
        return None, None
    if nxt.year < 1970:
        return None, None
    end = nxt - timedelta(days=1)
    # 上一次重置 = 上个月的同一号(该月没有这一号则取月末)
    y, m = (nxt.year - 1, 12) if nxt.month == 1 else (nxt.year, nxt.month - 1)
    days_in_prev = (date(nxt.year, nxt.month, 1) - timedelta(days=1)).day
    return date(y, m, min(nxt.day, days_in_prev)), end


def build_series(readings, end_iso=None, days=SERIES_DAYS, start_iso=None):
    """由累计读数按天求差得到每日用量(字节)。月度重置(读数变小)按当前读数计。
    给了 start_iso 就按 [start_iso, end_iso] 整个计费周期铺(长度随月份 28~31 天),
    否则按 days 天窗口以 end_iso(缺省今天)结尾;未到的日期暂为 0。"""
    daily = {}
    prev = None
    for r in sorted(readings, key=lambda x: x.get("t", 0)):
        u = r.get("u")
        if u is None:
            continue
        if prev is not None:
            delta = u - prev
            if delta < 0:        # 计费周期重置
                delta = u
            if delta < 0:
                delta = 0
            d = datetime.fromtimestamp(r["t"]).date().isoformat()
            daily[d] = daily.get(d, 0.0) + delta
        prev = u
    try:
        end_d = date.fromisoformat(end_iso[:10]) if end_iso else date.today()
    except Exception:
        end_d = date.today()
    if start_iso:
        try:
            span = (end_d - date.fromisoformat(str(start_iso)[:10])).days + 1
            if 1 <= span <= HIST_KEEP_DAYS:
                days = span
        except (TypeError, ValueError):
            pass
    out = []
    for i in range(days - 1, -1, -1):
        d = (end_d - timedelta(days=i)).isoformat()
        out.append({"date": d, "b": round(daily.get(d, 0.0))})
    return out


def prune_history(arr, now_ts):
    """限制 history.json 体积:近 SERIES_DAYS 窗口保留全部读数(柱状图按天求差要用),
    更早的按天降采样(每天只留最后一条),再整体裁掉超过 HIST_KEEP_DAYS 的。"""
    year_cutoff = now_ts - HIST_KEEP_DAYS * 86400
    recent_cutoff = now_ts - (SERIES_DAYS + 3) * 86400
    recent, old = [], {}
    for x in arr:
        t = x.get("t", 0)
        if t < year_cutoff:
            continue
        if t >= recent_cutoff:
            recent.append(x)
        else:
            d = datetime.fromtimestamp(t).date().toordinal()
            if d not in old or t > old[d].get("t", 0):
                old[d] = x
    merged = list(old.values()) + recent
    merged.sort(key=lambda x: x["t"])
    return merged


def record_history(hist, name, used_b, now_ts):
    """追加本次读数并修剪,返回该服务的读数序列。"""
    arr = hist.get(name) or []
    ts = int(now_ts)
    if arr and arr[-1]["t"] > ts:
        return arr  # system clock moved backwards: do not create a false reset
    if arr and arr[-1]["t"] == ts:
        arr = arr[:-1]
    arr = prune_history(arr + [{"t": ts, "u": float(used_b)}], now_ts)
    hist[name] = arr
    return arr


def main():
    load_config()
    hist = load_history()
    now = datetime.now()
    out = {"asOf": now.strftime("%H:%M"), "date": "%d月%d日" % (now.month, now.day),
           "ts": int(now.timestamp())}
    # Separate requests so one failing provider cannot consume every timeout.
    with ThreadPoolExecutor(max_workers=3) as pool:
        results = list(pool.map(provider_result, CONFIG.values()))
    changed = False
    for (name, cfg), r in zip(CONFIG.items(), results):
        r.update(label=cfg.get("label", name), brand=cfg.get("brand", ""), ts=out["ts"])
        if r.get("ok") and r.get("usedB") is not None:
            arr = record_history(hist, name, r["usedB"], out["ts"])
            changed = True
        else:
            arr = hist.get(name) or []
        r["lastSuccessTs"] = arr[-1]["t"] if arr else None
        # Keep the legacy billing-cycle series alongside the rolling 30 days.
        cyc_start, cyc_end = cycle_window(r.get("resetISO"))
        start_iso = (r.get("cycleStartISO") or "")[:10] or (
            cyc_start.isoformat() if cyc_start else None)
        r["heat"] = build_series(arr, None, HEAT_DAYS)
        r["recent"] = r["heat"][-SERIES_DAYS:]
        r["series"] = (build_series(arr, cyc_end.isoformat(), SERIES_DAYS, start_iso)
                       if cyc_end else r["recent"])
        out[name] = r
    if changed:
        save_history(hist)
    print(json.dumps(out, ensure_ascii=False, allow_nan=False))


if __name__ == "__main__":
    run_collector(DATA_DIR, main)
