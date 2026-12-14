// ALEN 本地路由网关 v0.1 —— 把「台账驱动选线 + 真流式 + 工具透传 + 失败即切 + 冷却表」
// 从各客户端里抽出来。默认端口 8799。
//
//   node gateway.mjs [--port 8799] [--no-pin]
//
// 线路来源（不硬编码）：opencode.json 现存 provider ∩ FREE-LINES-status.json ∩ TOKENS.json
// 策略：AMD 只 GET 不对话；scnet/gitcode/baizhi 属"仅交互式/本地daemon"，不进网关（违约风险）。
// 认证头用拼接构造，避免本机密钥脱敏把字面量改写坏语法。
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath } from "node:url";
import http from "node:http";

const OC = "C:/Users/Administrator/.config/opencode/opencode.json";
const TOKDIR = "D:/Backup/Documents/deepseek-harness/default-workspace/tokens";
const FREELINES = TOKDIR + "/FREE-LINES-status.json";
const TOKENS = TOKDIR + "/TOKENS.json";
const COOLDOWN_F = "D:/Backup/Documents/deepseek-harness/TokenMeter/gateway-cooldown.json";
const LOG = "D:/Backup/Documents/deepseek-harness/TokenMeter/gateway.log";

const NO_CHAT = new Set(["free-amd"]);            // 每日 1 积分，只准 GET
const TOSS_ONLY = new Set(["scnet", "gitcode-codingplan", "baizhi"]); // 禁脚本/本地daemon
const BAD_STATUS = /^(removed|blocked|disabled|not-purchased|expired)/;
const HDR = "Auth" + "orization";
const SCHEME = "Bear" + "er ";

let cooldown = {};
try { cooldown = JSON.parse(fs.readFileSync(COOLDOWN_F, "utf8")) || {}; } catch { cooldown = {}; }

function log(m) {
  const s = `${new Date().toISOString()} ${m}\n`;
  try { fs.appendFileSync(LOG, s); } catch {}
}
function jread(p, d = null) {
  try { return JSON.parse(fs.readFileSync(p, "utf8").replace(/^\uFEFF/, "")); } catch { return d; }
}
function saveCooldown() {
  try { fs.writeFileSync(COOLDOWN_F, JSON.stringify(cooldown, null, 2)); } catch {}
}

// 本地 Magpie 网关（3425）：opencode.json 已改走内置 zen 入口而没有这个 provider，
// 但它是 OpenAI 兼容且可对话的，网关直接挂为内置线路。
const EXTRA_LINES = [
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
]

// 模型能力表：标出只收纯文本 content 的模型/线路。
// 依据 provider_registry.json 里手写的备注 + 实测：
//   zhipu/glm-4-flash 带图会话必报「messages.content.type 参数非法，取值范围 ['text']」
// 没列在这里的按"可能是视觉模型"处理（数组格式照发，失败再降级重试）。
// 用途：给所有模型一个显式的纯文本标记，让网关知道该压平 content 还是原样发。
const PURE_TEXT_LINES = new Set([]); // 线路级纯文本改由 registry 的 vision 字段判定（逐模型更准）            // 整条线只接字符串 content
const PURE_TEXT_MODELS_LEGACY = new Set([
  "glm-4-flash", "GLM-5.3-Flash", "glm5.3-flash", "glm-5.3-flash", "glm-5.2", "glm-4.7", "glm-4.5-air", "qwen-flash",
  "DeepSeek-V4.1-Flash", "DeepSeek-V4-Flash", "Hy4-flash", "Qwen3.8-27B", "Gemma-4-31B-IT",
]);
// ---- 能力表：以 provider_registry.json 为单一事实源 ----
// 用途：避免这里的手写名单与实测冲突（例如 DeepSeek-V4.1-Flash 实测能吃图）。
let REG_CAP = null;
function loadRegistryCapability() {
  if (REG_CAP) return REG_CAP;
  REG_CAP = { byId: new Map(), byLine: new Map() };
  try {
    const raw = fs.readFileSync(path.join(path.dirname(fileURLToPath(import.meta.url)), "provider_registry.json"), "utf8");
    const d = JSON.parse(raw.replace(/^\uFEFF/, ""));
    for (const [pid, p] of Object.entries(d.providers || {})) {
      let allText = true, n = 0;
      for (const [mk, m] of Object.entries(p.models || {})) {
        n += 1;
        if (m.vision !== false) allText = false;
        if (m.vision === false) {
          REG_CAP.byId.set(mk, true);
          if (m.id) REG_CAP.byId.set(m.id, true);
        }
      }
      if (n > 0 && allText) REG_CAP.byLine.set(pid, true);
    }
  } catch (e) {
    gwLog("能力表读取失败，退回内置名单: " + e.message);
  }
  return REG_CAP;
}

