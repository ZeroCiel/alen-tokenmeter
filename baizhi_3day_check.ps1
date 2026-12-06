param([switch]$Quiet)
# 百智云「免费额度」三日核查包装器 —— 2026-12-06 由用户要求新增
# 用途: 每 3 天跑一次 baizhi_daily.ps1 核查百智云是否还能领免费积分;
#       脚本自己只看 UIA 控件, 遇到登录墙/验证码就停下来写状态 + 弹窗告知用户, 不硬闯。
# 退出码: 0=已领/今日已领  3=需要登录  5=需要人工验证码  2=找不到浏览器窗口  6=结果不确定
$ErrorActionPreference = 'Continue'
$base = Split-Path -Parent $MyInvocation.MyCommand.Path
$TOKDIR = if($env:TOKENS_DIR){ $env:TOKENS_DIR } else { 'D:\Backup\Documents\deepseek-harness\default-workspace\tokens' }
$P_LAST  = Join-Path $TOKDIR 'baizhi-3day-check.json'
$P_STATUS= Join-Path $TOKDIR 'baizhi-daily-claim.json'
$P_CREDIT= Join-Path $TOKDIR 'baizhi-credits.json'
$LOG     = Join-Path $base 'tokenmeter.log'
$PS1     = Join-Path $base 'baizhi_daily.ps1'

function WLog([string]$m){ try{ "$([DateTime]::Now.ToString('yyyy-MM-dd HH:mm:ss')) [baizhi-3day] $m" | Out-File -FilePath $LOG -Append -Encoding UTF8 }catch{} }
function Notify([string]$title,[string]$msg,[string]$icon){
  if($Quiet){ return }
  try{
    Add-Type -AssemblyName System.Windows.Forms
    [Windows.Forms.MessageBox]::Show($msg,$title,[Windows.Forms.MessageBoxButtons]::OK,[Windows.Forms.MessageBoxIcon]::$icon) | Out-Null
  }catch{}
}

WLog ('start check; ps1 exists=' + (Test-Path $PS1))
if(-not (Test-Path $PS1)){
  WLog 'fail: baizhi_daily.ps1 missing'
  Notify 'ALEN 额度条 · 百智云三日核查' '找不到 baizhi_daily.ps1，核查未执行。' Warning
  exit 2
}

# 核查前先记下余额, 用于判断"这次是否真领到"
$prev = $null
try{ $c = Get-Content $P_CREDIT -Raw -Encoding UTF8 | ConvertFrom-Json; if($null -ne $c.remaining){ $prev = [decimal]$c.remaining } }catch{}

$out = & powershell -NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File $PS1 -Force 2>&1
$code = $LASTEXITCODE
$text = (($out | Out-String).Trim())
WLog ('baizhi_daily exit=' + $code + ' out=' + $text)

$rem = $null
try{ $c2 = Get-Content $P_CREDIT -Raw -Encoding UTF8 | ConvertFrom-Json; if($null -ne $c2.remaining){ $rem = [decimal]$c2.remaining } }catch{}

$cap = $false
try{ $s = Get-Content $P_STATUS -Raw -Encoding UTF8 | ConvertFrom-Json; $cap = [bool]$s.need_captcha }catch{}
if($text -match 'captcha'){ $cap = $true }

$result = 'unknown'
switch ($code) {
  0 { $result = 'claimed' }
  3 { $result = 'login-wall' }
  5 { $result = 'captcha' }
  2 { $result = 'no-window' }
  4 { $result = 'click-failed' }
  6 { $result = 'uncertain' }
}
if($cap){ $result = 'captcha' }

$rec = @{
  at        = [DateTimeOffset]::Now.ToString('yyyy-MM-ddTHH:mm:sszzz')
  result    = $result
  exit_code = $code
  before    = $prev
  after     = $rem
  raw       = $text.Substring(0, [Math]::Min(300, $text.Length))
  need_user = ($result -in @('login-wall','captcha'))
}
[IO.File]::WriteAllText($P_LAST, ($rec | ConvertTo-Json -Depth 4), (New-Object Text.UTF8Encoding($false)))

# 需要人工介入的两种情况必须告知用户（含用户名/密码登录、验证码）
switch ($result) {
  'login-wall' {
    Notify 'ALEN 额度条 · 百智云需要登录' ("百智云三日核查：登录态已失效，无法自动领取免费积分。`n`n请打开浏览器登录 baizhi.cloud 控制台（账号密码或扫码），登录后额度条上点「领积分」即可补领。`n`n核查时间：" + (Get-Date -Format 'yyyy-MM-dd HH:mm')) Warning
  }
  'captcha' {
    Notify 'ALEN 额度条 · 百智云需要验证' ("百智云三日核查：领取时弹出了人机验证（验证码/请选中验证），脚本已停手。`n`n浏览器已切到前台，请手动完成验证并点击领取。`n`n核查时间：" + (Get-Date -Format 'yyyy-MM-dd HH:mm')) Warning
  }
  'no-window' {
    Notify 'ALEN 额度条 · 百智云核查失败' '找不到百智云浏览器窗口，核查未执行（需要开着 Edge 且能打开 baizhi.cloud）。' Warning
  }
  'claimed' {
    if($null -ne $rem -and $null -ne $prev -and $rem -gt $prev){
      WLog ('gained ' + $prev + ' -> ' + $rem)
    }
  }
}
exit $code
