import fs from "node:fs"
import os from "node:os"
import path from "node:path"
import { define } from "@opencode-ai/plugin/v2/promise"

/* model-fallback v2.1 · 额度条适配版自动切换 (2026-11-28)
 *
 * v1 的四宗罪已在 v2 修掉(硬编码档位/白烧 AMD 积分/只在启动选一次/与 select_model 抢 model)。
 * v2.1 新增「同时试两条 + 慢的退避」:
 *   - 每次最多并行探测 2 条(当前线 + 推荐序里的下一条), 记录实测延迟;
 *   - 当前线虽通但慢过 SLOW_MS, 且另一条快过 SWITCH_GAIN 倍 -> 主动切走(带迟滞, 防抖);
 *   - 禁脚本探测的线路(scnet/gitcode/baizhi)不测延迟, 只在当前线判死时按推荐序兜底;
 *   - free-amd 永远只做 GET, 不发对话(每日 1 积分)。
 * 职责边界: select_model 管选线, sync_opencode_models 管线路增删, 本插件只管「死/太慢」时跳线。
 *
 * 注: 认证头用拼接构造, 不写字面量, 否则会被本机密钥脱敏改写而破坏语法。
 * 禁用本次自动选路: OPENCODE_NO_FALLBACK=1
 */
const CFG_PATH = path.join(os.homedir(), ".config", "opencode", "opencode.json")
const LOG_PATH = path.join(os.homedir(), ".config", "opencode", "model-fallback.log")
const HEALTH_PATH = path.join(os.homedir(), ".config", "opencode", "line-health.json")
const TOKDIR = path.join("D:", "Backup", "Documents", "deepseek-harness", "default-workspace", "tokens")
const TOKENS_PATH = path.join(TOKDIR, "TOKENS.json")
const FREELINES_PATH = path.join(TOKDIR, "FREE-LINES-status.json")

const PROBE_TIMEOUT = 8000
const HEALTH_TTL = 45 * 60 * 1000
const DEAD_TTL_DEFAULT = 30 * 60 * 1000
const SLOW_MS = 6000 // 超过这个延迟算「慢」
const SWITCH_GAIN = 1.5 // 备选要快过当前线 1.5 倍才切, 防来回抖
const HDR_NAME = "Auth" + "orization"
const HDR_SCHEME = "Bear" + "er "

const GET_ONLY = new Set(["free-amd"])
const NO_SCRIPT_PROBE = new Set(["scnet", "gitcode-codingplan", "baizhi"])

/* 巡检线路名 -> 台账 id 口径对齐 */
const LINE_ALIAS: Record<string, string> = {
  amd: "free-amd",
  magpie: "opencode-zen-builtin",
  moma: "moma-deepseek",
  qiniu: "qiniu-conatus",
  "scnet-tokenplan": "scnet-tokenplan",
  modelscope: "modelscope",
  apinex: "apinex",
  tokenrouter: "tokenrouter",
  zhipu: "zhipu",
  gitcode: "gitcode-codingplan",
  baizhi: "baizhi",
}
const aliasToLine = new Map<string, string>(Object.entries(LINE_ALIAS))

function freeKeysFor(line: string): string[] {
  const out = [line]
  for (const [fk, tid] of Object.entries(LINE_ALIAS)) if (tid === line && !out.includes(fk)) out.push(fk)
  return out
}

function authHeaders(key: string): Record<string, string> {
  const h: Record<string, string> = { "Content-Type": "application/json" }
  h[HDR_NAME] = HDR_SCHEME + key
  return h
}

function log(msg: string) {
  try {
    fs.appendFileSync(LOG_PATH, `${new Date().toISOString()} ${msg}\n`, "utf8")
  } catch {
    /* 日志失败不影响主流程 */
  }
}

function readJson(p: string, fallback: any = null) {
  try {
    return JSON.parse(fs.readFileSync(p, "utf8").replace(/^\uFEFF/, ""))
  } catch {
    return fallback
  }
}

function msToNextMidnight(): number {
  const d = new Date()
  const t = new Date(d.getFullYear(), d.getMonth(), d.getDate() + 1, 0, 0, 0)
  return t.getTime() - d.getTime()
}

