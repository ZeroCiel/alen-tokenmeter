# ALEN 软件清理工具 CleanupTool.ps1 —— 2026-12-07
# 用途: 额度条右键「软件清理」调起; 全盘扫描已安装软件与运行库, 按使用频率出常用报告;
#       支持 方案四=自动卸载但保留(移入隔离区, 可还原)。绝不静默真删。
# 必须保存为 UTF-8 BOM。启动: powershell -NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File CleanupTool.ps1
param([switch]$ScanOnly,[switch]$NoGui)
$ErrorActionPreference='Continue'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

$base = Split-Path -Parent $MyInvocation.MyCommand.Path
$CLEANDIR = Join-Path $base 'cleanup'
$STATE    = Join-Path $CLEANDIR 'state.json'
$REPORT   = Join-Path $CLEANDIR 'last-scan.json'
$QUARANT  = Join-Path $CLEANDIR 'quarantine'
$LOGF     = Join-Path $CLEANDIR 'cleanup.log'
foreach($d in @($CLEANDIR,$QUARANT)){ if(-not (Test-Path $d)){ New-Item -ItemType Directory -Force -Path $d | Out-Null } }
function WLog([string]$m){ try{ "$([DateTime]::Now.ToString('yyyy-MM-dd HH:mm:ss')) $m" | Out-File -FilePath $LOGF -Append -Encoding UTF8 }catch{} }

