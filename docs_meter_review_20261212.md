# 额度条功能审查：aclaw 重做前后差多少

> 审查日期：2026-12-12 18:30
> 审查对象：`D:\Backup\Documents\deepseek-harness\TokenMeter\TokenMeter.ps1`（工作区未提交版本）
> 对照基线：git HEAD（上次提交 `163f806`）、2026-12-07 各份 `.bak`、更早的全部历史提交
> 结论先行：**功能零删减，只有 3 处 UI 改动；但重做引入了 1 个真 bug + 2 个小瑕疵，3 个都已修并回归验证。**

---

## 一、有没有被删掉的功能？——没有

### 1. 与 git HEAD（重做前最后一次提交）对比

| 指标 | HEAD | 重做后 | 差异 |
|---|---|---|---|
| 行数 | 2556 | 2556 | 0 |
| 函数数 | 62 | 62 | **0（无丢失）** |
| 右键菜单项 | 19 | 19 | **0（无丢失）** |

函数级、菜单级逐项比对：**丢失 = 无，新增 = 无**。

### 2. 与 2026-12-07 的各份备份对比

| 对照文件 | 函数 | 菜单 | 当前丢失 | 当前新增 |
|---|---|---|---|---|
| `TokenMeter.ps1.bak-20261207` | 62 | 16 | 无 | +3 菜单 |
| `TokenMeter.ps1.bak-modelmerge-20261207` | 62 | 16 | 无 | +3 菜单 |
| `TokenMeter.ps1.bak-before-agentpick-20261207` | 62 | 16 | 无 | +3 菜单 |
| `TokenMeter.ps1.bak-cleanupmenu-20261207` | 62 | 18 | 无 | +1 菜单 |

新增的菜单是后来正常加的，不是重做产物：
`执行Agent · 手动选择…`、`执行Agent · 自动选择（按Agent推选）`、`🧹 软件清理（扫描/卸载）…`

### 3. 与全部历史提交对比

从 `cbfd8c7`（v1.0.1 首版，11,551B / 62 函数以内）到现在的功能曲线是**单调递增**，
关键能力逐个在场检查全部 OK：

`Invoke-AutoSelect`、`select_model`、`CleanupTool`、`Show-RightPopup`(新)、`MessageBox`、
`wechat` 推送、`baizhi` 每日领分、`probe` 探活、`web_meter` 网页版、`ScheduleFloat`、
`AirSora`、`Drawer` 侧栏、`Build-Rows`、`Show-ExpiryReminders`、`local_scan`、
`autoclaw` 行、`gitcode`、`tokenrouter`

**结论：没有任何一项历史功能在这次重做中消失。**

---

## 二、重做到底改了什么？——3 处 UI 改动，共 18 行（9 增 9 删）

### 改动 1：进度条加长 + 整体加宽

```
$W=385 → 448                      （窗体加宽63px）
Set-RowSkin ... 132,12,56,8  → 140,12,110,8   （进度条 56px → 110px，起点右移 8）
右侧详情栏 194,6,183 → 254,6,131               （右栏跟着右移，右缘仍贴 W-8）
文字测量阈值 178/183 → 125/131                 （同步收紧，避免溢出）
```

实测生效：截图确认进度条明显变长、12 行右侧文字无截断。

### 改动 2：标题「N 条线」计数修复

```
+  $n++   # AutoClaw 行原本漏计数，导致标题「N 条线」比实际少 1
```

实测生效：标题显示 **12 条线**，行数正好 12 行（ZCode / 智谱 / AMD / TokenRouter /
GitCode Lite / baizhi / Zen / ruizhixiong / 魔搭 / OAI·Gem / Groq / AutoClaw）。
**这条是修好了，不是新 bug。**

### 改动 3：居中 MessageBox → 右侧非阻塞弹窗

- 新增未跟踪文件 `ui-right-popup.ps1`（7,052B），`TokenMeter.ps1` 顶部 dot-source 它
- key 到期提醒：`MessageBox::Show(...)` → `Show-RightPopup -Kind warn`
- `remind_tokenrouter_key.ps1`：22 行自绘 Form 整段删掉，改 3 行调 `Show-RightPopup -Blocking`

设计意图是对的：原 MessageBox 居中、模态阻塞，会打断主机上正在干的活。

### 顺带的（不属于额度条）

- `docs_server.mjs`：新增「最近报告 / 报告存档」分组 + 按修改时间排序（30 增 5 删）
- `README.md` / `COLLAB.md`：文档补充

---

## 三、审查发现的问题

