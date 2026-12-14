// ALEN 额度条 · 网页版 (web_meter.mjs)
// 用途: 把桌面额度条的同一批台账数据搬到浏览器里看(手机同网也能开), 并提供
//       待复测任务的 复测/忽略/丢弃/充值 四个动作。
// 启动: node web_meter.mjs [--port 8801] [--host 0.0.0.0]
// 安全: 默认监听 0.0.0.0(手机同网只看); 写操作(忽略/丢弃/复测)仅允许本机 127.0.0.1 发起。
import fs from "node:fs";
import http from "node:http";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { execFile, spawn } from "node:child_process";

// ================= 网关(原 gateway.mjs 合并进来) =================
// 用途: 台账驱动选线 + 真流式 + 失败即切 + 冷却表, 单独监听 8799, 与网页 8801 同进程。
// 线路来源(不硬编码): opencode.json 现存 provider / FREE-LINES-status.json / TOKENS.json
// 策略: AMD 只 GET 不对话; scnet/gitcode/baizhi 属"仅交互式/本地daemon", 不进网关(违约风险)。

const BASE = "D:/Backup/Documents/deepseek-harness/TokenMeter";
const TOK = "D:/Backup/Documents/deepseek-harness/default-workspace/tokens";
const METER_DIR = path.dirname(fileURLToPath(import.meta.url));   // models-origin.md lives here
const py = (f) => path.join(BASE, f);

const OC_CFG = "C:/Users/Administrator/.config/opencode/opencode.json";
const GATEWAY_PORT = 8799;
const GATEWAY_COOLDOWN = BASE + "/gateway-cooldown.json";
const GATEWAY_LOG = BASE + "/gateway.log";

// ---- shared UI tokens (ui-tokens.json) : single source for color + geometry ----
const UI = jread(path.join(BASE, "ui-tokens.json"), { color: {}, geometry: {}, typography: {}, web: {} });
const CSS_VARS = Object.entries(UI.color || {})
  .filter(([k]) => !k.startsWith("_"))
  .map(([k, v]) => `  --${k}: ${Array.isArray(v) ? `rgb(${v.join(",")})` : v};`)
  .join("\n");

const argv = process.argv.slice(2);
const argOf = (k, d) => { const i = argv.indexOf(k); return i >= 0 ? argv[i + 1] : d; };
const PORT = Number(argOf("--port", "8801"));
const HOST = argOf("--host", "0.0.0.0");

function jread(p, d) {
  try { return JSON.parse(fs.readFileSync(p, "utf8").replace(/^\uFEFF/, "")); } catch { return d; }
}

// token id -> FREE-LINES 线路 id 的别名表（两边历史命名不一致）
const ALIAS = {
  "moma-deepseek": "moma", "magpie-zen": "magpie", "qiniu-conatus": "qiniu",
  "deepseek-official": "deepseek-official", "apinex": "apinex",
};

// Progress fraction, same rule as desktop TokenMeter.ps1:
//   active+expiry -> clamp(remainHours / 24, 0.03, 1.0)
//   bad / expired -> 0.04 (desktop uses 0.03~0.04 flat stubs)
//   warn          -> 0.5 (desktop hardcodes 0.5 for "disabled"/"pending key" states)
function fracOf(r) {
  const bad = 0.04;
  // per-line overrides that mirror desktop TokenMeter.ps1 hardcoded stubs
  if (r.id === "apinex") return 0.3;                                  // desktop L1935
  if (r.id === "scnet-maas" && r.cls === "bad") return 0.5;           // desktop L1931 pending key
  if (r.id === "free-amd") {                                          // desktop L1938-1941 daily reset
    const t = new Date(); t.setHours(24, 0, 0, 0);
    const remH = (t.getTime() - Date.now()) / 3600000;
    return Math.max(0.03, Math.min(1.0, remH / 24));
  }
  if (r.expires_at) {
    const end = new Date(r.expires_at).getTime();
    const ms = end - Date.now();
    if (isFinite(ms)) {
      if (ms <= 0) return 0.03;   // desktop: expired -> 0.03
      // window start from ui-tokens.expiryWindow, else now (frac -> 1.0)
      const ws = (UI.expiryWindow || {})[r.id];
      const start = ws ? new Date(ws).getTime() : Date.now();
      const total = end - start;
      if (!isFinite(total) || total <= 0) return 1.0;
      return Math.max(0.03, Math.min(1.0, ms / total));
    }
  }
  if (r.cls === "bad") return bad;
  if (r.cls === "warn") return 0.5;
  return 1.0;   // no expiry on record -> full bar (desktop default $frac=1.0)
}

// Model rows shown when a line is expanded. Mirrors desktop New-ModelRow (TokenMeter.ps1 L2144-2173):
// only usable models are listed; right column is a short phrase, bar is 0.02..1.0.
const SLUG = { 'autoclaw':'autoclaw','zcode-context':'zcode-context','zhipu':'zhipu','magpie-zen':'magpie',
  'opencode-zen-builtin':'opencode-zen','free-amd':'amd','modelscope':'modelscope','moma-deepseek':'moma',
  'qiniu-conatus':'qiniu','deepseek-official':'deepseek-official','groq':'groq','openai-gemini':'openai-gemini',
  'scnet-token-plan':'scnet','scnet-maas':'scnet','scnet-tokenplan':'scnet','gitcode-codingplan':'gitcode',
  'baizhi':'baizhi','tokenrouter':'tokenrouter','apinex':'apinex','fulu':'fulu','ruizhixiong':'ruizhixiong' };
// purpose: map a line id to its section in models-origin.md (the same file the desktop bar opens); unknown -> whole doc
function originUrl(id, sec){ return '/origin?id=' + encodeURIComponent(id || '') + '&sec=' + encodeURIComponent(sec || 'top'); }
function slugOf(id){ return SLUG[String(id).replace(/^rm:/, '')] || 'top'; }
function modelRows(t, provOk, allProbeRed) {
  const out = [];
  for (const raw of t.models || []) {
    // TOKENS.json stores models either as "provider/model" strings or as objects with name/quota/probe
    const m = typeof raw === "string" ? { name: raw } : (raw || {});
    let usable = provOk;
    if (m.usable !== undefined && m.usable !== null) usable = usable && !!m.usable;
    if (allProbeRed) usable = false;
    if (!usable) continue;
    const q = m.quota || null;
    const unit = q && q.unit ? String(q.unit) : "";
    let right = "共享池", mfrac = 1.0, mcls = "ok";
    if (unit === "credits") right = "积分";
    else if (unit === "free") right = "免费";
    else if (q && Number(q.total) > 0) {
      const rem = q.remaining === undefined || q.remaining === null ? 0 : Number(q.remaining);
      mfrac = Math.max(0.02, Math.min(1.0, rem / Number(q.total)));
      if (rem <= 0) { right = "已用完"; mcls = "bad"; mfrac = 0.02; }
      else {
        right = "剩" + fmtNum(rem);
        if (mfrac <= 0.12) mcls = "bad";
        else if (mfrac <= 0.3) mcls = "warn";
      }
    }
    const short = shortName(String(m.name || ""));
    const tip = [String(m.name || "")];
    if (m.tier) tip.push("档位: " + m.tier);
    if (m.note) tip.push(String(m.note));
    if (m.probe && m.probe.at) {
      tip.push(m.probe.ok ? `探活: ${m.probe.at} OK ${m.probe.ms}ms`
                          : `探活: ${m.probe.at} 失败 [${m.probe.status}] ${m.probe.error || ""}`);
    }
    out.push({ name: short, right, frac: mfrac, cls: mcls, tip: tip.join("\n"), org: String(t.id || "") + "|" + String(m.name || "") });
  }
  return out;
}

function shortName(s) {
  const i = s.lastIndexOf("/");
  if (i > 0 && i <= 26) s = s.slice(i + 1);
  if (s.length > 34) s = s.slice(0, 33) + "\u2026";
  return s;
}

function fmtNum(n) {
  if (!isFinite(n)) return "?";
  if (n >= 1e6) return (n / 1e6).toFixed(1).replace(/\.0$/, "") + "M";
  if (n >= 1e3) return (n / 1e3).toFixed(1).replace(/\.0$/, "") + "k";
  return String(Math.round(n * 100) / 100);
}

