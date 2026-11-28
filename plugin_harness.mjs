// 插件逻辑隔离测试台：shim 掉 define，直接调 setup / event / chat.message
import fs from "node:fs"
import path from "node:path"
import os from "node:os"

const DIR = "D:/Backup/Documents/deepseek-harness/default-workspace/.opencode/plugins/model-fallback"
const CFG = path.join(os.homedir(), ".config", "opencode", "opencode.json")
const HEALTH = path.join(os.homedir(), ".config", "opencode", "line-health.json")
const LOG = path.join(os.homedir(), ".config", "opencode", "model-fallback.log")

// 1) 生成 shim 副本
fs.writeFileSync(path.join(DIR, "shim.mjs"), 'export const define = (o) => o\n', "utf8")
let src = fs.readFileSync(path.join(DIR, "index.ts"), "utf8")
src = src.replace(/import \{ define \} from "@opencode-ai\/plugin\/v2\/promise"/, 'import { define } from "./shim.mjs"')
fs.writeFileSync(path.join(DIR, "__test.ts"), src, "utf8")

const mod = await import("file:///" + path.join(DIR, "__test.ts").replace(/\\/g, "/"))
const hooks = mod.default
console.log("导出键:", Object.keys(hooks))

const snapshot = fs.readFileSync(CFG, "utf8")
const modelOf = () => JSON.parse(fs.readFileSync(CFG, "utf8-sig" === "utf8" ? "utf8" : "utf8").replace(/^\uFEFF/, "")).model
function setModel(m) {
  const d = JSON.parse(fs.readFileSync(CFG, "utf8").replace(/^\uFEFF/, ""))
  d.model = m
  fs.writeFileSync(CFG, JSON.stringify(d, null, 2) + "\n", "utf8")
}
function clearHealth() { try { fs.unlinkSync(HEALTH) } catch {} }
function seedHealth(o) { fs.writeFileSync(HEALTH, JSON.stringify(o, null, 2), "utf8") }
function logTail(n) {
  const L = fs.readFileSync(LOG, "utf8").trim().split(/\r?\n/)
  return L.slice(-n)
}

// 场景 A: 当前线路活着 -> 不许改 model
console.log("\n=== A) 活线路不动 model ===")
setModel("opencode/deepseek-v4.1-flash-free"); clearHealth()
await hooks.setup({})
console.log("  model =", modelOf())
console.log("  health =", fs.existsSync(HEALTH) ? fs.readFileSync(HEALTH, "utf8").replace(/\s+/g, " ") : "{}")
console.log("  log:", logTail(2).join(" || "))

// 场景 B: 当前线路判死 -> 自动切下一条
console.log("\n=== B) 判死自动跳线 ===")
setModel("zhipu/glm-4-flash")
seedHealth({ zhipu: { ok: false, until: Date.now() + 3600000, reason: "429 test-seed", at: Date.now() } })
await hooks.setup({})
console.log("  model =", modelOf())
console.log("  log:", logTail(2).join(" || "))

// 场景 C: event 收到 429 错误事件 -> 判死 + 切
console.log("\n=== C) event 判死并切 ===")
clearHealth()
await hooks.event({ event: { type: "session.error", properties: { error: { name: "APIError", statusCode: 429, message: "insufficient quota" } } } })
console.log("  model =", modelOf())
console.log("  log:", logTail(2).join(" || "))

// 场景 D: chat.message 对已判死线路就地换线
console.log("\n=== D) chat.message 换线 ===")
seedHealth({ "opencode-zen-builtin": { ok: false, until: Date.now() + 3600000, reason: "402 seeded", at: Date.now() } })
const inp = { sessionID: "s1", model: { providerID: "opencode", modelID: "deepseek-v4.1-flash-free" } }
await hooks["chat.message"](inp, {})
console.log("  改后 model =", JSON.stringify(inp.model))
console.log("  log:", logTail(1).join(" || "))

// 还原
fs.writeFileSync(CFG, snapshot, "utf8")
try { fs.unlinkSync(HEALTH) } catch {}
try { fs.unlinkSync(path.join(DIR, "__test.ts")) } catch {}
try { fs.unlinkSync(path.join(DIR, "shim.mjs")) } catch {}
console.log("\n已还原 opencode.json 与测试产物")
