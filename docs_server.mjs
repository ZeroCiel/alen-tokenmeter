// ALEN 知识库 · 局域网文档站 (docs_server.mjs)
// 用途: 把 knowledge/ 与 ALEN 总MD 以只读网页形式搬到局域网(手机/别的机器都能看),
//       供 agent 与用户直接开链接, 不用再翻本地文件。
//       2026-11-24: 首页加「任务池概览」, 手机同 Wi-Fi 打开即见待办/在办/已完成数量。
//       2026-12-09: 新增「最近报告 / 报告存档」分组(按修改时间倒序, 新的在前), 交付报告手机可读。
// 启动: node docs_server.mjs [--port 8802] [--host 0.0.0.0]
// 只读: 不提供任何写操作。
import fs from "node:fs";
import http from "node:http";
import path from "node:path";

const DIRS = [
  // 交付/调研类单篇报告(工作区), byDate = 卡片按修改时间倒序
  {
    id: "reports",
    label: "最近报告",
    dir: "D:/Backup/Documents/deepseek-harness/default-workspace",
    only: [
      "FINAL-PLAN-2026-12-07.md",
      "MULTI-AGENT-ORCHESTRATION-RESEARCH-2026-12-07.md",
      "WORK-CREDIT-MULTI-AGENT-ORCHESTRATION-2026-12-07.md",
      "_quota_team_final.md",
    ],
    byDate: true,
  },
  // 存档报告(知识库归档目录)
  { id: "reports-archive", label: "报告存档", dir: "D:/Backup/Documents/deepseek-harness/knowledge/_archive/reports-20261207", byDate: true },
  { id: "alen", label: "ALEN 总MD", dir: "D:/Backup/Documents/deepseek-harness/default-workspace", only: ["ALEN-总MD.md"] },
  { id: "knowledge", label: "知识库", dir: "D:/Backup/Documents/deepseek-harness/knowledge" },
];
// 任务池服务 (taskpool-service) 的本机回环地址; 只由本服务代理, 不把 token 暴露给手机
const TASKPOOL_BASE = "http://127.0.0.1:8770";
const TASKPOOL_TOKEN_FILE = "C:/Users/Administrator/AppData/Roaming/app/phone-token.txt";
const argv = process.argv.slice(2);
const argOf = (k, d) => { const i = argv.indexOf(k); return i >= 0 ? argv[i + 1] : d; };
const PORT = Number(argOf("--port", "8802"));
const HOST = argOf("--host", "0.0.0.0");