// ---------------- 网关: 状态与路由 ----------------
const GW_NO_CHAT = new Set(["free-amd"]);                              // 每日 1 积分, 只准 GET
const GW_TOSS = new Set(["scnet", "gitcode-codingplan", "baizhi"]);   // 仅交互式/本地 daemon, 禁脚本调用
const GW_BAD = /^(removed|blocked|disabled|not-purchased|expired)/;
const GW_HDR = "Auth" + "orization";                                  // 拼接构造, 避免密钥脱敏改写字面量
const GW_SCHEME = "Bear" + "er ";
let gwCooldown = {};
try { gwCooldown = JSON.parse(fs.readFileSync(GATEWAY_COOLDOWN, "utf8")) || {}; } catch { gwCooldown = {}; }

function gwLog(m) {
  try { fs.appendFileSync(GATEWAY_LOG, `${new Date().toISOString()} ${m}\n`); } catch {}
}
function gwSaveCooldown() {
  try { fs.writeFileSync(GATEWAY_COOLDOWN, JSON.stringify(gwCooldown, null, 2)); } catch {}
}

// 本地 Magpie 网关(3425): opencode.json 已改走内置 zen 入口, 但它是 OpenAI 兼容且可对话, 直接挂为内置线路
const GW_EXTRA = [
  {
    pid: "magpie-zen", line: "magpie-zen", base: "http://127.0.0.1:3425/v1", key: "magpie",
    models: ["opencode-zen/deepseek-v4.1-flash-free", "opencode-zen/glm-5.3-flash-free", "opencode-zen/mimo-v2.6-flash-free"],
    ids: [
      { key: "opencode-zen/deepseek-v4.1-flash-free", id: "opencode-zen/deepseek-v4.1-flash-free" },
      { key: "opencode-zen/glm-5.3-flash-free", id: "opencode-zen/glm-5.3-flash-free" },
      { key: "opencode-zen/mimo-v2.6-flash-free", id: "opencode-zen/mimo-v2.6-flash-free" },
    ],
    rank: 1, live: null,
  },
  // 2026-12-14: opencode zen 免费线 (无 baseURL/key, 走本机 CLI)。
  // 用途: 移动Claw/网页/OpenAI 兼容客户端选 opencode/<model> 时, 用 `opencode run` 执行,
  //       只负责跑命令与应答, 不承担复杂调度思考; 消耗 zen 免费额度。
  {
    pid: "opencode", line: "opencode", kind: "cli", base: "", key: "",
    models: ["deepseek-v4.1-flash-free", "hy4-flash-free", "big-pickle", "flint-40b-free",
             "iceman-free", "mimo-v2.6-flash-free", "nemotron-3.5-lightning-free", "nemotron-3.5-super-vl-free"],
    ids: [
      { key: "deepseek-v4.1-flash-free", id: "opencode/deepseek-v4.1-flash-free" },
      { key: "hy4-flash-free", id: "opencode/hy4-flash-free" },
      { key: "big-pickle", id: "opencode/big-pickle" },
      { key: "flint-40b-free", id: "opencode/flint-40b-free" },
      { key: "iceman-free", id: "opencode/iceman-free" },
      { key: "mimo-v2.6-flash-free", id: "opencode/mimo-v2.6-flash-free" },
      { key: "nemotron-3.5-lightning-free", id: "opencode/nemotron-3.5-lightning-free" },
      { key: "nemotron-3.5-super-vl-free", id: "opencode/nemotron-3.5-super-vl-free" },
    ],
    rank: 0, live: null,
  },
];

// 台账 -> 可对话线路(含 key)
function gwLines() {
  const oc = jread(OC_CFG, { provider: {} }) || { provider: {} };
  const tk = jread(path.join(TOK, "TOKENS.json"), { tokens: [] }) || { tokens: [] };
  const fl = jread(path.join(TOK, "FREE-LINES-status.json"), {}) || {};
  const byProv = new Map();
  const ACT = /^(active|usable|limited)/;
  for (const t of tk.tokens || []) {
    const pid = t && t.opencode_provider;
    if (!pid) continue;
    const prev = byProv.get(pid);
    if (!prev || (ACT.test(String(t.status || "")) && !ACT.test(String(prev.status || "")))) byProv.set(pid, t);
  }
  const order = new Map();
  (Array.isArray(fl.recommended_order) ? fl.recommended_order : []).forEach((l, i) => order.set(l, i));
  const alias = { amd: "free-amd", magpie: "opencode-zen-builtin", moma: "moma-deepseek", qiniu: "qiniu-conatus" };

  const out = [];
  for (const [pid, entry] of Object.entries(oc.provider || {})) {
    if ((oc.disabled_providers || []).includes(pid)) continue;
    if (GW_NO_CHAT.has(pid) || GW_TOSS.has(pid)) continue;
    const base = entry && entry.options ? entry.options.baseURL : null;
    if (!base) continue;                                  // 内置 provider 无 base, 不能路由
    let key = (entry.options && entry.options.apiKey) || "";
    const m = String(key).match(/^\{env:(\w+)\}$/);
    if (m) key = process.env[m[1]] || "";
    const t = byProv.get(pid);
    const lineId = (t && t.id) || pid;
    if (t && GW_BAD.test(String(t.status || ""))) continue;
    if (t && t.expires_at && Date.parse(t.expires_at) <= Date.now()) continue;
    const okv = (fl.lines || {})[Object.keys(alias).find(k => alias[k] === lineId) || lineId];
    const models = Object.keys((entry && entry.models) || {});
    if (!models.length) continue;
    const rk = order.has(lineId) ? order.get(lineId) : (order.has(pid) ? order.get(pid) : 900);
    out.push({
      pid, line: lineId, base: String(base).replace(/\/+$/, ""), key, models,
      ids: models.map(k => ({ key: k, id: (entry.models[k] && entry.models[k].id) || k, textOnly: gwIsTextOnlyModel(k) })),
      rank: rk, live: okv ? !!okv.ok : null,
      textOnly: PURE_TEXT_LINES.has(pid) || models.every(gwIsTextOnlyModel),
    });
  }
  return out.concat(GW_EXTRA).sort((a, b) => a.rank - b.rank);
}

// 模型能力表：只收纯文本 content 的模型/线路（与 gateway.mjs 保持一致）。
// 依据：zhipu/glm-4-flash 等带图会话会回「messages.content.type 参数非法，取值范围 ['text']」。
// 用途：让网关在轮到纯文本线时把数组 content 压平成字符串，而不是直接报错。
const PURE_TEXT_LINES = new Set([]); // 线路级纯文本改由 registry 的 vision 字段判定（逐模型更准）
const PURE_TEXT_MODELS = new Set([
  "glm-4-flash", "GLM-5.3-Flash", "glm5.3-flash", "glm-5.3-flash", "glm-5.2", "glm-4.7", "glm-4.5-air", "qwen-flash",
  "DeepSeek-V4.1-Flash", "DeepSeek-V4-Flash", "Hy4-flash", "Qwen3.8-27B", "Gemma-4-31B-IT",
]);
function gwIsTextOnlyModel(key) {
  const k = String(key || "");
  return PURE_TEXT_MODELS.has(k) || PURE_TEXT_MODELS.has(k.split("/").pop());
}

// 把视觉数组 content 压平成字符串；图片类 part 丢弃并计数。
function gwFlattenContent(body) {
  if (!body || !Array.isArray(body.messages)) return { body, dropped: 0 };
  let dropped = 0;
  const messages = body.messages.map((m) => {
    if (!m || !Array.isArray(m.content)) return m;
    const texts = [];
    for (const p of m.content) {
      if (typeof p === "string") texts.push(p);
      else if (p && p.type === "text" && typeof p.text === "string") texts.push(p.text);
      else if (p && (p.type === "image_url" || p.type === "image" || p.type === "input_image")) dropped += 1;
    }
    const joined = texts.join("\n").trim() || "（本条只含图片，已丢弃）";
    return { ...m, content: joined };
  });
  return { body: { ...body, messages }, dropped };
}

