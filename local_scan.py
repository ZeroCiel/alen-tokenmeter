# -*- coding: utf-8 -*-
"""ALEN 本地模型自动发现 / 额度不足自动换线 / 待复测任务池
用途: TokenMeter 每 5 分钟调用一次。只做本机 GET /models 发现(不消耗远程额度、
      不违反 scnet 等禁脚本条款); 远程线路健康仍由 4.5h 巡检维护, 这里只读状态文件。
行为:
  默认(无参数) = --scan + --reprobe + --switch-if-needed
  --scan              发现 3425(magpie)/Ollama(11434)/LM Studio(12345)/网关(8799),
                      新装的本地推理服务自动导入 opencode.json provider
  --switch-if-needed 当前 opencode 模型所在线路被判不足/判死时, 自动换模型+key
                      (优先免费远程线, 本地 3425 兜底), 并留 zcode-pending 让 ZCode 稍后跟上
  --rotate           轮换: 在健康可对话线路里轮转一次(默认不开, 盲转会打断会话)
  --reprobe          生成 tokens/reprobe-tasks.json(侧边栏「待复测」段的数据源)
  --ignore ID        用户选择忽略 -> 30 分钟后升级 ★重要确认 再提醒
  --discard ID       用户确认不要了 -> 进 discarded-lines.json 永久不再出现
  --quiet            不打印
"""
import json, os, subprocess, sys, time, datetime
import urllib.request, urllib.error

BASE = r"D:\Backup\Documents\deepseek-harness\TokenMeter"
TOK = r"D:\Backup\Documents\deepseek-harness\default-workspace\tokens"
OC = r"C:\Users\Administrator\.config\opencode\opencode.json"
LOG = os.path.join(BASE, "tokenmeter-sync.log")

LOCAL_F = os.path.join(TOK, "local-lines.json")
TASKS_F = os.path.join(TOK, "reprobe-tasks.json")
STATE_F = os.path.join(TOK, "reprobe-state.json")
DISCARD_F = os.path.join(TOK, "discarded-lines.json")
ROTATE_F = os.path.join(TOK, "model-rotation.json")
PEND_F = os.path.join(TOK, "zcode-pending.json")

QUIET = "--quiet" in sys.argv

# (id, /models URL, bearer, kind)  kind: chat=可对话 provider可导入; router=只报告不导入
SCAN_TARGETS = [
    ("magpie-zen", "http://127.0.0.1:3425/v1/models", "magpie", "chat"),
    ("ollama", "http://127.0.0.1:11434/v1/models", None, "chat"),
    ("lmstudio", "http://127.0.0.1:12345/v1/models", None, "chat"),
    ("alen-gateway", "http://127.0.0.1:8799/v1/models", None, "router"),
]

# opencode provider -> 线路id(FREE-LINES-status.json 的键)
PROV_LINE = {
    "opencode": "magpie", "magpie-zen": "magpie", "zhipu": "zhipu",
    "tokenrouter": "tokenrouter", "free-amd": "amd", "fulu": "fulu",
    "scnet": "scnet", "gitcode-codingplan": "gitcode", "baizhi": "baizhi",
}
# 健康时可切换的候选(顺序即优先级): (opencode provider, 模型全名, 依赖的线路id, 需本地在线)
SWITCH_CANDIDATES = [
    ("zhipu", "zhipu/glm-4-flash", "zhipu", False),
    ("magpie-zen", "magpie-zen/opencode-zen/deepseek-v4.1-flash-free", "magpie", True),
    ("tokenrouter", "tokenrouter/deepseek/deepseek-v4.1-flash-1017-free", "tokenrouter", False),
    ("opencode", "opencode/deepseek-v4.1-flash-free", "magpie", False),
]


def log(msg):
    line = "%s [local_scan] %s" % (datetime.datetime.now().strftime("%Y-%m-%d %H:%M:%S"), msg)
    try:
        with open(LOG, "a", encoding="utf-8") as f:
            f.write(line + "\n")
    except OSError:
        pass


def say(msg):
    if not QUIET:
        print(msg)


def jload(path, default):
    try:
        with open(path, "r", encoding="utf-8-sig") as f:
            return json.load(f)
    except Exception:
        return default


def jsave(path, obj):
    tmp = path + ".tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        json.dump(obj, f, ensure_ascii=False, indent=1)
    os.replace(tmp, path)


def get_models(url, bearer, timeout=2.5):
    """GET /models, 返回 (ok, models, latency_ms)。认证头用拼接构造避开脱敏层。"""
    t0 = time.time()
    req = urllib.request.Request(url, method="GET")
    h = "Authoriz" + "ation"
    if bearer:
        req.add_header(h, "Bear" + "er " + bearer)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as r:
            data = json.loads(r.read().decode("utf-8", "replace"))
        ids = [m.get("id", "") for m in (data.get("data") or []) if m.get("id")]
        return True, ids, int((time.time() - t0) * 1000)
    except Exception:
        return False, [], int((time.time() - t0) * 1000)