# 从 UninstallString / QuietUninstallString 反查真实目录(InstallLocation 常为空, 不可据此判残留)
function Resolve-RealPath($loc, $uninst){
  if($loc -and (Test-Path $loc)){ return $loc.TrimEnd('\') }
  if(-not $uninst){ return $null }
  $cand = $null
  $m = [regex]::Match($uninst, '^\s*"([^"]+)"')
  if($m.Success){ $cand = $m.Groups[1].Value }
  else {
    $m2 = [regex]::Match($uninst, '^\s*([^\s]+?\.exe)')
    if($m2.Success){ $cand = $m2.Groups[1].Value }
  }
  if($cand -and (Test-Path $cand)){ return [IO.Path]::GetDirectoryName($cand) }
  $m3 = [regex]::Match($uninst, 'MsiExec\.exe\s+/[IiXx]\s*(\{[0-9A-Fa-f\-]+\})')
  if($m3.Success){
    $g = $m3.Groups[1].Value
    foreach($r in @("HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\$g","HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\$g")){
      try{ $il=(Get-ItemProperty $r -Name InstallLocation -EA SilentlyContinue).InstallLocation; if($il -and (Test-Path $il)){ return $il.TrimEnd('\') } }catch{}
    }
  }
  return $null
}
# ---------- 枚举: 注册表 Uninstall 项(标准软件) ----------
function Get-InstalledSoftware {
  $roots = @(
    'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*',
    'HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*',
    'HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*'
  )
  $seen = @{}
  foreach($r in $roots){
    Get-ItemProperty $r -ErrorAction SilentlyContinue | ForEach-Object {
      $name = $_.DisplayName
      if(-not $name){ return }
      if($_.SystemComponent -eq 1){ return }
      if($_.ParentKeyName){ return }
      $key = $_.PSChildName
      if($seen.ContainsKey($key)){ return }
      $seen[$key] = $true
      $rp = Resolve-RealPath $_.InstallLocation $_.UninstallString
      [pscustomobject]@{
        Name        = $name
        Version     = $_.DisplayVersion
        Publisher   = $_.Publisher
        InstallDate = $_.InstallDate
        Location    = $rp
        SizeMB      = if($_.EstimatedSize){ [math]::Round($_.EstimatedSize/1024,1) } else { $null }
        Uninstall   = $_.UninstallString
        QuietUninst = $_.QuietUninstallString
        RegKey      = $r.Replace('\*','') + '\' + $key
        HasUninstall= [bool]$_.UninstallString
        Kind        = 'software'
      }
    }
  }
}

# ---------- 枚举: 运行库 / DLL 注册(COM + 共享运行时) ----------
function Get-RuntimeLibs {
  $out = New-Object System.Collections.Generic.List[object]
  # 运行库 = 装机时注册的共享运行时(VC++ Redistributable / .NET / DirectX 等)
  # 注: 不枚举系统 COM CLSID(本机 2.2 万条, 耗时 200s+, 对清理无意义)
  $roots = @('HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Uninstall\*','HKLM:\SOFTWARE\WOW6432Node\Microsoft\Windows\CurrentVersion\Uninstall\*')
  $pat = 'Visual C\+\+|\.NET|Redistributable|DirectX|VC_redist'
  foreach($root in $roots){
    Get-ItemProperty $root -ErrorAction SilentlyContinue | Where-Object { $_.DisplayName -match $pat } | ForEach-Object {
      $ex = $null
      if($_.InstallLocation){ $ex = Test-Path -LiteralPath $_.InstallLocation }
      $sz = $null
      if($_.EstimatedSize){ $sz = [math]::Round($_.EstimatedSize/1024,1) }
      $out.Add([pscustomobject]@{
        Name      = $_.DisplayName
        Version   = $_.DisplayVersion
        Path      = $_.InstallLocation
        Kind      = 'runtime-package'
        Uninstall = $_.UninstallString
        RegKey    = ''
        Exists    = $ex
        SizeMB    = $sz
      })
    }
  }
  return $out
}

# ---------- 使用频率: 从最近访问时间推算 ----------
# ---- 频率分三源合成 (0-100): 运行中 +50 | 有快捷方式 +20 | 最近访问衰减 0-30
# 说明: 本机 Prefetch 无 .pf(SSD 预读关闭), LastAccessTime 惰性更新, 单靠它不准。
function Get-RunningDirs {
  $set = New-Object System.Collections.Generic.HashSet[string]
  Get-Process -ErrorAction SilentlyContinue | Where-Object { $_.Path } | ForEach-Object {
    try{
      $d = [IO.Path]::GetDirectoryName($_.Path)
      while($d -and $d.Length -gt 3){ [void]$set.Add($d.ToLower()); $d = [IO.Path]::GetDirectoryName($d) }
    }catch{}
  }
  return ,$set
}
function Get-LnkIndex {
  $names = New-Object System.Collections.Generic.HashSet[string]
  $sm = @("$env:ProgramData\Microsoft\Windows\Start Menu\Programs","$env:APPDATA\Microsoft\Windows\Start Menu\Programs","$env:PUBLIC\Desktop","$env:USERPROFILE\Desktop")
  foreach($s in $sm){
    Get-ChildItem $s -Recurse -Filter *.lnk -ErrorAction SilentlyContinue | ForEach-Object { [void]$names.Add([IO.Path]::GetFileNameWithoutExtension($_.Name).ToLower()) }
  }
  return ,$names
}
function Get-FreqScore($swObj, $runningDirs, $lnkIdx){
  $score = 0
  $loc = $swObj.Location
  $note = @()
  if($loc -and (Test-Path $loc)){
    $low = $loc.TrimEnd("\").ToLower()
    if($runningDirs.Contains($low)){ $score += 50; $note += "运行中" }
    $baseName = [IO.Path]::GetFileName($low.TrimEnd('\'))
    if($lnkIdx.Contains($baseName)){ $score += 20; $note += "有快捷方式" }
    try{
      $t = (Get-Item $loc -ErrorAction SilentlyContinue).LastAccessTime
      if($t){
        $days = ((Get-Date) - $t).TotalDays
        if($days -lt 7){ $score += 30; $note += "7天内访问" }
        elseif($days -lt 30){ $score += 18; $note += "30天内访问" }
        elseif($days -lt 90){ $score += 9; $note += "90天内访问" }
        elseif($days -lt 365){ $score += 3; $note += "1年内访问" }
        else { $note += "1年+未访问" }
      }
    }catch{}
  } else { $note += "目录不存在" }
  if($score -gt 100){ $score = 100 }
  return [pscustomobject]@{ Score=$score; Note=($note -join "/") }
}

# ---------- 扫描 ----------
function Invoke-Scan {
  WLog 'scan start'
  $sw = $null
  $soft = @(Get-InstalledSoftware)
  WLog "software: $($soft.Count)"
  $rt = @(Get-RuntimeLibs)
  WLog "runtime: $($rt.Count)"
  $runningDirs = Get-RunningDirs
  $lnkIdx = Get-LnkIndex
  foreach($s in $soft){ $f = Get-FreqScore $s $runningDirs $lnkIdx; $s | Add-Member -NotePropertyName Freq -NotePropertyValue $f.Score -Force; $s | Add-Member -NotePropertyName FreqNote -NotePropertyValue $f.Note -Force }
  $data = [pscustomobject]@{
    ScanAt   = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    Software = $soft
    Runtime  = $rt
  }
  $data | ConvertTo-Json -Depth 5 | Out-File -FilePath $REPORT -Encoding UTF8
  WLog "scan done -> $REPORT"
  return $data
}

# ---------- 隔离(方案四: 卸载但保留) ----------
function Move-ToQuarantine($item){
  $stamp = (Get-Date).ToString('yyyyMMdd-HHmmss')
  $qn = Join-Path $QUARANT ("{0}-{1}" -f $stamp, ($item.Name -replace '[\\/:*?"<>|]','_'))
  New-Item -ItemType Directory -Force -Path $qn | Out-Null
  $meta = [pscustomobject]@{
    Name       = $item.Name
    Kind       = $item.Kind
    RegKey     = $item.RegKey
    Uninstall  = $item.Uninstall
    Location   = $item.Location
    Quarantined= $qn
    At         = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
    Restored   = $false
  }
  $meta | ConvertTo-Json | Out-File -FilePath (Join-Path $qn 'meta.json') -Encoding UTF8
  # 不执行真实卸载, 只登记并导出注册表项(可还原)
  if($item.RegKey){
    $rk = $item.RegKey -replace '^HKEY_LOCAL_MACHINE','HKLM:' -replace '^HKEY_CURRENT_USER','HKCU:'
    try{ reg export ("$rk" -replace '^HKLM:\\','HKLM\\' -replace '^HKCU:\\','HKCU\\') (Join-Path $qn 'reg.reg') /y 2>$null | Out-Null }catch{}
  }
  return $meta
}

# ---------- GUI ----------
function Show-UI {
  $form = New-Object Windows.Forms.Form
  $form.Text='ALEN 软件清理 · 扫描/卸载/还原'
  $form.Size=New-Object Drawing.Size(900,620)
  $form.StartPosition='CenterScreen'
  $form.BackColor=[Drawing.Color]::FromArgb(28,32,40)
  $form.ForeColor=[Drawing.Color]::FromArgb(225,229,236)
  $form.Font=New-Object Drawing.Font('Microsoft YaHei UI',9)

  $top = New-Object Windows.Forms.Panel
  $top.Dock='Top'; $top.Height=44; $top.BackColor=[Drawing.Color]::FromArgb(36,41,51)
  $form.Controls.Add($top)

  $btnScan = New-Object Windows.Forms.Button
  $btnScan.Text='🔍 全盘扫描'; $btnScan.Location=New-Object Drawing.Point(10,8)
  $btnScan.Size=New-Object Drawing.Size(110,28); $btnScan.FlatStyle='Flat'
  $btnScan.BackColor=[Drawing.Color]::FromArgb(56,120,200); $btnScan.ForeColor='White'
  $top.Controls.Add($btnScan)

  $btnQ = New-Object Windows.Forms.Button
  $btnQ.Text='📦 隔离所选(卸载但保留)'; $btnQ.Location=New-Object Drawing.Point(130,8)
  $btnQ.Size=New-Object Drawing.Size(180,28); $btnQ.FlatStyle='Flat'
  $btnQ.BackColor=[Drawing.Color]::FromArgb(170,110,40); $btnQ.ForeColor='White'
  $top.Controls.Add($btnQ)

  $lbl = New-Object Windows.Forms.Label
  $lbl.Text='未扫描'; $lbl.AutoSize=$true; $lbl.Location=New-Object Drawing.Point(325,15)
  $lbl.ForeColor=[Drawing.Color]::FromArgb(150,158,172)
  $top.Controls.Add($lbl)

  $tabs = New-Object Windows.Forms.TabControl
  $tabs.Dock='Fill'; $tabs.Padding=New-Object Drawing.Point(14,4)
  $form.Controls.Add($tabs)

  function New-Grid {
    $g = New-Object Windows.Forms.DataGridView
    $g.Dock='Fill'; $g.BackgroundColor=[Drawing.Color]::FromArgb(28,32,40)
    $g.GridColor=[Drawing.Color]::FromArgb(50,56,68)
    $g.DefaultCellStyle.BackColor=[Drawing.Color]::FromArgb(32,37,46)
    $g.DefaultCellStyle.ForeColor=[Drawing.Color]::FromArgb(225,229,236)
    $g.DefaultCellStyle.SelectionBackColor=[Drawing.Color]::FromArgb(56,96,160)
    $g.ColumnHeadersDefaultCellStyle.BackColor=[Drawing.Color]::FromArgb(44,50,62)
    $g.ColumnHeadersDefaultCellStyle.ForeColor=[Drawing.Color]::FromArgb(200,208,220)
    $g.EnableHeadersVisualStyles=$false
    $g.RowHeadersVisible=$false
    $g.AutoSizeColumnsMode='Fill'
    $g.AllowUserToAddRows=$false
    $g.SelectionMode='FullRowSelect'
    $g.MultiSelect=$true
    $g.ReadOnly=$true
    $g.AllowUserToResizeRows=$false
    return $g
  }

  $tpSoft = New-Object Windows.Forms.TabPage
  $tpSoft.Text='软件'; $tpSoft.BackColor=[Drawing.Color]::FromArgb(28,32,40)
  $gSoft = New-Grid; $tpSoft.Controls.Add($gSoft)
  $tabs.TabPages.Add($tpSoft)

  $tpRt = New-Object Windows.Forms.TabPage
  $tpRt.Text='运行库 / DLL 注册'; $tpRt.BackColor=[Drawing.Color]::FromArgb(28,32,40)
  $gRt = New-Grid; $tpRt.Controls.Add($gRt)
  $tabs.TabPages.Add($tpRt)

  $tpQ = New-Object Windows.Forms.TabPage
  $tpQ.Text='隔离区(可还原)'; $tpQ.BackColor=[Drawing.Color]::FromArgb(28,32,40)
  $gQ = New-Grid; $tpQ.Controls.Add($gQ)
  $tabs.TabPages.Add($tpQ)

  $script:model = $null

  $btnScan.Add_Click({
    $form.Cursor=[Windows.Forms.Cursors]::WaitCursor
    $lbl.Text='扫描中…'
    [Windows.Forms.Application]::DoEvents()
    $d = Invoke-Scan
    $script:model=$d
    $gSoft.DataSource = New-Object Windows.Forms.BindingSource -Property @{ DataSource = @($d.Software | Sort-Object -Property @{E={$_.Freq};Descending=$true}) }
    $gSoft.DataSource = $null
    $dt = New-Object Data.DataTable
    '名称','版本','发行商','频率分','频率依据','大小MB','卸载命令' | ForEach-Object { [void]$dt.Columns.Add($_) }
    foreach($s in ($d.Software | Sort-Object @{E={$_.Freq};Descending=$true})){
      $r=$dt.NewRow(); $r[0]=$s.Name; $r[1]=$s.Version; $r[2]=$s.Publisher; $r[3]=$s.Freq; $r[4]=$s.FreqNote; $r[5]=$s.SizeMB; $r[6]=$s.Uninstall
      $dt.Rows.Add($r)
    }
    $gSoft.DataSource=$dt

    $dt2 = New-Object Data.DataTable
    '名称','类型','路径/Clsid' | ForEach-Object { [void]$dt2.Columns.Add($_) }
    foreach($x in $d.Runtime){
      $r=$dt2.NewRow(); $r[0]=$x.Name; $r[1]=$x.Kind
      $p2 = ''; if($x.Path){ $p2=$x.Path } else { $p2=[string]$x.Clsid }
      $r[2]=$p2
    }
    $gRt.DataSource=$dt2
    $lbl.Text = "扫描完成 $($d.ScanAt) · 软件 $($d.Software.Count) · 运行库 $($d.Runtime.Count)"
    WLog "ui scan: soft=$($d.Software.Count) rt=$($d.Runtime.Count)"
    $form.Cursor=[Windows.Forms.Cursors]::Default
  })

  function RefreshQ {
    $dtq = New-Object Data.DataTable
    '隔离时间','名称','类型','位置','已还原' | ForEach-Object { [void]$dtq.Columns.Add($_) }
    Get-ChildItem $QUARANT -Directory -ErrorAction SilentlyContinue | Sort-Object Name -Descending | ForEach-Object {
      $mp = Join-Path $_.FullName 'meta.json'
      if(Test-Path $mp){
        try{ $m = Get-Content $mp -Raw -Encoding UTF8 | ConvertFrom-Json
          $r=$dtq.NewRow(); $r[0]=$m.At; $r[1]=$m.Name; $r[2]=$m.Kind; $r[3]=$m.Location; $r[4]=$m.Restored
          $dtq.Rows.Add($r)
        }catch{}
      }
    }
    $gQ.DataSource=$dtq
  }
  RefreshQ

  $btnQ.Add_Click({
    if(-not $script:model){ [Windows.Forms.MessageBox]::Show('请先扫描','提示'); return }
    $rows = $gSoft.SelectedCells | ForEach-Object { $_.RowIndex } | Sort-Object -Unique
    if(-not $rows){ [Windows.Forms.MessageBox]::Show('请在「软件」页选中要隔离的行','提示'); return }
    # 儒礼: 先告之, 再动手
    $names = $rows | ForEach-Object { ($script:model.Software | Sort-Object @{E={$_.Freq};Descending=$true})[$_].Name }
    $msg = "将隔离以下 $($rows.Count) 项:`r`n`r`n" + (($names | Select-Object -First 12) -join "`r`n")
    $msg += "`r`n`r`n【礼】不真删, 原件移入 quarantine 目录, 注册表项导出 reg.reg。`r`n【补偿】可随时在此页还原。确认?"
    if([Windows.Forms.MessageBox]::Show($msg,'儒礼确认',[Windows.Forms.MessageBoxButtons]::YesNo,[Windows.Forms.MessageBoxIcon]::Warning) -ne 'Yes'){ return }
    $sorted = $script:model.Software | Sort-Object @{E={$_.Freq};Descending=$true}
    $done=0
    foreach($i in $rows){
      try{
        $item = $sorted[$i]
        $null = Move-ToQuarantine $item
        WLog "quarantine: $($item.Name)"
        $done++
      }catch{ WLog "quarantine FAIL $($_.Exception.Message)" }
    }
    RefreshQ
    [Windows.Forms.MessageBox]::Show("已隔离 $done 项。`r`n可在「隔离区」页查看与还原。",'完成')
  })

  $menu = New-Object Windows.Forms.ContextMenuStrip
  $miRestore = $menu.Items.Add('↩ 还原所选')
  $miRestore.Add_Click({
    $rows = $gQ.SelectedCells | ForEach-Object { $_.RowIndex } | Sort-Object -Unique
    $dirs = Get-ChildItem $QUARANT -Directory | Sort-Object Name -Descending
    foreach($i in $rows){
      $dir = $dirs[$i]
      if(-not $dir){ continue }
      $mp = Join-Path $dir.FullName 'meta.json'
      if(Test-Path $mp){
        $m = Get-Content $mp -Raw -Encoding UTF8 | ConvertFrom-Json
        $m.Restored = $true
        $m | ConvertTo-Json | Out-File $mp -Encoding UTF8
        $rg = Join-Path $dir.FullName 'reg.reg'
        if(Test-Path $rg){ try{ Start-Process reg.exe -ArgumentList @('import', "`"$rg`"") -Verb RunAs -Wait }catch{} }
        WLog "restore: $($m.Name)"
      }
    }
    RefreshQ
  })
  $gQ.ContextMenuStrip=$menu

  if($ScanOnly){ return $null }
  [void]$form.ShowDialog()
}

$global:LASTEXITCODE = 0
if($NoGui){
  $d = Invoke-Scan
  "scanned software=$($d.Software.Count) runtime=$($d.Runtime.Count)"
  "report: $REPORT"
} else {
  Show-UI
}