/* ---------- 健康缓存(含延迟) ---------- */
type HEntry = { ok: boolean; until: number; reason: string; at: number; ms?: number | null }
type Health = Record<string, HEntry>

function loadHealth(): Health {
  return readJson(HEALTH_PATH, {}) || {}
}
function saveHealth(h: Health) {
  try {
    fs.writeFileSync(HEALTH_PATH, JSON.stringify(h, null, 2) + "\n", "utf8")
  } catch (e) {
    log(`健康缓存写入失败: ${e}`)
  }
}
function alive(h: Health, line: string): { ok: boolean; why?: string } {
  const e = h[line]
  if (!e) return { ok: true }
  if (Date.now() > e.until) return { ok: true }
  if (!e.ok) return { ok: false, why: e.reason }
  return { ok: true }
}
function note(h: Health, line: string, ok: boolean, reason: string, ms: number | null) {
  h[line] = {
    ok,
    until: Date.now() + (ok ? HEALTH_TTL : ttlFor(reason, ms)),
    reason,
    at: Date.now(),
    ms: ms ?? (h[line] && h[line].ok ? h[line].ms : null),
  }
  saveHealth(h)
}
function ttlFor(reason: string, ms: number | null): number {
  if (/429/.test(reason)) return Math.min(msToNextMidnight(), 6 * 3600000)
  if (/401|402|subscription|billing|insufficient/i.test(reason)) return 6 * 3600000
  if (ms !== null && ms > SLOW_MS) return 10 * 60 * 1000 // 慢线 10min 后复测
  return DEAD_TTL_DEFAULT
}

/* ---------- 候选 ---------- */
type Cand = { providerID: string; line: string; modelKey: string; probe: "chat" | "get" | "trust"; order: number }

function modelKeysOf(entry: any): string[] {
  const keys = Object.keys(entry?.models || {})
  if (keys.length) return keys
  const wl: string[] = Array.isArray(entry?.whitelist) ? entry.whitelist : []
  return wl.map((x) => (x.includes("/") ? (x.split("/").pop() as string) : x))
}

function buildCandidates(cfg: any): Cand[] {
  const tokens = readJson(TOKENS_PATH, { tokens: [] }) || { tokens: [] }
  const free = readJson(FREELINES_PATH, {}) || {}
  const disabled = new Set<string>(cfg.disabled_providers || [])

  const byProvider = new Map<string, any>()
  const ACTIVE_RE = /^(active|usable|limited)/
  for (const t of tokens.tokens || []) {
    const pid = t?.opencode_provider
    if (!pid || typeof pid !== "string") continue
    const prev = byProvider.get(pid)
    if (!prev) {
      byProvider.set(pid, t)
      continue
    }
    // 同一 provider 可能被多条台账引用(如 scnet-maas / scnet-tokenplan): 取状态最优
    if (ACTIVE_RE.test(String(t.status || "")) && !ACTIVE_RE.test(String(prev.status || ""))) byProvider.set(pid, t)
  }

  const order = new Map<string, number>()
  const ro: string[] = Array.isArray(free.recommended_order) ? free.recommended_order : []
  ro.forEach((l, i) => {
    order.set(l, i)
    const tid = aliasToLine.get(l)
    if (tid && !order.has(tid)) order.set(tid, i)
  })
  const lineOk = (l: string): boolean | null => {
    for (const k of freeKeysFor(l)) {
      const v = (free.lines || {})[k]
      if (v) return !!v.ok
    }
    return null
  }

  const out: Cand[] = []
  for (const providerID of Object.keys(cfg.provider || {})) {
    if (disabled.has(providerID)) continue
    const entry = (cfg.provider as any)[providerID]
    const t = byProvider.get(providerID)
    const line: string = t?.id || providerID
    const st: string = String(t?.status || "active")
    if (/^(removed|blocked|disabled|not-purchased|expired)/.test(st)) continue
    if (t?.expires_at && Date.parse(t.expires_at) <= Date.now()) continue
    if (lineOk(line) === false) continue
    const models = modelKeysOf(entry)
    if (!models.length) continue
    const probe = GET_ONLY.has(providerID) ? "get" : NO_SCRIPT_PROBE.has(providerID) ? "trust" : "chat"
    const o = order.get(line)
    for (const key of models) out.push({ providerID, line, modelKey: key, probe, order: o === undefined ? 999 : o })
  }
  return out.sort((a, b) => a.order - b.order)
}