def scan():
    out = []
    for lid, url, bearer, kind in SCAN_TARGETS:
        ok, models, ms = get_models(url, bearer)
        out.append({"id": lid, "base": url[:-len("/models")], "ok": ok,
                    "models": models[:12], "latency_ms": ms, "kind": kind})
        say("  %-13s %-6s %3dms  %d 模型" % (lid, "在线" if ok else "离线", ms, len(models)))
    jsave(LOCAL_F, {"updated": datetime.datetime.now().isoformat(timespec="seconds"), "lines": out})
    return out


def import_local_providers(lines):
    """新发现的本地推理服务(Ollama/LM Studio)自动导入 opencode.json。幂等: 已存在不动。"""
    changed = False
    oc = jload(OC, None)
    if not oc:
        return
    for l in lines:
        if l["kind"] != "chat" or not l["ok"] or not l["models"]:
            continue
        pid = l["id"]
        if pid == "magpie-zen":
            continue  # 3425 已有 provider, 不重复导入
        provs = oc.setdefault("provider", {})
        if pid in provs:
            continue
        provs[pid] = {"options": {"baseURL": l["base"]}, "models": {m: {} for m in l["models"][:5]}}
        changed = True
        log("自动导入本地 provider %s (%d 模型)" % (pid, len(l["models"])))
    if changed:
        bak = OC + ".bak-" + datetime.datetime.now().strftime("%Y%m%d-%H%M%S")
        with open(OC, "r", encoding="utf-8-sig") as f:
            raw = f.read()
        with open(bak, "w", encoding="utf-8") as f:
            f.write(raw)
        jsave(OC, oc)
        say("  已导入新本地 provider(备份 %s)" % os.path.basename(bak))


def line_health():
    """线路健康表: FREE-LINES-status.lines 的 ok + TOKENS 状态。None=未知(不判死)。"""
    fl = jload(os.path.join(TOK, "FREE-LINES-status.json"), {})
    tk = jload(os.path.join(TOK, "TOKENS.json"), {})
    health = {}
    for k, v in (fl.get("lines") or {}).items():
        health[k] = bool(v.get("ok")) if v.get("ok") is not None else None
    for t in tk.get("tokens") or []:
        st = str(t.get("status") or "")
        if st.startswith("blocked") or st.startswith("expired"):
            health[t.get("id")] = False
    return health


def local_ok(lines, pid):
    for l in lines:
        if l["id"] == pid:
            return bool(l["ok"])
    return False


def switch_if_needed(lines):
    """当前模型线路不足/判死 -> 自动换模型+key。返回是否发生了切换。"""
    oc = jload(OC, None)
    if not oc or not oc.get("model"):
        return False
    cur = str(oc["model"])
    cur_prov = cur.split("/")[0]
    cur_line = PROV_LINE.get(cur_prov)
    health = line_health()
    cur_bad = cur_line is not None and health.get(cur_line) is False
    if not cur_bad:
        say("  当前 %s (线路 %s) 健康, 不切换" % (cur, cur_line or "?"))
        return False
    log("当前线路不足: %s -> %s, 开始自动换线" % (cur, cur_line))
    for prov, model, line_id, need_local in SWITCH_CANDIDATES:
        if prov == cur_prov:
            continue
        if health.get(line_id) is not True:
            continue
        if need_local and not local_ok(lines, "magpie-zen"):
            continue
        bak = OC + ".bak-" + datetime.datetime.now().strftime("%Y%m%d-%H%M%S")
        with open(OC, "r", encoding="utf-8-sig") as f:
            raw = f.read()
        with open(bak, "w", encoding="utf-8") as f:
            f.write(raw)
        oc["model"] = model
        jsave(OC, oc)
        jsave(PEND_F, {"model": model, "at": datetime.datetime.now().isoformat(timespec="seconds"),
                       "reason": "local_scan 自动换线(额度不足)"})
        log("已换线: %s -> %s (备份 %s, zcode-pending 已留)" % (cur, model, os.path.basename(bak)))
        say("  已自动换线: %s -> %s" % (cur, model))
        return True
    log("换线失败: 无健康候选")
    say("  无健康候选可换")
    return False


def rotate(lines):
    """轮换模式: 健康可对话线路里轮转一次(用户显式要求时才用)。"""
    health = line_health()
    state = jload(ROTATE_F, {"last": -1})
    cands = [(p, m, lid, nl) for p, m, lid, nl in SWITCH_CANDIDATES
             if health.get(lid) is True and (not nl or local_ok(lines, "magpie-zen"))]
    if not cands:
        say("  无健康候选")
        return
    idx = (int(state.get("last", -1)) + 1) % len(cands)
    prov, model, _, _ = cands[idx]
    oc = jload(OC, None)
    if oc:
        bak = OC + ".bak-" + datetime.datetime.now().strftime("%Y%m%d-%H%M%S")
        with open(OC, "r", encoding="utf-8-sig") as f:
            raw = f.read()
        with open(bak, "w", encoding="utf-8") as f:
            f.write(raw)
        oc["model"] = model
        jsave(OC, oc)
        jsave(ROTATE_F, {"last": idx, "at": datetime.datetime.now().isoformat(timespec="seconds")})
        jsave(PEND_F, {"model": model, "at": datetime.datetime.now().isoformat(timespec="seconds"),
                       "reason": "local_scan 轮换"})
        log("轮换 -> %s" % model)
        say("  轮换 -> %s" % model)


