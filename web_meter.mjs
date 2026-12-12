// ALEN 额度条 · 网页版 (web_meter.mjs)
// 用途: 把桌面额度条的同一批台账数据搬到浏览器里看(手机同网也能开), 并提供
//       待复测任务的 复测/忽略/丢弃/充值 四个动作。
// 启动: node web_meter.mjs [--port 8801] [--host 0.0.0.0]
// 安全: 默认监听 0.0.0.0(手机同网只看); 写操作(忽略/丢弃/复测)仅允许本机 127.0.0.1 发起。
import fs from "node:fs";
import http from "node:http";
import path from "node:path";
import { execFile } from "node:child_process";

const BASE = "D:/Backup/Documents/deepseek-harness/TokenMeter";
const TOK = "D:/Backup/Documents/deepseek-harness/default-workspace/tokens";
const py = (f) => path.join(BASE, f);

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
    out.push({ name: short, right, frac: mfrac, cls: mcls, tip: tip.join("\n") });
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

  return {
    updated: new Date().toLocaleString("zh-CN", { hour12: false }),
    counts: {
      total: rows.length,
      ok: rows.filter(r => r.cls === "ok").length,
      warn: rows.filter(r => r.cls === "warn").length,
      bad: rows.filter(r => r.cls === "bad").length,
    },
    rows,
    tasks: (tasks.tasks || []),
    local: (local.lines || []),
    recommended: fl.recommended_order || [],
  };
}

