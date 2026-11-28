# -*- coding: utf-8 -*-
"""wechat_push.py — 额度条告警统一推送器（企业微信群机器人 / PushPlus / Server酱 三后端）

用法:
  python wechat_push.py --test            # 发一条测试消息（验证凭证通不通）
  python wechat_push.py --dry             # 只算事件与载荷，不发送
  python wechat_push.py                   # 正常巡检：有新事件才推，同事件当天不重推
  python wechat_push.py --quiet           # 供额度条后台调用（只写日志）

配置: TokenMeter\\wechat-notify.json（凭证也可用环境变量给，优先级 环境变量 > 配置文件）
  {
    "enabled": true,
    "wecom_webhook": "https://qyapi.weixin.qq.com/cgi-bin/webhook/send?key=***",   # 或 "WECOM_WEBHOOK_KEY": "裸 key"
    "pushplus_token": "<token>",
    "serverchan_sendkey": "SCTxxxx",
    "exp_warn_days": 3,
    "daily_digest": true
  }
  环境变量: WECOM_WEBHOOK_KEY / WECOM_WEBHOOK_URL / PUSHPLUS_TOKEN / SERVERCHAN_SENDKEY

事件来源（只读台账，不额外发模型请求）:
  1) 到期预警  TOKENS.json expires_at 剩余 <= exp_warn_days
  2) 线路判死  FREE-LINES-status.json ok true->false（与上次推送状态比）
  3) 鉴权异常  TOKEN-STATUS.json auth 非 ok（401/402/429/removed）
  4) 每日总览  当天第一次运行时汇总可用/不可用线路数

安全: 任何输出与日志都不打印凭证；未配置任何后端时静默跳过（退出码 0）。
"""
import argparse, datetime, json, os, sys, urllib.request, urllib.error

TM = r"D:\Backup\Documents\deepseek-harness\TokenMeter"
TOKDIR = r"D:\Backup\Documents\deepseek-harness\default-workspace\tokens"
CFG_P = os.path.join(TM, "wechat-notify.json")
STATE_P = os.path.join(TM, "wechat-notify-state.json")
LOG_P = os.path.join(TM, "wechat-push.log")


def log(msg, quiet=False):
    line = datetime.datetime.now().strftime("%Y-%m-%d %H:%M:%S ") + msg
    if not quiet:
        print(line)
    try:
        with open(LOG_P, "a", encoding="utf-8") as f:
            f.write(line + "\n")
    except OSError:
        pass


def jload(p, default=None):
    try:
        with open(p, encoding="utf-8-sig") as f:
            return json.load(f)
    except Exception:
        return default


def mask(v):
    v = str(v or "")
    return (v[:6] + "..." + v[-4:]) if len(v) > 12 else ("已设置" if v else "未设置")


def creds():
    cfg = jload(CFG_P, {}) or {}
    out = {}
    url = os.environ.get("WECOM_WEBHOOK_URL") or cfg.get("wecom_webhook") or ""
    key = os.environ.get("WECOM_WEBHOOK_KEY") or ""
    if not url and key:
        url = "https://qyapi.weixin.qq.com/cgi-bin/webhook/send?key=" + key
    out["wecom"] = url if url.startswith("http") else ""
    out["pushplus"] = os.environ.get("PUSHPLUS_TOKEN") or cfg.get("pushplus_token") or ""
    out["serverchan"] = os.environ.get("SERVERCHAN_SENDKEY") or cfg.get("serverchan_sendkey") or ""
    out["exp_warn_days"] = float(cfg.get("exp_warn_days", 3))
    out["daily_digest"] = bool(cfg.get("daily_digest", True))
    out["enabled"] = cfg.get("enabled", True)
    return out


def post(url, payload, timeout=15):
    req = urllib.request.Request(url, data=json.dumps(payload).encode("utf-8"),
                                 headers={"Content-Type": "application/json"})
    try:
        r = urllib.request.urlopen(req, timeout=timeout)
        body = r.read()[:200].decode("utf-8", "replace")
        return r.status, body
    except urllib.error.HTTPError as e:
        return e.code, e.read()[:200].decode("utf-8", "replace")
    except Exception as e:
        return None, str(e)[:120]


def send(text, title="ALEN 额度条", c=None):
    """把同一条内容发到所有已配置的后端。返回 [(后端, 状态, 摘要)]"""
    c = c or creds()
    res = []
    if c["wecom"]:
        s, b = post(c["wecom"], {"msgtype": "markdown", "markdown": {"content": text[:3800]}})
        res.append(("wecom", s, b[:60]))
    if c["pushplus"]:
        s, b = post("http://www.pushplus.plus/send",
                    {"token": c["pushplus"], "title": title, "content": text.replace("\n", "<br>"), "template": "markdown"})
        res.append(("pushplus", s, b[:60]))
    if c["serverchan"]:
        s, b = post("https://sctapi.ftqq.com/%s.send" % c["serverchan"],
                    {"title": title[:60], "desp": text[:3800]})
        res.append(("serverchan", s, b[:60]))
    return res


