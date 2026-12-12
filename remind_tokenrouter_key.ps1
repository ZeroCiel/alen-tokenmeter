# TokenRouter key 到期提醒（由计划任务 ALEN-TokenRouter-Key-Expiry 在 2026-12-26 触发）
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

$msg = @"
TokenRouter 免费 key 明天到期（2026-12-27）

要换的三处：
1. opencode.json  → provider.tokenrouter.options.apiKey
2. hermes config.yaml → api.tokenrouter.com 那条 api_key
3. tokens/TOKENS.json → tokenrouter.expires_at（改成新 key 的 +30 天）

新 key 拿法：tokenrouter.com 登录 → 控制台 → API Keys → 新建
不换的话：额度条该行会转红，select_model.py 会自动把它踢出候选。
"@

. (Join-Path $PSScriptRoot 'ui-right-popup.ps1')
Show-RightPopup -Title 'ALEN 额度条 · TokenRouter key 到期提醒' -Message $msg -Kind warn -Blocking
