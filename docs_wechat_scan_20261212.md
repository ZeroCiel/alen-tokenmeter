# 桌面微信消息拉取 · 排查报告

> 排查日期：2026-12-12　目标：拉取桌面端微信（本机数据）全部消息，列出全部账号与消息，标出「主号」；「不高兴」不过滤。
> 安装路径：`C:\Program Files\Tencent\Weixin\Weixin.exe`（版本 4.2.0.13 / 4.2.1.11）

## 结论

**本机桌面微信没有可拉取的消息数据。** 没有消息数据库，因此无法列出账号与消息、也无法判定「主号」。这不是过滤问题（「不高兴」按要求完全不过滤），而是根本没有数据。

本机 `xwechat` 目录下**仅有一个账号痕迹**：`wxid_a84xbx72ajwy22`，且该目录内**只有 `key_info.dat`（登录密钥文件），没有任何消息库（.db/.sqlite）**。

## 排查范围与证据

### 1. 全局扫描（35,587 条）
roots：`%APPDATA%\Tencent`、`C:\Users\{Administrator,All Users,Default,Default User,G9-B6,Public}`、`C:\ProgramData\Tencent`、`C:\Program Files\Tencent`、`C:\Program Files (x86)\Tencent`。
结果 `wx_scan2_out.txt`（35,587 条）。筛出的 `.db/.sqlite` 全部是：
- 火绒 Huorong Sysdiag 的 `pset0xx.db`
- `qimei\RanMgr.db`（与微信无关）
- 其他腾讯工具（Androws / beacon / QQNTOpenSDK / WeGame 等）

### 2. xwechat 目录深度扫描（3,991 条）
`%APPDATA%\Tencent\xwechat` 全部文件/目录。顶层：`All Users config confsdk crashinfo ilink log login net net_1 radium uh update xplayer XPlugin`。
- 仅 7 个 `.db`，全是 radium 内置浏览器缓存（`applet.db` / `heavy_ad_intervention_opt_out.db`），**无任何消息库**。
- `login\wxid_a84xbx72ajwy22\` 内仅 `key_info.dat`。
- `All Users\config` 下仅一个 `config` 项。
- radium Service Worker Database（CURRENT/LOG/MANIFEST）为浏览器同步数据，非消息。

### 3. 账号痕迹
| 账号 | 位置 | 内容 |
|---|---|---|
| `wxid_a84xbx72ajwy22` | `xwechat\login\` | 仅 `key_info.dat`，无消息库 |

### 4. 补充排除
- `%LOCALAPPDATA%` 与 `C:\Program Files\Tencent\Weixin` 专项扫描：无微信用户数据目录。
- Edge Cookie DB 仅 `mp.weixin.qq.com` 一条且为 DPAPI 加密；网页版微信未登录，不作主路径。
- `C:\Users\Default User`、`C:\Users\G9-B6` 无权限（WinError 5），但其余可读用户目录均无数据。

## 说明与建议
- 微信 4.x 桌面版本机消息库通常位于 `%APPDATA%\Tencent\xwechat\xwechat_files\<wxid>\db_storage\message\*.db`；本机**无此目录**，说明从未在该机登录/同步聊天记录。
- 如确需拉取，请先在桌面微信登录目标账号并同步消息（或提供已含 `db_storage` 的数据目录/备份），再用专用解密工具（微信 4.x 数据库为 SQLCipher 加密，需从内存/密钥文件取 key）解析。
- 「主号」判定口径未确认：当前只有一个账号痕迹，若确为唯一账号即为事实主号；请确认是否需要按「唯一账号=主号」标注。

## 附：产物文件
- `C:\Users\Administrator\AppData\Local\Temp\opencode\wx_scan2_out.txt`（全局 35,587 条）
- `C:\Users\Administrator\AppData\Local\Temp\opencode\wx_scan_xwechat.txt`（xwechat 3,991 条）
- `C:\Users\Administrator\AppData\Local\Temp\opencode\wx_account_check.txt`（账号/库筛选）