function run(task) {
  const child = execFile("python", task, { cwd: BASE, windowsHide: true }, () => {});
  child.unref?.();
}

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
.ok .dot{background:var(--green)} .warn .dot{background:var(--orange)} .bad .dot{background:var(--red)} .unk .dot{background:var(--gray)}
.ok::before{background:var(--green)} .warn::before{background:var(--orange)} .bad::before{background:var(--red)}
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
.mdl.warn .mbar b{background:var(--orange)}
.mdl.bad .mbar b{background:var(--red)}
.mdl .mrt{color:var(--dim);font-size:11px;text-align:right;white-space:nowrap;flex:0 0 auto}
@media(max-width:520px){.mdls{margin-left:12px}.mdl{gap:4px}.mdl .mnm{max-width:38%}}
@media(min-width:560px){.nm .pill{display:inline-block}}
.meta{color:var(--dim);font-size:12px;margin-left:auto;text-align:right;white-space:nowrap}
.bar{position:relative;flex:1 1 auto;min-width:var(--barMin);height:var(--barH,8px);border-radius:99px;background:var(--barSlot);border:1px solid var(--barEdge);overflow:hidden}
.bar b{display:block;height:100%;border-radius:99px;background:var(--gray);min-width:var(--barH,8px)}
.bar b::after{content:"";display:block;height:4px;margin:1px 2px 0;border-radius:99px;background:var(--barGloss);opacity:.35}
.ok .bar b{background:var(--green)} .warn .bar b{background:var(--orange)} .bad .bar b{background:var(--red)}
.pill{font-size:11px;border:1px solid var(--line);border-radius:99px;padding:1px 7px;color:var(--dim);margin-left:6px}
.task{background:var(--cardBg);border:1px solid var(--cardBrd);border-radius:var(--radius);padding:8px 10px;margin-bottom:var(--gap)}
.task.imp{border-color:#6b4a12;background:#241d10}
.thead{display:flex;align-items:center;gap:8px}
.tname{font-weight:600;color:var(--orange)}
.treason{color:var(--dim);font-size:12px}
.btns{display:flex;gap:6px;margin-left:auto}
button{background:#232833;color:var(--dim);border:1px solid var(--line);border-radius:6px;font-size:12px;padding:4px 9px;cursor:pointer}
button:hover{color:var(--txt);border-color:#3a4150}
button.warn{background:#3a2a12;color:var(--orange);border-color:#59401a}
button.danger{background:#3a1d1d;color:#eb8f88;border-color:#5a2a2a}
button.pri{background:#1d2b3a;color:var(--blue);border-color:#2a4560}
.foot{color:#5a6270;font-size:11px;margin-top:18px;text-align:center}
@media(max-width:520px){.meta{font-size:11px}.nm{max-width:40vw}}
</style></head><body>
<h1>ALEN 额度条 <span class="pill">网页版</span></h1>
<div class="sub" id="sub">加载中…</div>
<div class="badges" id="badges"></div>
<h2>线路</h2><div id="lines"></div>
<h2 id="taskTitle">待复测任务</h2><div id="tasks"></div>
<h2>本地模型</h2><div id="local"></div>
<div class="foot">数据同源: tokens\\TOKENS.json + FREE-LINES-status.json · 每 20 秒自动刷新 · 写操作仅限本机</div>
<script>
const LABEL={ok:"可用",warn:"注意",bad:"不可用",unk:"未知"};
function esc(s){
  return String(s==null?"":s).replace(/[&<>"']/g,c=>({"&":"&amp;","<":"&lt;",">":"&gt;",'"':"&quot;","'":"&#39;"}[c]));
}
// click a line row to expand/collapse its models; open set persists in sessionStorage
document.addEventListener("click",e=>{
  const row=e.target.closest(".row.has");
  if(!row) return;
  const id=row.dataset.id;
  const open=JSON.parse(sessionStorage.getItem("alen.exp")||"[]");
  const i=open.indexOf(id);
  if(i>=0){ open.splice(i,1); } else { open.push(id); }
  sessionStorage.setItem("alen.exp",JSON.stringify(open));
  const on=i<0;
  row.classList.toggle("exp",on);
  const box=document.querySelector('.mdls[data-for="'+CSS.escape(id)+'"]');
  if(box) box.classList.toggle("on",on);
  const car=row.querySelector(".car");
  if(car) car.textContent=on?"▾":"▸";
});

async function load(){
  try{
    const s=await (await fetch("/api/state")).json();
    document.getElementById("sub").textContent="更新于 "+s.updated+" · 推荐顺序: "+(s.recommended.join(" > ")||"—");
    document.getElementById("badges").innerHTML=[
      ["总线路",s.counts.total,""],["可用",s.counts.ok,"var(--green)"],
      ["注意",s.counts.warn,"var(--orange)"],["不可用",s.counts.bad,"var(--red)"]
    ].map(([k,v,c])=>\`<div class="b">\${k}<i style="color:\${c||'var(--txt)'}">\${v}</i></div>\`).join("");
    const open=JSON.parse(sessionStorage.getItem("alen.exp")||"[]");
    document.getElementById("lines").innerHTML=s.rows.map(r=>{
      const mdl=r.mdl||[], can=mdl.length>0, isOpen=can&&open.indexOf(r.id)>=0;
      const inner=mdl.map(m=>{
        const pct=((m.frac||0)*100).toFixed(1);
        return \`<div class="mdl \${m.cls}" title="\${esc(m.tip)}"><span class="mnm">\${esc(m.name)}</span><span class="mbar"><b style="width:\${pct}%"></b></span><span class="mrt">\${esc(m.right)}</span></div>\`;
      }).join("");
      return \`<div class="row \${r.cls}\${can?" has":""}\${isOpen?" exp":""}" data-id="\${esc(r.id)}">
        <span class="car">\${can?(isOpen?"▾":"▸"):""}</span>
        <span class="dot"></span>
        <span class="nm">\${esc(r.name)}<span class="pill">\${esc(r.id)}</span></span>
        <span class="bar" title="剩余 \${Math.round((r.frac||0)*100)}%"><b style="width:\${((r.frac||0)*100).toFixed(1)}%"></b></span>
        <span class="meta">\${r.latency?r.latency+"ms · ":""}\${esc(r.expire||LABEL[r.cls])}\${r.models?" · "+r.models+"型":""}</span>
      </div>
      <div class="mdls\${isOpen?" on":""}" data-for="\${esc(r.id)}">\${inner}</div>\`;
    }).join("")||'<div class="row unk"><span class="dot"></span><span class="nm">无数据</span></div>';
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
async function act(kind,id,url){
  if(kind==="url"){ window.open(url,"_blank"); return; }
  if(kind==="discard" && !confirm("确认不要了? 丢弃后永久不再提醒: "+id)) return;
  if(kind==="probe"){ await fetch("/api/probe",{method:"POST"}); alert("已启动全量复测(后台 1-2 分钟)"); }
  else{ const r=await fetch("/api/task/"+kind,{method:"POST",headers:{"Content-Type":"application/json"},body:JSON.stringify({id})});
        if(!r.ok){ alert(await r.text()); return; } }
  setTimeout(load,1200); setTimeout(load,6000);
}
load(); setInterval(load,20000);
</script></body></html>`;

const server = http.createServer((req, res) => {
  const u = new URL(req.url, "http://x");
  const fromLoopback = /^(127\.0\.0\.1|::1|::ffff:127\.0\.0\.1)$/.test(req.socket.remoteAddress || "");
  const json = (code, obj) => {
    res.writeHead(code, { "Content-Type": "application/json; charset=utf-8" });
    res.end(JSON.stringify(obj));
  };
  if (u.pathname === "/" || u.pathname === "/index.html") {
    res.writeHead(200, { "Content-Type": "text/html; charset=utf-8" });
    return res.end(PAGE);
  }
  if (u.pathname === "/api/state") return json(200, state());
  if (u.pathname.startsWith("/api/") && req.method === "POST") {
    if (!fromLoopback) return json(403, { error: "写操作仅限本机(127.0.0.1)发起, 手机可查看" });
    if (u.pathname === "/api/probe") { run([py("probe_models.py")]); return json(200, { ok: true }); }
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

server.listen(PORT, HOST, () => {
  console.log(`web-meter on http://127.0.0.1:${PORT}  (LAN: http://<本机IP>:${PORT})`);
  try { fs.appendFileSync(path.join(BASE, "tokenmeter.log"), `${new Date().toISOString()} [web-meter] listening ${HOST}:${PORT}\n`); } catch {}
});