function listDocs() {
  const out = [];
  for (const g of DIRS) {
    let files = [];
    try { files = fs.readdirSync(g.dir, { withFileTypes: true }); } catch { continue; }
    for (const f of files) {
      if (!f.isFile() || !f.name.endsWith(".md")) continue;
      if (g.only && !g.only.includes(f.name)) continue;
      if (/\.bak|\.archived/.test(f.name)) continue;
      const p = path.join(g.dir, f.name);
      let text = "";
      try { text = fs.readFileSync(p, "utf8"); } catch { continue; }
      let purpose = (text.match(/>\s*\*\*用途\*\*[:：]\s*(.+)/) || [])[1] || "";
      // 报告类文档没有「用途」行: 兜底取首段引用(> 开头)或首个标题, 列表页才有得看
      if (!purpose) {
        purpose = (text.match(/^>\s*(.+)$/m) || [])[1] || (text.match(/^#\s+(.+)$/m) || [])[1] || "";
      }
      const verified = (text.match(/>\s*\*\*最后验证\*\*[:：]\s*(.+)/) || [])[1] || "";
      out.push({ group: g.id, groupLabel: g.label, name: f.name, purpose: purpose.trim(), verified: verified.trim(), byDate: !!g.byDate, mtime: fs.statSync(p).mtime });
    }
  }
  // 分组顺序按 DIRS 声明; 组内: byDate 按修改时间倒序(新报告在前), 其余按文件名
  const order = new Map(DIRS.map((g, i) => [g.id, i]));
  return out.sort((a, b) =>
    (order.get(a.group) ?? 99) - (order.get(b.group) ?? 99) ||
    (a.byDate && b.byDate ? b.mtime - a.mtime : a.name.localeCompare(b.name)));
}

function esc(s) { return String(s).replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;"); }

// 拉任务池列表(回环+token), 失败返回 null —— 页面照常出, 只是显示「任务池离线」
async function fetchTasks() {
  try {
    const token = fs.readFileSync(TASKPOOL_TOKEN_FILE, "utf8").trim();
    const r = await fetch(`${TASKPOOL_BASE}/tasks?token=${encodeURIComponent(token)}`, { signal: AbortSignal.timeout(3000) });
    const j = await r.json();
    return Array.isArray(j.tasks) ? j.tasks : null;
  } catch {
    return null;
  }
}

function fmtTime(ms) {
  if (!ms) return "";
  const d = new Date(ms);
  return `${d.getMonth() + 1}/${d.getDate()} ${String(d.getHours()).padStart(2, "0")}:${String(d.getMinutes()).padStart(2, "0")}`;
}

// 极简 Markdown -> HTML（标题/粗体/行内码/代码块/列表/表格/链接/引用/分隔线）
function md2html(md) {
  const lines = md.replace(/\r\n/g, "\n").split("\n");
  let out = [], inCode = false, inTable = false, listOpen = false;
  const closeList = () => { if (listOpen) { out.push("</ul>"); listOpen = false; } };
  const closeTable = () => { if (inTable) { out.push("</tbody></table>"); inTable = false; } };
  for (const raw of lines) {
    let l = raw;
    if (/^```/.test(l)) {
      closeList(); closeTable();
      out.push(inCode ? "</code></pre>" : "<pre><code>");
      inCode = !inCode; continue;
    }
    if (inCode) { out.push(esc(l)); continue; }
    if (/^\s*$/.test(l)) { closeList(); closeTable(); continue; }
    if (/^\s*\|.*\|\s*$/.test(l)) {
      const cells = l.trim().replace(/^\||\|$/g, "").split("|").map(c => c.trim());
      if (cells.every(c => /^:?-{2,}:?$/.test(c))) continue;
      if (!inTable) { closeList(); out.push('<table><thead>'); inTable = true; out.push("<tr>" + cells.map(c => `<th>${inline(c)}</th>`).join("") + "</tr></thead><tbody>"); }
      else out.push("<tr>" + cells.map(c => `<td>${inline(c)}</td>`).join("") + "</tr>");
      continue;
    }
    closeTable();
    let m;
    if ((m = l.match(/^(#{1,4})\s+(.*)$/))) { closeList(); out.push(`<h${m[1].length}>${inline(m[2])}</h${m[1].length}>`); continue; }
    if (/^>\s?/.test(l)) { closeList(); out.push(`<blockquote>${inline(l.replace(/^>\s?/, ""))}</blockquote>`); continue; }
    if (/^\s*[-*]\s+\[[ x]\]\s+/.test(l)) { closeList(); out.push(`<div class="task">${inline(l.replace(/^\s*[-*]\s+/, ""))}</div>`); continue; }
    if ((m = l.match(/^\s*[-*]\s+(.*)$/))) { if (!listOpen) { out.push("<ul>"); listOpen = true; } out.push(`<li>${inline(m[1])}</li>`); continue; }
    if (/^---+$/.test(l.trim())) { closeList(); out.push("<hr>"); continue; }
    closeList(); out.push(`<p>${inline(l)}</p>`);
  }
  closeList(); closeTable(); if (inCode) out.push("</code></pre>");
  return out.join("\n");
}
function inline(s) {
  let t = esc(s);
  t = t.replace(/`([^`]+)`/g, "<code>$1</code>");
  t = t.replace(/\*\*([^*]+)\*\*/g, "<strong>$1</strong>");
  t = t.replace(/\[([^\]]+)\]\(([^)]+)\)/g, '<a href="$2">$1</a>');
  return t;
}

const CSS = `:root{--bg:#0f1218;--panel:#171c25;--line:#242c3a;--txt:#e6ebf5;--dim:#8b96ab;--acc:#6f9bff}
*{box-sizing:border-box}body{margin:0;background:var(--bg);color:var(--txt);font:15px/1.75 "Microsoft YaHei UI",system-ui,sans-serif}
.wrap{max-width:980px;margin:0 auto;padding:20px 18px 60px}
h1{font-size:22px;margin:0 0 6px}h2{font-size:17px;margin:26px 0 8px;border-bottom:1px solid var(--line);padding-bottom:6px}
h3{font-size:15px;margin:18px 0 6px}
a{color:var(--acc);text-decoration:none}a:hover{text-decoration:underline}
.sub{color:var(--dim);font-size:12px;margin-bottom:18px}
.card{display:block;background:var(--panel);border:1px solid var(--line);border-radius:10px;padding:11px 13px;margin-bottom:8px}
.card .n{font-weight:600}.card .p{color:var(--dim);font-size:12.5px;margin-top:2px}
.tag{display:inline-block;font-size:11px;color:var(--dim);border:1px solid var(--line);border-radius:99px;padding:0 7px;margin-left:6px}
table{border-collapse:collapse;width:100%;margin:10px 0;font-size:13.5px}th,td{border:1px solid var(--line);padding:6px 9px;text-align:left}
th{background:#1d2431;color:#cbd6ea}code{background:#1b2230;border:1px solid var(--line);border-radius:5px;padding:1px 5px;font-size:13px}
pre{background:#121826;border:1px solid var(--line);border-radius:8px;padding:12px;overflow:auto}pre code{background:none;border:0;padding:0}
blockquote{margin:10px 0;padding:8px 12px;border-left:3px solid var(--acc);background:#141b26;color:#c6d2e8}
ul{padding-left:22px}hr{border:0;border-top:1px solid var(--line);margin:22px 0}
.task{color:var(--dim);font-size:13px}.back{font-size:13px;color:var(--dim)}
.stats{display:grid;grid-template-columns:repeat(4,1fr);gap:8px;margin:12px 0 4px}
.stat{background:var(--panel);border:1px solid var(--line);border-radius:10px;padding:10px 6px;text-align:center}
.stat b{display:block;font-size:20px;line-height:1.2}.stat span{font-size:11.5px;color:var(--dim)}
.plist .card{border-left:3px solid var(--line)}.plist .card.s-pending{border-left-color:#e8b64c}
.plist .card.s-claimed{border-left-color:#6f9bff}.plist .card.s-done{border-left-color:#4cc38a}
.plist .card.s-failed{border-left-color:#e06c6c}
.meta{color:var(--dim);font-size:11.5px;margin-top:3px}
@media(max-width:520px){.stats{grid-template-columns:repeat(2,1fr)}.wrap{padding:14px 12px 50px}}
`;

function page(title, body) {
  return `<!doctype html><html lang="zh-CN"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1"><title>${esc(title)}</title><style>${CSS}</style></head>
<body><div class="wrap">${body}</div></body></html>`;
}

const server = http.createServer(async (req, res) => {
  const u = new URL(req.url, "http://x");
  const send = (code, html) => { res.writeHead(code, { "Content-Type": "text/html; charset=utf-8" }); res.end(html); };

  if (u.pathname === "/" || u.pathname === "/index.html") {
    const docs = listDocs();
    const tasks = await fetchTasks();
    const groups = {};
    for (const d of docs) (groups[d.groupLabel] ||= []).push(d);
    let body = `<h1>ALEN 局域网站</h1><div class="sub">手机同 Wi-Fi 可直接看 · ${docs.length} 篇文档 · 生成于 ${new Date().toLocaleString("zh-CN", { hour12: false })}</div>`;

    // 用途: 手机上一眼看到任务池还有多少活、哪些在跑、哪些已完成
    body += `<h2>任务池</h2>`;
    if (tasks) {
      const cnt = (s) => tasks.filter((t) => t.status === s).length;
      const cls = (s) => ['pending', 'claimed', 'done', 'failed'].includes(s) ? s : 'other';
      const esc2 = (s) => String(s).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
      body += `<div class=stats>`;
      body += `<div class=stat><b>${cnt('pending')}</b><span>待领</span></div>`;
      body += `<div class=stat><b>${cnt('claimed')}</b><span>在办</span></div>`;
      body += `<div class=stat><b>${cnt('done')}</b><span>已完成</span></div>`;
      body += `<div class=stat><b>${cnt('failed')}</b><span>失败</span></div>`;
      body += `</div><div class=plist>`;
      for (const t of tasks.slice(0, 12)) {
        const raw = String(t.text || t.title || t.prompt || '').replace(/\s+/g, ' ').slice(0, 120);
        body += `<div class=card s-${cls(t.status)}>`;
        body += `<div class=n>${esc2(t.agent || '未指派')} <span class=tag>${esc2(t.status || '?')}</span></div>`;
        body += `<div class=p>${esc2(raw || '（无正文）')}</div>`;
        body += `<div class=meta>${fmtTime(t.createdAt || t.receivedAt)}${t.claimedAt ? ' · 领于 ' + fmtTime(t.claimedAt) : ''}</div>`;
        body += `</div>`;
      }
      body += `</div><div class=sub>只显示最近 12 条，每次刷新重取。</div>`;
    } else {
      body += `<div class=card><div class=n>任务池离线</div><div class=p>8770 没响应（taskpool-service 未运行或 token 读不到）。下方文档照常可看。</div></div>`;
    }
    body += `<div class=note>用途: 在手机上看任务进度、全部知识库与总MD 文档；只读，不改任何数据。派单/领活仍用星图客户端。</div>`;

    for (const [label, arr] of Object.entries(groups)) {
      body += `<h2>${esc(label)}</h2>`;
      for (const d of arr) {
        const dateTag = d.byDate ? `<span class="tag">${fmtTime(d.mtime)}</span>` : "";
        body += `<a class="card" href="/doc?g=${encodeURIComponent(d.group)}&n=${encodeURIComponent(d.name)}">
          <div class="n">${esc(d.name.replace(/\.md$/, ""))}${dateTag}${d.verified ? `<span class="tag">验证 ${esc(d.verified)}</span>` : ""}</div>
          <div class="p">${esc(d.purpose || "（未写用途）")}</div></a>`;
      }
    }
    return send(200, page("ALEN 局域网站", body));
  }

  if (u.pathname === "/doc") {
    const gid = u.searchParams.get("g") || "";
    const name = u.searchParams.get("n") || "";
    const g = DIRS.find(x => x.id === gid);
    if (!g || !/^[\w\-. \u4e00-\u9fa5]+\.md$/.test(name)) return send(400, page("参数错误", "<p>参数不合法</p>"));
    // 目录内解析, 防目录穿越
    const full = path.resolve(g.dir, path.basename(name));
    if (!full.startsWith(path.resolve(g.dir))) return send(400, page("越界", "<p>路径不合法</p>"));
    let md = "";
    try { md = fs.readFileSync(full, "utf8"); } catch { return send(404, page("未找到", "<p>文件不存在</p>")); }
    const body = `<div class="back"><a href="/">← 返回索引</a> · ${esc(name)}</div>${md2html(md)}`;
    return send(200, page(name, body));
  }

  // 纯文本接口, 给 agent 直接取用
  if (u.pathname === "/api/list") {
    res.writeHead(200, { "Content-Type": "application/json; charset=utf-8" });
    return res.end(JSON.stringify(listDocs().map(d => ({ group: d.group, name: d.name, purpose: d.purpose, verified: d.verified })), null, 1));
  }
  if (u.pathname === "/api/doc") {
    const gid = u.searchParams.get("g") || "";
    const name = path.basename(u.searchParams.get("n") || "");
    const g = DIRS.find(x => x.id === gid);
    if (!g) { res.writeHead(400); return res.end("bad group"); }
    try {
      const md = fs.readFileSync(path.resolve(g.dir, name), "utf8");
      res.writeHead(200, { "Content-Type": "text/markdown; charset=utf-8" });
      return res.end(md);
    } catch { res.writeHead(404); return res.end("not found"); }
  }
  send(404, page("404", "<p>没有这个页面</p>"));
});

server.listen(PORT, HOST, () => console.log(`docs-server on http://127.0.0.1:${PORT} (LAN: http://<本机IP>:${PORT})`));
