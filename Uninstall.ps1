# ALEN TokenMeter 完整卸载器 Uninstall.ps1 —— 2026-12-12
# 用途: 停止 TokenMeter 全部进程/服务 -> 移除开机启动项 -> 备份 -> 删除程序目录与数据
# 默认 DryRun 只预览; 真删必须显式 -Confirm
# 铁律: 必须 UTF-8 带 BOM; 运行请带 -STA; 单实例互斥锁
param(
  [switch]$Confirm,    # 真正执行删除（不加则只预览，绝不改动）
  [switch]$KeepData,   # 保留 tokens 数据目录（只删程序目录）
  [switch]$NoBackup    # 跳过备份（不推荐，默认会备份到 Temp）
)
$ErrorActionPreference = 'Continue'

# ---- 单实例互斥 ----
$owned = $false
try { $mtx = New-Object System.Threading.Mutex($true, 'ALENTokenMeterUninstallMutex', [ref]$owned) } catch { $mtx = $null }
if ($mtx -and -not $owned) {
  Write-Host '另一个卸载实例正在运行，退出。'
  return
}

$base   = Split-Path -Parent $MyInvocation.MyCommand.Path
$parent = Split-Path -Parent $base
$TOKDIR = Join-Path $parent 'default-workspace\tokens'
$stamp  = Get-Date -Format 'yyyyMMdd-HHmmss'
$bkRoot = Join-Path $env:TEMP 'opencode'
if (-not (Test-Path $bkRoot)) { New-Item -ItemType Directory -Force -Path $bkRoot | Out-Null }
$bkApp  = Join-Path $bkRoot ('backup_tokenmeter_app_' + $stamp)
$bkData = Join-Path $bkRoot ('backup_tokenmeter_data_' + $stamp)
$LOGF   = Join-Path $bkRoot 'tokenmeter-uninstall.log'

function WLog([string]$m) {
  $line = "$(Get-Date -Format 'yyyy-MM-dd HH:mm:ss') $m"
  Write-Host $line
  try { $line | Out-File -FilePath $LOGF -Append -Encoding UTF8 } catch {}
}

$script:lines = New-Object System.Collections.Generic.List[string]
function Say([string]$m) { $script:lines.Add($m); Write-Host $m }

Say '===== ALEN TokenMeter 卸载器 ====='
Say ('模式: ' + $(if($Confirm){'执行(-Confirm)'}else{'预览(DryRun, 不改动任何东西)'}))
Say ('程序目录: ' + $base)
Say ('数据目录: ' + $TOKDIR)
Say ''

# ---------- 1. 收集将停止的进程 ----------
$procPats = @(
  $base, 'TokenMeter.ps1','ScheduleFloat.ps1','CleanupTool.ps1',
  'docs_server.mjs','web_meter.mjs','select_model.py',
  'agent_model_router.py','probe_models.py','local_scan.py','dsh_sync.py'
)
$killList = New-Object System.Collections.Generic.List[object]
$selfId = $PID
foreach ($p in (Get-CimInstance Win32_Process)) {
  # 排除卸载器自身（当前 PID + 父 PowerShell），否则 -Confirm 会杀掉自己
  if ($p.ProcessId -eq $selfId) { continue }
  $cl = $p.CommandLine
  if ($cl) {
    if ($cl -like '*Uninstall.ps1*' -and $cl -like '*TokenMeter*') { continue }
    $hit = $false
    foreach ($pat in $procPats) { if ($cl -like ('*' + $pat + '*')) { $hit = $true; break } }
    if ($hit) { $killList.Add([pscustomobject]@{ Name=$p.Name; Id=$p.ProcessId; Cmd=$cl }) }
  }
}
Say ("[进程] 命中 " + $killList.Count + " 个:")
foreach ($k in $killList) { Say ('  - ' + $k.Name + ' PID=' + $k.Id + ' :: ' + $k.Cmd) }

# ---------- 2. 收集开机启动项 ----------
$startup = Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs\Startup'
$killStartup = New-Object System.Collections.Generic.List[string]
if (Test-Path $startup) {
  foreach ($f in (Get-ChildItem $startup -File -ErrorAction SilentlyContinue)) {
    $txt = ''
    try { $txt = [IO.File]::ReadAllText($f.FullName) } catch {}
    if ($txt -like '*TokenMeter*' -or $txt -like '*docs_server.mjs*' -or $txt -like '*web_meter.mjs*' -or $txt -like '*ScheduleFloat*') {
      $killStartup.Add($f.FullName)
    }
  }
}
Say ''
Say ("[开机启动] 命中 " + $killStartup.Count + " 个:")
foreach ($s in $killStartup) { Say ('  - ' + $s) }