/* ---------- 探测(带计时) ---------- */
function resolveKey(raw: unknown): string | null {
  if (typeof raw !== "string" || !raw) return null
  const m = raw.match(/^\{env:([A-Za-z0-9_]+)\}$/)
  if (m) return process.env[m[1]] || null
  return raw
}

async function req(url: string, init: RequestInit, timeout: number): Promise<{ status: number | null; ms: number }> {
  const t0 = Date.now()
  try {
    const r = await fetch(url, { ...init, signal: AbortSignal.timeout(timeout) })
    return { status: r.status, ms: Date.now() - t0 }
  } catch {
    return { status: null, ms: Date.now() - t0 }
  }
}

type Probe = { c: Cand; ok: boolean; ms: number | null; why: string }

/** 单条探测: trust 线不发消息, 直接按巡检结论算通; get-only 只列模型。 */
async function probeOne(c: Cand, cfg: any): Promise<Probe> {
  if (c.probe === "trust") return { c, ok: true, ms: null, why: "trust(巡检结论)" }
  const entry = (cfg.provider as any)[c.providerID]
  const baseURL = entry?.options?.baseURL
  const apiKey = resolveKey(entry?.options?.apiKey)
  if (!baseURL || !apiKey) return { c, ok: true, ms: null, why: "内置/无凭证, 不代探" }
  if (c.probe === "get") {
    const r = await req(`${baseURL.replace(/\/+$/, "")}/models`, { headers: authHeaders(apiKey) }, PROBE_TIMEOUT)
    return { c, ok: r.status === 200, ms: r.status === 200 ? r.ms : null, why: r.status === 200 ? "GET 200" : `GET ${r.status ?? "断连"}` }
  }
  const id = entry?.models?.[c.modelKey]?.id || c.modelKey
  const body = JSON.stringify({ model: id, messages: [{ role: "user", content: "ping" }], max_tokens: 1 })
  let r = await req(`${baseURL.replace(/\/+$/, "")}/chat/completions`, {
    method: "POST",
    headers: authHeaders(apiKey),
    body,
  }, PROBE_TIMEOUT)
  if (r.status === 400) {
    // 个别网关不收 max_tokens
    r = await req(`${baseURL.replace(/\/+$/, "")}/chat/completions`, {
      method: "POST",
      headers: authHeaders(apiKey),
      body: JSON.stringify({ model: id, messages: [{ role: "user", content: "ping" }] }),
    }, PROBE_TIMEOUT)
  }
  const ok = r.status === 200
  return { c, ok, ms: ok ? r.ms : null, why: ok ? `chat ${r.status}` : `chat ${r.status ?? "断连/超时"}` }
}

/** 同时试两条: 当前线 + 推荐序下一条(跳过已知判死的)。 */
async function probePair(cfg: any, h: Health, startIdx: number, cands: Cand[]): Promise<Probe[]> {
  const targets: Cand[] = []
  for (let i = startIdx; i < cands.length && targets.length < 2; i++) {
    const c = cands[i]
    if (targets.some((t) => t.providerID === c.providerID)) continue
    if (!alive(h, c.line).ok) continue
    targets.push(c)
  }
  return Promise.all(targets.map((c) => probeOne(c, cfg)))
}

/** 从探测结果挑最优: 已测延迟的按快慢排, 未测的按推荐序兜底。 */
function chooseFrom(probes: Probe[]): Probe | null {
  const ok = probes.filter((p) => p.ok)
  if (!ok.length) return null
  const measured = ok.filter((p) => p.ms !== null).sort((a, b) => (a.ms as number) - (b.ms as number))
  return measured.length ? measured[0] : ok[0]
}

