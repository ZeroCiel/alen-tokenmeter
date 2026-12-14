# TokenMeter 多代理协作契约（2026-11-29）

> 给所有在此产品上干活的 agent：**文件所有权不重叠，数据桥走 JSON**。违反此契约=互相覆盖返工。

## 产品整合令（2026-11-30 产品终裁）：单一窗

**屏幕只剩右下角一个窗**（额度条主条 + 展开的侧边栏工作台），两个独立浮窗进程全部退役：

- **AirSoraPanel.ps1（白云协作台）** 与 **WechatCollector.ps1（微信收集器）** 两个独立进程退役，文件已改名存档为 `retired-AirSoraPanel.ps1.txt` / `retired-WechatCollector.ps1.txt`（保留逻辑供核对；勿改回 .ps1、勿删）。
- **主条侧边栏（385↔685 左展机制不变）扩容为完整工作台**，功能并入：
  - 顶部：任务池状态条（`⏱ 派单:<…> · 检查:<…> · 📋 N单待派X完成Y`，异常整行橙/红）+ 📚知识库按钮 + 收集器状态行（`📬 微信收集: 上次<日期> · 下次<天数>` + ⟳收集 强制跑按钮）。
  - 中部：任务列表（● status 色点 + title + agent 标签，★Sora 置顶，10s 自刷）+ @agent 指派条（opencode/zcode/dsh桌面/子代理/任意*）+ 回复框 + 「指派 →」按钮（POST /outbox）。
  - 底部：汇总行（额度 X/N · 30天平均）+ 星图动态 + 异常行清单。
- **收集器逻辑并入主条**：排程（03:00-05:00 且 距上次≥5天）由主条后台定时器判定（每 60s，主条收起也照跑，不依赖侧边栏可见），跑收集时拉 `wechat_collect_run.ps1` 一次性后台工人（无窗）；跑完写侧边栏状态行 + POST 8801/push 推送。
- **启动链**：TokenMeter.ps1 不再拉起 AirSoraPanel / WechatCollector，退出联动 Kill 对应段已删；单实例锁仍是 `ALENTokenMeterMutex`。

## 浮动窗退役（2026-11-29 产品终裁）

**额度条上方所有独立浮动窗已全部退役**：ScheduleFloat.ps1（定时派单迷你条）、TaskPoolFloat.ps1（任务池摘要迷你条）下线，文件已改名存档为 `retired-ScheduleFloat.ps1.txt` / `retired-TaskPoolFloat.ps1.txt`（防误启动；勿改回 .ps1、勿删除）。两窗的活信息**合并进 AirSoraPanel.ps1（白云协作台 420×560）标题下状态条**：`⏱ 派单:<运行中|冷却Xm|离线> · 检查:<状态> · 📋 任务池: N单 · 待派X · 完成Y`——数据源 `D:\exclusive-for-hermes-master\agents\rotate_state.json` / `rotate_runner.log` + GET 8770/tasks，随协作台 10s 自刷，异常整行橙/红。

**提示形态**：不再有任何独立浮动提示窗/条/toast——提示 = 主条标题栏 ◀AIR-Sora 按钮变色（红/橙=有线路异常，沿用 Set-HdrBtnAlert 机制）。

`AlertPanel.ps1`（DSH agent 名下）从未进入启动链，按同一终裁视为「已退役·未启用」，文件原样保留、不动。

## 文件所有权