function gwPickOrder(pinnedLine) {
  const L = gwLines();
  if (pinnedLine && pinnedLine !== "auto") {
    // 钉了不在表里的线: 直接空结果 -> 404, 不能把它的模型名发给别的线(否则打 400 还会误封线)
    return L.filter(l => l.pid === pinnedLine || l.line === pinnedLine);
  }
  const now = Date.now();
  return L.filter(l => { const c = gwCooldown[l.line]; return !c || c.until <= now; })
    .concat(L.filter(l => gwCooldown[l.line] && gwCooldown[l.line].until > now)); // 冷却线排最后兜底
}

function gwCooldownFor(line, status, err) {
  const now = Date.now();
  let until = now + 5 * 60000;
  if (status === 429) until = now + Math.min(6 * 3600000, 3600000 * 6);
  if (status === 401 || status === 402 || /subscription|billing|insufficient/i.test(String(err || ""))) until = now + 6 * 3600000;
  gwCooldown[line] = { until, status: status || 0, reason: String(err || "").slice(0, 120), at: now };
  gwSaveCooldown();
}

// ---- opencode CLI 线路执行: 用途=让网关把 opencode/<model> 交给本机 opencode 跑, 取用 zen 免费额度 ----
// 说明: opencode 无 HTTP baseURL/key, 只能经 CLI; 仅执行应答, 不做多步复杂思考(复杂任务仍走别的线)。
//       --pure 关掉上下文注入; timeout 60s; 输出取最后一段非空文本作 reply。
const OC_CLI_TIMEOUT = 90000;
// Windows 上 PATH 里通常只有 opencode.ps1, execFile 不认; 直接定位真正的 exe
const OC_CLI_BIN = [
  process.env.OPENCODE_BIN,
  "C:/Users/Administrator/AppData/Roaming/npm/node_modules/opencode-ai/bin/opencode.exe",
  "C:/Users/Administrator/AppData/Roaming/npm/opencode.cmd",
].filter((x) => x && fs.existsSync(x))[0] || "opencode";
// cwd 必须避开 TokenMeter 项目目录: 在项目里 opencode 会扫 AGENTS.md/插件, 冷启动 60s+ 超时
const OC_CLI_CWD = fs.existsSync("D:/Backup/Documents/deepseek-harness/default-workspace")
  ? "D:/Backup/Documents/deepseek-harness/default-workspace" : BASE;