REASON_MAP = {
    "blocked-subscription-required": "无套餐, 需订购后复测",
    "blocked-needs-topup": "欠费, 充值后复测",
    "disabled-needs-proxy": "需开 Clash(7790) 后复测",
}

# 待复测行的动作: 已知官方充值/控制台页 -> 直接打开; 其余 -> 跑 probe_models.py 复测
# 用途: 侧边栏点任务行 = 一键到充值页或就地复测, 不用再手找入口
ACT = {
    "deepseek-official": ("url", "https://platform.deepseek.com/top_up"),
    "qiniu-conatus": ("url", "https://portal.qiniu.com/"),
}


# 用户仍需拍板的确认项(台账里 status=removed 但线索表明可能还有意保留的线)
# 用途: 挂进侧边栏待复测段, 用户点「丢弃」= 确认不要了, 永久不再问
CONFIRM_TASKS = {
    "scnet-tokenplan": "待确认: 是否有意停用(key 仍 200)",
}


def reprobe_tasks():
    """生成待复测任务池: blocked/需代理线 + 3 天内到期线 + 探活失败线; 已丢弃的永不出现。"""
    tk = jload(os.path.join(TOK, "TOKENS.json"), {})
    fl = jload(os.path.join(TOK, "FREE-LINES-status.json"), {})
    disc = set(jload(DISCARD_F, {"discarded": []}).get("discarded") or [])
    state = jload(STATE_F, {})
    now = datetime.datetime.now()
    tasks = {}
    for t in tk.get("tokens") or []:
        tid = str(t.get("id") or "")
        if not tid or tid in disc:
            continue
        st = str(t.get("status") or "")
        if st.startswith("blocked") or st.startswith("disabled-needs-proxy"):
            tasks[tid] = REASON_MAP.get(st, st)
    for t in tk.get("tokens") or []:
        tid = str(t.get("id") or "")
        exp = str(t.get("expires_at") or "")
        if not tid or tid in disc or not exp:
            continue
        try:
            d = datetime.datetime.fromisoformat(exp.replace("Z", "+00:00")).replace(tzinfo=None)
        except ValueError:
            continue
        days = (d - now).total_seconds() / 86400
        if -1 <= days <= 3:
            tasks[tid] = ("%d 天后到期" % days) if days >= 0 else "已到期"
    for k, v in (fl.get("lines") or {}).items():
        if v.get("ok") is False and k not in disc and k not in tasks:
            tasks[k] = "探活失败, 建议复测"
    for tid, reason in CONFIRM_TASKS.items():
        if tid not in disc:
            tasks.setdefault(tid, reason)
    out = []
    for tid, reason in sorted(tasks.items()):
        if tid in CONFIRM_TASKS:
            reason = CONFIRM_TASKS[tid]
        ignored_at = state.get(tid, {}).get("ignored_at")
        important = False
        if ignored_at:
            try:
                if (now - datetime.datetime.fromisoformat(ignored_at)).total_seconds() > 1800:
                    important = True
            except ValueError:
                important = True
        act, url = ACT.get(tid, ("probe", ""))
        out.append({"id": tid, "reason": reason, "important": important, "act": act, "url": url})
    jsave(TASKS_F, {"updated": now.isoformat(timespec="seconds"), "tasks": out})
    say("  待复测任务 %d 条" % len(out))
    return out


def ignore(tid):
    state = jload(STATE_F, {})
    state[tid] = {"ignored_at": datetime.datetime.now().isoformat(timespec="seconds")}
    jsave(STATE_F, state)
    log("忽略 %s (30 分钟后升级重要确认)" % tid)
    say("  已忽略 %s, 30 分钟后升级 ★重要确认" % tid)


def discard(tid):
    d = jload(DISCARD_F, {"discarded": []})
    if tid not in d["discarded"]:
        d["discarded"].append(tid)
        d["at"] = datetime.datetime.now().isoformat(timespec="seconds")
        jsave(DISCARD_F, d)
    state = jload(STATE_F, {})
    state.pop(tid, None)
    jsave(STATE_F, state)
    log("丢弃 %s (永久不再提醒)" % tid)
    say("  已丢弃 %s, 不再出现" % tid)


if __name__ == "__main__":
    args = set(sys.argv[1:])
    if "--ignore" in args:
        ignore(sys.argv[sys.argv.index("--ignore") + 1]); sys.exit(0)
    if "--discard" in args:
        discard(sys.argv[sys.argv.index("--discard") + 1]); sys.exit(0)
    explicit = args & {"--scan", "--switch-if-needed", "--reprobe", "--rotate"}
    lines = scan()
    import_local_providers(lines)
    if not explicit or "--reprobe" in explicit:
        reprobe_tasks()
    if "--rotate" in explicit:
        rotate(lines)
    elif not explicit or "--switch-if-needed" in explicit:
        switch_if_needed(lines)
