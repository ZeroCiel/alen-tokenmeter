# 额度条「key 到期提醒」重审报告

> 重审日期：2026-12-14
> 触发：用户截图「ALEN 额度条 · key 到期提醒」（GitCode key 2026-12-02 已过期）+ 指令「这个加入右边额度条 重审」
> 范围：**现有提醒功能全链路复查**，不新增功能、不改业务代码
> 结论：**链路完整、逻辑与渲染均通过，无需改码**；发现 3 项体验层待决事项（见第五节）

---

## 一、链路与证据位置

```
tokens/TOKENS.json  (expires_at / status)
        │
        ▼
TokenMeter.ps1 :: Show-ExpiryReminders        (L3150–3186)
        ├─ 节流：tokens/expiry-reminder.json 的 last == 今天 → 直接返回
        ├─ 筛选：status 以 active 开头 + expires_at 存在 + 距到期 ≤ 7 天（含已过期）
        ├─ 落盘：写回 last / lines（UTF-8 无 BOM）
        └─ 展示：Show-RightPopup -Kind warn   (ui-right-popup.ps1)
                ├─ 右侧贴边、垂直居中、TopMost、非模态
                ├─ 正文绝对定位（顶部 40px 避开色条+标题栏）
                └─ 窗口标题 = 提醒标题（UIA/Alt+Tab 可枚举）

select_model.py :: candidates()               (L282–296)
        └─ expires_at < now → reasons 追加「key已过期」→ 踢出候选（与弹窗文案一致）
```

触发时机：`$timer2`（启动后 25 秒，L3116–3119 / L3158–3159）+ `$expTimer`（每小时，L3161–3164）。

---

## 二、静态校验

| 项 | 结果 |
|---|---|
| `TokenMeter.ps1` Parser | **0 错误** |
| `ui-right-popup.ps1` Parser | **0 错误** |
| 两文件 UTF-8 BOM | **均在**，无 U+FFFD |
| 弹窗正文绝对定位修复 | 在（L124–125：`Dock=None` + `SetBounds(padL,40,...)`） |
| 色条/标题 Dock 顺序修复 | 在（L85 先加 `$head`，L89 后加 `$bar`） |
| 窗标题赋值 `$f.Text = $Title` | 在（L73） |
| 到期后自动踢候选 | 在（`select_model.py` L282–296） |
| 额度条活体 | PID 13128（12/14 16:43 启动），日志 `shown rows=6` |

---

## 三、逻辑回归（无 GUI，直接从现行脚本抽取 Show-ExpiryReminders 函数跑，6/6 通过）

| 用例 | 输入 | 期望 | 实测 |
|---|---|---|---|
| A | active，6 天后到期，无当日状态 | 弹窗 + 写状态 | ✅ 文案「还有 6 天到期」，state.last=今天 |
| B | active，8 天后到期 | 不弹 | ✅ 无弹窗、不写状态 |
| C | removed-token-dead，已过期 | 不弹 | ✅ 无弹窗（已移除线路不打扰） |
| D | active，**过期 60 天** | 弹窗 | ✅ 文案「key 已过期」——见待决事项 2 |
| E | expires_at 非法字符串 | 不弹、不崩溃 | ✅ 静默跳过 |
| F | 状态文件 last=今天 | 不弹 | ✅ 当天只弹一次 |

测试脚本与原始输出（仅临时目录）：
`%TEMP%\opencode\exp_logic_audit.ps1` / `exp_logic_result.txt`

---

## 四、弹窗渲染实测（UIA，不是看图）

用真实 `expiry-reminder.json` 文案调 `Show-RightPopup`，再用 UI Automation 读回控件：

| 项 | 结果 |
|---|---|
| 按窗标题找到弹窗 | ✅ `ALEN 额度条 · 重审测试` |
| 位置 | rect=(1421,388)-(1904,645)，工作区右缘 1920 → **右距 16px**（设计值） |
| 正文文本 | 与源消息 **逐字符相同**（211/211 字符，9 行） |
| 「1. opencode」/「2. tokens」 | 均存在，且 `apiKey` 后**确有换行** |
| 关闭 | `WindowPattern.Close()` 成功，无残留窗口 |

**关于截图里的「options.apiKey2. tokens/TOKENS.json」**：当前代码与 UIA 读回值都确认两处之间正常换行，截图该处是缩放/投递造成的粘连，**不是现行代码 bug**（旧帧或图像投递问题，不据此改码）。

测试脚本与原始输出：`%TEMP%\opencode\exp_ui_audit.ps1` / `exp_ui_result.txt`

---

## 五、待决事项（未改码，等你拍板）