/* ---------- 写默认模型 ---------- */
function writeDefaultModel(providerID: string, modelKey: string) {
  const target = `${providerID}/${modelKey}`
  try {
    const parsed = readJson(CFG_PATH, null)
    if (!parsed) return false
    if (parsed.model === target) return false
    const stamp = new Date().toISOString().replace(/[:.]/g, "-")
    fs.copyFileSync(CFG_PATH, `${CFG_PATH}.bak_fallback_${stamp}`)
    parsed.model = target
    fs.writeFileSync(CFG_PATH, JSON.stringify(parsed, null, 2) + "\n", "utf8")
    log(`已切默认模型 -> ${target} (旧值备份 .bak_fallback_${stamp})`)
    pruneBackups()
    return true
  } catch (e) {
    log(`写默认模型失败: ${e}`)
    return false
  }
}

function pruneBackups() {
  try {
    const dir = path.dirname(CFG_PATH)
    const all = fs
      .readdirSync(dir)
      .filter((f) => f.startsWith("opencode.json.bak_fallback_"))
      .map((f) => ({ f, t: fs.statSync(path.join(dir, f)).mtimeMs }))
      .sort((a, b) => b.t - a.t)
    for (const x of all.slice(10)) fs.unlinkSync(path.join(dir, x.f))
  } catch {
    /* 清理失败无所谓 */
  }
}

function markDead(h: Health, line: string, reason: string, code: number | null) {
  let until = Date.now() + DEAD_TTL_DEFAULT
  if (code === 429) until = Date.now() + Math.min(msToNextMidnight(), 6 * 3600000)
  if (code === 401 || code === 402 || /subscription|billing|insufficient/i.test(reason)) until = Date.now() + 6 * 3600000
  h[line] = { ok: false, until, reason: `${code ?? "ERR"} ${reason}`.slice(0, 160), at: Date.now(), ms: null }
  saveHealth(h)
}

function pickNext(cfg: any, h: Health, skipProvider?: string): Cand | null {
  for (const c of buildCandidates(cfg)) {
    if (c.providerID === skipProvider) continue
    if (alive(h, c.line).ok) return c
  }
  return null
}