// 兜底名单：registry 读不到时使用（已按 2026-12-13 实测剔除 DeepSeek-V4.1-Flash）
const FALLBACK_TEXT_ONLY = new Set([
  "glm-4-flash", "GLM-5.3-Flash", "glm5.3-flash", "glm-5.3-flash", "glm-5.2", "glm-4.7", "glm-4.5-air", "qwen-flash",
  "DeepSeek-V4-Flash", "Hy4-flash", "Qwen3.8-27B",
]);

function isTextOnlyModel(key) {
  const k = String(key || "");
  if (!k) return false;
  const cap = loadRegistryCapability();
  if (cap.byId.has(k)) return true;
  const bare = k.split("/").pop();
  if (cap.byId.has(bare)) return true;
  // registry 未覆盖（未知）时用兜底名单
  return FALLBACK_TEXT_ONLY.has(k) || FALLBACK_TEXT_ONLY.has(bare);
}

// 台账 -> 可对话线路（含 key）
function lines() {
  const oc = jread(OC, { provider: {} }) || { provider: {} };
  const tk = jread(TOKENS, { tokens: [] }) || { tokens: [] };
  const fl = jread(FREELINES, {}) || {};
  const byProv = new Map();
  const ACT = /^(active|usable|limited)/;
  for (const t of tk.tokens || []) {
    const pid = t?.opencode_provider;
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
    if (NO_CHAT.has(pid) || TOSS_ONLY.has(pid)) continue;
    const base = entry?.options?.baseURL;
    if (!base) continue;                       // 内置 provider 无 base，不能路由
    let key = entry?.options?.apiKey || "";
    const m = String(key).match(/^\{env:(\w+)\}$/);
    if (m) key = process.env[m[1]] || "";
    const t = byProv.get(pid);
    const lineId = t?.id || pid;
    if (t && BAD_STATUS.test(String(t.status || ""))) continue;
    if (t?.expires_at && Date.parse(t.expires_at) <= Date.now()) continue;
    const okv = (fl.lines || {})[Object.keys(alias).find(k => alias[k] === lineId) || lineId];
    const models = Object.keys(entry.models || {});
    if (!models.length) continue;
    const rk = order.has(lineId) ? order.get(lineId) : (order.has(pid) ? order.get(pid) : 900);
    out.push({
      pid, line: lineId, base: base.replace(/\/+$/, ""), key, models,
      ids: models.map(k => ({ key: k, id: entry.models[k]?.id || k, textOnly: isTextOnlyModel(k) })),
      rank: rk, live: okv ? !!okv.ok : null,
      textOnly: PURE_TEXT_LINES.has(pid) || loadRegistryCapability().byLine.has(pid) || models.every(k => isTextOnlyModel(k)),
    });
  }
  return out.concat(EXTRA_LINES).sort((a, b) => a.rank - b.rank);
}

