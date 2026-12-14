# -*- coding: utf-8 -*-
"""expiry_notify.py -- key 到期提醒的多通道派发器（2026-12-14）

设计：
  1. 数据源与额度条同源：tokens/TOKENS.json（status=active* 且 expires_at <= 7 天）
  2. 右侧弹窗由额度条自己负责；本脚本不重复弹窗
  3. 永远发 QQ（PushPlus channel=qq）
  4. 额度条没在跑 -> 追加手机通道：wechat / app（免费）+ sms（收费，可选）
  5. 按日期 + 通道去重，写 tokens/expiry-push-state.json；失败通道不标记，下次补发

用法：
  py -3 expiry_notify.py --dry                 # 只打印计划，不发任何请求
  py -3 expiry_notify.py --send                # 真发
  py -3 expiry_notify.py --send --test         # 发一条测试消息，忽略到期判断

凭证优先级：环境变量 PUSHPLUS_TOKEN > tokens/pushplus-token.txt > wechat-notify.json
（token 只读不打印；不要把 token 写进 git。）
"""
import argparse
import datetime as dt
import io
import json
import os
import subprocess
import sys
import urllib.parse
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
WORKSPACE = r"D:\Backup\Documents\deepseek-harness\default-workspace"
TOKDIR = os.path.join(WORKSPACE, "tokens")
TOKJSON = os.path.join(TOKDIR, "TOKENS.json")
STATE = os.path.join(TOKDIR, "expiry-push-state.json")
TOKEN_FILE = os.path.join(TOKDIR, "pushplus-token.txt")
LEGACY_CFG = r"D:\Backup\Documents\deepseek-harness\TokenMeter\wechat-notify.json"
LOG = r"D:\Backup\Documents\deepseek-harness\TokenMeter\expiry-notify.log"
METER_DIR = r"D:\Backup\Documents\deepseek-harness\TokenMeter"
METER_SCRIPT = "TokenMeter.ps1"

SEND_URL = "https://www.pushplus.plus/send"
QUERY_URL = "https://www.pushplus.plus/api/open/message/sendMessageResult"


def log(msg):
    line = "[%s] %s" % (dt.datetime.now().strftime("%Y-%m-%d %H:%M:%S"), msg)
    with io.open(LOG, "a", encoding="utf-8") as f:
        f.write(line + "\n")
    print(line)


def load_json(path, default=None):
    try:
        raw = open(path, "rb").read().decode("utf-8-sig")
        return json.loads(raw)
    except Exception:
        return default


def token():
    """Never echo the value."""
    v = os.environ.get("PUSHPLUS_TOKEN", "").strip()
    if v:
        return v
    try:
        v = open(TOKEN_FILE, encoding="utf-8-sig").read().strip()
        if v:
            return v
    except Exception:
        pass
    cfg = load_json(LEGACY_CFG, {}) or {}
    return str(cfg.get("pushplus_token") or "").strip()


def meter_running():
    """True when a live TokenMeter.ps1 powershell process exists."""
    ps = (
        "Get-CimInstance Win32_Process -Filter \"Name='powershell.exe'\" | "
        "Where-Object { $_.CommandLine -like '*%s*' } | "
        "Measure-Object | Select-Object -ExpandProperty Count" % METER_SCRIPT
    )
    try:
        out = subprocess.check_output(
            ["powershell", "-NoProfile", "-Command", ps],
            stderr=subprocess.STDOUT, timeout=20)
        return int(out.decode("utf-8", "replace").strip().splitlines()[-1]) > 0
    except Exception as e:
        log("meter_running probe failed (%r); assume NOT running -> phone fallback" % (e,))
        return False