# ---------------- 事件收集 ----------------
def collect(c, state):
    now = datetime.datetime.now().astimezone()
    today = now.strftime("%Y-%m-%d")
    events = []
    tokens = (jload(os.path.join(TOKDIR, "TOKENS.json"), {}) or {}).get("tokens", [])
    free = jload(os.path.join(TOKDIR, "FREE-LINES-status.json"), {}) or {}
    keys = jload(os.path.join(TOKDIR, "TOKEN-STATUS.json"), {}) or {}
    flines = free.get("lines") or {}
    kmap = {k.get("name"): k for k in (keys.get("keys") or [])}

    ok_cnt = 0
    line_alias = {"moma-deepseek": "moma", "free-amd": "amd", "magpie-zen": "magpie",
                  "opencode-zen-builtin": "magpie", "qiniu-conatus": "qiniu",
                  "scnet-tokenplan": "scnet-tokenplan", "tokenrouter": "tokenrouter",
                  "zhipu": "zhipu", "modelscope": "modelscope", "apinex": "apinex"}
    # 按线路聚合，避免同一条线 auth + dead 各报一次
    per_line = {}

    def add(tid, kind, text):
        cur = per_line.setdefault(tid, {"kinds": [], "text": "", "tid": tid})
        if kind in cur["kinds"]:
            return
        cur["kinds"].append(kind)
        cur["text"] = (cur["text"] + "\n" + text) if cur["text"] else text

    for t in tokens:
        tid = t.get("id")
        if not tid or str(t.get("status", "")).startswith("removed"):
            continue
        name = t.get("provider") or tid
        # 到期预警
        exp = t.get("expires_at")
        if exp:
            try:
                rem = (datetime.datetime.fromisoformat(exp) - now).total_seconds() / 86400.0
                if 0 < rem <= c["exp_warn_days"]:
                    k = "exp:%s:%s" % (tid, today)
                    if k not in state:
                        events.append(("exp", k, "⏰ **%s** 剩 %.1f 天到期（%s）" % (name, rem, exp[:16])))
                elif rem <= 0:
                    k = "expired:%s:%s" % (tid, today)
                    if k not in state:
                        events.append(("expired", k, "❌ **%s** 已到期，需换新 key 或续费" % name))
            except Exception:
                pass
        # 鉴权异常：只报真正需要动手的码（401/402/403/429/5xx）；
        # disabled/removed 是人为禁用态（如等代理、已下架），不算告警
        lk = {"moma-deepseek": "moma", "qiniu-conatus": "qiniu", "openai-gemini": "openai/gemini"}.get(tid, tid)
        ki = kmap.get(lk)
        if ki:
            au = str(ki.get("auth", "ok")).lower()
            if au not in ("ok", "true", "200", "disabled", "removed", "none", "") and not au.startswith("disabled"):
                k = "auth:%s:%s:%s" % (tid, au, today)
                if k not in state:
                    add(tid, "auth", "🔐 **%s** 鉴权异常 %s｜%s" % (name, ki.get("auth"), str(ki.get("note", ""))[:60]))
        # 线路判死（探活 false）
        fk = line_alias.get(tid, tid)
        li = flines.get(fk)
        if li:
            if li.get("ok"):
                ok_cnt += 1
            else:
                k = "dead:%s:%s" % (tid, today)
                if k not in state and state.get("lineok:" + str(tid)) is not False:
                    add(tid, "dead", "🛑 **%s** 探活失败｜%s" % (name, str(li.get("note", ""))[:70]))
                state["lineok:" + str(tid)] = False
        else:
            state.setdefault("lineok:" + str(tid), None)

    for tid, e in per_line.items():
        key = "%s:%s:%s" % ("+".join(e["kinds"]), tid, today)
        if key not in state:
            events.append(("line", key, e["text"]))

    if c["daily_digest"] and state.get("digest") != today:
        total = len([t for t in tokens if not str(t.get("status", "")).startswith("removed")])
        events.append(("digest", "digest:" + today,
                       "📊 今日线路总览：%d/%d 可用｜推荐序 %s" % (ok_cnt, total, " → ".join(free.get("recommended_order") or []))))
        state["digest"] = today
    return events


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--test", action="store_true")
    ap.add_argument("--dry", action="store_true")
    ap.add_argument("--quiet", action="store_true")
    args = ap.parse_args()

    c = creds()
    backends = [n for n in ("wecom", "pushplus", "serverchan") if c.get(n)]
    if not c["enabled"]:
        log("wechat-notify.json enabled=false，跳过", args.quiet)
        return 0
    if not backends and not args.dry:
        log("未配置任何推送后端（wecom/pushplus/serverchan 都空），跳过。凭证写入 %s" % CFG_P, args.quiet)
        return 0
    if backends:
        log("已配置后端: " + ", ".join("%s[%s]" % (b, mask(c[b])) for b in backends), args.quiet)
    else:
        log("DRY 模式：暂无后端，只算事件不发送", args.quiet)

    if args.test:
        txt = "**ALEN 额度条 测试消息**\n> 时间 %s\n> 后端 %s\n\n收到即表示通道可用。" % (
            datetime.datetime.now().strftime("%Y-%m-%d %H:%M:%S"), "/".join(backends))
        if args.dry:
            print(txt)
            return 0
        for name, st, body in send(txt, "ALEN 额度条测试", c):
            log("  %s -> %s %s" % (name, st, body), args.quiet)
        return 0

    state = jload(STATE_P, {}) or {}
    events = collect(c, state)
    fresh = [e for e in events if e[1] not in state]
    if not fresh:
        log("无新事件，不推送", args.quiet)
        return 0
    body = "\n\n".join(e[2] for e in fresh)
    title = "ALEN 额度条告警（%d 条）" % len(fresh)
    log("新事件 %d 条:\n%s" % (len(fresh), body), args.quiet)
    if args.dry:
        log("DRY: 未发送", args.quiet)
        return 0
    for name, st, resp in send(body, title, c):
        log("  %s -> %s %s" % (name, st, resp), args.quiet)
        if st == 200:
            for e in fresh:
                state[e[1]] = datetime.datetime.now().isoformat(timespec="seconds")
    with open(STATE_P, "w", encoding="utf-8") as f:
        json.dump(state, f, ensure_ascii=False, indent=2)
    return 0


if __name__ == "__main__":
    sys.exit(main())