### 1. ⚠️ 已弹提醒不会随台账变化自动撤回（体验层）
- 证据：提醒日志 `2026-12-13 00:28:10` 仍报 GitCode「key 已过期」；但 `TOKENS.json` 在 **23:18:15** 已改为 `status=removed-token-dead`，`opencode.json` 当前也**没有** GitCode provider（`disabled_providers` 无墓碑，provider 表已删）。
- 影响：留在屏上的弹窗仍让用户去改一个已不存在的 provider，指令过时。
- 性质：**提醒触发时逻辑正确**（当时该行还是 active），不是误报；只是后续状态变更无法回溯已显示的窗。
- 可选改进：正文加一句「若该线路已被移除，请以台账为准」；或给弹窗 `-AutoCloseSeconds 25` 避免长驻。需你同意再改。

### 2. ⚠️ active 且过期很久的线路会每天提醒（用例 D）
- 现状：`days -le 7` 对**所有过去时间**成立，只要状态还是 active 就会天天弹。
- 可选改进：过期超过 30 天的 active 行只提醒一次（或降级为条内角标）。需你同意再改。

### 3. ⚠️ 状态先写、弹窗后发
- 现状：L3175 写 `expiry-reminder.json`，L3184 才 `Show-RightPopup`；若弹窗异常，当天不会再补弹。
- 可选改进：把写状态挪到 `Show-RightPopup` 之后（或成功回执后）。影响很小。

---

## 六、干净交付 / 回滚

- 本次**没有修改仓库任何文件**（`TokenMeter.ps1` / `ui-right-popup.ps1` / 台账数据均只读）。
- 工作区原有未提交改动（`TokenMeter.ps1` / `gateway.mjs` / `web_meter.mjs`，+1388 行，属另一轮重做）**原样保留、未触碰**。
- 测试产物只在 `%TEMP%\opencode\`：构建器、测试脚本、结果文本、若干 `expaudit-*` 临时台账目录；正式目录零新增。
- 无需回滚；若要按第五节改码，先备份 `TokenMeter.ps1` 并遵守 UTF-8 BOM / `-STA` / Parser 0 错误 / `shown rows=N` 验收铁律。

---

## 七、后续实现（2026-12-14 晚，用户定案：PushPlus 单 token）

> 本节记录重审后的落地；第一~六节是重审当时的快照，结论仍是「原链路无 bug」。

**新链路**

```
原链路（保留）：TOKENS.json → Show-ExpiryReminders → 右侧弹窗
                                      │
                                      └─ 后台拉起 expiry_notify.py --send → QQ（channel=qq）
每日 09:05 兜底：automation / 计划任务 → expiry_notify.py --send --sms
                                      ├─ QQ：必发
                                      └─ 额度条没在跑 → 微信/App（免费）+ 短信（收费 0.1元/条）
```

**新增/修改文件**

| 文件 | 作用 |
|---|---|
| `TokenMeter/expiry_notify.py` | 多通道派发器；同源读 TOKENS.json，按日期+通道去重写 `tokens/expiry-push-state.json`，支持 `--dry/--send/--test/--sms` |
| `TokenMeter/TokenMeter.ps1` | 在 `Show-RightPopup` 后追加后台 `Start-Process python expiry_notify.py --send`（不阻塞界面）；备份 `TokenMeter.ps1.bak_before_expiry_notify_20261214-175004`，Parser 0 错误、BOM 在 |
| `TokenMeter/run_expiry_notify.cmd` | 计划任务包装器 |
| `TokenMeter/install_expiry_task_admin.cmd` | 右键「以管理员身份运行」安装 Windows 计划任务（本会话非提升，schtasks 被拒） |
| `default-workspace/.gitignore` | 忽略 `tokens/pushplus-token.txt`，凭证不入库 |
| Code Mode automation `aut_273f6047d001p3qhDQZkalQNfU` | 每天 09:05 跑兜底（需 OpenCode 在跑；更稳的 Windows 计划任务留管理员安装） |

**凭证**：`PUSHPLUS_TOKEN` 环境变量 > `tokens/pushplus-token.txt` > 旧 `wechat-notify.json`；当前全空。
**当前状态**：`--dry` / `--test --dry --sms` 已通过；**真实发送待用户提供 token 后执行** `py -3 expiry_notify.py --test --send --sms`。
**验收口径**：4 个通道 HTTP 200 且 `code=200` 并返回流水号；日志 `expiry-notify.log` 有记录；消息内容在 pushplus 短链可查；失败通道不写 state，下次补发。

**首次真实测试（2026-12-14 18:52）**：token 已写入 `tokens/pushplus-token.txt`（32 位，未回显）；四通道 `qq / wechat / app / sms` 均为 **HTTP 200 + code=905「账户未进行实名认证」**，未发出任何消息，`expiry-push-state.json` 未标记（下次会补发）。用户需到 `https://verify.pushplus.plus` 完成实名，并配 QQ 机器人「发给自己」、短信积分；完成后重跑 `--test --send --sms` 验收。