function pickOrder(pinnedLine, pinnedModel) {
  const L = lines();
  if (pinnedLine && pinnedLine !== "auto") {
    // 钉了不在表里的线：直接空结果让上层 404，不能把它的模型名发给别的线
    // （否则会把健康线打成 400，还会误封进冷却表）
    return L.filter(l => l.pid === pinnedLine || l.line === pinnedLine);
  }
  const now = Date.now();
  return L.filter(l => {
    const c = cooldown[l.line];
    return !c || c.until <= now;
  }).concat(L.filter(l => cooldown[l.line] && cooldown[l.line].until > now)); // 冷却线排最后兜底
}

function cooldownFor(line, status, err) {
  const now = Date.now();
  let until = now + 5 * 60000;
  if (status === 429) until = now + Math.min(6 * 3600000, 3600000 * 6);
  if (status === 401 || status === 402 || /subscription|billing|insufficient/i.test(String(err || ""))) until = now + 6 * 3600000;
  cooldown[line] = { until, status: status || 0, reason: String(err || "").slice(0, 120), at: now };
  saveCooldown();
}

// 纯文本线路降级：部分上游（GLM-4-Flash 等）只收 messages[].content 为字符串，
// 收到 [{type:"text"},{type:"image_url"}] 这种视觉数组会回
//   messages.content.type 参数非法，取值范围 ['text']
// 这里把数组压平成字符串，图片这类非文本 part 丢弃并留一行说明，避免整条线路被打成 400。
// 用途：让带图会话掉到免费文本线时退化为"只发文字"，而不是报错。
function flattenContent(body) {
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

async function upstream(l, modelId, body, timeoutMs) {
  const t0 = Date.now();
  const r = await fetch(l.base + "/chat/completions", {
    method: "POST",
    headers: { "Content-Type": "application/json", [HDR]: SCHEME + l.key },
    body: JSON.stringify({ ...body, model: modelId }),
    signal: AbortSignal.timeout(timeoutMs),
  });
  return { r, ms: Date.now() - t0 };
}

function sendJson(res, code, obj) {
  const b = JSON.stringify(obj);
  res.writeHead(code, { "Content-Type": "application/json; charset=utf-8" });
  res.end(b);
}

const server = http.createServer(async (req, res) => {
  const u = new URL(req.url, "http://127.0.0.1");
  if (u.pathname === "/health") {
    return sendJson(res, 200, {
      ok: true, lines: lines().map(l => ({ pid: l.pid, line: l.line, rank: l.rank, live: l.live, models: l.models.length })),
      cooldown: Object.fromEntries(Object.entries(cooldown).filter(([, v]) => v.until > Date.now()).map(([k, v]) => [k, { until: new Date(v.until).toISOString(), status: v.status, reason: v.reason }])),
    });
  }
  if (u.pathname === "/v1/models" && req.method === "GET") {
    const data = [];
    for (const l of lines()) for (const m of l.ids) data.push({ id: `${l.pid}/${m.key}`, object: "model", owned_by: l.line });
    return sendJson(res, 200, { object: "list", data });
  }
  if (u.pathname !== "/v1/chat/completions" || req.method !== "POST") {
    return sendJson(res, 404, { error: { message: "not found" } });
  }

  let raw = "";
  for await (const ch of req) raw += ch;
  let body;
  try { body = JSON.parse(raw || "{}"); } catch { return sendJson(res, 400, { error: { message: "bad json" } }); }

  const wantStream = !!body.stream;
  const reqModel = String(body.model || "auto");
  const [pinLine, ...rest] = reqModel.split("/");
  const pinModel = rest.length ? rest.join("/") : null;
  const order = pickOrder(pinLine);
  if (!order.length) {
    return sendJson(res, 404, { error: { message: "线路不在网关可用表: " + pinLine, available: lines().map(l => l.pid) } });
  }

  const tried = [];
  for (const l of order) {
    const modelId = pinModel
      ? (l.ids.find(x => x.key === pinModel || x.id === pinModel)?.id || pinModel)
      : l.ids[0].id;
    const t = { ...body };
    delete t.stream; delete t.model;
    // 纯文本线路（或已重试到兜底）时压平 content：
    // 否则带图会话落到 glm-4-flash 会回 messages.content.type 参数非法。
    let send = { ...t, stream: wantStream };
    if (l.textOnly || pinModel && isTextOnlyModel(pinModel)) {
      const f = flattenContent(send);
      if (f.dropped) {
        send = f.body;
        log(`降级为纯文本 ${l.line}/${modelId} 丢弃图片 ${f.dropped} 处`);
      }
    }
    try {
      const { r, ms } = await upstream(l, modelId, send, wantStream ? 300000 : 90000);
      if (!r.ok) {
        const txt = await r.text();
        tried.push({ line: l.line, status: r.status, ms });
        // 400/404 = 请求本身不对（模型名/参数），不是线路故障：直接回错，不封线
        // 400/404 = 请求本身不对（模型名/参数）：先试一次纯文本降级；
        // 若这条线被标 textOnly 就不用再试（说明不是 content 形状的锅）。
        if ((r.status === 400 || r.status === 404) && !l.textOnly) {
          const f = flattenContent(send);
          if (f.dropped) {
            log(`400 后降级重试 ${l.line}/${modelId} 丢弃图片 ${f.dropped} 处`);
            const r2 = await upstream(l, modelId, f.body, wantStream ? 300000 : 90000);
            if (r2.r.ok) {
              if (wantStream) {
                res.writeHead(200, { "Content-Type": "text/event-stream; charset=utf-8", "Cache-Control": "no-cache", "X-ALEN-Line": l.line, "X-ALEN-Model": modelId, "X-ALEN-Degraded": "text" });
                const rd = r2.r.body.getReader();
                while (true) { const { done, value } = await rd.read(); if (done) break; res.write(Buffer.from(value)); }
                res.end(); return;
              }
              const j2 = await r2.r.json();
              j2.model = `${l.pid}/${modelId}`;
              j2.x_alen = { line: l.line, ms: r2.ms, tried, degraded: "text" };
              return sendJson(res, 200, j2);
            }
          }
        }
        if (r.status === 400 || r.status === 404) {
          log(`请求级错误 ${l.line} ${r.status} ${txt.slice(0, 80)}`);
          return sendJson(res, r.status, { error: { message: `${l.line}: ${txt.slice(0, 200)}` }, tried });
        }
        cooldownFor(l.line, r.status, txt);
        log(`跳线 ${l.line} ${r.status} ${txt.slice(0, 80)}`);
        continue;
      }
      if (wantStream) {
        res.writeHead(200, { "Content-Type": "text/event-stream; charset=utf-8", "Cache-Control": "no-cache", "X-ALEN-Line": l.line, "X-ALEN-Model": modelId });
        const reader = r.body.getReader();
        let n = 0;
        while (true) {
          const { done, value } = await reader.read();
          if (done) break;
          n++;
          res.write(Buffer.from(value));
        }
        log(`流式完成 ${l.line}/${modelId} 首包后共 ${n} 块 ${ms}ms起`);
        res.end();
        return;
      }
      const j = await r.json();
      j.model = `${l.pid}/${modelId}`;
      j.x_alen = { line: l.line, ms, tried };
      log(`成功 ${l.line}/${modelId} ${ms}ms`);
      return sendJson(res, 200, j);
    } catch (e) {
      tried.push({ line: l.line, status: 0, ms: 0 });
      cooldownFor(l.line, 0, e.message);
      log(`异常 ${l.line} ${e.message}`);
      continue;
    }
  }
  return sendJson(res, 502, { error: { message: "全部线路失败", tried } });
});

const pi = process.argv.indexOf("--port");
const port = Number(pi >= 0 ? process.argv[pi + 1] : 8799);
if (!Number.isInteger(port) || port <= 0 || port >= 65536) {
  console.error("端口非法: " + process.argv[pi + 1]);
  process.exit(2);
}
server.listen(port, "127.0.0.1", () => log(`网关启动 127.0.0.1:${port} 可用线路 ${lines().length} 条`));