# ---------- 3. 文件计数/大小 ----------
$appCnt = 0; $appBytes = 0
if (Test-Path $base) {
  $appFiles = @(Get-ChildItem $base -Recurse -File -Force -ErrorAction SilentlyContinue)
  $appCnt = $appFiles.Count
  foreach ($f in $appFiles) { $appBytes += $f.Length }
}
$dataCnt = 0; $dataBytes = 0
if (Test-Path $TOKDIR) {
  $dataFiles = @(Get-ChildItem $TOKDIR -Recurse -File -Force -ErrorAction SilentlyContinue)
  $dataCnt = $dataFiles.Count
  foreach ($f in $dataFiles) { $dataBytes += $f.Length }
}
Say ''
Say ("[文件] 程序目录 $appCnt 个文件 / $([math]::Round($appBytes/1MB,2)) MB; 数据目录 $dataCnt 个文件 / $([math]::Round($dataBytes/1MB,2)) MB")

if (Test-Path $TOKDIR) {
  $foreign = @(Get-ChildItem $TOKDIR -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -match '^(dsh_|install_dsh|register_dsh|DSH-|add_atomic|patch_dsh|update-recommended)' } | ForEach-Object { $_.Name })
  if ($foreign.Count -gt 0) { Say ('[注意] 数据目录含被其它工具共享的文件，将一并删除(可从备份恢复): ' + ($foreign -join ', ')) }
}

$REPORT = Join-Path $bkRoot ('tokenmeter-uninstall-report-' + $stamp + '.txt')

if (-not $Confirm) {
  Say ''
  Say '以上为预览，未做任何改动。要真正执行请重新运行并加 -Confirm（可选 -KeepData 保留数据）。'
  $script:lines -join "`r`n" | Out-File -FilePath $REPORT -Encoding UTF8
  WLog ("DRYRUN done -> " + $REPORT)
  if ($mtx) { try { $mtx.ReleaseMutex() } catch {} }
  return
}

# ================= 执行 =================
Set-Location $env:TEMP
Say ''
Say '>>> 开始执行'

# 1) 停进程
foreach ($k in $killList) {
  try { Stop-Process -Id $k.Id -Force -ErrorAction Stop; WLog ('killed PID ' + $k.Id) }
  catch { WLog ('kill FAIL PID ' + $k.Id + ': ' + $_.Exception.Message) }
}
Start-Sleep -Milliseconds 600

# 2) 删开机启动项
foreach ($s in $killStartup) {
  try { Remove-Item -LiteralPath $s -Force -ErrorAction Stop; WLog ('removed startup: ' + $s) }
  catch { WLog ('startup FAIL: ' + $s + ' :: ' + $_.Exception.Message) }
}

# 3) 备份
if (-not $NoBackup) {
  if (Test-Path $base) {
    try { Copy-Item -LiteralPath $base -Destination $bkApp -Recurse -Force -ErrorAction Stop; WLog ('backup app -> ' + $bkApp) }
    catch { WLog ('backup app FAIL: ' + $_.Exception.Message) }
  }
  if ((Test-Path $TOKDIR) -and -not $KeepData) {
    try { Copy-Item -LiteralPath $TOKDIR -Destination $bkData -Recurse -Force -ErrorAction Stop; WLog ('backup data -> ' + $bkData) }
    catch { WLog ('backup data FAIL: ' + $_.Exception.Message) }
  }
}

# 4) 删程序目录
if (Test-Path $base) {
  $ok = $true
  try { Remove-Item -LiteralPath $base -Recurse -Force -ErrorAction Stop }
  catch { $ok = $false; WLog ('remove app FAIL: ' + $_.Exception.Message) }
  if ($ok) { WLog ('removed app dir: ' + $base) }
}

# 5) 删数据
if (-not $KeepData) {
  if (Test-Path $TOKDIR) {
    $ok = $true
    try { Remove-Item -LiteralPath $TOKDIR -Recurse -Force -ErrorAction Stop }
    catch { $ok = $false; WLog ('remove data FAIL: ' + $_.Exception.Message) }
    if ($ok) { WLog ('removed data dir: ' + $TOKDIR) }
  }
} else {
  WLog 'KeepData: 数据目录已保留'
}

Say ''
Say '===== 卸载完成 ====='
if (-not $NoBackup) { Say ('备份位置: ' + $bkApp + $(if(Test-Path $bkData){' ; ' + $bkData}else{''})) }
$script:lines -join "`r`n" | Out-File -FilePath $REPORT -Encoding UTF8
WLog ('REPORT -> ' + $REPORT)
if ($mtx) { try { $mtx.ReleaseMutex() } catch {} }