def due_lines():
    tk = load_json(TOKJSON, {}) or {}
    now = dt.datetime.now(dt.timezone.utc).astimezone()
    due = []
    for t in tk.get("tokens", []):
        exp = t.get("expires_at")
        if not exp or not str(t.get("status", "")).startswith("active"):
            continue
        try:
            d = dt.datetime.fromisoformat(str(exp))
        except Exception:
            continue
        if d > now + dt.timedelta(days=7):
            continue
        name = str(t.get("id"))
        prov = str(t.get("provider") or "")
        if prov:
            name = prov.split(" ")[0].split("（")[0].split("(")[0].split(",")[0]
        days = (d - now).total_seconds() / 86400.0
        if days < 0:
            due.append("%s：key 已过期 (%s)" % (name, str(exp)[:10]))
        else:
            due.append("%s：key 还有 %d 天到期 (%s)"
                       % (name, int(-(-days // 1)), str(exp)[:10]))
    return due


def build_message(due):
    msg = "以下 key 快到期了，请提前换新：\n\n" + "\n".join(due) + "\n\n"
    msg += "要换的两处：\n"
    msg += "1. opencode.json → 对应 provider 的 options.apiKey\n"
    msg += "2. tokens/TOKENS.json → 该线路的 expires_at（改成新 key 的 +30 天）\n\n"
    msg += "若该线路已在台账标为 removed，则以台账为准，无需再改。"
    return "ALEN 额度条 · key 到期提醒", msg


def http_post(path, data, timeout=25):
    body = json.dumps(data, ensure_ascii=False).encode("utf-8")
    req = urllib.request.Request(SEND_URL + path, data=body,
                                 headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=timeout) as r:
        return r.status, r.read().decode("utf-8", "replace")


def send(channel, title, content, tok, option=None):
    data = {"token": tok, "title": title, "content": content,
            "template": "markdown", "channel": channel}
    if option:
        data["option"] = option
    try:
        status, body = http_post("", data)
        parsed = load_json_from_text(body) or {}
        code = parsed.get("code")
        short = parsed.get("data")
        ok = status == 200 and code == 200
        log("send %-7s http=%s code=%s short=%s msg=%s"
            % (channel, status, code, short, parsed.get("msg")))
        return ok, short
    except Exception as e:
        log("send %-7s FAILED %r" % (channel, e))
        return False, None


def load_json_from_text(s):
    try:
        return json.loads(s)
    except Exception:
        return None


def result_query(short, tok):
    """PushPlus /send is async; poll once via open API only if configured."""
    return None  # optional: needs access-key; /send code=200 + short is our acceptance


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--dry", action="store_true", help="only show plan")
    ap.add_argument("--send", action="store_true", help="actually send")
    ap.add_argument("--test", action="store_true", help="send a test message")
    ap.add_argument("--sms", action="store_true", help="also send paid SMS channel")
    args = ap.parse_args()
    if not (args.dry or args.send):
        ap.error("use --dry or --send")

    today = dt.date.today().isoformat()
    state = load_json(STATE, {}) or {}
    state.setdefault("days", {})
    day = state["days"].setdefault(today, {"sent": []})
    sent = set(day.get("sent", []))

    if args.test:
        title, body = "ALEN 到期提醒 · 测试", "这是一条来自额度条到期提醒通道的测试消息。"
        channels = ["qq", "wechat", "app"] + (["sms"] if args.sms else [])
    else:
        due = due_lines()
        if not due:
            log("no due key lines, skip")
            return 0
        title, body = build_message(due)
        running = meter_running()
        log("meter_running=%s due_lines=%d" % (running, len(due)))
        channels = ["qq"]
        if not running:
            channels += ["wechat", "app"]
            if args.sms:
                channels += ["sms"]
        else:
            log("desktop popup owned by TokenMeter; phone push skipped by design")

    todo = list(channels) if args.test else [c for c in channels if c not in sent]
    log("channels todo=%s already_sent=%s" % (todo, sorted(sent)))
    if args.dry:
        log("DRY RUN: no request sent")
        return 0
    if not todo:
        log("all channels already sent today, skip")
        return 0

    tok = token()
    if not tok:
        log("NO PUSHPLUS TOKEN: set PUSHPLUS_TOKEN or write tokens/pushplus-token.txt")
        return 2

    for c in todo:
        ok, short = send(c, title, body, tok)
        if ok:
            sent.add(c)
        else:
            log("channel %s not marked sent; will retry next run" % c)

    if not args.test:
        day["sent"] = sorted(sent)
        with io.open(STATE, "w", encoding="utf-8") as f:
            f.write(json.dumps(state, ensure_ascii=False, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
