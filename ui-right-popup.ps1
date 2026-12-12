# ui-right-popup.ps1 —— 额度条统一「右侧弹窗」工具（2026-12-08）
# 起因：key 到期提醒原来是居中 MessageBox，既挡住主条又模态阻塞，主机上正在干别的会被打断。
# 用法：
#   . (Join-Path $PSScriptRoot 'ui-right-popup.ps1')
#   Show-RightPopup -Title '...' -Message "..." -Kind warn
#   Show-RightPopup -Title '...' -Message "..." -Kind warn -Blocking      # 短脚本用，等用户关掉再退出
#   Show-RightPopup -Title '...' -Message "..." -AutoCloseSeconds 25     # 计时自动关
# 注意：必须存成 UTF-8 BOM，PowerShell 5.1 否则中文乱码。

function Show-RightPopup {
  param(
    [string]$Title = 'ALEN 额度条',
    [string]$Message = '',
    [ValidateSet('info','warn','error')][string]$Kind = 'warn',
    [int]$AutoCloseSeconds = 0,
    [switch]$Blocking
  )

  Add-Type -AssemblyName System.Windows.Forms
  Add-Type -AssemblyName System.Drawing

  if(-not $script:__popupSlot){ $script:__popupSlot = 0 }
  $slot = $script:__popupSlot
  $script:__popupSlot = ($slot + 1) % 4

  $accent = switch($Kind){
    'info'  { [Drawing.Color]::FromArgb(72,148,255) }
    'error' { [Drawing.Color]::FromArgb(226,74,74) }
    default { [Drawing.Color]::FromArgb(228,158,42) }
  }

  $wa = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea

  $padL = 14; $padR = 10
  $bodyFont = New-Object Drawing.Font('Microsoft YaHei UI', 9.5)

  # [2026-12-12] 用 GDI 实测每行像素宽 -> 窗体宽度刚好容下最长行, 长路径不再被硬折成碎片
  # 无 Graphics 时退回 MeasureString 所需的面板
  $meas = New-Object Drawing.Bitmap(1, 1)
  $mg = [Drawing.Graphics]::FromImage($meas)
  $mg.TextRenderingHint = [Drawing.Text.TextRenderingHint]::AntiAliasGridFit
  $raww = ($Message -split "`r?`n")
  $linePx = @()
  foreach($raw in $raww){
    if([string]::IsNullOrEmpty($raw)){ $linePx += 0; continue }
    $sz = $mg.MeasureString($raw, $bodyFont)
    $linePx += [int][Math]::Ceiling($sz.Width)
  }
  $widest = 0
  foreach($v in $linePx){ if($v -gt $widest){ $widest = $v } }
  $mg.Dispose(); $meas.Dispose()

  $chromeW = $padL + $padR + 20      # 左右留白 + 垂直滚动条宽带余量
  $w  = [int][Math]::Min(760, [Math]::Max(340, ($widest + $chromeW)))
  if($wa.Width -lt 700){ $w = [Math]::Max(280, $wa.Width - 40) }

  # 正文可用宽度（与 TextBox 实际客户区一致：窗体宽 - 左右 Padding - 滚动条 17）
  $availPx = [Math]::Max(120, ($w - $padL - $padR - 17))
  $lh = [int][Math]::Ceiling($bodyFont.GetHeight())
  $wrapped = 0
  foreach($v in $linePx){
    if($v -le $availPx){ $wrapped += 1 }
    else{ $wrapped += [int][Math]::Ceiling($v / [double]$availPx) }
  }
  $bodyH = [Math]::Min(460, [Math]::Max(92, ($lh * $wrapped) + 18))
  $hTotal = 4 + 36 + $bodyH + 46

  $f = New-Object Windows.Forms.Form
  $f.FormBorderStyle = 'None'
  $f.StartPosition   = 'Manual'
  $f.TopMost         = $true
  $f.ShowInTaskbar   = $false
  $f.Text            = $Title   # 2026-12-12 修: 原来没设, 窗口在 Alt+Tab/任务管理器/UIA 里没有名字
  $f.Width           = $w
  $f.Height          = $hTotal
  $f.BackColor       = [Drawing.Color]::FromArgb(26,28,32)
  # 顶部色条 4 + 标题栏 36 + 正文 + 底部按钮 46; 正文左右各留 16, 避免文字贴边
  $f.Padding         = New-Object Windows.Forms.Padding($padL, 0, $padR, 0)

  # 顶部色条 + 标题栏: WinForms 按「后加的先 dock」排布, 所以要先加标题、后加色条,
  # 渲染出来才是色条在最上、标题在下 (2026-12-12 修: 原来先加色条, 结果色条跑到标题底下)
  $head = New-Object Windows.Forms.Panel
  $head.Dock = 'Top'; $head.Height = 36
  $head.BackColor = [Drawing.Color]::FromArgb(34,37,42)
  [void]$f.Controls.Add($head)

  $bar = New-Object Windows.Forms.Panel
  $bar.Dock = 'Top'; $bar.Height = 4; $bar.BackColor = $accent
  [void]$f.Controls.Add($bar)

  # 标题栏内容（先加 ×，再加填充标题，Dock 顺序不能反）
  $x = New-Object Windows.Forms.Button
  $x.Text = '×'; $x.Dock = 'Right'; $x.Width = 36; $x.Height = 36
  $x.FlatStyle = 'Flat'; $x.FlatAppearance.BorderSize = 0
  $x.BackColor = $head.BackColor
  $x.ForeColor = [Drawing.Color]::FromArgb(176,180,188)
  $x.Font = New-Object Drawing.Font('Segoe UI', 12)
  $x.TabStop = $false
  [void]$head.Controls.Add($x)

  $tit = New-Object Windows.Forms.Label
  $tit.Text = $Title; $tit.Dock = 'Fill'; $tit.TextAlign = 'MiddleLeft'
  $tit.Padding = New-Object Windows.Forms.Padding(14, 0, 8, 0)
  $tit.ForeColor = [Drawing.Color]::FromArgb(238,240,244)
  $tit.Font = New-Object Drawing.Font('Microsoft YaHei UI', 9.5, [Drawing.FontStyle]::Bold)
  [void]$head.Controls.Add($tit)

  # 正文（只读文本框，支持滚动，不做模态）
  $body = New-Object Windows.Forms.TextBox
  $body.Multiline = $true; $body.ReadOnly = $true
  $body.Dock = 'Fill'; $body.BorderStyle = 'None'
  $body.ScrollBars = 'Vertical'
  $body.WordWrap = $true
  $body.TabStop = $false
  $body.Margin = New-Object Windows.Forms.Padding(0)
  $body.Font = $bodyFont
  $body.BackColor = [Drawing.Color]::FromArgb(26,28,32)
  $body.ForeColor = [Drawing.Color]::FromArgb(214,218,226)
  $body.Font = New-Object Drawing.Font('Microsoft YaHei UI', 9.5)
  $body.Text = $Message
  [void]$f.Controls.Add($body)
  # [2026-12-12 修] Dock=Fill 会把正文顶到窗体最上沿, 前 2 行(色条4+标题36)被标题栏盖住 —— 实测 LINE1/LINE2 不可见。
  # 改绝对定位: 顶部 40 = 色条4 + 标题36, 高度用算好的 $bodyH, 底部正好接 footer。
  $body.Dock = 'None'
  $body.SetBounds($padL, 40, ($w - $padL - $padR), $bodyH)

  # 底部按钮
  $foot = New-Object Windows.Forms.Panel
  $foot.Dock = 'Bottom'; $foot.Height = 46
  $foot.BackColor = [Drawing.Color]::FromArgb(30,33,38)
  [void]$f.Controls.Add($foot)

  $ok = New-Object Windows.Forms.Button
  $ok.Text = '知道了'; $ok.Width = 88; $ok.Height = 28
  $ok.FlatStyle = 'Flat'; $ok.FlatAppearance.BorderSize = 1
  $ok.BackColor = $accent
  $ok.ForeColor = [Drawing.Color]::White
  $ok.Font = New-Object Drawing.Font('Microsoft YaHei UI', 9)
  $ok.Anchor = 'Right,Top'
  $ok.Left = $w - 88 - 14; $ok.Top = 9
  [void]$foot.Controls.Add($ok)

  $x.Add_Click({ $f.Close() })
  $ok.Add_Click({ $f.Close() })
  if($AutoCloseSeconds -gt 0){
    $tip = New-Object Windows.Forms.Label
    $tip.Text = "$AutoCloseSeconds 秒后自动关闭"
    $tip.AutoSize = $true; $tip.Left = 14; $tip.Top = 14
    $tip.ForeColor = [Drawing.Color]::FromArgb(128,134,144)
    $tip.Font = New-Object Drawing.Font('Microsoft YaHei UI', 8.5)
    [void]$foot.Controls.Add($tip)
  }

  # 落位：贴右缘、垂直居中；多张叠开，避免互相压住
  $f.Left = $wa.Right - $f.Width - 16
  $mid  = $wa.Top + [int](($wa.Height - $f.Height) / 2)
  $f.Top = [Math]::Max($wa.Top + 12, $mid + ($slot * 18))

  if($AutoCloseSeconds -gt 0){
    $t = New-Object Windows.Forms.Timer
    $t.Interval = $AutoCloseSeconds * 1000
    $t.Add_Tick({ $t.Stop(); $f.Close() })
    $t.Start()
    $f.Add_Shown({ $t.Start() })
  }

  # 首帧强制建句柄 + 重绘: 否则 TextBox 在非激活态下可能整块不画(曾表现为正文空白/只剩后半截)
  $f.Add_Shown({
    # 只标脏, 交给消息泵异步重绘; 在 Shown 里同步 Update 会重入卡死
    $f.Invalidate($true)
  })

  if($Blocking){ [void]$f.ShowDialog() } else { $f.Show() }
}