function gwRunOpencode(modelId, text) {
  return new Promise((resolve) => {
    const t0 = Date.now();
    const mc = String(modelId || "").replace(/^opencode\//, "") || "deepseek-v4.1-flash-free";
    // 用 spawn 不用 execFile: opencode.exe 是 Bun 单文件二进制, execFile 的管道下会挂死到超时
    let out = "", err = "", done = false;
    const finish = (r) => { if (done) return; done = true; clearTimeout(tm); resolve(r); };
    let child;
    try {
      child = spawn(OC_CLI_BIN, ["run", "--pure", "-m", "opencode/" + mc, String(text || "")],
        { cwd: OC_CLI_CWD, windowsHide: true, stdio: ["ignore", "pipe", "pipe"] });
    } catch (e) {
      return resolve({ ok: false, ms: Date.now() - t0, model: "opencode/" + mc, error: e.message, reply: "" });
    }
    const tm = setTimeout(() => {
      try { child.kill("SIGKILL"); } catch {}
      finish({ ok: false, ms: Date.now() - t0, model: "opencode/" + mc,
        error: "超时 " + OC_CLI_TIMEOUT + "ms" + (out ? " (有部分输出)" : ""), reply: "" });
    }, OC_CLI_TIMEOUT);
    child.stdout.on("data", (d) => { if (out.length < 262144) out += d; });
    child.stderr.on("data", (d) => { if (err.length < 65536) err += d; });
    child.on("error", (e) => finish({ ok: false, ms: Date.now() - t0, model: "opencode/" + mc, error: e.message, reply: "" }));
    child.on("close", () => {
      const strip = (x) => String(x).replace(/\x1b\[[0-9;]*m/g, "");
      const reply = strip(out).split(/\r?\n/).map((x) => x.trim())
        .filter((x) => x && !/^>\s*build\b/.test(x)).pop() || "";
      const ms = Date.now() - t0;
      if (!reply) {
        return finish({ ok: false, ms, model: "opencode/" + mc,
          error: strip(err).trim().slice(0, 300) || "无输出", reply: "" });
      }
      finish({ ok: true, ms, model: "opencode/" + mc, reply: reply.slice(0, 2000) });
    });
  });
}

function gwHealth() {
  const now = Date.now();
  return {
    ok: true,
    lines: gwLines().map(l => ({ pid: l.pid, line: l.line, rank: l.rank, live: l.live, models: l.models.length })),
    cooldown: Object.fromEntries(Object.entries(gwCooldown)
      .filter(([, v]) => v.until > now)
      .map(([k, v]) => [k, { until: new Date(v.until).toISOString(), status: v.status, reason: v.reason }])),
  };
}

function state() {
  const tk = jread(path.join(TOK, "TOKENS.json"), { tokens: [] });
  const fl = jread(path.join(TOK, "FREE-LINES-status.json"), { lines: {} });
  const tasks = jread(path.join(TOK, "reprobe-tasks.json"), { tasks: [] });
  const local = jread(path.join(TOK, "local-lines.json"), { lines: [] });
  const now = Date.now();

  const rows = [];
  for (const t of tk.tokens || []) {
    const id = String(t.id || "");
    const live = (fl.lines || {})[id] || (fl.lines || {})[ALIAS[id]] || null;
    const st = String(t.status || "");
    const bad = /^(blocked|removed|disabled|not-purchased|expired)/.test(st);
    let expText = "", days = null;
    if (t.expires_at) {
      const d = Date.parse(t.expires_at);
      if (Number.isFinite(d)) {
        days = Math.floor((d - now) / 86400000);
        expText = days >= 0 ? `${days} 天后到期` : `已到期 ${-days} 天`;
      }
    }
    let cls = "unk";
    if (bad) cls = "bad";
    else if (live && live.ok === false) cls = "bad";
    else if (days !== null && days <= 3) cls = "warn";
    else if (live && live.ok === true) cls = "ok";
    else if (st.startsWith("active") || st.startsWith("usable") || st.startsWith("limited")) cls = "ok";
    rows.push({
      id, name: t.provider || id, status: st, cls,
      latency: live && live.latency_ms ? live.latency_ms : null,
      expire: expText, expires_at: t.expires_at || "",
      models: (t.models || []).length, base: t.base_url || "",
      note: live && live.note ? live.note : "",
    });
    rows[rows.length - 1].frac = fracOf(rows[rows.length - 1]);
    rows[rows.length - 1].mdl = modelRows(t, cls !== "bad", cls === "bad");
  }
  const order = { bad: 2, warn: 1, unk: 1, ok: 0 };
  rows.sort((a, b) => order[a.cls] - order[b.cls] || (a.latency || 9e9) - (b.latency || 9e9));

  // 2026-12-13 与桌面额度条同口径: 主条最多 maxRows(默认 6) 行; 断线/需付费(bad)不进主条,
  // 沉到底部折叠段(dedicated dead), 页面开关「显示断线/需付费」决定是否展开。
  const mcfg = jread(path.join(TOK, "meter-settings.json"), { showDead: true, maxRows: 6 });
  const maxRows = Math.max(3, Math.min(30, Number(mcfg.maxRows) || 6));
  const headRows = rows.filter(r => r.cls !== "bad").slice(0, maxRows);
  const overflowRows = rows.filter(r => r.cls !== "bad").slice(maxRows);
  const deadRows = rows.filter(r => r.cls === "bad");

  return {
    updated: new Date().toLocaleString("zh-CN", { hour12: false }),
    counts: {
      total: rows.length,
      ok: rows.filter(r => r.cls === "ok").length,
      warn: rows.filter(r => r.cls === "warn").length,
      bad: rows.filter(r => r.cls === "bad").length,
    },
    rows: headRows, overflow: overflowRows, dead: deadRows, maxRows, showDead: mcfg.showDead !== false,
    tasks: (tasks.tasks || []),
    local: (local.lines || []),
    recommended: fl.recommended_order || [],
  };
}

function run(task) {
  const child = execFile("python", task, { cwd: BASE, windowsHide: true }, () => {});
  child.unref?.();
}

// 用途: 网页版已下线时的落地页, 只指向仍然在跑的 8799 网关。
const WEB_RETIRED = `<!doctype html><html lang="zh-CN"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1"><title>ALEN 额度条 · 网页版已下线</title>
<style>body{background:#16181d;color:#e8e8e8;font:14px/1.7 "Microsoft YaHei UI",sans-serif;
margin:0;display:flex;min-height:100vh;align-items:center;justify-content:center}
.card{max-width:460px;padding:26px 28px;background:#232730;border:1px solid #2c313b;border-radius:8px}
h1{font-size:15px;margin:0 0 10px;font-weight:600;color:#7c9cff}
p{margin:6px 0;color:#9aa0a8;font-size:13px}
code{background:#1a1d24;padding:1px 5px;border-radius:3px;color:#3ddc84;font-size:12px}
</style></head><body><div class="card">
<h1>网页版额度条已下线</h1>
<p>桌面面板仍是唯一定稿界面（工作台已并进面板）。</p>
<p>本端口只保留网关 API，供程序调用：</p>
<p><code>POST /api/gateway/chat</code> · 网关在 <code>127.0.0.1:8799/v1</code></p>
<p>移动端请直连 8799 的 OpenAI 兼容接口，不再走网页。</p>
</div></body></html>`;

const PAGE = `<!doctype html><html lang="zh-CN"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>ALEN 额度条 · 网页版</title>
<style>
:root{
${CSS_VARS}
  --blue:#7c9cff;
  --card:var(--cardBg);--line:var(--cardBrd);
  --radius:6px;
  --gap:4px;
  --rowH:30px;
  --maxW:620px;
  --barMin:72px;
}
*{box-sizing:border-box}
body{margin:0;background:var(--bg);color:var(--txt);font:14px/1.5 "Microsoft YaHei UI",system-ui,sans-serif;padding:12px 8px;max-width:var(--maxW);margin:0 auto}
h1{font-size:16px;margin:0 0 2px;letter-spacing:.5px}
.sub{color:var(--dim);font-size:12px;margin-bottom:14px}
.badges{display:flex;gap:8px;margin-bottom:16px;flex-wrap:wrap}
.b{background:var(--cardBg);border:1px solid var(--cardBrd);border-radius:var(--radius);padding:5px 10px;font-size:12px}
.b i{font-style:normal;font-weight:700;margin-left:4px}
h2{font-size:13px;color:var(--dim);font-weight:600;margin:18px 0 8px;letter-spacing:.5px}
.row{position:relative;display:flex;align-items:center;gap:8px;background:var(--cardBg);border:1px solid var(--cardBrd);border-radius:var(--radius);min-height:var(--rowH);padding:6px 10px 6px 14px;margin-bottom:var(--gap)}
.row::before{content:"";position:absolute;left:3px;top:50%;transform:translateY(-50%);width:3px;height:calc(var(--rowH) - 12px);min-height:10px;border-radius:2px;background:var(--gray)}
.dot{width:9px;height:9px;border-radius:50%;flex:0 0 auto}
.ok .dot{background:var(--green)} .warn .dot{background:var(--yellow)} .bad .dot{background:var(--red)} .unk .dot{background:var(--gray)}
.ok::before{background:var(--green)} .warn::before{background:var(--yellow)} .bad::before{background:var(--red)}
.nm{font-weight:600;min-width:0;flex:0 1 auto;max-width:42%;overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
.nm .pill{display:none}
.car{flex:0 0 auto;width:10px;color:var(--dim);font-size:10px;text-align:center;-webkit-user-select:none;user-select:none}
.row.has{cursor:pointer}
.row.has .car{color:var(--txt)}
.mdls{display:none;margin:-2px 0 var(--gap) 24px}
.mdls.on{display:block}
.mdl{display:flex;align-items:center;gap:6px;background:var(--mrow);border:1px solid var(--mrowBrd);border-radius:4px;min-height:22px;padding:3px 8px;margin-top:2px;font-size:12px}
.mdl .mnm{min-width:0;flex:0 1 auto;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;color:var(--txt)}
.mdl .mbar{position:relative;flex:1 1 auto;min-width:40px;height:6px;border-radius:99px;background:var(--barSlot);border:1px solid var(--barEdge);overflow:hidden}
.mdl .mbar b{display:block;height:100%;border-radius:99px;background:var(--green);min-width:6px}
.mdl.warn .mbar b{background:var(--yellow)}
.mdl.bad .mbar b{background:var(--red)}
.org{color:#66c0f4;font-size:12px;text-decoration:none;flex:0 0 auto;padding:0 3px;opacity:.85}
.org:hover{opacity:1;text-decoration:underline}
.lineorg{font-size:11px;margin-left:4px}
.mdl .mrt{color:var(--dim);font-size:11px;text-align:right;white-space:nowrap;flex:0 0 auto}
@media(max-width:520px){.mdls{margin-left:12px}.mdl{gap:4px}.mdl .mnm{max-width:38%}}
@media(min-width:560px){.nm .pill{display:inline-block}}
.meta{color:var(--dim);font-size:12px;margin-left:auto;text-align:right;white-space:nowrap}
.bar{position:relative;flex:1 1 auto;min-width:var(--barMin);height:var(--barH,8px);border-radius:99px;background:var(--barSlot);border:1px solid var(--barEdge);overflow:hidden}
.bar b{display:block;height:100%;border-radius:99px;background:var(--gray);min-width:var(--barH,8px)}
.bar b::after{content:"";display:block;height:4px;margin:1px 2px 0;border-radius:99px;background:var(--barGloss);opacity:.35}
.ok .bar b{background:var(--green)} .warn .bar b{background:var(--yellow)} .bad .bar b{background:var(--red)}
.pill{font-size:11px;border:1px solid var(--line);border-radius:99px;padding:1px 7px;color:var(--dim);margin-left:6px}
.task{background:var(--cardBg);border:1px solid var(--cardBrd);border-radius:var(--radius);padding:8px 10px;margin-bottom:var(--gap)}
.task.imp{border-color:#6b4a12;background:#241d10}
.thead{display:flex;align-items:center;gap:8px}
.tname{font-weight:600;color:var(--yellow)}
.treason{color:var(--dim);font-size:12px}
.btns{display:flex;gap:6px;margin-left:auto}
button{background:#232833;color:var(--dim);border:1px solid var(--line);border-radius:6px;font-size:12px;padding:4px 9px;cursor:pointer}
button:hover{color:var(--txt);border-color:#3a4150}
button.warn{background:#3a2a12;color:var(--yellow);border-color:#59401a}
button.danger{background:#3a1d1d;color:#eb8f88;border-color:#5a2a2a}
button.pri{background:#1d2b3a;color:var(--blue);border-color:#2a4560}
.gw-line{display:flex;align-items:center;gap:8px;background:var(--cardBg);border:1px solid var(--cardBrd);border-radius:var(--radius);padding:6px 10px;margin-bottom:var(--gap);font-size:12px;flex-wrap:wrap}
.gw-line.cool{border-color:#6b4a12;background:#221c11}
.gw-rk{flex:0 0 auto;color:var(--dim);font-size:11px;min-width:20px}
.gw-nm{font-weight:600;flex:0 0 auto}
.gw-ms{color:var(--dim);flex:1 1 160px;min-width:0;overflow:hidden;text-overflow:ellipsis;white-space:nowrap;font-size:11px}
.gw-tag{font-size:11px;border-radius:99px;padding:1px 7px;border:1px solid var(--line);color:var(--dim);flex:0 0 auto}
.gw-tag.on{color:var(--green);border-color:#2a4a33}
.gw-tag.off{color:var(--red);border-color:#4a2a2a}
.gw-tag.cool{color:var(--yellow);border-color:#59401a}
.gwt{display:flex;gap:6px;margin-bottom:10px;flex-wrap:wrap}
.gwt input{flex:1 1 140px;min-width:0;background:#1a1e26;border:1px solid var(--line);border-radius:6px;color:var(--txt);font:12px "Microsoft YaHei UI",system-ui,sans-serif;padding:5px 8px}
.gwt input:focus{outline:1px solid #2a4560}
#gwOut{white-space:pre-wrap;word-break:break-all;background:#161a21;border:1px solid var(--line);border-radius:6px;padding:8px;font-size:12px;margin-bottom:10px;display:none}
#gwOut.on{display:block}
.foot{color:#5a6270;font-size:11px;margin-top:18px;text-align:center}
@media(max-width:520px){.meta{font-size:11px}.nm{max-width:40vw}}
</style></head><body>
<h1>ALEN 额度条 +网页版</span></h1>
<div class="sub" id="sub">加载中…</div>
<div class="badges" id="badges"></div>
<h2>线路</h2><div id="lines"></div>
<h2>网关 <span class="pill" id="gwPort">8799</span></h2>
<div class="gwt">
  <input id="gwIn" placeholder="测试对话, 留空=只回复两个字: 收到">
  <button class="pri" onclick="gwTest()">测试</button>
  <button class="warn" onclick="gwClear()">清冷却</button>
</div>
<div id="gwOut"></div>
<div id="gw"></div>
<h2 id="taskTitle">待复测任务</h2><div id="tasks"></div>
<h2>本地模型</h2><div id="local"></div>
<div class="foot">数据同源: tokens\\TOKENS.json + FREE-LINES-status.json · 每 20 秒自动刷新 · 写操作仅限本机</div>
<script>
const LABEL={ok:"可用",warn:"注意",bad:"不可用",unk:"未知"};
function esc(s){
  return String(s==null?"":s).replace(/[&<>"']/g,c=>({"&":"&amp;","<":"&lt;",">":"&gt;",'"':"&quot;","'":"&#39;"}[c]));
}
// click a line row to expand/collapse its models; open set persists in sessionStorage
async function load(){
  try{
    const s=await (await fetch("/api/state")).json();
    document.getElementById("sub").textContent="更新于 "+s.updated+" · 推荐顺序: "+((s.recommended||[]).join(" > ")||"—");
    document.getElementById("badges").innerHTML=[
      ["总线路",s.counts.total,""],["可用",s.counts.ok,"var(--green)"],
      ["注意",s.counts.warn,"var(--yellow)"],["不可用",s.counts.bad,"var(--red)"]
    ].map(([k,v,c])=>\`<div class="b">\${k}<i style="color:\${c||'var(--txt)'}">\${v}</i></div>\`).join("");
    const open=JSON.parse(sessionStorage.getItem("alen.exp")||"[]");
    const rowHtml=r=>{
      const mdl=r.mdl||[], can=mdl.length>0, isOpen=can&&open.indexOf(r.id)>=0;
      const inner=mdl.map(m=>{
        const pct=((m.frac||0)*100).toFixed(1);
        return '<div class="mdl '+m.cls+'" title="'+esc(m.tip)+'"><span class="mnm">'+esc(m.name)+'</span><span class="mbar"><b style="width:'+pct+'%"></b>'+esc(m.right)+'</span></div>';
      }).join("");
      const meta=(r.latency?r.latency+"ms · ":"")+esc(r.expire||LABEL[r.cls])+(r.models?" · "+r.models+"型":"");
      const barW=((r.frac||0)*100).toFixed(1);
      return '<div class="row '+r.cls+(can?" has":"")+(isOpen?" exp":"")+'" data-id="'+esc(r.id)+'">'
        +'<span class="car">'+(can?(isOpen?"▾":"▸"):"")+'</span>'
        +'<span class="dot"></span>'
        +'<span class="nm">'+esc(r.name)+'<i>'+esc(r.id)+'</i></span>'
        +'<span class="bar" title="剩余 '+Math.round((r.frac||0)*100)+'%"><b style="width:'+barW+'%"></b></span>'
        +'<span class="meta">'+meta+'</span>'
        +'</div>'
        +'<div class="mdls'+(isOpen?" on":"")+'" data-for="'+esc(r.id)+'">'+inner+'</div>';
    };
    // 主条只放活的线(最多 maxRows), 断线/需付费折到底部, 由页面开关决定展开
    const liveRows=((s.rows||[]).concat(s.overflow||[])).slice();
    const deadRows=(s.dead||[]);
    const maxN=Number(s.maxRows||6);
    const moreN=Math.max(0,liveRows.length-maxN);
    let html=liveRows.slice(0,maxN).map(rowHtml).join("");
    if(moreN>0) html+='<div class="row unk"><span class="dot"></span><span class="nm">另有 '+moreN+' 条在线线未显示（主条上限 '+maxN+' 条）</span></div>';
    if(deadRows.length){
      const dOpen=sessionStorage.getItem("alen.dead")==="1";
      html+='<div class="row bad" id="deadToggle" style="cursor:pointer"><span class="car">'+(dOpen?"▾":"▸")+'</span><span class="dot"></span><span class="nm">断线 / 需付费 '+deadRows.length+' 条</span><span class="meta">点击'+(dOpen?"收起":"展开")+'</span></div>';
      if(dOpen) html+='<div class="mdls on">'+deadRows.map(r=>'<div class="mdl bad" title="'+esc(r.status)+'"><span class="mnm">'+esc(r.name)+'</span><span class="mbar">'+esc(r.status)+'</span></div>').join("")+'</div>';
    }
    document.getElementById("lines").innerHTML=html||'<div class="row unk"><span class="dot"></span><span class="nm">无数据</span></div>';
    const ts=s.tasks||[];
    document.getElementById("taskTitle").textContent="待复测任务 ("+ts.length+")";
    document.getElementById("tasks").innerHTML=ts.map(t=>\`
      <div class="task \${t.important?"imp":""}">
        <div class="thead"><span class="tname">\${t.id}</span>
          <span class="treason">\${t.important?"★重要确认 · ":""}\${t.reason}</span>
          <span class="btns">
            \${t.url?\`<button class="pri" onclick="act('url','\${t.id}','\${t.url}')">充值</button>\`:\`<button class="pri" onclick="act('probe','\${t.id}')">复测</button>\`}
            <button class="warn" onclick="act('ignore','\${t.id}')">忽略</button>
            <button class="danger" onclick="act('discard','\${t.id}')">丢弃</button>
          </span></div>
      </div>\`).join("")||'<div class="task"><span class="treason">暂无 (全部处置完)</span></div>';
    document.getElementById("local").innerHTML=(s.local||[]).map(l=>\`
      <div class="row \${l.ok?"ok":"bad"}"><span class="dot"></span>
        <span class="nm">\${l.id}</span>
        <span class="meta">\${l.ok?("在线 · "+l.models.length+" 个模型 · "+l.latency_ms+"ms"):"离线"}</span>
      </div>\`).join("")||'<div class="row unk"><span class="dot"></span><span class="nm">未扫描</span></div>';
  }catch(e){ document.getElementById("sub").textContent="加载失败: "+e; }
}
document.addEventListener("click",e=>{
  const dt=e.target.closest&&e.target.closest("#deadToggle");
  if(dt){ e.stopPropagation(); sessionStorage.setItem("alen.dead", sessionStorage.getItem("alen.dead")==="1"?"0":"1"); load(); return; }
  const orgA=e.target.closest&&e.target.closest("[data-org]");
  if(orgA){ e.preventDefault(); e.stopPropagation(); const p=String(orgA.getAttribute("data-org")||"").split("|"); window.open(rep14+(p[1]?"&model="+encodeURIComponent(p[1]):""), "_blank"); return; }
  const row=e.target.closest(".row.has");
  if(!row) return;
  const id=row.dataset.id;
  const open=JSON.parse(sessionStorage.getItem("alen.exp")||"[]");
  const i=open.indexOf(id);
  if(i>=0) open.splice(i,1); else open.push(id);
  sessionStorage.setItem("alen.exp", JSON.stringify(open));
  load();
});

async function gwClear(){
  if(!confirm("清空网关冷却表? 所有被跳过的线路会重新参与排序")) return;
  const r=await fetch("/api/gateway/clear",{method:"POST"});
  if(!r.ok){ alert(await r.text()); return; }
  loadGw();
}
async function loadGw(){
  try{
    const g=await (await fetch("/api/gateway")).json();
    document.getElementById("gwPort").textContent=(g.listening?"● ":"○ ")+g.port;
    const rows=(g.lines||[]).map((l,i)=>\`<div class="gw-line \${l.cool?"cool":""}">
      <span class="gw-rk">\${i+1}</span>
      <span class="gw-nm">\${esc(l.pid)}</span>
      <span class="gw-tag \${l.live?"on":"off"}">\${l.live?"在线":"离线"}</span>
      \${l.cool?\`<span class="gw-tag cool">冷却至 \${esc((l.cool.until||"").slice(11,16))} UTC</span>\`:""}
      <span class="gw-ms" title="\${esc((l.models||[]).join("\\n"))}">\${esc((l.models||[]).join("  "))||"—"}</span>
    </div>\`).join("");
    document.getElementById("gw").innerHTML=rows||'<div class="row unk"><span class="dot"></span><span class="nm">网关无可用线路</span></div>';
  }catch(e){ document.getElementById("gw").innerHTML='<div class="row bad"><span class="dot"></span><span class="nm">网关读取失败</span></div>'; }
}
async function gwTest(){
  const inp=document.getElementById("gwIn");
  const out=document.getElementById("gwOut");
  const txt=(inp.value||"").trim()||"只回复两个字: 收到";
  out.className="on"; out.textContent="测试中…(按线路顺序依次尝试, 失败的线会进冷却表)";
  try{
    const r=await fetch("/api/gateway/chat",{method:"POST",headers:{"Content-Type":"application/json"},body:JSON.stringify({model:"auto",text:txt})});
    const j=await r.json();
    const NL="\\n";
    const tried=(j.tried||[]).map(q=>"  · "+q.line+" -> "+(q.status||"异常")+" "+q.ms+"ms").join(NL);
    out.textContent=j.ok
      ? "✓ 命中 "+j.line+" / "+j.model+"  "+j.ms+"ms"+NL+"尝试路径:"+NL+tried+NL+NL+"回复:"+NL+(j.reply||"(空)")
      : "✗ "+(j.error||"失败")+(j.status?" (HTTP "+j.status+")":"")+NL+(j.reply?j.reply+NL:"")+"尝试路径:"+NL+tried;
  }catch(e){ out.textContent="请求失败: "+e; }
  loadGw();
}

async function act(kind,id,url){
  if(kind==="url"){ window.open(url,"_blank"); return; }
  if(kind==="discard" && !confirm("确认不要了? 丢弃后永久不再提醒: "+id)) return;
  if(kind==="probe"){ await fetch("/api/probe",{method:"POST"}); alert("已启动全量复测(后台 1-2 分钟)"); }
  else{ const r=await fetch("/api/task/"+kind,{method:"POST",headers:{"Content-Type":"application/json"},body:JSON.stringify({id})});
        if(!r.ok){ alert(await r.text()); return; } }
  setTimeout(load,1200); setTimeout(load,6000);
}
load(); loadGw(); setInterval(load,20000); setInterval(loadGw,20000);
</script></body></html>`;

// ===== 由来页辅助（2026-12-13）: 用途=网页额度条点「由来」打开 models-origin.md 对应小节，手机/局域网都能看 =====
function escH(s) { return String(s == null ? "" : s).replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;").replace(/"/g, "&quot;"); }
function inlineMd(s) {
  return s
    .replace(/\[([^\]]+)\]\((https?:\/\/[^)\s]+)\)/g, '<a href="$2" target="_blank" rel="noreferrer">$1</a>')
    .replace(/`([^`]+)`/g, '<code>$1</code>')
    .replace(/\*\*([^*]+)\*\*/g, '<b>$1</b>');
}
function markdownToHtml(md) {
  const out = [];
  for (const raw of String(md).split(/\r?\n/)) {
    const line = raw.trim();
    if (!line) { out.push(""); continue; }
    if (/^<a id=/.test(line)) continue;
    let t = escH(line);
    if (/^###\s/.test(t)) out.push("<h3>" + inlineMd(t.replace(/^###\s+/, "")) + "</h3>");
    else if (/^##\s/.test(t)) out.push("<h2>" + inlineMd(t.replace(/^##\s+/, "")) + "</h2>");
    else if (/^#\s/.test(t)) out.push("<h1>" + inlineMd(t.replace(/^#\s+/, "")) + "</h1>");
    else if (/^-\s/.test(t)) out.push("<li>" + inlineMd(t.replace(/^-\s+/, "")) + "</li>");
    else if (/^---+$/.test(t)) out.push("<hr>");
    else out.push("<p>" + inlineMd(t) + "</p>");
  }
  return out.join("\n").replace(/(<li>[\s\S]*?<\/li>)(?!\s*<li>)/g, "<ul>$1</ul>");
}
function allSections(md) {
  const res = [];
  const re = /<a id="([^"]+)"><\/a>/g;
  let mm;
  while ((mm = re.exec(String(md)))) {
    const start = mm.index + mm[0].length;
    const rest = String(md).slice(start);
    const nextA = rest.search(/<a id="/);
    const chunk = nextA >= 0 ? rest.slice(0, nextA) : rest;
    const titleM = chunk.match(/^[\s\S]*?^##\s+(.+)$/m);
    res.push({ slug: mm[1], title: titleM ? titleM[1].trim() : mm[1] });
  }
  return res;
}
function navHtml(id, sec, md) {
  const links = allSections(md || "").map(s =>
    `<a href="/origin?id=${encodeURIComponent(id)}&sec=${encodeURIComponent(s.slug)}" class="${s.slug === sec ? "on" : ""}">${escH(s.title)}</a>`
  ).join("");
  return `<div class="nav"><a href="/" class="back">&larr; 回额度条</a><div class="navbtns">${links}</div></div>`;
}
function pageHtml(nav, body) {
  return `<!doctype html><html lang="zh-CN"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>模型由来 · ALEN 额度条</title><style>