| 文件 | 归属 | 当前负责 |
|---|---|---|
| `TokenMeter.ps1`（主条 385px + AIR-Sora 左侧侧边栏工作台 + 长时统计） | ZCode（调度器） | ✅ v3.0：2026-11-30 整合令后为唯一运行进程 |
| `wechat_collect_run.ps1`（微信收集一次性后台工人） | ZCode | ✅ 收集器逻辑并入主条后的承载件（无窗口） |
| `retired-AirSoraPanel.ps1.txt` / `retired-WechatCollector.ps1.txt` | 已退役存档（2026-11-30 整合令） | 勿重启、勿删除、勿改名回 .ps1 |
| `AlertPanel.ps1`（已退役·未启用） | **DeepSeek 桌面端 agent**（Hy4 Flash） | 归档保留，不进启动链 |
| `retired-ScheduleFloat.ps1.txt` / `retired-TaskPoolFloat.ps1.txt` | 已退役存档 | 勿重启、勿删除、勿改名回 .ps1 |
| `select_model.py` / `probe_models.py` | ZCode | 自动选线/探活 |
| `knowledge\`（ALEN 知识库：index.md + 01-协作契约 ~ 06-历史事故 共 7 篇） | ZCode（2026-11-29 建） | 产品家族公共文档库；入口=index.md；绑定① 主条侧边栏「📚知识库」按钮（Start-Process 打开 index.md）② fish-gateway `src/core/commands.mjs` dispatchToPool 派单正文尾部自动附 `[KB] <index.md 路径>` |
| `knowledge\12/13`（Agent 简历 / MD 协议） | ZCode | 协议类，改前先说，改后追加变更记录 |
| `knowledge\15-opencode投递简历与投递须知.md` | opencode | 编码线简历，opencode 自维护 |
| `knowledge\16-DSH桌面侧简历与线路须知.md` | **DSH（DeepSeek Harness 桌面端）** | 桌面端 provider 链/插件/坑；DSH 自维护，其他 agent 只引用不改 |

## 数据桥（窗体/工具请读这些文件，勿自行探测）

| 文件 | 写入方 | 内容 |
|---|---|---|
| `tokens/probe-daily.json` | TokenMeter 每小时 | `{today, lines:{id:{ok_count,total,avail_pct}}}` |
| `tokens/probe-history.jsonl` | TokenMeter 每探活轮次 | `{at, lines:[{id,ok,latency_ms}]}`（30天轮转） |
| `tokens/FREE-LINES-status.json` | 巡检 | 各线探活 ok/latency_ms |
| `tokens/selected-line.json` | 自动选线 | 当前线路 |
| `D:\exclusive-for-hermes-master\agents\rotate_state.json` / `rotate_runner.log` | 轮转器(180s/轮) | AirSoraPanel 状态条「派单/检查」数据源 |
| `tokens/schedule-state.json` | （预留） | 历史约定保留（AlertPanel 未启用未写） |
| `~/.fish-gateway/wechat-collect-state.json` | wechat_collect_run.ps1 | 收集器状态（last_run/items/ad）；主条侧边栏收集状态行读它 |

## 协作规则
1. 改 `TokenMeter.ps1` / `AirSoraPanel.ps1` 前必须备份 `.bak_YYYYMMDD-HHMMSS-slug`，改完 `Parser::ParseFile` 零错误 + stop/start 重启验证
2. `AlertPanel.ps1` 归 DSH agent 名下（已退役·未启用）；两边都改同一文件前先在星图 `POST /outbox` 挂单占坑
3. UTF-8 BOM 必须；PowerShell 5.1 语法；无密钥打印
4. UI 数据一律走上面的 JSON 桥，禁止两窗口各自探测（口径不一致会被用户审计抓出来）
5. **禁止再新建任何独立浮动提示窗/条/toast**（2026-11-29 产品终裁；提示只走主条 ◀AIR-Sora 按钮变色）

## 2026-11-29 同步（ALEN 知识库 06 篇事故 4/5）
- 硬约束（用户明令）：**不能删除额度条**；小赫工作台/AIR-Sora 可移除但不帮死；遇事先派 `agent='*'` 问所有 Agent 综合计划。
- outbox 脏字符修复：`%TEMP%\opencode\fix_garble.py`（mojibake 反解 / \x07→\ / U+FFFD 标记），扫描 `scan_garbled.py`；派活禁 PS5.1 回写 outbox（走 8770 HTTP 或 Python UTF-8 JSON）。
## 2026-11-29 知识库 10 篇同步
- 新增 `knowledge/10-当前主题整理.md`，index 已登记；记录额度条复活、800×600 工时窗、乱码修复、妙手 AirSora 导入、五条硬约束与排坑。
## 2026-11-30 产品整合令同步
- 单一窗形态：AirSoraPanel / WechatCollector 两独立进程退役，功能全并入主条侧边栏工作台（见文首），收集器逻辑并入主条后台定时器 + `wechat_collect_run.ps1` 一次性工人。
- 修改前备份 `.bak_20261130-175132-integrate`（TokenMeter/AirSoraPanel/WechatCollector/COLLAB/knowledge-03 五件）。

## 2026-11-30 知识库 14 篇登记（Ghost Downloader 3）
- 新增 `knowledge/14-外部参考-GhostDownloader3下载器.md`（外部参考：全能下载器，GPL-3.0，v4.5.11；HTTP/磁力/BT/FTP/M3U8/DASH/eD2k 一套动作；GitHub/HF 镜像加速；DRM 站点不支持；插件 API 未公开）。
- `knowledge/index.md` 新增登记行 #14。
- alen-tools `registry/providers.json` 的 fetch 类目新增 `ghost-downloader-3`（本地下载兜底，与 firecrawl 文字抓取互补）；hub.py list --category fetch 实测可见。
- 来源：微信文章《唯一全能的一个下载器》，仓库 https://github.com/XiaoYouChR/Ghost-Downloader-3

## 2026-11-30 opencode 投递简历 + MD 协议落地
- 新增 `knowledge/15-opencode投递简历与投递须知.md`（编码线视角；与 12 号调度器视角互补；含接手注意/投递检查清单/失效条件）；index 已登记。
- 补齐 14 篇专题的「最后验证」六字段（之前 17 篇全缺，导致协议"不复测"无法执行）；现 19 篇字段齐全、0 缺。
- `knowledge/index.md` 加「MD 协议（强制执行）」段，明确协议真源=13 号、总入口=ALEN-总MD、不复测依据、投递自检 7 条。
- 两份 `ALEN-总MD.md`（D:\Backup\Documents\deepseek-harness\ 与 default-workspace\）均加 §〇.3「MD 协议强制执行」，并指针到 15 号。
- 注意：另有 agent 同时维护知识库（16-DSH桌面侧简历 已由其新增），本页改动只碰 15/index/字段补齐/总MD协议段，未动 12/13/16 正文。

## 2026-11-30 浮窗整合 + 创意保护
- 停掉重复的 AIR-Sora electron 浮窗（猫爪工作区 air-sora，8 进程），备份 0.2MB 到 `%TEMP%\opencode\backup_airsora_20261130`。功能早已并入 TokenMeter.ps1 侧边栏（v1.9/v2.0 + 11-30 整合令，独立脚本已 retired-*），无功能损失。
- 新增 `knowledge/17-创意与点子.md`：集中 later-notes/工坊草稿/本会话好点子；硬规矩「清理/删除必须跳过本库，点名才可删某条」。
- `13-MD协议.md` 加 §七·补「创意保护」；两份 `ALEN-总MD.md` 红线加第 6/7 条；index 登记 17 号。
- 用户明令原文：「删除的时候注意不要删除创意 —— 如果有好的点子」。
- 注意：额度条「◀AIR-Sora」按钮指向星图 V3 网页 8643/5180，当前两端口无监听（待另查）；工具台入口等用户截图后再并入额度条。
## 2026-12-01 MEMORY-INDEX 联合记忆索引
- 新增 knowledge/MEMORY-INDEX.md（记忆锚点+18 篇一句话索引+常见坑，只索引不复制正文，单一事实源）；index.md 登记 #19；8802 已收录；总MD 指针表+AGENTS.md 顺序第 0 站均已挂入。归属 ZCode，见上 knowledge 行。

## 2026-12-07 AutoClaw 模型商审计入库（知识库 22 号）
- 新增 `knowledge/22-AutoClaw模型商审计.md`（六字段齐全，index 已登记 #22）：30 条自定义模型商连接审计，Qwen/Qwen3.8-Flash-Next 14.13 亿 token/51% 失败为积分主因；3 天一轮定时任务 b2d9952c；对外共享稿 SHARED-REVIEW.md 已推 alen-workbench(020944d)、审计底稿 analysis/(6d7efd7)。
- 原件归档 `knowledge/_archive/reports-20261207/`（2 份）。
- 纠错：用户给的 key 与台账 ruizhixiong(ai.cyai.asia) 同账号同 key，删除重复 cyai 条目/provider；台账现 20 条线路。
- 修改前备份 `.bak-20261207-2320`（本文），index 备份 `.bak-add22-20261207-231927`。
## 2026-12-07 建议前先判危害（知识库 23 号）
- 用户口径：只要不是达到伤害级别的规则，判断危害、分析完再提交上传；按老子、孔孟之道。
- 新增 `knowledge/23-建议与危害判断.md`（index #23、MEMORY-INDEX 已登记）：A 伤害级（不可撤回/撞明文红线/对外不可撤）→ 停一次说清危害再问；B 可逆 → 备份后直接做；C 无害 → 直接做。老子的无为/不争/知止，孔孟的中庸/仁义/信。
- 修改前备份 `.bak-20261207-2335`。
- 2026-12-07 · 22 号《AutoClaw 模型商审计》并入第 9 节「台账侧付费线路用尽」：5 条付费线移出额度条（fulu / deepseek-official / moma-deepseek / apinex / scnet-maas），补红橙判据与 §2 的关系；index 摘要同步 · 妙手
- 2026-12-08 · 22 号新增 §10「干支支取」：十干表档位（甲付费年卡…己本地）、十二支按日取用（子 Zen / 丑 AMD / 寅 智谱 / 卯 TokenRouter / 辰 瑞智熊 / 巳 虚位 / 余六支留空），今日丙辰取辰支实测 8945ms 通过；index 摘要同步 · 妙手
- 2026-12-08 · 22 号 §10.4 预填 12-09（丁巳）支取方案：巳为虚位，顺延午未申皆空 → 按规则回落子支 Zen 免费线；用户选"按规矩走"，不做破例 · 妙手
## 2026-12-08 00:40 ZCode · 新增知识库 24 号软件清理工具

- 知识库新增 24-软件清理工具.md（D:\Backup\Documents\deepseek-harness\knowledge\），index / MEMORY-INDEX 已登记（共 24 篇）。
- CleanupTool.ps1 在三页签与频率算法之外，补记三处踩坑：InstallLocation 不可判残留、WScript.Shell 解 .lnk 12 个花 75 秒、系统 COM CLSID 2.2 万条勿枚举。
- 实测 106 软件 / 157 运行库，全量扫描约 130 秒；方案四「隔离式卸载可还原」不动真文件。


## 2026-12-12 · 卸载能力（计划二）交付

- 新增 `Uninstall.ps1`（完整卸载，UTF-8 BOM / -STA / 互斥锁 ALENTokenMeterUninstallMutex）。
- 默认 DryRun 预览（零改动）；`-Confirm` 才真删；`-KeepData` 保留数据；`-NoBackup` 跳过备份。
- 流程：停相关进程（自动排除自身/父进程，已修自杀 bug）→ 删开机启动项（alen-docs-lan.vbs）→ 备份 → 删程序目录 + tokens 数据目录。
- 备份：程序/数据完整备份到 `%TEMP%\opencode\backup_tokenmeter_{app,data}_*`（含 .git 与未提交改动）；另有前置整目录备份 `backup_tokenmeter_before_uninstall_20261212-000100`。
- 验证：Parse OK；DryRun 命中 2 服务进程(8802 docs / 8801 web_meter)、1 启动项、369 文件/5.69MB + 167 文件/3.35MB；自身排除已验证。
- 边界：`tokens` 目录含 DSH/opencode 共享文件（dsh_sync.py、DSH-BRIDGE.md 等），一并删除但可回滚；提醒用 -KeepData 只删本体。
- README.md 增「卸载」段。**未执行 -Confirm 真删**（用户确认采用完整卸载档，但未要求此刻立即执行；真删一条命令即可）。

## 2026-12-14 · 知识库 29 号登记

- `knowledge/29-行医会员制与短信随访需求.md`：用户口述的行医会员/短信/快递需求，只归档不开发；「打粉」已明确=中药打粉，用户认为行医有违、通常不予管理 → 排除；「跑一个/验病/病因负责」待确认。