/* ---------- 插件 ---------- */
export default define({
  id: "model-fallback",
  async setup(_ctx: any) {
    if (process.env.OPENCODE_NO_FALLBACK === "1") {
      log("OPENCODE_NO_FALLBACK=1, 本次跳过自动选路")
      return
    }
    const cfg = readJson(CFG_PATH, null)
    if (!cfg) return
    const h = loadHealth()
    const cands = buildCandidates(cfg)
    if (!cands.length) {
      log("没有可用候选线路(全被台账/巡检判死), 保留现有 model")
      return
    }
    const cur: string = cfg.model || ""
    const curProvider = cur.split("/")[0]
    const curIdx = cands.findIndex((c) => c.providerID === curProvider)

    // A) 当前 provider 已不在候选(被删/禁用/过期) -> 并行试前两条, 选快的
    if (curIdx < 0) {
      log(`当前 model ${cur} 的 provider 已不在候选线路内, 并行试两条择优`)
      const probes = await probePair(cfg, h, 0, cands)
      for (const p of probes) note(h, p.c.line, p.ok, p.why, p.ms)
      const best = chooseFrom(probes) || pickNext(cfg, h)
      if (best) {
        log(`改用 ${best.c.providerID}/${best.c.modelKey} (${best.why}${best.ms !== null ? " " + best.ms + "ms" : ""})`)
        writeDefaultModel(best.c.providerID, best.c.modelKey)
      } else log("前两条都不可用, 保留现有 model")
      return
    }

    const curCand = cands[curIdx]
    const curLine = curCand.line

    // B) 当前线已判死 -> 试下一条(含当前线共两条)
    if (!alive(h, curLine).ok) {
      const nxt = pickNext(cfg, h, curProvider)
      if (nxt) {
        log(`启动时 ${curLine} 判死(${alive(h, curLine).why}) -> 切 ${nxt.providerID}/${nxt.modelKey}`)
        writeDefaultModel(nxt.providerID, nxt.modelKey)
      } else log(`启动时 ${curLine} 判死(${alive(h, curLine).why}), 但无其他活线`)
      return
    }

    // C) 缓存新鲜 -> 不动(活着且不慢, 选线归 select_model)
    const e = h[curLine]
    if (e && e.ok && Date.now() - e.at < HEALTH_TTL) return

    // D) 并行试「当前线 + 次优线」: 活着但太慢 -> 按增益切换
    const probes = await probePair(cfg, h, curIdx, cands)
    for (const p of probes) note(h, p.c.line, p.ok, p.why, p.ms)
    const me = probes.find((p) => p.c.providerID === curProvider)
    if (!me || !me.ok) {
      const best = chooseFrom(probes.filter((p) => p.c.providerID !== curProvider))
      if (best) {
        log(`当前线 ${curLine} 探测失败(${me?.why}) -> 切 ${best.c.providerID}/${best.c.modelKey} (${best.ms ?? "?"}ms)`)
        writeDefaultModel(best.c.providerID, best.c.modelKey)
      } else log(`当前线 ${curLine} 探测失败(${me?.why}), 备选也不通, 保留现有 model`)
      return
    }
    const alt = probes.find((p) => p.c.providerID !== curProvider && p.ok && p.ms !== null)
    if (me.ms !== null && me.ms > SLOW_MS && alt && alt.ms !== null && alt.ms * SWITCH_GAIN < me.ms) {
      log(`慢线退避: ${curLine} ${me.ms}ms > ${SLOW_MS}ms, ${alt.c.line} 仅 ${alt.ms}ms(快 ${Math.round(me.ms / (alt.ms as number) * 10) / 10}x) -> 切 ${alt.c.providerID}/${alt.c.modelKey}`)
      writeDefaultModel(alt.c.providerID, alt.c.modelKey)
      return
    }
    log(`当前线路 ${curLine}(${curProvider}/${curCand.modelKey}) 探测通过 ${me.ms ?? "未测"}ms, 不动 model`)
  },

  /* 运行时: 错误事件 -> 判死当前线路并切到下一条活线 */
  async event(input: any) {
    const ev = input?.event
    const type: string = ev?.type || ""
    if (!/error/i.test(type)) return
    const txt: string = JSON.stringify(ev?.properties || {}).slice(0, 4000)
    const codeM = txt.match(/"(?:statusCode|status)"\s*:\s*(\d{3})/) || txt.match(/\b(401|402|403|415|429|500|502|503)\b/)
    const code = codeM ? Number(codeM[1]) : null
    const msgM = txt.match(/"(?:message|msg|error)"\s*:\s*"([^"]{0,140})"/)
    const reason = (msgM && msgM[1]) || "unknown"
    if (!code && !/ECONNREFUSED|timeout|ETIMEDOUT|fetch failed/i.test(txt)) return

    const cfg = readJson(CFG_PATH, null)
    if (!cfg) return
    const h = loadHealth()
    const cands = buildCandidates(cfg)
    const curProvider = (cfg.model || "").split("/")[0]
    const line = cands.find((c) => c.providerID === curProvider)?.line || curProvider
    markDead(h, line, reason, code)
    const nxt = pickNext(cfg, h, curProvider)
    if (!nxt) {
      log(`event: ${line} 判死(${code} ${reason}), 已无其他活线`)
      return
    }
    log(`event: ${line} 判死(${code} ${reason}) -> 自动切 ${nxt.providerID}/${nxt.modelKey}`)
    writeDefaultModel(nxt.providerID, nxt.modelKey)
  },

  /* 按消息兜底: 本条消息要用的线路已判死 -> 就地换线 */
  async "chat.message"(inp: any, _out: any) {
    const m = inp?.model
    if (!m || !m.providerID) return
    const cfg = readJson(CFG_PATH, null)
    if (!cfg) return
    const h = loadHealth()
    const cands = buildCandidates(cfg)
    const line = cands.find((c) => c.providerID === m.providerID)?.line || m.providerID
    if (alive(h, line).ok) return
    const nxt = pickNext(cfg, h, m.providerID)
    if (!nxt) return
    m.providerID = nxt.providerID
    m.modelID = nxt.modelKey
    log(`chat.message: ${line} 判死, 本条消息改用 ${nxt.providerID}/${nxt.modelKey}`)
  },
})