body{margin:0;background:#16181d;color:#e8e8e8;font:14px/1.7 "Microsoft YaHei UI",system-ui,sans-serif}
.nav{position:sticky;top:0;background:#1e2127;border-bottom:1px solid #2c3038;padding:8px 12px;display:flex;flex-wrap:wrap;gap:6px 10px;align-items:center;z-index:9}
.nav .back{color:#66c0f4;text-decoration:none;font-weight:700;margin-right:8px}
.navbtns{display:flex;flex-wrap:wrap;gap:6px}
.navbtns a{color:#9aa2ad;text-decoration:none;font-size:12px;padding:2px 8px;border:1px solid #2c3038;border-radius:10px}
.navbtns a.on{color:#0e141a;background:#66c0f4;border-color:#66c0f4}
main{max-width:780px;margin:0 auto;padding:14px 18px 40px}
h1{font-size:20px;color:#a4d007;margin:10px 0} h2{font-size:17px;color:#66c0f4;margin:18px 0 6px;border-left:3px solid #66c0f4;padding-left:8px}
h3{font-size:15px;margin:12px 0 4px}
p{margin:4px 0 6px} ul{margin:4px 0 8px;padding-left:20px}
a{color:#66c0f4} code{background:#24272e;padding:1px 5px;border-radius:4px;font-size:12px;color:#ffd479}
hr{border:0;border-top:1px solid #2c3038;margin:14px 0}
.tip{color:#8f98a3;font-size:12px;border:1px dashed #2c3038;border-radius:8px;padding:8px 10px;margin:8px 0}
</style></head><body>${nav}<main>${body}</main></body></html>`;
}

const server = http.createServer((req, res) => {
  const u = new URL(req.url, "http://x");
  const fromLoopback = /^(127\.0\.0\.1|::1|::ffff:127\.0\.0\.1)$/.test(req.socket.remoteAddress || "");
  const json = (code, obj) => {
    res.writeHead(code, { "Content-Type": "application/json; charset=utf-8" });
    res.end(JSON.stringify(obj));
  };
  if (u.pathname === "/" || u.pathname === "/index.html") {
    // 2026-12-14: 恢复网页版（手机同网只读可看）；写操作仍仅限本机 127.0.0.1
    res.writeHead(200, { "Content-Type": "text/html; charset=utf-8" });
    return res.end(PAGE);
  }
  // /origin?id=xx&sec=slug&model=yy : render the matching section of models-origin.md as a page (phone/LAN can open it)
  if (u.pathname === "/origin") {
    const mdPath = path.join(METER_DIR, "models-origin.md");
    let md = "";
    try { md = fs.readFileSync(mdPath, "utf8"); } catch (e) { try { md = fs.readFileSync(path.join(TOK, "models-origin.md"), "utf8"); } catch (e2) {} }
    const id = u.searchParams.get("id") || "";
    const sec = (u.searchParams.get("sec") || "top").replace(/[^A-Za-z0-9\-]/g, "");
    res.writeHead(200, { "Content-Type": "text/html; charset=utf-8" });
    if (!md) return res.end(pageHtml(navHtml(id, "", ""), '<h2>models-origin.md 还没生成</h2><div class="tip">预期位置: ' + escH(mdPath) + '</div>'));
    let body = md;
    const re = new RegExp('<a id="' + sec + '"></a>([\\s\\S]*?)(?=<a id="|$)', "i");
    const mm = md.match(re);
    if (mm) body = mm[1];
    const tipModel = u.searchParams.get("model") || "";
    return res.end(pageHtml(navHtml(id, sec, md), (tipModel ? '<div class="tip">本行模型: <b>' + escH(tipModel) + '</b> · 出处见下方小节的官方链接</div>' : "") + markdownToHtml(body)));
  }  if (u.pathname === "/api/state") return json(200, state());
  // ---- 网关状态(只读, 手机也能看): 路由顺序 / 冷却 / 每线可用模型 ----
  if (u.pathname === "/api/gateway") {
    const h = gwHealth();
    const L = gwLines();
    return json(200, {
      port: GATEWAY_PORT,
      listening: typeof gwServer !== "undefined" && !!gwServer.listening,
      lines: L.map(l => ({
        pid: l.pid, line: l.line, rank: l.rank, live: l.live,
        models: l.ids.map(x => `${l.pid}/${x.key}`),
        cool: gwCooldown[l.line] && gwCooldown[l.line].until > Date.now()
          ? { until: new Date(gwCooldown[l.line].until).toISOString(), status: gwCooldown[l.line].status, reason: gwCooldown[l.line].reason }
          : null,
      })),
      ok: h.ok,
    });
  }
  if (u.pathname === "/api/gateway/clear" && req.method === "POST") {
    if (!fromLoopback) return json(403, { error: "写操作仅限本机(127.0.0.1)发起" });
    gwCooldown = {}; gwSaveCooldown();
    gwLog("冷却表已清空 (网页操作)");
    return json(200, { ok: true });
  }
  if (u.pathname.startsWith("/api/") && req.method === "POST") {
    if (!fromLoopback) return json(403, { error: "写操作仅限本机(127.0.0.1)发起, 手机可查看" });
    if (u.pathname === "/api/probe") { run([py("probe_models.py")]); return json(200, { ok: true }); }
    if (u.pathname === "/api/gateway/chat") {
      let body = "";
      req.on("data", (c) => (body += c));
      req.on("end", async () => {
        let j = {};
        try { j = JSON.parse(body || "{}"); } catch {}
        const model = String(j.model || "auto");
        const text = String(j.text || "只回复两个字: 收到");
        const order = gwPickOrder(model.split("/")[0]);
        if (!order.length) return json(404, { error: "线路不在网关可用表: " + model, available: gwLines().map(l => l.pid) });
        const tried = [];
        for (const l of order) {
          const pinModel = model.includes("/") ? model.slice(model.indexOf("/") + 1) : null;
          const modelId = pinModel ? ((l.ids.find(x => x.key === pinModel || x.id === pinModel) || {}).id || pinModel) : l.ids[0].id;
          const t0 = Date.now();
          try {
            if (l.kind === "cli") {
              // opencode CLI 线路: 交给本机 opencode 跑, 失败换下一条
              const r0 = await gwRunOpencode(modelId, text);
              tried.push({ line: l.line, status: r0.ok ? 200 : 0, ms: r0.ms });
              if (!r0.ok) { gwLog(`CLI 失败 ${l.line} ${r0.error}`); continue; }
              gwLog(`CLI 成功 ${l.line}/${modelId} ${r0.ms}ms`);
              return json(200, { ok: true, line: l.line, model: modelId, ms: r0.ms, tried, reply: String(r0.reply).slice(0, 500) });
            }
            const r = await fetch(l.base + "/chat/completions", {
              method: "POST",
              headers: { "Content-Type": "application/json", [GW_HDR]: GW_SCHEME + l.key },
              body: JSON.stringify({ model: modelId, messages: [{ role: "user", content: text }], max_tokens: 64 }),
              signal: AbortSignal.timeout(30000),
            });
            const ms = Date.now() - t0;
            const raw = await r.text();
            tried.push({ line: l.line, status: r.status, ms });
            if (!r.ok) {
              if (r.status === 400 || r.status === 404) {
                gwLog(`请求级错误 ${l.line} ${r.status} ${raw.slice(0, 80)}`);
                return json(200, { ok: false, line: l.line, model: modelId, status: r.status, ms, tried, reply: raw.slice(0, 300) });
              }
              gwCooldownFor(l.line, r.status, raw);
              gwLog(`跳线 ${l.line} ${r.status} ${raw.slice(0, 80)}`);
              continue;
            }
            let reply = "";
            try {
              const jj = JSON.parse(raw);
              reply = (jj.choices && jj.choices[0] && jj.choices[0].message && jj.choices[0].message.content) || "";
            } catch { reply = raw.slice(0, 300); }
            gwLog(`成功 ${l.line}/${modelId} ${ms}ms`);
            return json(200, { ok: true, line: l.line, model: modelId, ms, tried, reply: String(reply).slice(0, 500) });
          } catch (e) {
            tried.push({ line: l.line, status: 0, ms: Date.now() - t0 });
            gwCooldownFor(l.line, 0, e.message);
            gwLog(`异常 ${l.line} ${e.message}`);
          }
        }
        return json(200, { ok: false, error: "全部线路失败", tried });
      });
      return;
    }
    if (u.pathname === "/api/scan") { run([py("local_scan.py")]); return json(200, { ok: true }); }
    const m = u.pathname.match(/^\/api\/task\/(ignore|discard)$/);
    if (m) {
      let body = "";
      req.on("data", (c) => (body += c));
      req.on("end", () => {
        let id = "";
        try { id = String(JSON.parse(body || "{}").id || ""); } catch {}
        if (!id) return json(400, { error: "缺 id" });
        run([py("local_scan.py"), "--" + m[1], id, "--quiet"]);
        return json(200, { ok: true });
      });
      return;
    }
    return json(404, { error: "not found" });
  }
  json(404, { error: "not found" });
});

// ================= 8799 网关监听器 (OpenAI 兼容, 供 opencode/客户端直连) =================
function gwSendJson(res, code, obj) {
  res.writeHead(code, { "Content-Type": "application/json; charset=utf-8" });
  res.end(JSON.stringify(obj));
}

const gwServer = http.createServer(async (req, res) => {
  const u = new URL(req.url, "http://127.0.0.1");
  if (u.pathname === "/health") return gwSendJson(res, 200, gwHealth());
  if (u.pathname === "/v1/models" && req.method === "GET") {
    const data = [];
    for (const l of gwLines()) for (const m of l.ids) data.push({ id: `${l.pid}/${m.key}`, object: "model", owned_by: l.line });
    return gwSendJson(res, 200, { object: "list", data });
  }
  if (u.pathname !== "/v1/chat/completions" || req.method !== "POST") {
    return gwSendJson(res, 404, { error: { message: "not found" } });
  }

  let raw = "";
  for await (const ch of req) raw += ch;
  let body;
  try { body = JSON.parse(raw || "{}"); } catch { return gwSendJson(res, 400, { error: { message: "bad json" } }); }

  const wantStream = !!body.stream;
  const reqModel = String(body.model || "auto");
  const slash = reqModel.indexOf("/");
  const pinLine = slash > 0 ? reqModel.slice(0, slash) : reqModel;
  const pinModel = slash > 0 ? reqModel.slice(slash + 1) : null;
  const order = gwPickOrder(pinLine);
  if (!order.length) {
    return gwSendJson(res, 404, { error: { message: "线路不在网关可用表: " + pinLine, available: gwLines().map(l => l.pid) } });
  }

  const tried = [];
  for (const l of order) {
    const found = pinModel ? l.ids.find(x => x.key === pinModel || x.id === pinModel) : null;
    const modelId = found ? found.id : (pinModel || l.ids[0].id);
    const t = { ...body };
    delete t.stream; delete t.model;
    // 纯文本线路把数组 content 压平，避免「messages.content.type 参数非法」
    let send = { ...t, model: modelId, stream: wantStream };
    let degradedNow = 0;   // 本线路被丢弃的图片数，0=未降级
    if (l.textOnly || (pinModel && gwIsTextOnlyModel(pinModel))) {
      const f = gwFlattenContent(send);
      if (f.dropped) {
        send = f.body;
        degradedNow = f.dropped;
        gwLog(`降级为纯文本 ${l.line}/${modelId} 丢弃图片 ${f.dropped} 处`);
      }
    }
    const t0 = Date.now();
    try {
      if (l.kind === "cli") {
        // opencode CLI 线路: 只取最后一条 user 文本交给 opencode; 兼容非流式优先
        const lastUser = [...(send.messages || [])].reverse()
          .find((m) => m && m.role === "user");
        const utext = lastUser ? (typeof lastUser.content === "string"
          ? lastUser.content
          : (Array.isArray(lastUser.content) ? lastUser.content.map((p) => (p && p.text) || "").join(" ") : "")) : "";
        const r0 = await gwRunOpencode(modelId, utext);
        tried.push({ line: l.line, status: r0.ok ? 200 : 0, ms: r0.ms });
        if (!r0.ok) { gwLog(`CLI 失败 ${l.line} ${r0.error}`); continue; }
        gwLog(`CLI 成功 ${l.line}/${modelId} ${r0.ms}ms`);
        const created = Math.floor(Date.now() / 1000);
        const fullId = String(modelId).startsWith(l.pid + "/") ? String(modelId) : `${l.pid}/${modelId}`;
        if (wantStream) {
          res.writeHead(200, {
            "Content-Type": "text/event-stream; charset=utf-8", "Cache-Control": "no-cache",
            "X-ALEN-Line": l.line, "X-ALEN-Model": modelId,
          });
          const chunk = { id: "chatcmpl-cli-" + created, object: "chat.completion.chunk", created, model: fullId,
            choices: [{ index: 0, delta: { role: "assistant", content: r0.reply }, finish_reason: "stop" }] };
          res.write("data: " + JSON.stringify(chunk) + "\n\n");
          res.end("data: [DONE]\n\n");
          return;
        }
        return gwSendJson(res, 200, {
          id: "chatcmpl-cli-" + created, object: "chat.completion", created, model: fullId,
          choices: [{ index: 0, message: { role: "assistant", content: r0.reply }, finish_reason: "stop" }],
          usage: { prompt_tokens: 0, completion_tokens: 0, total_tokens: 0 },
          x_alen: { line: l.line, ms: r0.ms, tried, kind: "cli" },
        });
      }
      const r = await fetch(l.base + "/chat/completions", {
        method: "POST",
        headers: { "Content-Type": "application/json", [GW_HDR]: GW_SCHEME + l.key },
        body: JSON.stringify(send),
        signal: AbortSignal.timeout(wantStream ? 300000 : 90000),
      });
      const ms = Date.now() - t0;
      if (!r.ok) {
        const txt = await r.text();
        tried.push({ line: l.line, status: r.status, ms });
        // 400/404 = 请求本身不对(模型名/参数), 不是线路故障: 直接回错, 不封线
        // 400/404 先试一次纯文本降级（客户端发了视觉数组但这条线只吃字符串）
        if ((r.status === 400 || r.status === 404) && !l.textOnly) {
          const f = gwFlattenContent(send);
          if (f.dropped) {
            gwLog(`400 后降级重试 ${l.line}/${modelId} 丢弃图片 ${f.dropped} 处`);
            const r2 = await fetch(l.base + "/chat/completions", {
              method: "POST",
              headers: { "Content-Type": "application/json", [GW_HDR]: GW_SCHEME + l.key },
              body: JSON.stringify(f.body),
              signal: AbortSignal.timeout(wantStream ? 300000 : 90000),
            });
            if (r2.ok) {
              if (wantStream) {
                res.writeHead(200, {
                  "Content-Type": "text/event-stream; charset=utf-8", "Cache-Control": "no-cache",
                  "X-ALEN-Line": l.line, "X-ALEN-Model": modelId, "X-ALEN-Degraded": "text",
                });
                const rd = r2.body.getReader();
                while (true) { const { done, value } = await rd.read(); if (done) break; res.write(Buffer.from(value)); }
                gwLog(`降级流式完成 ${l.line}/${modelId}`);
                res.end();
                return;
              }
              const j2 = await r2.json();
              j2.model = `${l.pid}/${modelId}`;
              j2.x_alen = { line: l.line, ms: Date.now() - t0, tried, degraded: "text" };
              gwLog(`降级成功 ${l.line}/${modelId}`);
              return gwSendJson(res, 200, j2);
            }
          }
        }
        if (r.status === 400 || r.status === 404) {
          gwLog(`请求级错误 ${l.line} ${r.status} ${txt.slice(0, 80)}`);
          return gwSendJson(res, r.status, { error: { message: `${l.line}: ${txt.slice(0, 200)}` }, tried });
        }
        gwCooldownFor(l.line, r.status, txt);
        gwLog(`跳线 ${l.line} ${r.status} ${txt.slice(0, 80)}`);
        continue;
      }
      if (wantStream) {
        const hdr = {
          "Content-Type": "text/event-stream; charset=utf-8", "Cache-Control": "no-cache",
          "X-ALEN-Line": l.line, "X-ALEN-Model": modelId,
        };
        if (degradedNow) { hdr["X-ALEN-Degraded"] = "text"; hdr["X-ALEN-Dropped"] = String(degradedNow); }
        res.writeHead(200, hdr);
        const reader = r.body.getReader();
        let n = 0;
        while (true) {
          const { done, value } = await reader.read();
          if (done) break;
          n++;
          res.write(Buffer.from(value));
        }
        gwLog(`流式完成 ${l.line}/${modelId} 共 ${n} 块 ${ms}ms起${degradedNow ? " (已降级为纯文本)" : ""}`);
        res.end();
        return;
      }
      const j = await r.json();
      j.model = `${l.pid}/${modelId}`;
      j.x_alen = { line: l.line, ms, tried };
      if (degradedNow) { j.x_alen.degraded = "text"; j.x_alen.dropped = degradedNow; }
      gwLog(`成功 ${l.line}/${modelId} ${ms}ms${degradedNow ? " (已降级为纯文本, 丢图 " + degradedNow + ")" : ""}`);
      return gwSendJson(res, 200, j);
    } catch (e) {
      tried.push({ line: l.line, status: 0, ms: Date.now() - t0 });
      gwCooldownFor(l.line, 0, e.message);
      gwLog(`异常 ${l.line} ${e.message}`);
      continue;
    }
  }
  return gwSendJson(res, 502, { error: { message: "全部线路失败", tried } });
});

// 端口被别的进程占用时只告警, 不影响 8801 网页
gwServer.on("error", (e) => {
  gwLog(`网关端口 ${GATEWAY_PORT} 启动失败: ${e.message} (网页 8801 不受影响)`);
  console.log(`[gateway] port ${GATEWAY_PORT} error: ${e.message} -- web 8801 keeps running`);
});

gwServer.listen(GATEWAY_PORT, "127.0.0.1", () => {
  gwLog(`网关启动 127.0.0.1:${GATEWAY_PORT} 可用线路 ${gwLines().length} 条 (随网页版同进程)`);
  console.log(`[gateway] on http://127.0.0.1:${GATEWAY_PORT}  lines=${gwLines().length}`);
});

server.listen(PORT, HOST, () => {
  console.log(`web-meter on http://127.0.0.1:${PORT}  (LAN: http://<本机IP>:${PORT})`);
  try { fs.appendFileSync(path.join(BASE, "tokenmeter.log"), `${new Date().toISOString()} [web-meter] listening ${HOST}:${PORT}\n`); } catch {}
});