### 🔴 P1（真 bug，已修）：弹窗正文前 2 行被标题栏盖住

**现象**：任何调用 `Show-RightPopup` 的提醒，正文最上面 2 行永远看不见。

**复现**：发 5 行编号文本，只看得到 LINE3 / LINE4 / LINE5：

```
LINE1 第一行   ← 被盖住
LINE2 第二行   ← 被盖住
LINE3 第三行   ← 第一条可见
LINE4 第四行
LINE5 第五行
```

**根因**：`$body.Dock='Fill'` 把 TextBox 铺到窗体最上沿（y=0），
而色条(4px)+标题栏(36px) 覆盖在它上面，前 40px ≈ 2 行内容被吃掉。
按行数算出来的 `$bodyH` 也正好少了这 2 行的可视空间。

**修复**（已改 `ui-right-popup.ps1`，UTF-8 BOM 已确认、无 U+FFFD）：

```powershell
$body.Dock = 'None'
$body.SetBounds($padL, 40, ($w - $padL - $padR), $bodyH)   # 40 = 色条4 + 标题36
```

**回归验证**：同样 5 行文本，LINE1–LINE5 全部可见，窗体尺寸 340×189 不变。

### ✅ P2（已修）：顶部色条跑到标题栏下面了

代码注释写的是「顶部色条 4 + 标题栏 36」，实际渲染顺序是**标题在上、橙/蓝色条在下**。
根因是 WinForms 按「后加的先 dock」排布，原来先加色条、后加标题，结果反了。
**修复**：`Controls.Add` 顺序对调（先加 `$head`、后加 `$bar`）。
**回归验证**：色条已到最顶，标题紧随其下。

### ✅ P3（已修）：弹窗窗体没设 `Text`

`Show-RightPopup` 从头到尾没给 `$f.Text` 赋值，标题只画在内部 Label 上。
后果：窗口在 Alt+Tab、任务管理器、UIA 自动化里**没有名字**，只能靠类名+坐标定位
（这次审查就是这么绕过去的）。
**修复**：补一行 `$f.Text = $Title`。
**回归验证**：直接按窗口标题就能枚举到该弹窗，不再需要类名+坐标兜底。

---

## 四、本次顺带完成的另一件事：任务栏固定

Win11 对**所有** .lnk 都不提供「固定到任务栏」右键项（用 `GitHub Desktop.lnk` 对照测过，
两个的菜单完全一样，只有「固定到"开始"」），且系统里不存在 `taskbarpin` verb，
`Taskband\Favorites` 注册表是二进制存储 —— 三条常规路全堵死。

最终用**拖拽**打通：定位任务栏空白区 → 模拟拖放 `ALEN 额度条.lnk`。

| 项 | 结果 |
|---|---|
| `Taskband\Favorites` | 3799 → **4294 字节，已变更** |
| 固定目录 | 新增 `ALEN 额度条 (2).lnk`（注册表备份 `taskband_backup_20261212-173901.reg` 可回滚） |
| 屏幕截图 | 任务栏上**已出现额度条图标** |
| 清理 | 手动复制遗留的孤儿 `ALEN 额度条.lnk` 已删；11 个测试用资源管理器窗口已关；AutoClaw 已还原 |

---

## 五、改动清单（可回滚）

| 文件 | 改动 |
|---|---|
| `TokenMeter\ui-right-popup.ps1` | **本次审查修复 3 处**：① 正文由 `Dock=Fill` 改绝对定位（修前 2 行被盖）② 色条/标题 `Controls.Add` 顺序对调（色条回到最顶）③ 补 `$f.Text = $Title`（窗口有名字了） |
| `TokenMeter\docs_meter_review_20261212.md` | **本次审查新增**：本报告 |
| `TokenMeter\TokenMeter.ps1` | aclaw 未提交改动（18 行，未动） |
| `TokenMeter\Uninstall.ps1` | 之前交付的卸载器（未动） |
| 注册表 | `Taskband\Favorites` 被拖拽固定改动，备份在 `%TEMP%\opencode\taskband_backup_20261212-173901.reg` |

**验收口径**（三条全过）：
- 解析 `PARSE_OK`、UTF-8 BOM 在、无 U+FFFD
- 5 行编号文本 LINE1–LINE5 全部可见
- 色条在最顶、窗口标题可被枚举到

回滚方式：弹窗修复直接还原该 3 处（都在 `ui-right-popup.ps1`，改动集中可 diff）；
任务栏固定可在固定图标上右键「从任务栏取消固定」，或导入上面的 .reg 备份。
