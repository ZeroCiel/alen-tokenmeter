param([switch]$Query,[switch]$Settings)
# ALEN TokenMeter 额度条 v2.0 —— v2.0(2026-11-29): 主条加宽 385px; AIR-Sora 顶部抽屉改「向左展开侧边栏」
#                            （右缘锚定/横向动画/◀▶换向/按钮 hover; ScheduleFloat/TaskPoolFloat 浮动窗退役,
#                              活信息并入 AirSoraPanel 状态条; 提示仅保留 ◀AIR-Sora 按钮变色）
#                            v1.9: AIR-Sora 顶部延伸抽屉(并入主条窗体, 取代独立异常提醒悬浮窗; 数据与主条同源)
#                                  + 探活历史持久化 probe-history.jsonl(30天/5MB) + 24h可用率列 + 30天平均 + probe-daily.json
#                            v1.7.4: 长条按「警戒值」归一化(剩余/警戒值 满格, 低于警戒值缩红条)
#                            v1.7.2: 百智领积分按钮入百智云行; DS 官方行加「充值」入口(platform.deepseek.com/usage)
# 数据源: tokens\TOKENS.json (台账, 含 model_details) + FREE-LINES-status.json (探活) + TOKEN-STATUS.json (钥匙巡检)
# 交互: 点线路行展开/收起模型; 按住拖动移动窗口; 右键菜单
# 必须保存为 UTF-8 BOM; 启动: powershell -NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File TokenMeter.ps1
$ErrorActionPreference = 'Continue'
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

$base = Split-Path -Parent $MyInvocation.MyCommand.Path
$log  = Join-Path $base 'tokenmeter.log'
. (Join-Path $base 'ui-right-popup.ps1')   # 2026-12-08 右侧弹窗（取代居中 MessageBox）
function Write-Log([string]$m){ try{ "$([DateTime]::Now.ToString('yyyy-MM-dd HH:mm:ss')) $m" | Out-File -FilePath $log -Append -Encoding UTF8 }catch{} }

$TOKDIR  = if($env:TOKENS_DIR){ $env:TOKENS_DIR } else { 'D:\Backup\Documents\deepseek-harness\default-workspace\tokens' }
$TOKJSON = Join-Path $TOKDIR 'TOKENS.json'
$LINEJSON= Join-Path $TOKDIR 'FREE-LINES-status.json'
$KEYJSON = Join-Path $TOKDIR 'TOKEN-STATUS.json'
$CREDITJSON = Join-Path $TOKDIR 'baizhi-credits.json'
$WARNJSON = Join-Path $TOKDIR 'warn.json'
# 警戒值表: 剩余低于该值即红条; 长条长度 = 剩余/警戒值 (>=1 满格)
$script:warnMap = @{}
try{
  if(Test-Path $WARNJSON){
    $wt = [IO.File]::ReadAllText($WARNJSON)
    if($wt){ foreach($pp in (ConvertFrom-Json $wt).PSObject.Properties){ if($pp.Name -notlike '_*'){ try{ $script:warnMap[[string]$pp.Name] = [double]$pp.Value }catch{} } } }
  }
}catch{}
$CUSTJSON= Join-Path $TOKDIR 'custom-providers.json'
# [2026-12-13 面板重做] 额度条显示设置持久化。用途: 让用户自己决定「额度条显示几条线 / 是否把已断线+需付费线也显示出来」,
#   重启后仍生效。缺省 showDead=true / maxRows=6 = 用户口径「保持 6 个红线左右, 按设置要求允许显示」。
$METERCFG = Join-Path $TOKDIR 'meter-settings.json'
$script:cfg = @{ showDead = $true; maxRows = 6; heightPct = 60 }
function Save-MeterCfg {
  try{ [IO.File]::WriteAllText($METERCFG, ($script:cfg | ConvertTo-Json -Depth 5), (New-Object Text.UTF8Encoding($true))) }catch{}
}
function Read-MeterCfg {
  try{
    if(Test-Path $METERCFG){
      $o = [IO.File]::ReadAllText($METERCFG, [Text.Encoding]::UTF8) | ConvertFrom-Json
      foreach($k in @('showDead','maxRows','heightPct')){ if($null -ne $o.$k){ $script:cfg[$k] = $o.$k } }
    }
  }catch{}
  # 2026-12-13: 面板高度比例(clamp 30..95)
  try{ $p = [int]$script:cfg.heightPct; if($p -lt 30){ $p = 30 }; if($p -gt 95){ $p = 95 }; $script:cfg.heightPct = $p }catch{ $script:cfg.heightPct = 60 }
}
$script:NL = [string][char]10
Read-MeterCfg

function Read-Utf8Json([string]$p){
  try{
    $sr = New-Object IO.StreamReader($p, [Text.Encoding]::UTF8)
    $s  = $sr.ReadToEnd(); $sr.Close()
    return ($s | ConvertFrom-Json)
  }catch{ return $null }
}

# ===== 启动自动选线路（可用 + 高分档 + 低延迟，写 opencode/zcode；hermes 已弃用 2026-12-06 移除）=====
function Invoke-AutoSelect {
  $py = Join-Path $base 'select_model.py'
  if(-not (Test-Path $py)){ return }
  $lk = Read-Utf8Json (Join-Path $TOKDIR 'model-lock.json')
  if($lk -and $lk.locked){ Write-Log 'auto-select skipped (locked)'; return }
  try{
    Start-Process -FilePath 'python' -ArgumentList @($py, '--apply', '--quiet') -WindowStyle Hidden | Out-Null
    Write-Log 'auto-select started (background)'
  }catch{
    Write-Log ('auto-select failed: ' + $_.Exception.Message)
  }
}

# ===== 模型自动导入同步（额度条线路状态 -> opencode.json，每 2h + 启动时一次）=====
function Invoke-ModelSync {
  $py = Join-Path $base 'sync_opencode_models.py'
  if(-not (Test-Path $py)){ return }
  try{
    Start-Process -FilePath 'python' -ArgumentList @($py, '--quiet') -WindowStyle Hidden | Out-Null
    Write-Log 'model-sync started (background)'
  }catch{
    Write-Log ('model-sync failed: ' + $_.Exception.Message)
  }
}

# ===== 微信告警推送（未配凭证时 wechat_push.py 自行静默跳过）=====
function Invoke-WechatAlert {
  $py = Join-Path $base 'wechat_push.py'
  if(-not (Test-Path $py)){ return }
  $cfg = Join-Path $base 'wechat-notify.json'
  if(-not (Test-Path $cfg)){ return }
  try{
    Start-Process -FilePath 'python' -ArgumentList @($py, '--quiet') -WindowStyle Hidden | Out-Null
  }catch{
    Write-Log ('wechat-alert failed: ' + $_.Exception.Message)
  }
}

# ===== ZCode 退出后自动补应用（有挂起标记才动手，不白跑探活）=====
function Invoke-ZcodePendingRetry {
  $pend = Join-Path $TOKDIR 'zcode-pending.json'
  if(-not (Test-Path $pend)){ return }
  $py = Join-Path $base 'select_model.py'
  if(-not (Test-Path $py)){ return }
  try{
    Start-Process -FilePath 'python' -ArgumentList @($py, '--zcode-only', '--quiet') -WindowStyle Hidden | Out-Null
    Write-Log 'zcode-pending retry started (background)'
  }catch{
    Write-Log ('zcode-pending retry failed: ' + $_.Exception.Message)
  }
}

# ===== 本地模型发现 + 额度不足自动换线（5 分钟档; 只读本机, 远程探活仍走 4.5h 巡检）=====
function Invoke-LocalScan {
  $py = Join-Path $base 'local_scan.py'
  if(-not (Test-Path $py)){ return }
  try{
    Start-Process -FilePath 'python' -ArgumentList @($py,'--quiet') -WindowStyle Hidden | Out-Null
    Write-Log 'local-scan started (background)'
  }catch{
    Write-Log ('local-scan failed: ' + $_.Exception.Message)
  }
  # 2026-12-14: 恢复网页版保活 —— 8801 未监听就拉起(手机同网可看只读页)
  try{
    $up = (Get-NetTCPConnection -LocalPort 8801 -State Listen -EA SilentlyContinue) -ne $null
    if(-not $up){
      $js = Join-Path $base 'web_meter.mjs'
      if(Test-Path $js){
        Start-Process -FilePath 'node' -ArgumentList @($js,'--port','8801','--host','0.0.0.0') -WindowStyle Hidden | Out-Null
        Write-Log 'web-meter started (port 8801)'
      }
    }
  }catch{}
}

# ===== 百智云每日领积分（配合额度条的控件 + 每日自动）=====
function Start-BaizhiDailyBackground {
  $ps = Join-Path $base 'baizhi_daily.ps1'
  if(-not (Test-Path $ps)){ return }
  try{
    Start-Process -FilePath 'powershell' -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-STA','-WindowStyle','Hidden','-File',$ps) -WindowStyle Hidden | Out-Null
  }catch{}
}
function Invoke-BaizhiDaily([switch]$Force){
  $ps = Join-Path $base 'baizhi_daily.ps1'
  if(-not (Test-Path $ps)){ Write-Log 'baizhi_daily.ps1 missing'; return $false }
  try{
    $pargs = @('-NoProfile','-ExecutionPolicy','Bypass','-STA','-WindowStyle','Hidden','-File',$ps)
    if($Force){ $pargs += '-Force' }
    $out = & powershell @pargs 2>&1
    $line = (($out | Out-String).Trim())
    Write-Log ('baizhi daily -> ' + $line)
    if($line -match 'captcha'){
      try{ [Windows.Forms.MessageBox]::Show('百智云弹出验证码，已把浏览器切到前台，请手动完成。','ALEN 额度条') | Out-Null }catch{}
    }
    return ($line -match '^ok:')
  }catch{
    Write-Log ('baizhi daily failed: ' + $_.Exception.Message)
    return $false
  }
}
function Get-BaizhiDailyText {
  $p = Join-Path $TOKDIR 'baizhi-daily-claim.json'
  $st = Read-Utf8Json $p
  if($st -and $st.date -eq (Get-Date -Format 'yyyy-MM-dd') -and $st.ok){ return '✓积分' }
  if($st -and $st.date -eq (Get-Date -Format 'yyyy-MM-dd') -and $st.need_captcha){ return '待验证' }
  return '领积分'
}

# ===== 自定义服务商接入（手写）=====
function Read-CustomProviders {
  $o = Read-Utf8Json $CUSTJSON
  $arr = @()
  if($o -and $o.providers){ $arr = @($o.providers) }
  return ,$arr
}

function Write-CustomProviders($arr){
  $json = @{ providers = @($arr) } | ConvertTo-Json -Depth 5
  [IO.File]::WriteAllText($CUSTJSON, $json, (New-Object Text.UTF8Encoding($true)))
}

function Show-SettingsForm {
  $script:cust = Read-CustomProviders
  $sf = New-Object System.Windows.Forms.Form
  $sf.Text='设置 · 自定义服务商接入'
  $sf.FormBorderStyle='FixedDialog'; $sf.StartPosition='CenterScreen'
  $sf.Size=New-Object Drawing.Size(570,470); $sf.TopMost=$true
  $sf.BackColor=[Drawing.Color]::FromArgb(24,26,31)
  $sf.Font=New-Object Drawing.Font('Microsoft YaHei UI',(9+1.6))

  $lb = New-Object System.Windows.Forms.ListBox
  $lb.Location=New-Object Drawing.Point(12,12); $lb.Size=New-Object Drawing.Size(200,364)
  $lb.BackColor=[Drawing.Color]::FromArgb(32,35,42); $lb.ForeColor=[Drawing.Color]::FromArgb(232,232,232)
  $sf.Controls.Add($lb); $script:setLb=$lb; $script:setSf=$sf

  # [2026-12-13 面板重做 / 用户口径「保持 6 个红线左右的, 按设置要求允许显示」]
  # 用途: 在这里调「额度条主条显示几条线」和「是否显示断线/需付费线路」, 决定后写 tokens\meter-settings.json 长期生效。
  $cfgLbl = New-Object System.Windows.Forms.Label
  $cfgLbl.Text='额度条显示'; $cfgLbl.AutoSize=$true; $cfgLbl.ForeColor=[Drawing.Color]::FromArgb(154,160,168)
  $cfgLbl.Location=New-Object Drawing.Point(226,14); $sf.Controls.Add($cfgLbl)
  $cfgNum = New-Object System.Windows.Forms.NumericUpDown
  $cfgNum.Minimum=3; $cfgNum.Maximum=30; $cfgNum.Increment=1
  $cfgNum.Value=[int]$script:cfg.maxRows
  $cfgNum.Size=New-Object Drawing.Size(58,24); $cfgNum.Location=New-Object Drawing.Point(226,34)
  $cfgNum.BackColor=[Drawing.Color]::FromArgb(32,35,42); $cfgNum.ForeColor=[Drawing.Color]::FromArgb(232,232,232)
  $sf.Controls.Add($cfgNum)
  $cfgNum2 = New-Object System.Windows.Forms.Label
  $cfgNum2.Text='行（建议 6）'; $cfgNum2.AutoSize=$true; $cfgNum2.ForeColor=[Drawing.Color]::FromArgb(154,160,168)
  $cfgNum2.Location=New-Object Drawing.Point(290,38); $sf.Controls.Add($cfgNum2)
  $cfgChk = New-Object System.Windows.Forms.CheckBox
  $cfgChk.Text='显示断线/需付费线路（面板底部）'; $cfgChk.AutoSize=$true; $cfgChk.Checked=[bool]$script:cfg.showDead
  $cfgChk.ForeColor=[Drawing.Color]::FromArgb(232,232,232)
  $cfgChk.Location=New-Object Drawing.Point(226,66); $sf.Controls.Add($cfgChk)

  # 2026-12-13: 面板高度比例（屏幕工作区百分比）
  $pctLbl = New-Object System.Windows.Forms.Label
  $pctLbl.Text='面板高度占比'; $pctLbl.AutoSize=$true; $pctLbl.ForeColor=[Drawing.Color]::FromArgb(154,160,168)
  $pctLbl.Location=New-Object Drawing.Point(226,96); $sf.Controls.Add($pctLbl)
  $pctNum = New-Object System.Windows.Forms.NumericUpDown
  $pctNum.Minimum=30; $pctNum.Maximum=95; $pctNum.Increment=5
  $pctNum.Value=[int]$script:cfg.heightPct
  $pctNum.Size=New-Object Drawing.Size(58,24); $pctNum.Location=New-Object Drawing.Point(226,116)
  $pctNum.BackColor=[Drawing.Color]::FromArgb(32,35,42); $pctNum.ForeColor=[Drawing.Color]::FromArgb(232,232,232)
  $sf.Controls.Add($pctNum)
  $pctInfo = New-Object System.Windows.Forms.Label
  $waNow = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
  $pctInfo.Text=('% 屏幕高 · 当前屏 ' + [int]($waNow.Height * [int]$script:cfg.heightPct / 100) + 'px')
  $pctInfo.AutoSize=$true; $pctInfo.ForeColor=[Drawing.Color]::FromArgb(154,160,168)
  $pctInfo.Location=New-Object Drawing.Point(290,120); $sf.Controls.Add($pctInfo)

  $cfgSave = New-Object System.Windows.Forms.Button
  $cfgSave.Text='保存显示设置'; $cfgSave.Size=New-Object Drawing.Size(100,26); $cfgSave.Location=New-Object Drawing.Point(226,150)
  $cfgSave.BackColor=[Drawing.Color]::FromArgb(46,50,58); $cfgSave.ForeColor=[Drawing.Color]::FromArgb(232,232,232)
  $cfgSave.FlatStyle='Flat'; $cfgSave.Add_Click({ $script:cfg.maxRows=[int]$cfgNum.Value; $script:cfg.showDead=[bool]$cfgChk.Checked; $script:cfg.heightPct=[int]$pctNum.Value; Save-MeterCfg; try{ [void](Build-Rows) }catch{}; try{ if($script:panelOpen){ [void](Update-MeterPanel); Set-PanelGeometry } }catch{}; Write-Log ('meter cfg saved: maxRows=' + $script:cfg.maxRows + ' showDead=' + $script:cfg.showDead + ' heightPct=' + $script:cfg.heightPct) })
  $sf.Controls.Add($cfgSave)

  $script:refreshList = {
    $script:setLb.Items.Clear()
    foreach($cp in @($script:cust)){ $script:setLb.Items.Add([string]$cp.name) }
  }
  & $script:refreshList

  $labels = @('名称*','ID*','Base URL*','Key 环境变量','模型(逗号分隔)','备注')
  $txts = @()
  $x0=228; $y0=14; $step=46
  for($i=0; $i -lt $labels.Count; $i++){
    $l = New-Object System.Windows.Forms.Label
    $l.Text=$labels[$i]; $l.Location=New-Object Drawing.Point($x0, ($y0 + $i*$step))
    $l.Size=New-Object Drawing.Size(160,16); $l.ForeColor=[Drawing.Color]::FromArgb(154,160,168)
    $sf.Controls.Add($l)
    $t = New-Object System.Windows.Forms.TextBox
    $t.Location=New-Object Drawing.Point($x0, ($y0 + $i*$step + 18))
    $t.Size=New-Object Drawing.Size(310,24)
    $t.BackColor=[Drawing.Color]::FromArgb(32,35,42); $t.ForeColor=[Drawing.Color]::FromArgb(232,232,232)
    $sf.Controls.Add($t); $txts += $t
  }
  $script:setTxts=$txts

  $lb.Add_SelectedIndexChanged({
    param($s,$e)
    if($script:setLb.SelectedIndex -lt 0){ return }
    $cp = $script:cust[$script:setLb.SelectedIndex]
    if(-not $cp){ return }
    $t0=$script:setTxts
    $t0[0].Text=[string]$cp.name; $t0[1].Text=[string]$cp.id
    $t0[2].Text=[string]$cp.base_url; $t0[3].Text=[string]$cp.key_env
    $t0[4].Text=(@($cp.models) -join ','); $t0[5].Text=[string]$cp.note
  })

  $btnSave = New-Object System.Windows.Forms.Button
  $btnSave.Text='保存'; $btnSave.Location=New-Object Drawing.Point(228,388); $btnSave.Size=New-Object Drawing.Size(96,28)
  $btnSave.BackColor=[Drawing.Color]::FromArgb(61,220,132); $btnSave.ForeColor=[Drawing.Color]::FromArgb(12,20,16); $btnSave.FlatStyle='Flat'
  $btnSave.Add_Click({
    $t0=$script:setTxts
    $nm=$t0[0].Text.Trim(); $id=$t0[1].Text.Trim(); $bu=$t0[2].Text.Trim()
    if($nm -eq '' -or $bu -eq ''){ [Windows.Forms.MessageBox]::Show('名称和 Base URL 必填','提示') | Out-Null; return }
    if($id -eq ''){ $id='cust-' + (Get-Date -Format 'MMddHHmmss') }
    $ms=@(); foreach($m in ($t0[4].Text -split ',')){ $mm=$m.Trim(); if($mm -ne ''){ $ms += $mm } }
    $item=[pscustomobject]@{ name=$nm; id=$id; base_url=$bu; key_env=$t0[3].Text.Trim(); models=@($ms); note=$t0[5].Text.Trim(); added_at=[DateTimeOffset]::Now.ToString('o') }
    $arr=@($script:cust)
    $found=-1; for($j=0;$j -lt $arr.Count;$j++){ if([string]$arr[$j].id -eq $id){ $found=$j; break } }
    if($found -ge 0){ $arr[$found]=$item } else { $arr += $item }
    Write-CustomProviders $arr
    $script:cust = Read-CustomProviders
    & $script:refreshList
    if($rebuild){ $rebuild.Start() }
  })
  $sf.Controls.Add($btnSave)

  $btnDel = New-Object System.Windows.Forms.Button
  $btnDel.Text='删除选中'; $btnDel.Location=New-Object Drawing.Point(332,388); $btnDel.Size=New-Object Drawing.Size(96,28)
  $btnDel.BackColor=[Drawing.Color]::FromArgb(46,50,58); $btnDel.ForeColor=[Drawing.Color]::FromArgb(232,232,232); $btnDel.FlatStyle='Flat'
  $btnDel.Add_Click({
    if($script:setLb.SelectedIndex -lt 0){ return }
    $arr=@($script:cust); $new=@()
    for($j=0;$j -lt $arr.Count;$j++){ if($j -ne $script:setLb.SelectedIndex){ $new += $arr[$j] } }
    Write-CustomProviders $new
    $script:cust = Read-CustomProviders
    & $script:refreshList
    foreach($t in $script:setTxts){ $t.Text='' }
    if($rebuild){ $rebuild.Start() }
  })
  $sf.Controls.Add($btnDel)

  $btnClose = New-Object System.Windows.Forms.Button
  $btnClose.Text='关闭'; $btnClose.Location=New-Object Drawing.Point(444,388); $btnClose.Size=New-Object Drawing.Size(96,28)
  $btnClose.BackColor=[Drawing.Color]::FromArgb(46,50,58); $btnClose.ForeColor=[Drawing.Color]::FromArgb(232,232,232); $btnClose.FlatStyle='Flat'
  $btnClose.Add_Click({ $script:setSf.Close() })
  $sf.Controls.Add($btnClose)

  $sf.Add_Shown({ $script:setTxts[0].Focus() })
  $null = $sf.ShowDialog()
  $sf.Dispose()
}

function Get-Recommended {
  # 读三份数据, 返回当前可用且在推荐顺序中排第一的线路
  $tok   = Read-Utf8Json $TOKJSON
  $lines = Read-Utf8Json $LINEJSON
  $keys  = Read-Utf8Json $KEYJSON
  if(-not $lines){ return $null }
  $keyMap=@{}
  if($keys -and $keys.keys){ foreach($k in $keys.keys){ $keyMap[$k.name]=$k } }
  $lineMap=@{}
  if($lines.lines){ foreach($p in $lines.lines.PSObject.Properties){ $lineMap[$p.Name]=$p.Value } }
  $order=@($lines.recommended_order)
  if($order.Count -eq 0){ $order=@('zhipu','magpie','moma','qiniu','modelscope','amd') }
  $active=@{}
  if($tok -and $tok.tokens){
    foreach($t in @($tok.tokens)){
      if($t.status -like 'removed*'){ continue }
      if($t.status -ne 'active'){ continue }
      $active[[string]$t.id]=$true
    }
  }
  $ocProv=@{}
  try{
    $oc=Read-Utf8Json 'C:\Users\Administrator\.config\opencode\opencode.json'
    if($oc -and $oc.provider){
      foreach($p in $oc.provider.PSObject.Properties){
        $first=$null
        if($p.Value.models){ foreach($m in $p.Value.models.PSObject.Properties){ $first=$m.Name; break } }
        elseif($p.Value.whitelist){ $first=@($p.Value.whitelist)[0] }   # 内置 Zen 只有 whitelist, 没 models
        $ocProv[$p.Name]=$first
      }
    }
  }catch{}
  $provOf=@{ 'zhipu'='zhipu'; 'moma'='deepseek'; 'magpie'='opencode'; 'amd'='free-amd'; 'modelscope'='modelscope'; 'qiniu'=$null }
  $idsOf=@{ 'zhipu'=@('zhipu'); 'moma'=@('moma-deepseek'); 'magpie'=@('opencode-zen-builtin'); 'amd'=@('free-amd'); 'modelscope'=@('modelscope'); 'qiniu'=@('qiniu-conatus') }
  foreach($ln in $order){
    $ok=$true
    if($lineMap.ContainsKey($ln)){ $ok=[bool]$lineMap[$ln].ok }
    $ids=@($idsOf[$ln])
    if($ids.Count -gt 0){
      $anyActive=$false
      foreach($id in $ids){ if($active.ContainsKey($id)){ $anyActive=$true } }
      if(-not $anyActive){ $ok=$false }
      foreach($id in $ids){ if($keyMap.ContainsKey($id) -and ([string]$keyMap[$id].auth -eq '401' -or [string]$keyMap[$id].auth -eq '402' -or [string]$keyMap[$id].auth -eq '429' -or [string]$keyMap[$id].auth -eq 'removed')){ $ok=$false } }
    }
    if($ok){
      $ocPid=$provOf[$ln]
      $model=$null
      if($ocPid -and $ocProv.ContainsKey($ocPid)){ $model=$ocProv[$ocPid] }
      return [pscustomobject]@{ line=$ln; provider=$ocPid; models=@(if($model){$model}) }
    }
  }
  return $null
}

function Write-Recommendation {
  try{
    $r=Get-Recommended
    if($r){
      $obj=[ordered]@{
        at=[DateTime]::Now.ToString('yyyy-MM-dd HH:mm:ss')
        line=$r.line; provider=$r.provider; models=@($r.models)
        note='当前可用推荐线路(FREE-LINES-status.recommended_order 首个 ok)'
      }
      ($obj | ConvertTo-Json -Compress) | Out-File (Join-Path $TOKDIR 'recommended-line.json') -Encoding UTF8
    }
  }catch{ Write-Log ('recommendation write failed: ' + $_.Exception.Message) }
}

$shortNames = @{
  'moma-deepseek'='MoMA 移动云'; 'qiniu-conatus'='七牛活动'; 'free-amd'='AMD 云'; 'modelscope'='魔搭'
  'zhipu'='智谱'; 'magpie-zen'='Magpie Zen'; 'opencode-zen-builtin'='Zen 内置'; 'deepseek-official'='DS 官方'
  'groq'='Groq'; 'openai-gemini'='OAI/Gem'; 'scnet-maas'='SCNet按量'; 'scnet-tokenplan'='SCNet套餐'
  'gitcode-codingplan'='GitCode Lite'; 'tokenrouter'='TokenRouter'; 'apinex'='APINEX'
  'zcode-context'='ZCode 上下文'
}

if($Query){
  $r=Get-Recommended
  if($r){ Write-Output ($r | ConvertTo-Json -Compress) } else { Write-Output '{"line":null,"provider":null,"models":[]}' }
  exit 0
}

if($Settings){
  Show-SettingsForm
  exit 0
}

$mutex = New-Object System.Threading.Mutex($false, 'ALENTokenMeterMutex')
if(-not $mutex.WaitOne(0, $false)){ Write-Log 'already running - exit'; exit }

$winStart = @{
  'moma-deepseek'   = [DateTimeOffset]'2026-11-24T00:00:00+08:00'
  'qiniu-conatus'   = [DateTimeOffset]'2026-10-24T00:00:00+08:00'
  'scnet-tokenplan' = [DateTimeOffset]'2026-11-24T22:51:00+08:00'
  'gitcode-codingplan' = [DateTimeOffset]'2026-11-25T18:38:00+08:00'
}

# ---- shared UI tokens (ui-tokens.json) : single source for color + geometry, shared with web_meter.mjs ----
$script:TOKENS_PATH = Join-Path $PSScriptRoot 'ui-tokens.json'
$script:UI = $null
try {
  if(Test-Path $script:TOKENS_PATH){
    $script:UI = Get-Content $script:TOKENS_PATH -Raw -Encoding UTF8 | ConvertFrom-Json
  }
}catch{ }
function Get-UIColor([string]$k,[int]$r,[int]$g,[int]$b){
  # token value is [r,g,b]; fall back to the hardcoded default when tokens are missing
  try{
    if($script:UI -and $script:UI.color -and $script:UI.color.$k){
      $v = $script:UI.color.$k
      return [Drawing.Color]::FromArgb([int]$v[0],[int]$v[1],[int]$v[2])
    }
  }catch{ }
  return [Drawing.Color]::FromArgb($r,$g,$b)
}
function Get-UINum([string]$k,[int]$d){
  try{
    if($script:UI -and $script:UI.geometry -and $null -ne $script:UI.geometry.$k){ return [int]$script:UI.geometry.$k }
  }catch{ }
  return $d
}
$C = @{
  bg     = Get-UIColor 'bg'      22 24 29
  row    = Get-UIColor 'row'     30 33 39
  mrow   = Get-UIColor 'mrow'    26 28 33
  track  = Get-UIColor 'track'   45 49 58
  txt    = Get-UIColor 'txt'     232 232 232
  dim    = Get-UIColor 'dim'     154 160 168
  green  = Get-UIColor 'green'   61 220 132
  orange = Get-UIColor 'orange'  255 179 0
  yellow = Get-UIColor 'yellow'  255 179 0
  # 四色标准: 红=故障 / 灰=停用 / 绿=正常 / 黄=预警; orange 为兼容别名
  red    = Get-UIColor 'red'     255 82 82
  gray   = Get-UIColor 'gray'    107 112 120
  rowBrd = Get-UIColor 'rowBrd'  61 220 132
  mrowBrd= Get-UIColor 'mrowBrd' 86 94 106
}

$W=Get-UINum 'panelW' 448; $HDR=Get-UINum 'hdr' 40; $ROWH=Get-UINum 'rowH' 32; $MODELH=Get-UINum 'modelH' 24; $GAP=Get-UINum 'gap' 4
   # 2026-12-12: geometry now comes from ui-tokens.json (shared with web bar); fallbacks = current values
$ROWX=8; $ROWW=$W-20

Invoke-AutoSelect

$f = New-Object System.Windows.Forms.Form
$f.FormBorderStyle='None'; $f.BackColor=$C.bg
$f.Size=New-Object Drawing.Size($W,240)
$f.TopMost=$true; $f.ShowInTaskbar=$false; $f.StartPosition='Manual'; $f.Text='ALEN额度条'
$f.Opacity=0.97
# 窗口外框: 1px 深灰边框 + 标题区下方分隔线
$f.Add_Paint({
  param($s,$e)
  $g = $e.Graphics
  $p = New-Object Drawing.Pen([Drawing.Color]::FromArgb(42,47,56))
  $g.DrawRectangle($p, 0, 0, ($s.Width-1), ($s.Height-1))
  [void]$g.DrawLine($p, 0, ($HDR-1), ($s.Width-1), ($HDR-1))
  if($script:drawerOpen -and ($s.Width -gt ($W + 2))){ [void]$g.DrawLine($p, ($s.Width-$W-1), 0, ($s.Width-$W-1), ($s.Height-1)) }   # v2.0: 侧边栏与主条分隔线
})

$title = New-Object System.Windows.Forms.Label
$title.Text='◆ ALEN 额度条'; $title.AutoSize=$false
$title.Size=New-Object Drawing.Size(160,24); $title.Location=New-Object Drawing.Point(12,9)
$title.ForeColor=$C.txt; $title.Font=New-Object Drawing.Font('Microsoft YaHei UI',(9.75+1.6),[Drawing.FontStyle]::Bold)
$title.BackColor=[Drawing.Color]::Transparent
$f.Controls.Add($title)

$sub = New-Object System.Windows.Forms.Label
$sub.Text='…'; $sub.AutoSize=$false
$sub.Size=New-Object Drawing.Size(112,20)   # v1.9: 右侧让位给 AIR-Sora 延伸抽屉触发按钮
$subX = $W - 202
$sub.Location=New-Object Drawing.Point($subX,11)
$sub.ForeColor=$C.dim; $sub.Font=New-Object Drawing.Font('Microsoft YaHei UI',(8.25+1.6))
$sub.TextAlign='MiddleRight'; $sub.BackColor=[Drawing.Color]::Transparent
$f.Controls.Add($sub)

# 2026-12-14: 恢复「网页」按钮 —— 一键打开 http://127.0.0.1:8801/ (手机同网改 IP 即可看)
$script:webBtn = New-Object System.Windows.Forms.Button
$script:webBtn.Text='网页'
$script:webBtn.AutoSize=$false
$script:webBtn.Size=New-Object Drawing.Size(52,22)
$script:webBtn.Location=New-Object Drawing.Point((Get-UINum 'webBtnX' 150),9)
$script:webBtn.FlatStyle='Flat'; $script:webBtn.FlatAppearance.BorderSize=0
$script:webBtn.BackColor=[Drawing.Color]::FromArgb(40,44,52)
$script:webBtn.ForeColor=[Drawing.Color]::FromArgb(150,165,190)
$script:webBtn.Font=New-Object Drawing.Font('Microsoft YaHei UI',(7.5+1.6))
$script:webBtn.Cursor='Hand'
$script:webBtn.Add_Click({ try{ Start-Process 'http://127.0.0.1:8801/' }catch{ } })
$f.Controls.Add($script:webBtn)

# 2026-11-24: 「卦」按钮 —— 在窗口上方弹出奇门八卦阵(死门红、生门留空), 供用户手动推演
$script:baguaBtn = New-Object System.Windows.Forms.Button
$script:baguaBtn.Text='卦'
$script:baguaBtn.AutoSize=$false
$script:baguaBtn.Size=New-Object Drawing.Size(30,22)
$script:baguaBtn.Location=New-Object Drawing.Point(206,9)
$script:baguaBtn.FlatStyle='Flat'; $script:baguaBtn.FlatAppearance.BorderSize=0
$script:baguaBtn.BackColor=[Drawing.Color]::FromArgb(40,44,52)
$script:baguaBtn.ForeColor=[Drawing.Color]::FromArgb(226,190,110)
$script:baguaBtn.Font=New-Object Drawing.Font('Microsoft YaHei UI',(8+1.6),[Drawing.FontStyle]::Bold)
$script:baguaBtn.Cursor='Hand'
$script:baguaBtn.Add_Click({ try{ Show-Bagua }catch{ Write-Log ('bagua open failed: ' + $_.Exception.Message) } })
$tipTip.SetToolTip($script:baguaBtn, '奇门八卦阵: 在额度条上方弹出八门盘，死门红字、生门留空，可点门高亮做手动推演')
$f.Controls.Add($script:baguaBtn)
$script:baguaBtn.BringToFront()

# 百智每日领积分小控件（v1.7.0: 从标题栏移到百智云行内, 仅当日未领时出现）
$script:bzRowY = -1
$script:bzDone = $false
$script:bzBtn = New-Object System.Windows.Forms.Button
$script:bzBtn.Text = Get-BaizhiDailyText
$script:bzBtn.Size = New-Object Drawing.Size(36,20)
$script:bzBtn.Visible = $false
$script:bzBtn.FlatStyle = 'Flat'
$script:bzBtn.BackColor = [Drawing.Color]::FromArgb(46,50,58)
$script:bzBtn.ForeColor = [Drawing.Color]::FromArgb(255,182,72)
$script:bzBtn.Font = New-Object Drawing.Font('Microsoft YaHei UI',(8+1.6))
$script:bzBtn.Add_Click({
  [void](Invoke-BaizhiDaily -Force)
  [void](Build-Rows)
})

# DS 官方充值入口（固定挂在 DS 官方行右侧，点开 DeepSeek 用量/充值页）
$script:dsRowY = -1
$script:dsBtn = New-Object System.Windows.Forms.Button
$script:dsBtn.Text = '充值'
$script:dsBtn.Size = New-Object Drawing.Size(36,20)
$script:dsBtn.Visible = $false
$script:dsBtn.FlatStyle = 'Flat'
$script:dsBtn.BackColor = [Drawing.Color]::FromArgb(46,50,58)
$script:dsBtn.ForeColor = [Drawing.Color]::FromArgb(124,156,255)
$script:dsBtn.Font = New-Object Drawing.Font('Microsoft YaHei UI',(8+1.6))
$script:dsBtn.Add_Click({ try{ Start-Process 'https://platform.deepseek.com/usage' }catch{} })

$list = New-Object System.Windows.Forms.Panel
$list.Location=New-Object Drawing.Point(0,$HDR)
$list.Size=New-Object Drawing.Size($W,160)
$list.AutoScroll=$true
$list.BackColor=$C.bg
$f.Controls.Add($list)

$script:expanded = @{}
$script:provIds  = @()
$script:rowCtl     = @()
$script:dragState = @{ on=$false; moved=$false; sx=0; sy=0; fx=0; fy=0 }

$tipTip = New-Object System.Windows.Forms.ToolTip
$tipTip.AutoPopDelay=20000; $tipTip.InitialDelay=300
$tipTip.SetToolTip($script:webBtn,'打开网页版额度条 (http://127.0.0.1:8801/) —— 手机/局域网也能看')

$rebuild = New-Object System.Windows.Forms.Timer
$rebuild.Interval = 20
$rebuild.Add_Tick({ $rebuild.Stop(); [void](Build-Rows) })

$script:skinMeta = @{}

# ===== AIR-Sora 左侧侧边栏（v2.0 2026-11-29: 顶部顶出抽屉退役, 改为向左展开侧边栏）=====
# 形态: 展开时窗体向左生长 300px（Location.X 左移、Width 同步增加, 右缘 fX+fW 恒定、fY 不变）;
#       左侧出现竖向侧边栏 Panel（宽 300、高=主条高）, 主条列（标题/列表）本地 X 同步右移 →
#       屏幕上主条位置原样不动, 侧边栏从左侧揭出; 收起反向。
# 动画: Timer 步进 15ms/12px 横向推进; 实测本形态（~90 个子控件全量 re-layout+重绘, 2026-11-29）
#       实际 tick 间隔被拖慢到 ~150-300ms（300px 要 5-10 秒, 远超 0.38s 预期）→ 按用户裁定
#       「横向动画抖动就退化成无动画直接开合」: sbNoAnim 默认 true（直接开合）;
#       要看动画可手动改 $script:sbAnimEnabled = $true（代码路径保留）。
# 数据: 线路行直接吃 Build-Rows 捕获的 $script:recLines(dot/right 与主条完全一致, 同一口径)
#       可用率来自 tokens\probe-history.jsonl(探活轮次持久化)聚合; 星图动态后台异步拉 8770/tasks
$script:SBW          = 300
$script:SBH          = 620      # [2026-11-30 整合令] 侧边栏展开为完整工作台时窗体目标高（底部锚定，上长）
$script:wbBottomY    = 700      # [2026-11-30 整合令] 工作台内容底（AutoScroll 高度，Update-DrawerRows 刷新）
$script:drawerOpen    = $false   # 重启默认收起（[SCREENSHOT] 已改回）
$script:drawerAnim    = @{ on=$false; opening=$true; p=0 }
$script:drawerRounded = $false
$script:drawerRowCtl  = @()
$script:drawerRowY    = 122
$script:sbAnimEnabled = $false   # 横向动画实测卡顿(见上), 默认无动画直接开合; 置 true 可试动画
$script:sbNoAnim      = -not $script:sbAnimEnabled
$script:probeHistPath  = Join-Path $TOKDIR 'probe-history.jsonl'
$script:probeDailyPath = Join-Path $TOKDIR 'probe-daily.json'
$script:probeHistMtime = [DateTime]::MinValue
$script:probeHistPruneDay = ''
$script:probeStats = @{ per24 = @{}; overall24 = @{ ok = 0; total = 0 }; spanH = 0.0; d30ok = 0; d30total = 0 }

# =====================================================================
# [2026-11-30 整合令] 工作台并入侧边栏：任务池/指派/收集器（自 AirSoraPanel.ps1 + WechatCollector.ps1 并入）
# 数据源沿用 AirSoraPanel 同口径：GET 8770/tasks（8s 超时）+ rotate_state/rotate_runner.log 本地读
# + ~/.fish-gateway/wechat-collect-state.json（收集器状态）。8770 服务 / fish-gateway 一律不动。
# =====================================================================
$script:tpUrl   = 'http://127.0.0.1:8770'
$script:kbIndex = 'D:\Backup\Documents\deepseek-harness\knowledge\index.md'   # ALEN 知识库入口
$script:wcStateFile = Join-Path $env:USERPROFILE '.fish-gateway\wechat-collect-state.json'
$script:wcRunPs1 = Join-Path $base 'wechat_collect_run.ps1'
$script:wcBusy   = $false        # 收集工人是否在跑（防重入）
$script:wcStatus = @{ last='—'; next='—' }

# ---- 8770 在线点 ----
function Test-TpOnline {
  try{
    $req = [System.Net.HttpWebRequest]::Create($script:tpUrl + '/ping')
    $req.Method='GET'; $req.Timeout=2500; $req.ReadWriteTimeout=2500; $req.Proxy=$null
    $resp = $req.GetResponse(); $resp.Close(); return $true
  }catch{ return $false }
}

# ---- GET /tasks（同 AirSoraPanel 口径；8s 超时，读取异常返回 $null）----
function Get-TpTasks {
  try{
    $req = [System.Net.HttpWebRequest]::Create($script:tpUrl + '/tasks')
    $req.Method='GET'; $req.Timeout=8000; $req.ReadWriteTimeout=8000; $req.Proxy=$null
    $resp = $req.GetResponse()
    try{
      $ms = New-Object System.IO.MemoryStream
      $resp.GetResponseStream().CopyTo($ms)
      $json = [System.Text.Encoding]::UTF8.GetString($ms.ToArray())
      return (ConvertFrom-Json $json)
    }finally{ $resp.Close() }
  }catch{ return $null }
}

# ---- 指派：POST /outbox {agent,text,kind:'task',title:前20字} ----
function Send-TpAssign([string]$agent,[string]$body){
  $title = ([string]$body) -replace "\r?\n",' '
  if($title.Length -gt 20){ $title = $title.Substring(0,20) }
  $payload = ConvertTo-Json @{ agent=$agent; text=$body; kind='task'; title=$title } -Compress
  $bytes = [System.Text.Encoding]::UTF8.GetBytes($payload)
  $req = [System.Net.HttpWebRequest]::Create($script:tpUrl + '/outbox')
  $req.Method='POST'; $req.Timeout=8000; $req.ReadWriteTimeout=8000; $req.Proxy=$null
  $req.ContentType='application/json; charset=utf-8'
  $req.ContentLength=$bytes.Length
  $rs = $req.GetRequestStream()
  try{ $rs.Write($bytes,0,$bytes.Length) }finally{ $rs.Close() }
  $resp = $req.GetResponse()
  try{
    $ms = New-Object System.IO.MemoryStream
    $resp.GetResponseStream().CopyTo($ms)
    return (ConvertFrom-Json ([System.Text.Encoding]::UTF8.GetString($ms.ToArray())))
  }finally{ $resp.Close() }
}

# ---- @解析：'@名 内容' → 覆盖指派目标（自 AirSoraPanel.ps1 原样并入）----
function Resolve-AtAssign([string]$text,[string]$fallback){
  $t = ([string]$text).Trim()
  if($t.StartsWith('@')){
    $rest = $t.Substring(1)
    if($rest.StartsWith('dsh桌面')){ return @{agent='dsh桌面'; text=$rest.Substring(5).Trim(); matched=$true} }
    if($rest.StartsWith('opencode')){ return @{agent='opencode'; text=$rest.Substring(8).Trim(); matched=$true} }
    if($rest.StartsWith('zcode')){ return @{agent='zcode'; text=$rest.Substring(5).Trim(); matched=$true} }
    if($rest.StartsWith('子代理')){ return @{agent='子代理'; text=$rest.Substring(3).Trim(); matched=$true} }
    if($rest.StartsWith('任意')){ return @{agent='*'; text=$rest.Substring(2).Trim(); matched=$true} }
    if($rest.StartsWith('*')){ return @{agent='*'; text=$rest.Substring(1).Trim(); matched=$true} }
    $parts = $rest -split '\s+',2
    if($parts[0]){ return @{agent=$parts[0]; text=$(if($parts.Count -gt 1){ $parts[1].Trim() } else { '' }); matched=$true} }
  }
  return @{agent=$fallback; text=$t; matched=$false}
}

# ---- 状态条数据源：定时派单轮转器（rotate_state.json / rotate_runner.log，自 AirSoraPanel 并入）----
$AGENTS_DIR = 'D:\exclusive-for-hermes-master\agents'
$ROT_LOG  = Join-Path $AGENTS_DIR 'rotate_runner.log'
$ROT_STATE= Join-Path $AGENTS_DIR 'rotate_state.json'

function Get-RotateStatus {
  $r = @{ sched='离线'; schedLevel=2; check='—'; checkLevel=0 }
  try{
    $procs = @(Get-CimInstance Win32_Process | Where-Object { $_.CommandLine -like '*rotate_runner.py*' -and $_.Name -like 'python*' })
    $running = ($procs.Count -gt 0)
    if(-not $running){ $r.sched = '离线'; $r.schedLevel = 2 }
    else{
      $r.sched = '运行中'; $r.schedLevel = 0
      $st = $null
      try{ if(Test-Path $ROT_STATE){ $st = Get-Content $ROT_STATE -Raw -Encoding UTF8 | ConvertFrom-Json } }catch{}
      if($st -and $st.executor_stats){
        $nowMs = [int64]([DateTimeOffset]::Now.ToUnixTimeMilliseconds())
        $maxLeft = [int64]0
        foreach($p in $st.executor_stats.PSObject.Properties){
          try{
            $cu = [int64]$p.Value.cooldown_until
            if($cu -gt $nowMs){ $left = [int64](($cu - $nowMs)/60000) + 1; if($left -gt $maxLeft){ $maxLeft = $left } }
          }catch{}
        }
        if($maxLeft -gt 0){ $r.sched = ('冷却' + $maxLeft + 'm'); $r.schedLevel = 1 }
      }
    }
  }catch{ $r.sched = '离线'; $r.schedLevel = 2 }
  try{
    if(Test-Path $ROT_LOG){
      $lines = @(Get-Content $ROT_LOG -Tail 6 -Encoding UTF8 | Where-Object { $_ -match '^\[' })
      if($lines.Count -gt 0){
        $last = [string]$lines[-1]
        $stale = $false
        if($last -match '^\[([0-9:\- ]+)\]'){ try{ if(([DateTime]::Parse($Matches[1]) -lt ([DateTime]::Now.AddMinutes(-10)))){ $stale = $true } }catch{} }
        if($stale){ $r.check = '停滞'; $r.checkLevel = 1 }
        elseif($last -match '断网'){ $r.check = '断网'; $r.checkLevel = 2 }
        elseif($last -match '连不上'){ $r.check = '连接异常'; $r.checkLevel = 1 }
        elseif($last -match '轮到|试派'){ $r.check = '派单中'; $r.checkLevel = 0 }
        elseif($last -match '在线'){ $r.check = '在线'; $r.checkLevel = 0 }
        else{ $r.check = '—'; $r.checkLevel = 0 }
      }else{ $r.check = '无日志'; $r.checkLevel = 1 }
    }else{ $r.check = '无日志'; $r.checkLevel = 1 }
  }catch{ $r.check = '—'; $r.checkLevel = 0 }
  return $r
}

# ---- 收集器状态行数据源：读 ~/.fish-gateway/wechat-collect-state.json ----
# 上次 = last_run；下次 = 距「≥5天 + 03:00-05:00」下一次窗口的天数。
function Get-WechatCollectStatus {
  $last = '—'; $next = '—'
  try{
    $st = $null
    if(Test-Path $script:wcStateFile){ $st = Get-Content -Raw $script:wcStateFile -Encoding UTF8 | ConvertFrom-Json }
    if($st -and $st.last_run){ $last = [string]$st.last_run }
  }catch{}
  # 下次：若上次未跑 → 当日；否则距上次 >=5 天即达窗（03:00-05:00 由排程判定）
  try{
    $lastDt = $null
    if($last -and $last -ne '—'){ try{ $lastDt = [datetime]::ParseExact([string]$last, 'yyyy-MM-dd HH:mm:ss', $null) }catch{} }
    if($null -eq $lastDt){ $next = '今日' }
    else{
      $el = ((Get-Date) - $lastDt).TotalDays
      if($el -ge 5){ $next = '今日' }
      else{ $next = ('{0}天' -f ([int][Math]::Ceiling(5 - $el))) }
    }
  }catch{ $next = '—' }
  $script:wcStatus = @{ last=$last; next=$next }
  return $script:wcStatus
}

# ---- 收集器排程判定（自 WechatCollector.ps1 Should-Run 并入主条）----
# 条件: 距上次>=5天 且 03:00-05:00；主条收起也照跑（后台定时器，不依赖侧边栏可见）
function Should-Run-Wechat {
  $hr = (Get-Date).Hour
  if($hr -lt 3 -or $hr -ge 5){ return $false }
  $st = $null
  try{ if(Test-Path $script:wcStateFile){ $st = Get-Content -Raw $script:wcStateFile -Encoding UTF8 | ConvertFrom-Json } }catch{}
  if(-not $st -or -not $st.last_run){ return $true }
  try{
    $last = [datetime]::ParseExact([string]$st.last_run, 'yyyy-MM-dd HH:mm:ss', $null)
    return ((Get-Date) - $last).TotalDays -ge 5
  }catch{ return $true }
}

# ---- 后台拉起一次性收集工人（隐藏、无窗；主条不阻塞）----
function Start-WechatCollectRun {
  if($script:wcBusy){ return }
  if(-not (Test-Path $script:wcRunPs1)){ Write-Log 'wechat_collect_run.ps1 missing'; return }
  $script:wcBusy = $true
  try{
    Start-Process -FilePath 'powershell' -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-WindowStyle','Hidden','-File',$script:wcRunPs1) -WindowStyle Hidden | Out-Null
    Write-Log 'wechat collect run started (background)'
    # 收集完成后由 wcRefresh 定时器重读状态行；这里约 20s 后解忙（工人跑完或长时间失败）
    $script:wcBusy = $false
  }catch{
    $script:wcBusy = $false
    Write-Log ('wechat collect run failed: ' + $_.Exception.Message)
  }
}

# 主条后台收集定时器：每 60s 检查一次排程（主条收起也照跑）。在 Set-SidebarGeometry 里 Start。
$script:wcTimer = New-Object System.Windows.Forms.Timer
$script:wcTimer.Interval = 60000
$script:wcTimer.Add_Tick({
  try{ if(Should-Run-Wechat){ Start-WechatCollectRun } }catch{}
})

# 侧边栏容器: 收起时 0 宽且隐藏; 展开时占窗体左侧 0..SBW 全高（背景与主条同 $C.bg 调色）
$drawer = New-Object System.Windows.Forms.Panel
$drawer.Location = New-Object Drawing.Point(0, 0)
$drawer.Size = New-Object Drawing.Size(0, 240)
$drawer.BackColor = $C.bg
$drawer.AutoScroll = $true        # [2026-11-30 整合令] 工作台纵向可滚动（内容超高时）
$drawer.Visible = $false
$f.Controls.Add($drawer)

function New-DrawerButton([string]$text,[int]$x,[int]$y,[int]$wd,[int]$ht,$bg,$fg,[bool]$bold,[string]$tip,[scriptblock]$act){
  $b = New-Object System.Windows.Forms.Button
  $b.Text=$text; $b.Size=New-Object Drawing.Size($wd,$ht); $b.Location=New-Object Drawing.Point($x,$y)
  $b.FlatStyle='Flat'; $b.FlatAppearance.BorderSize=0
  $b.BackColor=$bg; $b.ForeColor=$fg
  $b.Tag=$bg   # hover 还原基准色
  if($bold){ $b.Font=New-Object Drawing.Font('Microsoft YaHei UI',(8.5+1.6),[Drawing.FontStyle]::Bold) }
  else{ $b.Font=New-Object Drawing.Font('Microsoft YaHei UI',(8.25+1.6)) }
  $b.Cursor='Hand'
  # v2.0: hover 增亮（背景色提亮 30%, 移出还原 Tag 基准色）
  $b.Add_MouseEnter({ try{ $s.BackColor = [System.Drawing.ControlPaint]::Light([Drawing.Color]$s.Tag, 0.3) }catch{} })
  $b.Add_MouseLeave({ try{ $s.BackColor = [Drawing.Color]$s.Tag }catch{} })
  $tipTip.SetToolTip($b,$tip)
  $b.Add_Click($act)
  $drawer.Controls.Add($b)
  return $b
}

# 侧边栏 300 宽布局: 两行按钮（工作台/星图 + 摘要/重测）→ 汇总行 → 星图动态 → 异常行清单
$drawerBtn1 = New-DrawerButton 'AIR-Sora 工作台' 8 6 138 30 $C.green ([Drawing.Color]::FromArgb(12,20,16)) $true '打开 AIR-Sora 工作台（--desk 桌面窗口同一 App）· 优先本机 127.0.0.1:5181；回退手机同网 192.168.43.4:5180（手机只能看，派单口 8770 仅本机）' { Open-AirSoraWorkbench }
$drawerBtn2 = New-DrawerButton '任务星图' 152 6 132 30 ([Drawing.Color]::FromArgb(46,50,58)) $C.txt $false '打开任务星图 127.0.0.1:8770/tasks' { try{ Start-Process 'http://127.0.0.1:8770/tasks'; Write-Log 'drawer: open task map' }catch{} }
$drawerBtn3 = New-DrawerButton '任务池摘要' 8 40 138 30 ([Drawing.Color]::FromArgb(46,50,58)) $C.txt $false '打开任务池摘要页 127.0.0.1:8770/tasks' { try{ Start-Process 'http://127.0.0.1:8770/tasks' }catch{} }

# 汇总行: 额度 X/N(=主条绿点行数, 同口径) + 30 天平均可用率
$drawerSum = New-Object System.Windows.Forms.Label
$drawerSum.Text='额度 … · 30天平均 …'
$drawerSum.AutoSize=$false
$drawerSum.Size=New-Object Drawing.Size(284,20)
$drawerSum.Location=New-Object Drawing.Point(8,464)   # [2026-11-30 整合令] 汇总/星图/异常下移到底部工作台下方
$drawerSum.ForeColor=$C.txt
$drawerSum.Font=New-Object Drawing.Font('Microsoft YaHei UI',(8.25+1.6),[Drawing.FontStyle]::Bold)
$drawerSum.TextAlign='MiddleLeft'
$drawerSum.BackColor=[Drawing.Color]::Transparent
$drawer.Controls.Add($drawerSum)

# 手动重测（原 AlertPanel 重测按钮入口, 改为后台跑 probe_models.py）
function Start-LineProbe {
  $py = Join-Path $base 'probe_models.py'
  if(-not (Test-Path $py)){ return }
  try{
    Start-Process -FilePath 'python' -ArgumentList @($py) -WindowStyle Hidden | Out-Null
    Write-Log 'drawer: probe_models.py 已启动(手动重测)'
  }catch{ Write-Log ('drawer: probe start failed: ' + $_.Exception.Message) }
}
$drawerRetest = New-Object System.Windows.Forms.Button
$drawerRetest.Text='↻重测'
$drawerRetest.Size=New-Object Drawing.Size(64,30); $drawerRetest.Location=New-Object Drawing.Point(152,40)
$drawerRetest.FlatStyle='Flat'; $drawerRetest.FlatAppearance.BorderSize=0
$drawerRetest.BackColor=[Drawing.Color]::FromArgb(46,50,58); $drawerRetest.ForeColor=[Drawing.Color]::FromArgb(154,160,168)
$drawerRetest.Font=New-Object Drawing.Font('Microsoft YaHei UI',(7.5+1.6))
$drawerRetest.Cursor='Hand'
$drawerRetest.Tag=[Drawing.Color]::FromArgb(46,50,58)   # hover 还原基准色
$drawerRetest.Add_MouseEnter({ try{ $s.BackColor = [System.Drawing.ControlPaint]::Light([Drawing.Color]$s.Tag, 0.3) }catch{} })
$drawerRetest.Add_MouseLeave({ try{ $s.BackColor = [Drawing.Color]$s.Tag }catch{} })
$drawerRetest.Add_Click({ Start-LineProbe })
$tipTip.SetToolTip($drawerRetest,'手动重测探活（probe_models.py 后台运行，结果由主条/侧边栏吸收）')
$drawer.Controls.Add($drawerRetest)

# 最新星图动态: GET 8770/tasks 取第一条 title/status（后台异步, 8s 超时, 失败显示「任务池离线」, 绝不阻塞 UI）
$drawerStat = New-Object System.Windows.Forms.Label
$drawerStat.Text='星图动态: 待展开拉取'
$drawerStat.AutoSize=$false
$drawerStat.Size=New-Object Drawing.Size(284,20)
$drawerStat.Location=New-Object Drawing.Point(8,486)   # [2026-11-30 整合令] 下移到工作台下方
$drawerStat.ForeColor=$C.dim
$drawerStat.Font=New-Object Drawing.Font('Microsoft YaHei UI',(8.25+1.6))
$drawerStat.TextAlign='MiddleLeft'
$drawerStat.AutoEllipsis=$true
$drawerStat.BackColor=[Drawing.Color]::Transparent
$drawer.Controls.Add($drawerStat)

# =====================================================================
# [2026-11-30 整合令] 工作台区：任务池状态条 + 📚知识库 + 收集器状态 + 任务列表 + 指派（自 AirSoraPanel 并入）
# =====================================================================

# ---- 任务池状态条（⏱ 派单 · 检查 · 📋 N单待派X完成Y）+ 📚知识库按钮 ----
$drawerSt = New-Object System.Windows.Forms.Label
$drawerSt.Text='⏱ 派单:… · 检查:… · 📋 任务池: …'
$drawerSt.AutoSize=$false
$drawerSt.Size=New-Object Drawing.Size(222,20)
$drawerSt.Location=New-Object Drawing.Point(8,74)
$drawerSt.ForeColor=$C.txt
$drawerSt.Font=New-Object Drawing.Font('Microsoft YaHei UI',(8+1.6),[Drawing.FontStyle]::Bold)
$drawerSt.TextAlign='MiddleLeft'
$drawerSt.AutoEllipsis=$true
$drawerSt.BackColor=[Drawing.Color]::Transparent
$drawer.Controls.Add($drawerSt)

$drawerKb = New-Object System.Windows.Forms.Button
$drawerKb.Text='📚知识库'
$drawerKb.Size=New-Object Drawing.Size(58,20)
$drawerKb.Location=New-Object Drawing.Point(234,74)
$drawerKb.FlatStyle='Flat'; $drawerKb.FlatAppearance.BorderSize=1
$drawerKb.FlatAppearance.BorderColor=[Drawing.Color]::FromArgb(120,170,220)
$drawerKb.BackColor=[Drawing.Color]::FromArgb(46,50,58)
$drawerKb.ForeColor=[Drawing.Color]::FromArgb(124,156,255)
$drawerKb.Font=New-Object Drawing.Font('Microsoft YaHei UI',(7.5+1.6))
$drawerKb.Cursor='Hand'
$drawerKb.Tag=[Drawing.Color]::FromArgb(46,50,58)
$drawerKb.Add_MouseEnter({ try{ $s.BackColor = [System.Drawing.ControlPaint]::Light([Drawing.Color]$s.Tag, 0.3) }catch{} })
$drawerKb.Add_MouseLeave({ try{ $s.BackColor = [Drawing.Color]$s.Tag }catch{} })
$drawerKb.Add_Click({
  try{ Start-Process $script:kbIndex; Write-Log 'drawer: kb index opened' }catch{ Write-Log ('drawer: kb open failed: ' + $_.Exception.Message) }
})
$tipTip.SetToolTip($drawerKb,'打开 ALEN 知识库入口 index.md')
$drawer.Controls.Add($drawerKb)

# ---- 收集器状态行（📬 微信收集: 上次 · 下次）+ ⟳收集 强制跑按钮 ----
$drawerWc = New-Object System.Windows.Forms.Label
$drawerWc.Text='📬 微信收集: 上次 — · 下次 —'
$drawerWc.AutoSize=$false
$drawerWc.Size=New-Object Drawing.Size(200,20)
$drawerWc.Location=New-Object Drawing.Point(8,98)
$drawerWc.ForeColor=$C.dim
$drawerWc.Font=New-Object Drawing.Font('Microsoft YaHei UI',(8+1.6))
$drawerWc.TextAlign='MiddleLeft'
$drawerWc.AutoEllipsis=$true
$drawerWc.BackColor=[Drawing.Color]::Transparent
$drawer.Controls.Add($drawerWc)

$drawerWcBtn = New-Object System.Windows.Forms.Button
$drawerWcBtn.Text='⟳收集'
$drawerWcBtn.Size=New-Object Drawing.Size(52,20)
$drawerWcBtn.Location=New-Object Drawing.Point(240,98)
$drawerWcBtn.FlatStyle='Flat'; $drawerWcBtn.FlatAppearance.BorderSize=1
$drawerWcBtn.FlatAppearance.BorderColor=[Drawing.Color]::FromArgb(120,170,220)
$drawerWcBtn.BackColor=[Drawing.Color]::FromArgb(46,50,58)
$drawerWcBtn.ForeColor=[Drawing.Color]::FromArgb(124,156,255)
$drawerWcBtn.Font=New-Object Drawing.Font('Microsoft YaHei UI',(7.5+1.6))
$drawerWcBtn.Cursor='Hand'
$drawerWcBtn.Tag=[Drawing.Color]::FromArgb(46,50,58)
$drawerWcBtn.Add_MouseEnter({ try{ $s.BackColor = [System.Drawing.ControlPaint]::Light([Drawing.Color]$s.Tag, 0.3) }catch{} })
$drawerWcBtn.Add_MouseLeave({ try{ $s.BackColor = [Drawing.Color]$s.Tag }catch{} })
$drawerWcBtn.Add_Click({ Start-WechatCollectRun })
$tipTip.SetToolTip($drawerWcBtn,'强制跑一次微信收集（后台工人，不阻塞主条）')
$drawer.Controls.Add($drawerWcBtn)

# ---- 任务列表 cap + OwnerDraw ListBox（● status 色点 + title + agent 标签；★Sora 置顶；10s 自刷）----
$drawerTaskCap = New-Object System.Windows.Forms.Label
$drawerTaskCap.Text='任务列表 · 10s自刷'
$drawerTaskCap.AutoSize=$false
$drawerTaskCap.Size=New-Object Drawing.Size(284,16)
$drawerTaskCap.Location=New-Object Drawing.Point(8,122)
$drawerTaskCap.ForeColor=[Drawing.Color]::FromArgb(120,160,255)
$drawerTaskCap.Font=New-Object Drawing.Font('Microsoft YaHei UI',(7.5+1.6),[Drawing.FontStyle]::Bold)
$drawerTaskCap.BackColor=[Drawing.Color]::Transparent
$drawer.Controls.Add($drawerTaskCap)

# status → 色点颜色（pending=橙 claimed=蓝 done=绿 deleted=灰）
function Get-WbStatusColor([string]$st){
  switch($st){
    'pending' { return [Drawing.Color]::FromArgb(232,146,60) }
    'claimed' { return [Drawing.Color]::FromArgb(62,120,216) }
    'done'    { return [Drawing.Color]::FromArgb(42,161,96) }
    'deleted' { return [Drawing.Color]::FromArgb(150,156,164) }
    default   { return [Drawing.Color]::FromArgb(150,156,164) }
  }
}
function Get-WbTitle([object]$t){
  try{
    $s = [string]$t.title
    if(-not $s){ $s = [string]$t.text }
    if($s.Length -gt 22){ $s = $s.Substring(0,22) }
    return ($s -replace "\r?\n",' ')
  }catch{ return '—' }
}

$script:wbRows = @()     # 排序后的任务数组
$script:wbSel   = $null  # 当前选中任务
$wbFontRow = New-Object Drawing.Font('Microsoft YaHei UI',(8.25+1.6))
$wbFontAg  = New-Object Drawing.Font('Microsoft YaHei UI',(7.5+1.6))

$wbList = New-Object System.Windows.Forms.ListBox
$wbList.Location=New-Object Drawing.Point(8,138)
$wbList.Size=New-Object Drawing.Size(284,150)
$wbList.BorderStyle='None'
$wbList.DrawMode='OwnerDrawFixed'
$wbList.ItemHeight=20
$wbList.IntegralHeight=$false
$wbList.BackColor=[Drawing.Color]::FromArgb(30,33,39)
$wbList.Font=$wbFontRow
$wbList.HorizontalScrollbar=$false
$drawer.Controls.Add($wbList)

$wbList.Add_DrawItem({
  param($s,$e)
  try{
    if($e.Index -lt 0 -or $e.Index -ge $script:wbRows.Count){ return }
    $t = $script:wbRows[$e.Index]
    $g = $e.Graphics
    $g.SmoothingMode = [Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $b = $e.Bounds
    $sel = (($e.State -band [System.Windows.Forms.DrawItemState]::Selected) -ne 0)
    $bgCol = [Drawing.Color]::FromArgb(30,33,39)
    if($sel){ $bgCol = [Drawing.Color]::FromArgb(52,58,66) }
    $g.FillRectangle((New-Object Drawing.SolidBrush($bgCol)),$b)
    $g.FillEllipse((New-Object Drawing.SolidBrush((Get-WbStatusColor ([string]$t.status)))),($b.X+4),($b.Y+[int](($b.Height-9)/2)),9,9)
    $txt = Get-WbTitle $t
    if(([string]$t.title) -match 'sora'){ $txt = '★' + $txt }
    $rfT = New-Object Drawing.RectangleF(($b.X+18),($b.Y+1),($b.Width-18-50),($b.Height-2))
    $g.DrawString($txt,$wbFontRow,(New-Object Drawing.SolidBrush([Drawing.Color]::FromArgb(232,232,232))),$rfT)
    $ag = '[' + [string]$t.agent + ']'
    $sf = New-Object Drawing.StringFormat
    $sf.Alignment='Far'; $sf.FormatFlags='NoWrap'; $sf.Trimming='EllipsisCharacter'
    $g.DrawString($ag,$wbFontAg,(New-Object Drawing.SolidBrush([Drawing.Color]::FromArgb(154,160,168))),(New-Object Drawing.RectangleF(($b.X+2),($b.Y+2),($b.Width-24),($b.Height-2))),$sf)
  }catch{}
})

# 点一行 = 任务题进回复框前缀
$wbList.Add_SelectedIndexChanged({
  try{
    $i = $wbList.SelectedIndex
    if($i -lt 0 -or $i -ge $script:wbRows.Count){ return }
    $t = $script:wbRows[$i]
    $script:wbSel = $t
    $t18 = Get-WbTitle $t
    $body = $wbReply.Text -replace '^\[[^\]]*\]\s*',''
    $wbReply.Text = ('[' + $t18 + '] ' + $body)
    $wbReply.SelectionStart = $wbReply.Text.Length
    $wbReply.ScrollToCaret()
  }catch{}
})

# ---- 指派给 cap + agent 按钮（opencode/zcode/dsh桌面/子代理/任意*）----
$wbAgCap = New-Object System.Windows.Forms.Label
$wbAgCap.Text='指派给:'
$wbAgCap.AutoSize=$false
$wbAgCap.Size=New-Object Drawing.Size(284,14)
$wbAgCap.Location=New-Object Drawing.Point(8,290)
$wbAgCap.ForeColor=$C.dim
$wbAgCap.Font=New-Object Drawing.Font('Microsoft YaHei UI',(7.5+1.6),[Drawing.FontStyle]::Bold)
$wbAgCap.BackColor=[Drawing.Color]::Transparent
$drawer.Controls.Add($wbAgCap)

$script:wbAssign = '*'
$script:wbAgBtns = @()
$script:wbAgTag = @{}   # Button -> 备用值 (Tag2 替代品)
function Add-WbAgentBtn([string]$disp,[string]$val,[int]$x,[int]$y,[int]$w){
  $b = New-Object System.Windows.Forms.Button
  $b.Text=$disp; $b.Tag=$val
  $b.Size=New-Object Drawing.Size($w,26); $b.Location=New-Object Drawing.Point($x,$y)
  $b.FlatStyle='Flat'; $b.FlatAppearance.BorderColor=[Drawing.Color]::FromArgb(120,170,220); $b.FlatAppearance.BorderSize=1
  $b.BackColor=[Drawing.Color]::FromArgb(46,50,58); $b.ForeColor=[Drawing.Color]::FromArgb(232,232,232)
  $b.Font=New-Object Drawing.Font('Microsoft YaHei UI',(7.5+1.6)); $b.Cursor='Hand'
  $script:wbAgTag[$b] = $val   # 2026-12-12: Button 无 Tag2 属性, 改用哈希表存备用值
  $b.Add_Click({ try{ $script:wbAssign = [string]$script:wbAgTag[$this]; Style-WbAgentButtons }catch{} })
  $drawer.Controls.Add($b)
  $script:wbAgBtns += $b
}
function Style-WbAgentButtons {
  foreach($b in $script:wbAgBtns){
    try{
      if([string]$script:wbAgTag[$b] -eq $script:wbAssign){ $b.BackColor=[Drawing.Color]::FromArgb(52,80,120); $b.ForeColor=[Drawing.Color]::FromArgb(124,156,255) }
      else{ $b.BackColor=[Drawing.Color]::FromArgb(46,50,58); $b.ForeColor=[Drawing.Color]::FromArgb(232,232,232) }
    }catch{}
  }
}
Add-WbAgentBtn 'opencode' 'opencode' 8  306 70
Add-WbAgentBtn 'zcode'    'zcode'    82 306 52
Add-WbAgentBtn 'dsh桌面'   'dsh桌面'  138 306 64
Add-WbAgentBtn '子代理'    '子代理'   8  336 70
Add-WbAgentBtn '任意*'     '*'       82 336 70
Style-WbAgentButtons

# ---- 回复框 + 指派→ 按钮 ----
$wbReply = New-Object System.Windows.Forms.TextBox
$wbReply.Multiline=$true
$wbReply.ScrollBars='Vertical'
$wbReply.BorderStyle='None'
$wbReply.BackColor=[Drawing.Color]::FromArgb(30,33,39)
$wbReply.ForeColor=[Drawing.Color]::FromArgb(232,232,232)
$wbReply.Font=New-Object Drawing.Font('Microsoft YaHei UI',(8+1.6))
$wbReply.Location=New-Object Drawing.Point(8,366)
$wbReply.Size=New-Object Drawing.Size(284,60)
$drawer.Controls.Add($wbReply)

$wbSend = New-Object System.Windows.Forms.Button
$wbSend.Text='指派 →'
$wbSend.Size=New-Object Drawing.Size(284,30)
$wbSend.Location=New-Object Drawing.Point(8,430)
$wbSend.FlatStyle='Flat'; $wbSend.FlatAppearance.BorderColor=[Drawing.Color]::FromArgb(120,170,220); $wbSend.FlatAppearance.BorderSize=1
$wbSend.BackColor=[Drawing.Color]::FromArgb(52,58,66); $wbSend.ForeColor=[Drawing.Color]::FromArgb(124,156,255)
$wbSend.Font=New-Object Drawing.Font('Microsoft YaHei UI',(8.5+1.6),[Drawing.FontStyle]::Bold)
$wbSend.Cursor='Hand'
$wbSend.Tag=[Drawing.Color]::FromArgb(52,58,66)
$wbSend.Add_MouseEnter({ try{ $s.BackColor = [System.Drawing.ControlPaint]::Light([Drawing.Color]$s.Tag, 0.3) }catch{} })
$wbSend.Add_MouseLeave({ try{ $s.BackColor = [Drawing.Color]$s.Tag }catch{} })
$drawer.Controls.Add($wbSend)

# 指派动作：@解析覆盖目标 → POST /outbox
$wbSend.Add_Click({
  try{
    $raw = $wbReply.Text.Trim()
    if(-not $raw){ $drawerSt.Text = '✗ 回复内容为空'; $drawerSt.ForeColor=$C.red; return }
    $res = Resolve-AtAssign $raw $script:wbAssign
    $body = [string]$res.text
    if(-not $body){ $drawerSt.Text = '✗ @名后没有内容'; $drawerSt.ForeColor=$C.red; return }
    $agent = [string]$res.agent
    if(-not $agent){ $agent='*' }
    if($agent.Length -gt 40){ $agent = $agent.Substring(0,40) }
    $drawerSt.ForeColor=$C.txt
    $drawerSt.Text = ('发送中 → ' + $agent + ' …')
    $r = Send-TpAssign $agent $body
    if($r -and $r.ok){
      $wbReply.Text=''
      $script:wbSel=$null
      $drawerSt.Text = ('✓ 已指派 → ' + $agent + '  #' + $r.id)
      $drawerSt.ForeColor=$C.green
      Write-Log ('drawer assigned -> ' + $agent + ' id=' + $r.id)
      Update-DrawerWorkbench   # 成功后立即刷新任务列表
    }else{
      $drawerSt.Text = '✗ 指派失败: 服务返回异常'
      $drawerSt.ForeColor=$C.red
    }
  }catch{
    $drawerSt.Text = ('✗ 指派失败: ' + $_.Exception.Message)
    $drawerSt.ForeColor=$C.red
    try{ Write-Log ('drawer assign failed: ' + $_.Exception.Message) }catch{}
  }
})

# ---- 工作台刷新：8770 在线点 + 任务列表（★Sora 置顶 → 状态级 → 新任务在前）+ 收集器状态 ----
function Update-DrawerWorkbench {
  try{
    # 收集器状态行（读 state，本地即时）
    $st = Get-WechatCollectStatus
    $drawerWc.Text = ('📬 微信收集: 上次 {0} · 下次 {1}' -f $st.last, $st.next)
    # 任务池状态条 + 任务列表
    $on = Test-TpOnline
    if($on){
      $rot = Get-RotateStatus
      $data = Get-TpTasks
      if($data -and $data.ok){
        $tasks = @($data.tasks)
        $script:wbRows = @($tasks | Sort-Object -Property `
          @{Expression={ if(([string]$_.title) -match 'sora'){0}else{1} }}, `
          @{Expression={ $sr=[string]$_.status; if($sr -eq 'pending'){0}elseif($sr -eq 'claimed'){1}elseif($sr -eq 'done'){2}else{3} }}, `
          @{Expression={ [long]$_.createdAt };Descending=$true})
        $p = @($tasks | Where-Object { [string]$_.status -eq 'pending' }).Count
        $d = @($tasks | Where-Object { [string]$_.status -eq 'done' }).Count
        $drawerSt.Text = ('⏱ 派单:{0} · 检查:{1} · 📋 {2}单待派{3}完成{4}' -f $rot.sched, $rot.check, $tasks.Count, $p, $d)
        $drawerSt.ForeColor=$C.txt
        # 异常整行橙/红
        $lv = [Math]::Max([int]$rot.schedLevel, [int]$rot.checkLevel)
        if($lv -ge 2){ $drawerSt.ForeColor=$C.red }
        elseif($lv -eq 1){ $drawerSt.ForeColor=$C.yellow }
        $wbList.BeginUpdate()
        $wbList.Items.Clear()
        foreach($t in $script:wbRows){ [void]$wbList.Items.Add([string]$t.id) }
        $wbList.EndUpdate()
        $drawerTaskCap.Text = ('任务列表 · {0} 单 (待派 {1} / 完成 {2}) · 10s自刷' -f $tasks.Count, $p, $d)
      }else{
        $drawerSt.Text = '⏱ 任务池: 读取失败'
        $drawerSt.ForeColor=$C.red
      }
    }else{
      $drawerSt.Text = '⏱ 任务池: 离线 (127.0.0.1:8770)'
      $drawerSt.ForeColor=$C.red
    }
  }catch{
    try{ Write-Log ('wb refresh failed: ' + $_.Exception.Message) }catch{}
  }
}

# ---- 工作台 10s 自刷定时器（仅展开时开启；收集状态行每次刷新都会重读）----
$script:wbTimer = New-Object System.Windows.Forms.Timer
$script:wbTimer.Interval = 10000
$script:wbTimer.Add_Tick({ Update-DrawerWorkbench })

$script:asFetchTimer = New-Object System.Windows.Forms.Timer
$script:asFetchTimer.Interval = 120
function Start-AirSoraFetch {
  $script:asReq = $null; $script:asState = $null
  $script:asDeadline = [DateTime]::Now.AddSeconds(8)
  $drawerStat.Text = '星图动态: 拉取中…'
  $drawerStat.ForeColor = $C.dim
  try{
    $req = [System.Net.WebRequest]::Create('http://127.0.0.1:8770/tasks')
    $req.Method = 'GET'
    $req.Timeout = 8000
    $req.ReadWriteTimeout = 8000
    $req.Proxy = $null
    $req.AllowAutoRedirect = $false
    $script:asReq = $req
    $script:asState = $req.BeginGetResponse($null, $null)
    $script:asFetchTimer.Start()
  }catch{
    $drawerStat.Text = '星图动态: 任务池离线'
    $script:asFetchTimer.Stop()
  }
}
$script:asFetchTimer.Add_Tick({
  try{
    if($script:asState -and $script:asState.IsCompleted){
      $script:asFetchTimer.Stop()
      $resp = $script:asReq.EndGetResponse($script:asState)
      $sr = New-Object IO.StreamReader($resp.GetResponseStream(), [Text.Encoding]::UTF8)
      $txt = $sr.ReadToEnd(); $sr.Close(); $resp.Close()
      $j = $null
      try{ $j = $txt | ConvertFrom-Json }catch{}
      $t0 = $null
      if($j -is [array]){ $a=@($j); if($a.Count -gt 0){ $t0=$a[0] } }
      elseif($j -and $j.tasks){ $a=@($j.tasks); if($a.Count -gt 0){ $t0=$a[0] } }
      elseif($j -and $j.data){ $a=@($j.data); if($a.Count -gt 0){ $t0=$a[0] } }
      elseif($j -and $j.items){ $a=@($j.items); if($a.Count -gt 0){ $t0=$a[0] } }
      if($t0){
        $st=[string]$t0.status; if($st -eq ''){ $st=[string]$t0.state }
        if($st -eq ''){ $st='?' }
        $ti=[string]$t0.title; if($ti -eq ''){ $ti=[string]$t0.name }
        if($ti.Length -gt 34){ $ti = $ti.Substring(0,34) + '…' }
        $drawerStat.Text = ('星图动态: 【{0}】{1}' -f $st, $ti)
        $drawerStat.ForeColor = $C.txt
      }else{
        $drawerStat.Text = '星图动态: 任务池暂无任务'
        $drawerStat.ForeColor = $C.dim
      }
    } elseif([DateTime]::Now -gt $script:asDeadline){
      $script:asFetchTimer.Stop()
      try{ if($script:asReq){ $script:asReq.Abort() } }catch{}
      $drawerStat.Text = '星图动态: 任务池离线'
      $drawerStat.ForeColor = $C.dim
    }
  }catch{
    $script:asFetchTimer.Stop()
    try{ if($script:asReq){ $script:asReq.Abort() } }catch{}
    $drawerStat.Text = '星图动态: 任务池离线'
    $drawerStat.ForeColor = $C.dim
  }
})

# ===== 探活历史持久化（v1.9：FREE-LINES-status.json 每轮次更新即追加一行; 保留 30 天; >5MB 截断; 失败轮 ok=false 也是数据）=====
function Save-ProbeSnapshot($linesObj){
  try{
    if(-not (Test-Path $LINEJSON)){ return }
    $fi = Get-Item $LINEJSON
    if($fi.LastWriteTime -le $script:probeHistMtime){ return }   # 同一轮次不重复记录
    $script:probeHistMtime = $fi.LastWriteTime
    if(-not $linesObj -or -not $linesObj.lines){ return }
    $arr = @()
    foreach($p in $linesObj.lines.PSObject.Properties){
      $lat = $null
      if($null -ne $p.Value.latency_ms){ try{ $lat = [int]$p.Value.latency_ms }catch{} }
      $arr += [ordered]@{ id = [string]$p.Name; ok = [bool]$p.Value.ok; latency_ms = $lat }
    }
    if($arr.Count -eq 0){ return }
    $rec = @{ at = [DateTime]::Now.ToString('yyyy-MM-ddTHH:mm:ss'); lines = $arr } | ConvertTo-Json -Compress -Depth 4
    $path = $script:probeHistPath
    $needPrune = $false
    if(Test-Path $path){
      if((Get-Item $path).Length -gt 5MB){ $needPrune = $true }
    }
    $today = [DateTime]::Now.ToString('yyyy-MM-dd')
    if($script:probeHistPruneDay -ne $today){ $script:probeHistPruneDay = $today; $needPrune = $true }   # 每天首写裁一次 30 天外旧数据
    if($needPrune -and (Test-Path $path)){
      $cut = [DateTime]::Now.AddDays(-30)
      $keep = @()
      foreach($ln in [IO.File]::ReadAllLines($path)){
        if([string]$ln.Trim() -eq ''){ continue }
        $in30 = $true
        if($ln -match '"at":"([0-9T:\-\+\.]+)"'){ try{ if([DateTime]::Parse($Matches[1]) -lt $cut){ $in30 = $false } }catch{} }
        if($in30){ $keep += $ln }
      }
      [IO.File]::WriteAllLines($path, $keep, (New-Object Text.UTF8Encoding($false)))
      Write-Log ('probe-history pruned -> ' + $keep.Count + ' records')
    }
    [IO.File]::AppendAllText($path, $rec + "`r`n", (New-Object Text.UTF8Encoding($false)))
    Update-ProbeStats   # 历史文件很小, 直扫刷新可用率缓存
  }catch{ Write-Log ('probe-history append failed: ' + $_.Exception.Message) }
}

# 可用率统计（一次扫描同时算: 24h 分线 + 24h 总体 + 30 天平均; 纯文本扫描, 不访问网络）
function Update-ProbeStats {
  $st = @{ per24 = @{}; overall24 = @{ ok = 0; total = 0 }; spanH = 0.0; d30ok = 0; d30total = 0 }
  try{
    if(Test-Path $script:probeHistPath){
      $cut24 = [DateTime]::Now.AddHours(-24)
      $cut30 = [DateTime]::Now.AddDays(-30)
      $now = [DateTime]::Now
      $oldest = $now
      $text = [IO.File]::ReadAllText($script:probeHistPath)
      $ms = [regex]::Matches($text, '"at":"(?<at>[0-9T:\-\+\.]+)"|"id":"(?<id>[^"]+)","ok":(?<ok>true|false)')
      $curAt = $null
      foreach($m in $ms){
        if($m.Groups['at'].Success){
          try{ $curAt = [DateTime]::Parse($m.Groups['at'].Value) }catch{ $curAt = $null }
          if($curAt -and $curAt -lt $oldest){ $oldest = $curAt }
          continue
        }
        if(-not $curAt -or $curAt -lt $cut30 -or $curAt -gt $now){ continue }
        $isok = ($m.Groups['ok'].Value -eq 'true')
        $st.d30total++
        if($isok){ $st.d30ok++ }
        if($curAt -ge $cut24){
          $st.overall24.total++
          if($isok){ $st.overall24.ok++ }
          $id = $m.Groups['id'].Value
          if(-not $st.per24.ContainsKey($id)){ $st.per24[$id] = @{ ok = 0; total = 0 } }
          $st.per24[$id].total++
          if($isok){ $st.per24[$id].ok++ }
        }
      }
      $span = ($now - $oldest).TotalHours
      if($span -lt 0){ $span = 0 }
      if($span -gt 24){ $span = 24 }
      $st.spanH = [Math]::Round($span, 1)
    }
  }catch{ Write-Log ('probe-stats failed: ' + $_.Exception.Message) }
  $script:probeStats = $st
}

function Get-AvailLabel([string]$id){
  # 面板行右侧「24h 97%」可用率列; 数据不足 24h 用现有跨度并标注 (N h)
  $st = $script:probeStats
  if(-not $st -or -not $st.per24.ContainsKey($id)){ return '—' }
  $e = $st.per24[$id]
  if($e.total -le 0){ return '—' }
  $pct = [int][Math]::Round(100.0 * $e.ok / $e.total)
  if($st.spanH -lt 24){ return ('{0}%({1}h)' -f $pct, [Math]::Max(1, [int][Math]::Ceiling($st.spanH))) }
  return ('24h {0}%' -f $pct)
}

function Get-Avg30Label {
  $st = $script:probeStats
  if(-not $st -or $st.d30total -le 0){ return '30天平均 —' }
  $pct = [int][Math]::Round(100.0 * $st.d30ok / $st.d30total)
  return ('30天平均 {0}%' -f $pct)
}

# 每小时把当日分线聚合写 tokens\probe-daily.json（原子写: tmp + Replace）
function Update-ProbeDaily {
  try{
    if(-not (Test-Path $script:probeHistPath)){ return }
    $today = [DateTime]::Now.ToString('yyyy-MM-dd')
    $per = @{}
    $text = [IO.File]::ReadAllText($script:probeHistPath)
    $ms = [regex]::Matches($text, '"at":"(?<at>[0-9T:\-\+\.]+)"|"id":"(?<id>[^"]+)","ok":(?<ok>true|false)')
    $curAt = $null
    foreach($m in $ms){
      if($m.Groups['at'].Success){
        try{ $curAt = [DateTime]::Parse($m.Groups['at'].Value) }catch{ $curAt = $null }
        continue
      }
      if(-not $curAt){ continue }
      try{ if($curAt.ToString('yyyy-MM-dd') -ne $today){ continue } }catch{ continue }
      $id = $m.Groups['id'].Value
      if(-not $per.ContainsKey($id)){ $per[$id] = @{ ok_count = 0; total = 0 } }
      $per[$id].total++
      if($m.Groups['ok'].Value -eq 'true'){ $per[$id].ok_count++ }
    }
    if($per.Count -eq 0){ return }
    $ol = New-Object System.Collections.Specialized.OrderedDictionary
    foreach($id in ($per.Keys | Sort-Object)){
      $e = $per[$id]
      $pct = 0
      if($e.total -gt 0){ $pct = [Math]::Round(100.0 * $e.ok_count / $e.total, 1) }
      $ol[$id] = @{ ok_count = [int]$e.ok_count; total = [int]$e.total; avail_pct = $pct }
    }
    $out = @{ today = $today; generated_at = [DateTime]::Now.ToString('yyyy-MM-ddTHH:mm:ss'); lines = $ol }
    $tmp = $script:probeDailyPath + '.tmp'
    [IO.File]::WriteAllText($tmp, ($out | ConvertTo-Json -Depth 4), (New-Object Text.UTF8Encoding($false)))
    if(Test-Path $script:probeDailyPath){ Remove-Item $script:probeDailyPath -Force -ErrorAction SilentlyContinue }; Move-Item $tmp $script:probeDailyPath -Force
  }catch{ Write-Log ('probe-daily write failed: ' + $_.Exception.Message) }
}

$script:probeStatsTimer = New-Object System.Windows.Forms.Timer
$script:probeStatsTimer.Interval = 300000   # 5 min 刷新可用率缓存
$script:probeStatsTimer.Add_Tick({ Update-ProbeStats })
$script:probeDailyTimer = New-Object System.Windows.Forms.Timer
$script:probeDailyTimer.Interval = 3600000  # 每小时写当日聚合
$script:probeDailyTimer.Add_Tick({ Update-ProbeDaily })
$script:probeKickTimer = New-Object System.Windows.Forms.Timer
$script:probeKickTimer.Interval = 8000
$script:probeKickTimer.Add_Tick({
  $script:probeKickTimer.Stop()
  Update-ProbeStats
  Update-ProbeDaily
  $script:probeStatsTimer.Start()
  $script:probeDailyTimer.Start()
})
$script:probeKickTimer.Start()

# ===== AIR-Sora 入口（2026-12-06 整合令: 优先本机 5181(AIR-Sora --desk 工作台), 兼容旧 8643, 再回退 LAN 5180）=====
function Test-TcpOpen([string]$h,[int]$port){
  try{
    $tc = New-Object System.Net.Sockets.TcpClient
    $ar = $tc.BeginConnect($h, $port, $null, $null)
    $ok = $ar.AsyncWaitHandle.WaitOne(1200, $false) -and $tc.Connected
    $tc.Close()
    return $ok
  }catch{ return $false }
}
function Open-AirSoraWorkbench {
  # 本机 AIR-Sora 本地服务默认 5181（electron/main.cjs: PORT = AIRSORA_PORT || 5181）
  foreach($pt in @(5181, 8643)){
    if(Test-TcpOpen '127.0.0.1' $pt){
      try{ Start-Process ("http://127.0.0.1:$pt/"); Write-Log ("open air-sora: local $pt"); return }catch{}
    }
  }
  if(Test-TcpOpen '192.168.43.4' 5180){
    try{ Start-Process 'http://192.168.43.4:5180/'; Write-Log 'open air-sora: lan 5180 (派单口 8770 仅绑本机, 手机只能看不能派单)' }catch{}
    # 手机同网提示(每次启动只弹一次): 看得到页面, 但派单口 8770 只绑 127.0.0.1
    try{
      $tipFlag = Join-Path $TOKDIR 'air-sora-lan-tip.json'
      $tipToday = [DateTime]::Now.ToString('yyyy-MM-dd')
      $ts = Read-Utf8Json $tipFlag
      if(-not $ts -or $ts.last -ne $tipToday){
        [IO.File]::WriteAllText($tipFlag, (@{ last=$tipToday } | ConvertTo-Json), (New-Object Text.UTF8Encoding($false)))
        [Windows.Forms.MessageBox]::Show(
          "已打开 AIR-Sora 工作台（手机同网 192.168.43.4:5180）。`n`n注意：这个页面手机能看，但派单不行 —— 派单口 8770 只监听电脑本机 127.0.0.1，手机访问不到。`n`n手机要看额度/任务状态可以；要派单请在电脑上操作。",
          'ALEN 额度条 · 手机同网说明',
          [Windows.Forms.MessageBoxButtons]::OK,
          [Windows.Forms.MessageBoxIcon]::Information) | Out-Null
      }
    }catch{ Write-Log ('lan tip failed: ' + $_.Exception.Message) }
    return
  }
  # 全部端口不通：先尝试拉起 AIR-Sora 工作台进程，再等它起来后打开
  $sora = 'C:\Users\Administrator\.meituan-catpaw\5097292384\desk_default_workspace\air-sora'
  $exe = Join-Path $sora 'node_modules\electron\dist\electron.exe'
  if(Test-Path $exe){
    try{
      Start-Process -FilePath $exe -ArgumentList ('"' + $sora + '"'),'--desk' -WorkingDirectory $sora | Out-Null
      Write-Log 'launch air-sora: electron started'
      for($i=0; $i -lt 15; $i++){
        Start-Sleep -Milliseconds 800
        if(Test-TcpOpen '127.0.0.1' 5181){ break }
      }
    }catch{ Write-Log ('launch air-sora failed: ' + $_.Exception.Message) }
  }
  try{ $u = 'http://127.0.0.1:5181/'; Start-Process $u }catch{}
  Write-Log 'open air-sora: ensured workbench then opened local 5181'
}

# ===== 侧边栏异常行渲染（与主条同源: $script:recLines 的 dot/right 即主条行数据）=====
function New-DrawerRow([string]$nm,[string]$rt,$dotC,[string]$avail,[string]$tip){
  $rp = New-Object System.Windows.Forms.Panel
  $rp.Size=New-Object Drawing.Size(284,22); $rp.Location=New-Object Drawing.Point(8,$script:drawerRowY)
  $rp.BackColor=[Drawing.Color]::FromArgb(32,35,42)
  $d = New-Object System.Windows.Forms.Label
  $d.Size=New-Object Drawing.Size(8,8); $d.Location=New-Object Drawing.Point(5,7); $d.BackColor=$dotC
  $n = New-Object System.Windows.Forms.Label
  $n.Text=$nm; $n.AutoSize=$false; $n.Size=New-Object Drawing.Size(84,20); $n.Location=New-Object Drawing.Point(17,1)
  $n.ForeColor=$C.txt; $n.Font=New-Object Drawing.Font('Microsoft YaHei UI',(8.25+1.6)); $n.BackColor=[Drawing.Color]::Transparent
  $s = New-Object System.Windows.Forms.Label
  $s.Text=$rt; $s.AutoSize=$false; $s.Size=New-Object Drawing.Size(120,20); $s.Location=New-Object Drawing.Point(103,1)
  $s.ForeColor=$C.dim; $s.Font=New-Object Drawing.Font('Microsoft YaHei UI',(8+1.6)); $s.BackColor=[Drawing.Color]::Transparent
  $s.AutoEllipsis=$true; $s.TextAlign='MiddleLeft'
  $a = New-Object System.Windows.Forms.Label
  $a.Text=$avail; $a.AutoSize=$false; $a.Size=New-Object Drawing.Size(64,20); $a.Location=New-Object Drawing.Point(214,1)
  $a.ForeColor=$C.gray; $a.Font=New-Object Drawing.Font('Microsoft YaHei UI',(8+1.6)); $a.BackColor=[Drawing.Color]::Transparent
  $a.TextAlign='MiddleRight'
  if($avail -ne '—'){
    $pct = 0
    if($avail -match '(\d+)%'){ $pct = [int]$Matches[1] }
    if($pct -ge 95){ $a.ForeColor=$C.green } elseif($pct -ge 80){ $a.ForeColor=$C.yellow } else { $a.ForeColor=$C.red }
  }
  foreach($ctl in @($d,$n,$s,$a)){ $rp.Controls.Add($ctl) }
  if($tip){ $tipTip.SetToolTip($rp,$tip); $tipTip.SetToolTip($n,$tip) }
  $drawer.Controls.Add($rp)
  $script:drawerRowCtl += $rp
  $script:drawerRowY += 24
}

function Update-DrawerRows {
  # 注意: 循环变量不能用 $c —— 会因 PowerShell 变量大小写不敏感遮蔽调色板 $C
  foreach($oldRow in @($script:drawerRowCtl)){ try{ $drawer.Controls.Remove($oldRow); $oldRow.Dispose() }catch{} }
  $script:drawerRowCtl = @()
  $script:drawerRowY = 510   # [2026-11-30 整合令] 异常行清单下移到工作台（汇总464/星图486）之后
  $rl = @($script:recLines)
  $okCnt = @($rl | Where-Object { $_.ok }).Count
  $bad = @($rl | Where-Object { -not $_.ok })
  $txt = ('额度 {0}/{1} · {2}' -f $okCnt, $rl.Count, (Get-Avg30Label))
  if($bad.Count -gt 3){ $txt += (' · 异常 {0} 条' -f $bad.Count) }
  $drawerSum.Text = $txt
  if($bad.Count -eq 0){
    $ov = '—'
    $s = $script:probeStats
    if($s -and $s.overall24.total -gt 0){
      $pct = [int][Math]::Round(100.0 * $s.overall24.ok / $s.overall24.total)
      if($s.spanH -lt 24){ $ov = ('{0}%({1}h)' -f $pct, [Math]::Max(1, [int][Math]::Ceiling($s.spanH))) }
      else{ $ov = ('24h {0}%' -f $pct) }
    }
    New-DrawerRow '全部线路正常' '与主条同口径' $C.green $ov '可用率=近24h探活统计(不足24h标注实际跨度); 与主条绿点同口径'
  }else{
    foreach($b in ($bad | Select-Object -First 3)){
      New-DrawerRow ([string]$b.name) ([string]$b.right) ($b.dot) (Get-AvailLabel ([string]$b.id)) ('与主条行一致 · ' + [string]$b.id)
    }
  }

  # ---- 待复测任务（local_scan.py 每 5 分钟生成; 忽略=30 分钟后升级★重要确认; 丢弃=永久不再出现）----
  $tasks = @()
  try{ $tj = Read-Utf8Json (Join-Path $TOKDIR 'reprobe-tasks.json'); if($tj -and $tj.tasks){ $tasks = @($tj.tasks) } }catch{}
  if($tasks.Count -gt 0){
    New-DrawerSectionLabel ('待复测任务 {0}' -f $tasks.Count)
    foreach($t in ($tasks | Select-Object -First 5)){
      $treason = [string]$t.reason
      if([bool]$t.important){ $treason = '★重要确认 ' + $treason }
      New-DrawerTaskRow ([string]$t.id) $treason ([string]$t.act) ([string]$t.url)
    }
  }

  # ---- 本地模型（自动发现: 3425 magpie / Ollama / LM Studio; 新装即自动导入 opencode）----
  $lls = @()
  try{ $lj = Read-Utf8Json (Join-Path $TOKDIR 'local-lines.json'); if($lj -and $lj.lines){ $lls = @($lj.lines) } }catch{}
  if($lls.Count -gt 0){
    New-DrawerSectionLabel ('本地模型 {0}' -f $lls.Count)
    foreach($l in $lls){
      if([bool]$l.ok){
        New-DrawerRow ([string]$l.id) ('在线 · ' + @($l.models).Count + ' 个模型') $C.green '—' ('本地服务 · ' + [string]$l.base + ' · 额度不足时自动兜底切换')
      }else{
        New-DrawerRow ([string]$l.id) '离线' $C.red '—' ('本地服务 · ' + [string]$l.base)
      }
    }
  }
  $script:wbBottomY = [int]($script:drawerRowY + 16)   # [2026-11-30 整合令] 工作台 AutoScroll 内容底（供展开态滚动）
}

function New-DrawerSectionLabel([string]$txt){
  $h = New-Object System.Windows.Forms.Label
  $h.Text=('── {0} ──' -f $txt)
  $h.AutoSize=$false; $h.Size=New-Object Drawing.Size(284,16)
  $h.Location=New-Object Drawing.Point(8,($script:drawerRowY + 4))
  $h.ForeColor=[Drawing.Color]::FromArgb(120,160,255)
  $h.Font=New-Object Drawing.Font('Microsoft YaHei UI',(7.5+1.6),[Drawing.FontStyle]::Bold)
  $h.BackColor=[Drawing.Color]::Transparent
  $drawer.Controls.Add($h)
  $script:drawerRowCtl += $h
  $script:drawerRowY += 22
}

# 待复测任务行: 名称 + 原因 + [忽略]/[丢弃] 两个小按钮; 点行体 = 充值页/就地复测（act=url 开充值页, act=probe 跑 probe_models.py）
function New-DrawerTaskRow([string]$tid,[string]$reason,[string]$act,[string]$url){
  $rp = New-Object System.Windows.Forms.Panel
  $rp.Size=New-Object Drawing.Size(284,22); $rp.Location=New-Object Drawing.Point(8,$script:drawerRowY)
  $rp.BackColor=[Drawing.Color]::FromArgb(32,35,42)
  $n = New-Object System.Windows.Forms.Label
  $n.Text=$tid; $n.AutoSize=$false; $n.Size=New-Object Drawing.Size(72,20); $n.Location=New-Object Drawing.Point(5,1)
  $n.ForeColor=$C.yellow; $n.Font=New-Object Drawing.Font('Microsoft YaHei UI',(8.25+1.6)); $n.BackColor=[Drawing.Color]::Transparent; $n.AutoEllipsis=$true
  $s = New-Object System.Windows.Forms.Label
  $s.Text=$reason; $s.AutoSize=$false; $s.Size=New-Object Drawing.Size(130,20); $s.Location=New-Object Drawing.Point(80,1)
  $s.ForeColor=$C.dim; $s.Font=New-Object Drawing.Font('Microsoft YaHei UI',(7.5+1.6)); $s.BackColor=[Drawing.Color]::Transparent; $s.AutoEllipsis=$true; $s.TextAlign='MiddleLeft'
  $bI = New-Object System.Windows.Forms.Button
  $bI.Text='忽略'; $bI.Tag=$tid
  $bI.Size=New-Object Drawing.Size(40,18); $bI.Location=New-Object Drawing.Point(212,2)
  $bI.FlatStyle='Flat'; $bI.FlatAppearance.BorderSize=0
  $bI.BackColor=[Drawing.Color]::FromArgb(52,58,66); $bI.ForeColor=$C.dim
  $bI.Font=New-Object Drawing.Font('Microsoft YaHei UI',(7+1.6)); $bI.Cursor='Hand'
  $bI.Add_Click({ try{ Start-Process -FilePath 'python' -ArgumentList @((Join-Path $base 'local_scan.py'),'--ignore',($this.Tag),'--quiet') -WindowStyle Hidden | Out-Null; Write-Log ('reprobe ignore: ' + $this.Tag); $rebuild.Start() }catch{} })
  $tipTip.SetToolTip($bI,'忽略: 30 分钟后升级 ★重要确认 再提醒一次')
  $bD = New-Object System.Windows.Forms.Button
  $bD.Text='丢弃'; $bD.Tag=$tid
  $bD.Size=New-Object Drawing.Size(28,18); $bD.Location=New-Object Drawing.Point(254,2)
  $bD.FlatStyle='Flat'; $bD.FlatAppearance.BorderSize=0
  $bD.BackColor=[Drawing.Color]::FromArgb(112,38,44); $bD.ForeColor=$C.dim
  $bD.Font=New-Object Drawing.Font('Microsoft YaHei UI',(7+1.6)); $bD.Cursor='Hand'
  $bD.Add_Click({ try{ Start-Process -FilePath 'python' -ArgumentList @((Join-Path $base 'local_scan.py'),'--discard',($this.Tag),'--quiet') -WindowStyle Hidden | Out-Null; Write-Log ('reprobe discard: ' + $this.Tag); $rebuild.Start() }catch{} })
  $tipTip.SetToolTip($bD,'丢弃: 确认不要了, 永久不再出现在待复测列表')
  $rp.Cursor='Hand'
  $rp.Tag=@{ act=$act; url=$url }
  $rowAct = {
    try{
      $tg = $this.Tag
      if($tg -and $tg.url){ Start-Process $tg.url; Write-Log ('task open: ' + $tg.url) }
      else{
        $py = Join-Path $base 'probe_models.py'
        if(Test-Path $py){ Start-Process -FilePath 'python' -ArgumentList @($py) -WindowStyle Hidden | Out-Null; Write-Log ('task reprobe: ' + $tg.act) }
      }
    }catch{}
  }
  $rp.Add_Click($rowAct)
  $n.Add_Click($rowAct); $s.Add_Click($rowAct)
  $n.Tag=$rp.Tag; $s.Tag=$rp.Tag; $n.Cursor='Hand'; $s.Cursor='Hand'
  if($url){ $tipTip.SetToolTip($n,('点击打开充值/控制台页: ' + $url)) }
  else{ $tipTip.SetToolTip($n,'点击就地复测该线路(probe_models.py)') }
  foreach($ctl in @($n,$s,$bI,$bD)){ $rp.Controls.Add($ctl) }
  $drawer.Controls.Add($rp)
  $script:drawerRowCtl += $rp
  $script:drawerRowY += 24
}

# 标题栏右侧触发按钮: ◀AIR-Sora 向左展开侧边栏 / ▶收起; 收起状态下底色承担异常提醒(红/橙)
$hdrBtn = New-Object System.Windows.Forms.Button
# [2026-12-13 面板重做 / 用户口径] 标题栏右端由「◀ AIR-Sora」小圆按钮改为宽版「▾ 面板」入口:
#   用途 = 一眼看出这是「展开/收起下方明细面板」的开关, 不再和椭圆挤在一起; 收起态底色仍承担异常提醒(红/橙)。
$hdrBtn.Text='▾ 面板'
$hdrBtn.AutoSize=$false
$hdrBtn.Size=New-Object Drawing.Size(96,24)
$hdrBtn.Location=New-Object Drawing.Point(($W-104),8)
$hdrBtn.FlatStyle='Flat'; $hdrBtn.FlatAppearance.BorderSize=0
$hdrBtn.BackColor=[Drawing.Color]::FromArgb(46,50,58)
$hdrBtn.ForeColor=[Drawing.Color]::FromArgb(124,156,255)
$hdrBtn.Font=New-Object Drawing.Font('Segoe UI Symbol',(8.25+1.6))   # 含 ▾/▴, YaHei UI 缺字形会显示问号
$hdrBtn.Cursor='Hand'
$hdrBtn.Add_Click({ Toggle-MeterPanel })
$tipTip.SetToolTip($hdrBtn,'展开/收起下方明细面板（由来 / 充值 / 可用率 / 工作台）; 收起时按钮变红/橙 = 有线路异常')
$f.Controls.Add($hdrBtn)
$title.Add_DoubleClick({ Toggle-MeterPanel })

function Set-HdrBtnAlert {
  try{
    if($script:drawerOpen){ $hdrBtn.BackColor=[Drawing.Color]::FromArgb(46,50,58); return }
    $worst = 0
    foreach($r in @($script:recLines)){
      if(-not $r.ok){
        if($r.dot -eq $C.red){ $worst = 2 }
        elseif($worst -lt 1){ $worst = 1 }
      }
    }
    if($worst -eq 2){ $hdrBtn.BackColor=[Drawing.Color]::FromArgb(112,38,44) }
    elseif($worst -eq 1){ $hdrBtn.BackColor=[Drawing.Color]::FromArgb(94,66,24) }
    else{ $hdrBtn.BackColor=[Drawing.Color]::FromArgb(46,50,58) }
  }catch{ $hdrBtn.BackColor=[Drawing.Color]::FromArgb(46,50,58) }
}

# 侧边栏几何: 右缘锚定（fX+fW 恒定 = wa.Right-8）、fY 不变; p = 当前展开像素(0..SBW)
# 主条列（标题/sub/hdrBtn/列表）本地 X 同步右移 p → 屏幕上主条位置原样不动, 左侧揭出侧边栏
function Set-SidebarGeometry([int]$p){
  $wa = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
  $fx = ($wa.Right - 8) - $W - $p
  if($fx -lt $wa.Left){ $fx = $wa.Left }   # 工作区边界保护: 展开后不出左屏
  $f.Location = New-Object Drawing.Point($fx, $f.Top)
  $f.Width = $W + $p
  $drawer.Location = New-Object Drawing.Point(0, 0)
  $drawer.Size = New-Object Drawing.Size($p, $f.Height)
  $title.Location   = New-Object Drawing.Point((12 + $p), 9)
  $sub.Location     = New-Object Drawing.Point(([int]($W - 104 - 6 - 212) + $p), 11)
  if($script:webBtn){ $script:webBtn.Location = New-Object Drawing.Point(((Get-UINum 'webBtnX' 150) + $p), 9) }
  $hdrBtn.Location  = New-Object Drawing.Point(($W - 104 + $p), 8)
  $list.Location    = New-Object Drawing.Point($p, $HDR)
  $drawer.BringToFront()
}

# =====================================================================
# [2026-12-13 面板重做 / 用户口径] 「由来 · 充值 · 展开」等明细移到底部, 点开折叠
# 用途: ① 主条只留 6 行左右的线路(密度可控, 椭圆=副标不再被挤)
#       ② 标题栏「▾ 面板」点开后, 窗体贴着主条左下方往下长出明细面板:
#          顶端是「已移除/断线/需付费」线(按设置开关), 下面是每条可用线的
#          由来/充值/可用率链接, 再下面 Air-Sora 工作台入口。
#       ③ 面板与主条同宽同左缘, 不存在「压着椭圆」「圆太小」的问题。
# 数据: 全部来自 Build-Rows 捕获的 $script:recLines / TOKENS.json, 同一口径。
# =====================================================================
$script:hdrH = 302   # 收起态主条高度(标题栏+6行左右), Toggle 用它算面板高
$script:panelDeadOpen = $false   # 断线段默认折叠(用户口径「点开折叠了入口」)
$script:panelOpen = $false
# 2026-12-13: 默认展开面板到 890px（底部放托盘快捷启动）
$script:launchStatus = @{}
$script:panelH    = 0
$script:panel     = New-Object System.Windows.Forms.Panel
$script:panel.BackColor = [Drawing.Color]::FromArgb(18,20,25)
# [2026-12-13] 手动竖向滚动: AutoScroll 在内容高于面板时会自行裁剪, 14 条断线线会漏显; 改由 VScrollBar 控制 Panel.Top
$script:panel.AutoScroll = $false
$script:panel.Visible = $false
$script:panelScroll = New-Object System.Windows.Forms.VScrollBar
$script:panelScroll.Visible = $false
$script:panelScroll.Width = 14
$f.Controls.Add($script:panelScroll)
$script:panelBaseTop = 0
$script:panelScroll.Add_ValueChanged({ try{ $script:panel.Top = -[int]$script:panelScroll.Value }catch{} })
$script:panel.Add_Paint({
  param($s,$e)
  $g = $e.Graphics
  $pn = New-Object Drawing.Pen([Drawing.Color]::FromArgb(42,47,56))
  [void]$g.DrawLine($pn, 0, 0, ($s.Width-1), 0)
  $pn.Dispose()
})
$f.Controls.Add($script:panel)

# 2026-12-14: 托盘快捷启动 -> 已合并进面板滚动列表(Update-MeterPanel 的「托盘快捷启动」段),
#             不再用 Dock=Bottom 的独立条, 省下的高度全部归面板。
$script:launchStatus = @{}
$script:launchItems = @(
  @{ Name='OpenCode';         Tip='启动 OpenCode 桌面版（使用最频繁：本机 223 个会话 / 近 7 天 77 个）'; Exe='C:\Users\Administrator\AppData\Local\Programs\ai.opencode.desktop\OpenCode.exe'; Dir='C:\Users\Administrator\AppData\Local\Programs\ai.opencode.desktop' },
  @{ Name='ZCode';            Tip='启动 ZCode 4.0.0（日常高频）'; Exe='C:\Users\Administrator\AppData\Local\Programs\ZCode\ZCode.exe'; Dir='C:\Users\Administrator\AppData\Local\Programs\ZCode' },
  @{ Name='AutoClaw';         Tip='启动 AutoClaw（自动执行 / 任务轮转）'; Exe='C:\Users\Administrator\AppData\Local\Programs\AutoClaw2\AutoClaw2.exe'; Dir='C:\Users\Administrator\AppData\Local\Programs\AutoClaw2' },
  @{ Name='DeepSeek Harness'; Tip='启动 DeepSeek Harness 小赫全功能版'; Exe='C:\Users\Administrator\AppData\Local\Programs\DeepSeek Harness\DeepSeek Harness.exe'; Dir='C:\Users\Administrator\AppData\Local\Programs\DeepSeek Harness' }
)

# 用途: 在面板里画一段「托盘快捷启动」图标行(每格=图标+名称+状态小字), 返回占用高度。
#       用面板同一套 $y 坐标, 跟随 VScrollBar 一起滚; 每次面板重建都重新生成。
function Add-LaunchRowsToPanel([int]$y){
  $y = Show-PanelSection ('托盘快捷启动 · 一键拉起（' + @($script:launchItems).Count + ' 个）') $y
  $gw = 200; $gh = 84; $gapX = 8; $gapY = 6
  $gx = 12
  $ci = 0
  foreach($li in $script:launchItems){
    $exePath = [string]$li.Exe
    $dirPath = [string]$li.Dir
    $bx = $gx + ($ci % 2) * ($gw + $gapX)
    $by = $y + [int][Math]::Floor($ci / 2) * ($gh + $gapY)
    $grp = New-Object System.Windows.Forms.Panel
    $grp.BackColor = [Drawing.Color]::FromArgb(32,34,40)
    $grp.Size = New-Object Drawing.Size($gw, $gh)
    $grp.Location = New-Object Drawing.Point($bx, $by)
    $grp.Cursor = [System.Windows.Forms.Cursors]::Hand
    $pb = New-Object System.Windows.Forms.PictureBox
    $pb.SizeMode = 'CenterImage'
    $pb.Size = New-Object Drawing.Size(44, 44)
    $pb.Location = New-Object Drawing.Point(([int]($gw/2) - 22), 4)
    $pb.BackColor = [Drawing.Color]::Transparent
    try{
      if(Test-Path -LiteralPath $exePath){
        $ic = [System.Drawing.Icon]::ExtractAssociatedIcon($exePath)
        if($ic){ $pb.Image = ($ic.ToBitmap()).GetThumbnailImage(44,44,$null,[IntPtr]::Zero) }
      }
    }catch{ }
    if($null -eq $pb.Image){
      $pb.BackColor = [Drawing.Color]::FromArgb(70,70,80)
      $pb.Paint.Add({ param($s,$e) $e.Graphics.DrawString('?', (New-Object Drawing.Font('Microsoft YaHei UI',(14+1.6))), ([Drawing.Brushes]::White), 12, 10) })
    }
    $grp.Controls.Add($pb)
    $nm = New-Object System.Windows.Forms.Label
    $nm.Text = [string]$li.Name
    $nm.AutoSize = $false; $nm.TextAlign = 'MiddleCenter'
    $nm.Size = New-Object Drawing.Size($gw, 18)
    $nm.Location = New-Object Drawing.Point(0, 46)
    $nm.Font = New-Object Drawing.Font('Microsoft YaHei UI',(7.5+1.6))
    $nm.ForeColor = [Drawing.Color]::FromArgb(200,205,214)
    $nm.BackColor = [Drawing.Color]::Transparent
    $grp.Controls.Add($nm)
    # 状态下拉：运行时显示沙漏 ⏳，可直接下拉切换显示
    $st = New-Object System.Windows.Forms.ComboBox
    $st.DropDownStyle = 'DropDownList'
    $st.FlatStyle = 'Flat'
    [void]$st.Items.AddRange([string[]]@('⏳ 运行中','未启动','缺失'))
    $st.Size = New-Object Drawing.Size($gw, 20)
    $st.Location = New-Object Drawing.Point(0, 60)
    $st.Font = New-Object Drawing.Font('Microsoft YaHei UI',(7+1.6))
    $st.BackColor = [Drawing.Color]::FromArgb(26,28,33)
    $st.ForeColor = [Drawing.Color]::FromArgb(120,126,138)
    $grp.Controls.Add($st)
    $grp.Tag = @{ exe = $exePath; dir = $dirPath }
    $grp.Add_Click({ param($s,$e) try{ $tgt = $s.Tag; Start-Process -FilePath ([string]$tgt.exe) -WorkingDirectory ([string]$tgt.dir); Write-Log ('launch: ' + [string]$tgt.exe) }catch{ Write-Log ('launch failed: ' + $_.Exception.Message) } })
    $tipTip.SetToolTip($grp, ([string]$li.Tip + "`n" + $exePath))
    $script:panel.Controls.Add($grp)
    $script:launchStatus[$grp] = $st
    $ci++
  }
  $rows = [int][Math]::Ceiling(@($script:launchItems).Count / 2)
  return ($y + $rows * ($gh + $gapY) + 2)
}

# 2026-12-13: 刷新托盘快捷启动行的「运行中/未启动/缺失」状态
function Update-LaunchStatus {
  try{
    foreach($kv in @($script:launchStatus.GetEnumerator())){
      $lb = $kv.Key; $st = $kv.Value
      if($null -eq $lb -or $null -eq $st){ continue }
      $tgt = $lb.Tag
      if(-not $tgt){ continue }
      $exePath = [string]$tgt.exe
      if(-not (Test-Path -LiteralPath $exePath)){
        $st.SelectedItem = '缺失'
        $st.ForeColor = [Drawing.Color]::FromArgb(255,82,82)
        continue
      }
      $pname = [System.IO.Path]::GetFileNameWithoutExtension($exePath)
      $isRun = @(Get-Process -Name $pname -ErrorAction SilentlyContinue).Count -gt 0
      $st.SelectedItem = if($isRun){ '⏳ 运行中' } else { '未启动' }
      $stColor = [Drawing.Color]::FromArgb(120,126,138); if($isRun){ $stColor = [Drawing.Color]::FromArgb(61,220,132) }
      $st.ForeColor = $stColor
    }
  }catch{ }
}

function Get-PanelSection([string]$title){
  $l = New-Object System.Windows.Forms.Label
  $l.Text = $title; $l.AutoSize = $false
  $l.Size = New-Object Drawing.Size(($W - 32), 16)
  $l.Font = New-Object Drawing.Font('Microsoft YaHei UI',(7.75+1.6),[Drawing.FontStyle]::Bold)
  $l.ForeColor = [Drawing.Color]::FromArgb(110,116,126)
  $l.BackColor = [Drawing.Color]::Transparent
  return $l
}

function Get-PanelLink([string]$text,[string]$tip,[scriptblock]$act,[string]$fgKey){
  $l = New-Object System.Windows.Forms.Label
  $l.Text = $text; $l.AutoSize = $false
  $l.Size = New-Object Drawing.Size(($W - 32), 20)
  $l.Font = New-Object Drawing.Font('Microsoft YaHei UI',(8.25+1.6))
  $fg = $C.dim
  if($fgKey -eq 'blue'){ $fg = [Drawing.Color]::FromArgb(102,192,244) }
  elseif($fgKey -eq 'green'){ $fg = $C.green }
  elseif($fgKey -eq 'red'){ $fg = $C.red }
  elseif($fgKey -eq 'yellow' -or $fgKey -eq 'orange'){ $fg = $C.yellow }
  $l.ForeColor = $fg
  $l.BackColor = [Drawing.Color]::Transparent
  $l.Cursor = [System.Windows.Forms.Cursors]::Hand
  $l.Add_Click($act)
  if($tip){ $tipTip.SetToolTip($l,$tip) }
  return $l
}

# 每行线 -> (名称, 状态短词, 充值/控制台 URL, 历史用量链接)
$script:chargeUrl = @{
  'zhipu'            = 'https://open.bigmodel.cn/usercenter/apikeys'
  'free-amd'         = 'https://developer.amd.com.cn/radeon/'
  'modelscope'       = 'https://www.modelscope.cn/my/myaccesstoken'
  'tokenrouter'      = 'https://api.tokenrouter.com/'
  'baizhi'           = 'https://ai-models.app.baizhi.cloud/'
  'opencode-zen-builtin' = 'https://opencode.ai/'
  'deepseek-official'= 'https://platform.deepseek.com/usage'
  'moma-deepseek'    = 'https://ecloud.10086.cn/'
  'scnet-maas'       = 'https://api.scnet.cn/'
  'scnet-tokenplan'  = 'https://www.scnet.cn/home/subject/maas/index.html'
  'gitcode-codingplan' = 'https://atomgit.com/'
  'qiniu-conatus'    = 'https://portal.qiniu.com/ai-inference/api-key'
  'apinex'           = 'https://apinex.io/'
  'fulu'             = 'https://fulu.ai/'
  'ruizhixiong'      = 'https://ai.cyai.asia/'
  'groq'             = 'https://console.groq.com/keys'
  'openai-gemini'    = 'https://platform.openai.com/usage'
}

function Show-PanelSection([string]$title,[int]$y){
  $l = Get-PanelSection $title
  $l.Location = New-Object Drawing.Point(12,$y)
  $script:panel.Controls.Add($l)
  return ($y + 18)
}

function Update-PanelScroll {
  # 面板可视高 < 内容高时显示竖向滚动条(宽 14, 贴窗口底右缘); 内容高度用 panelNeedH
  if(-not $script:panelH -or $script:panelH -le 0){ $script:panelScroll.Visible = $false; return }
  $contentH = [int]$script:panelNeedH
  if($contentH -gt $script:panelH){
    $script:panelScroll.Visible = $true
    $script:panelScroll.Location = New-Object Drawing.Point(($W - 14), $f.Height - $script:panelH)
    $script:panelScroll.Size = New-Object Drawing.Size(14, $script:panelH)
    $script:panelScroll.Minimum = 0
    $script:panelScroll.Maximum = [int]($contentH - 1)
    $script:panelScroll.LargeChange = [int][Math]::Max(1, $script:panelH - 20)
    $script:panelScroll.SmallChange = 20
    if($script:panelScroll.Value -gt $script:panelScroll.Maximum){ $script:panelScroll.Value = 0 }
    $script:panel.Width = $W - 14
    $script:panel.Top = -[int]$script:panelScroll.Value
  }else{
    $script:panelScroll.Visible = $false
    $script:panelScroll.Value = 0
    $script:panel.Width = $W
    $script:panel.Top = 0
  }
}
function Update-MeterPanel {
  # 重建明细面板内容(每次 Build-Rows / 开关切换后调用)
  try{
    $script:panel.Controls.Clear()
    $y = 8
    $live = @($script:recLines | Where-Object { $_.id -ne '__removed__' -and ([string]$_.id) -notlike 'rm:*' })
    $dead = @($script:removedBuf)

    # 段 1: 断线/需付费线 —— 默认折叠成一行入口(用户口径「点开折叠了入口」), 点标题展开/收起明细
    $deadOpen = [bool]$script:panelDeadOpen -and [bool]$script:cfg.showDead -and $dead.Count -gt 0
    if([bool]$script:cfg.showDead -and $dead.Count -gt 0){
      $arrow = [string][char]0x25B8; if($deadOpen){ $arrow = [string][char]0x25BE }
      $hdTxt = $arrow + '   断线 / 需付费线路（' + $dead.Count + ' 条 · 点击'
      if($deadOpen){ $hdTxt += '收起' }else{ $hdTxt += '展开' }
      $hdTxt += '）'
      $hdTip = '这些线路已在 TOKENS.json 标记为 removed(断线/到期/需付费), 不参与调用; 展开后可点名字看由来、点充值进控制台; 续费/修复后去掉 removed 标记即回到主条'
      $hd = Get-PanelLink $hdTxt $hdTip ({ param($s2,$e) try{ $sc0 = 0; try{ $sc0 = [int]$script:panelScroll.Value }catch{}; $script:panelDeadOpen = -not [bool]$script:panelDeadOpen; [void](Update-MeterPanel); if($script:panelOpen){ Set-PanelGeometry }; try{ $script:panelScroll.Value = [Math]::Min($sc0, [Math]::Max(0, [int]$script:panelScroll.Maximum)) }catch{} }catch{ Write-Log ('dead fold failed: ' + $_.Exception.Message) } }) 'yellow'
      $hd.Size = New-Object Drawing.Size(($W - 24), 20)
      $hd.Location = New-Object Drawing.Point(12,$y)
      $script:panel.Controls.Add($hd)
      $y += 20
      if($deadOpen){
        foreach($rm in $dead){
          $rname = $shortNames[$rm.id]; if(-not $rname){ $rname = $rm.id }
          $rreason = [string]$rm.status
          if($rreason -like 'removed-*'){ $rreason = $rreason.Substring(8) }
          $rtip = [string]$rm.provider
          if($rm.expires_at){ $rtip += "`n到期: " + $rm.expires_at }
          if($rm.retire_note){ $rtip += "`n移除原因: " + [string]$rm.retire_note }
          if($rm.reactivate_when){ $rtip += "`n恢复条件: " + [string]$rm.reactivate_when }
          $cu = $script:chargeUrl[[string]$rm.id]
          $l = Get-PanelLink ('      ● ' + $rname) $rtip ({ param($s2,$e) try{ Open-OriginLink ([string]$s2.Tag) '' }catch{} }) 'red'
          $l.Tag = [string]$rm.id
          $l.Size = New-Object Drawing.Size(($W - 24 - 110), 20)
          $l.Location = New-Object Drawing.Point(24,$y)
          $script:panel.Controls.Add($l)
          $rs = New-Object System.Windows.Forms.Label
          $rs.Text = $rreason; $rs.AutoSize = $false; $rs.TextAlign = 'MiddleRight'
          $rs.Size = New-Object Drawing.Size(94, 20)
          $rs.Location = New-Object Drawing.Point(($W - 24 - 94), $y)
          $rs.Font = New-Object Drawing.Font('Microsoft YaHei UI',(7.75+1.6))
          $rs.ForeColor = [Drawing.Color]::FromArgb(150,96,96)
          $rs.BackColor = [Drawing.Color]::Transparent
          $script:panel.Controls.Add($rs)
          if($cu){
            $cb = Get-PanelLink '   充值 >' ('打开该线路的控制台/充值页: ' + $cu) ([scriptblock]::Create('try{ Start-Process '''' }catch{}')) 'green'
            $cb.Size = New-Object Drawing.Size(56,20)
            $cb.Location = New-Object Drawing.Point(($W - 14 - 56),$y)
            $script:panel.Controls.Add($cb)
          }
          $y += 20
        }
      }
      $y += 4
    }

    # 段 2: 在线线路 -> 由来 / 充值
    $y = Show-PanelSection ('在线线路（' + $live.Count + ' 条）· 点名字看由来，点充值进控制台') $y
    foreach($r in $live){
      $rid = [string]$r.id
      if($rid -eq 'autoclaw' -or $rid -eq 'zcode-context'){ continue }
      $nm = $shortNames[$rid]; if(-not $nm){ $nm = $rid }
      $stTxt = [string]$r.right
      $ln = Get-PanelLink ('  ' + $nm) ('状态: ' + $stTxt + "`n点击打开 models-origin.md 的由来小节") ({ param($s2,$e) try{ Open-OriginLink ([string]$s2.Tag) '' }catch{} }) 'blue'
      $ln.Tag = $rid
      $ln.Location = New-Object Drawing.Point(12,$y)
      $script:panel.Controls.Add($ln)
      $cu = $script:chargeUrl[$rid]
      if($cu){
        $cb = Get-PanelLink '   充值 >' ('打开该线路的控制台/充值页: ' + $cu) ([scriptblock]::Create('try{ Start-Process ''' + $cu + ''' }catch{}')) 'green'
        $cb.Size = New-Object Drawing.Size(56,20)
        $cb.Location = New-Object Drawing.Point(($W - 32 - 56),$y)
        $script:panel.Controls.Add($cb)
      }
      $y += 20
    }
    $y += 4

    # 段 3: 工作台 / 工具入口
    $y = Show-PanelSection '工作台 / 工具' $y
    $tools = @(
      @('  ▸ Air-Sora 工作台', '打开 Air-Sora 工作台（本机 5181，兼容 8643，LAN 作回退）', ({ Open-AirSoraWorkbench })),
      @('  ▸ 任务星图（任务池）', '打开 127.0.0.1:8770/tasks 任务池', ({ try{ Start-Process 'http://127.0.0.1:8770/tasks' }catch{} })),
      @('  ▸ 模型由来全表', '打开 models-origin.md，一处看清所有线路的出处/额度规矩', ({ try{ Start-Process ('file:///' + (Join-Path $base 'models-origin.md').Replace('\','/')) }catch{} })),
      @('  ▸ 台账目录', '打开 tokens 目录（TOKENS.json 等台账）', ({ Start-Process explorer.exe $TOKDIR })),
      @('  ▸ 显示设置…', '设置额度条显示几条线、是否显示断线/需付费线路', ({ Show-SettingsForm }))
    )
    foreach($tt in $tools){
      $tl = Get-PanelLink $tt[0] $tt[1] $tt[2] 'blue'
      $tl.Location = New-Object Drawing.Point(12,$y)
      $script:panel.Controls.Add($tl)
      $y += 20
    }
    $y += 6

    # 段 4: 托盘快捷启动(原底部 Dock 条, 2026-12-14 合并进面板)
    try{ $y = Add-LaunchRowsToPanel $y }catch{ Write-Log ('launch rows failed: ' + $_.Exception.Message) }
    $y += 4

    $script:panel.AutoScrollMinSize = New-Object Drawing.Size(0,$y)
    $script:panelNeedH = $y
    Write-Log ("panel built: h=" + $y + " ctl=" + $script:panel.Controls.Count + " dead=" + @($script:removedBuf).Count)
    return $y
  }catch{
    Write-Log ('panel build failed: ' + $_.Exception.Message)
    return 0
  }
}

# 布局: 面板展开时窗体贴着主条左下缘往下生长(同宽同左缘), 主条始终在窗口顶部原位置
function Set-PanelGeometry {
  # 窗口顶部锚定: 展开/收起只加减高度, Top 保持不变 -> 「面板」按钮位置不动, 不会被二次点击误关。
  $wa = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
  $hdrH = $f.Height - $script:panelH   # 主条高度(不含面板)
  if($script:panelOpen){
    # 2026-12-14: 托盘已合进面板, 不再占独立底栏高度
    $barH = 0
    $pct = [int]$script:cfg.heightPct; if($pct -lt 30){ $pct = 30 }; if($pct -gt 95){ $pct = 95 }
    $targetTotal = [int][Math]::Min([int]($wa.Height * $pct / 100.0), ($wa.Height - 16)) - 205
    if($targetTotal -lt 300){ $targetTotal = 300 }
    $script:panelH = [int]($targetTotal - $HDR - $barH)
    if($script:panelH -lt 120){ $script:panelH = 120 }
    $script:panel.Location = New-Object Drawing.Point(0, $HDR)
    $script:panel.Size = New-Object Drawing.Size($W, $script:panelH)
    try{ Update-PanelScroll }catch{}
    $script:panel.Visible = $true
    try{ Update-LaunchStatus }catch{}
    $f.Height = $HDR + $script:panelH + $barH
    $hdrBtn.Text = [string][char]0x25B4 + ' 收起'
  }else{
    $script:panelH = 0
    $script:panel.Visible = $false

    $f.Height = $script:hdrH
    $hdrBtn.Text = [string][char]0x25BE + ' 面板'
  }
  $hdrBtn.Location = New-Object Drawing.Point(([int]$W - 104), 8)
}

function Toggle-MeterPanel {
  # 只开合底部明细面板(不再左右滑出 300px 侧边栏)。
  # 关键1: 展开底边不得越过任务栏 —— 默认停靠右下角, 展开时整窗上移到刚好容纳 fullH。
  # 关键2: 「面板」按钮在窗口内固定右下, 窗口 Height 变化时按钮屏幕坐标不变, 不会因重排落到鼠标下被二次点击关掉。
  $wa = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
  # 主条高固定按收起态标准高算(不随当前窗口高推, 否则窗口高被别处改过时会算偏)
  $hdrH = [int]$script:hdrH
  if($hdrH -lt 20){ $hdrH = 302 }
  $script:panelOpen = -not $script:panelOpen
  $script:drawerOpen = $false              # 老侧边栏彻底退役
  try{ $drawer.Visible = $false }catch{}
  try{ $script:wbTimer.Stop() }catch{}
  if($script:panelOpen){
    try{ Update-DrawerRows }catch{}
    try{ Start-AirSoraFetch }catch{}
    try{ Update-DrawerWorkbench }catch{}
    [void](Update-MeterPanel)
    # 2026-12-14: 托盘已合进面板, 不再占独立底栏高度
    $barH = 0
    # 目标总高 = 屏幕工作区 * heightPct%
    $pct = [int]$script:cfg.heightPct; if($pct -lt 30){ $pct = 30 }; if($pct -gt 95){ $pct = 95 }
    $targetTotal = [int][Math]::Min([int]($wa.Height * $pct / 100.0), ($wa.Height - 16)) - 205
    if($targetTotal -lt 300){ $targetTotal = 300 }
    # 面板高 = 目标总高 - 主条($HDR) - 托盘栏
    $desired = [int]($targetTotal - $HDR - $barH)
    if($desired -lt 120){ $desired = 120 }
    $script:panelH = $desired
    # 整窗 = 主条 + 面板 + 托盘栏, 底边贴工作区底部
    $totalH = $HDR + $script:panelH + $barH
    $newTop = [int]($wa.Bottom - 8 - $totalH)
    if($newTop -lt $wa.Top){ $newTop = [int]$wa.Top }
    $f.Location = New-Object Drawing.Point(($wa.Right - $W - 8), $newTop)
    $f.Height = $totalH
    $script:panel.Location = New-Object Drawing.Point(0, $HDR)
    $script:panel.Size = New-Object Drawing.Size($W, $script:panelH)
    $f.Top = $newTop                       # 先定高再对齐底缘, 保证底边不离任务栏
    $script:panel.Visible = $true
    try{ $script:panel.BringToFront() }catch{}   # 2026-12-13: 主列表控件按行高覆盖全窗, 面板必须置顶否则被盖住
    try{ Update-LaunchStatus }catch{}
    try{ Update-PanelScroll }catch{}
    $hdrBtn.Text = [string][char]0x25B4 + ' 收起'
  }else{
    $script:panelH = 0
    $script:panel.Visible = $false
    try{ $script:panelScroll.Visible = $false }catch{}
    $f.Height = $hdrH
    $f.Location = New-Object Drawing.Point(($wa.Right - $W - 8), ($wa.Bottom - $f.Height - 8))
    $hdrBtn.Text = [string][char]0x25BE + ' 面板'
  }
  $hdrBtn.Location = New-Object Drawing.Point(([int]$W - 104), 8)
  Write-Log ('panel ' + $(if($script:panelOpen){'open'}else{'closed'}) + ' h=' + $script:panelH + ' top=' + $f.Top + ' need=' + $script:panelNeedH)
}

function Toggle-Drawer {
  if($script:drawerAnim.on){ return }   # 动画进行中忽略连点
  $script:asFetchTimer.Stop()
  if($script:drawerOpen){
    $script:drawerOpen = $false
    try{ $script:wbTimer.Stop() }catch{}
    $hdrBtn.Text = '◀ AIR-Sora'
    if($script:sbNoAnim){
      # 无动画直接收起（横向动画抖动兜底路径）
      Set-SidebarGeometry 0
      $drawer.Visible = $false
      $drawer.Size = New-Object Drawing.Size(0, $f.Height)
      [void](Build-Rows)
    }else{
      $script:drawerAnim = @{ on=$true; opening=$false; p=$script:SBW }
      $script:drawerTimer.Start()
    }
  }else{
    $script:drawerOpen = $true
    $hdrBtn.Text = '▶ 收起'
    if(-not $script:drawerRounded){
      $script:drawerRounded = $true
      foreach($b in @($drawerBtn1,$drawerBtn2,$drawerBtn3,$drawerRetest,$hdrBtn)){
        try{
          $p = Get-RoundRect 0 0 $b.Width $b.Height 6
          $b.Region = New-Object Drawing.Region($p)
          $p.Dispose()
        }catch{}
      }
    }
    $drawer.Visible = $true
    try{ Update-DrawerRows }catch{ Write-Log ('drawer rows failed: ' + $_.Exception.Message) }
    Start-AirSoraFetch
    Set-HdrBtnAlert
    try{ Update-DrawerWorkbench }catch{ Write-Log ('wb init failed: ' + $_.Exception.Message) }
    try{ $script:wbTimer.Start() }catch{}
    if($script:sbNoAnim){
      # 无动画直接展开（抖动兜底路径）
      Set-SidebarGeometry $script:SBW
      [void](Build-Rows)
    }else{
      $script:drawerAnim = @{ on=$true; opening=$true; p=0 }
      $script:drawerTimer.Start()
    }
  }
}

# 横向滑出/收回动画: 每 15ms 步进 12px（300px 约 0.38s）; Location.X 与 Width 同步反向变化;
# 两端完成时按目标态重排一次保证几何一致。若抖动: $script:sbNoAnim = $true 退化无动画直接开合
$script:drawerTimer = New-Object System.Windows.Forms.Timer
$script:drawerTimer.Interval = 15
$script:drawerTimer.Add_Tick({
  $a = $script:drawerAnim
  if(-not $a.on){ $script:drawerTimer.Stop(); return }
  if($a.opening){
    $a.p = $a.p + 12
    if($a.p -gt $script:SBW){ $a.p = $script:SBW }
  }else{
    $a.p = $a.p - 12
    if($a.p -lt 0){ $a.p = 0 }
  }
  Set-SidebarGeometry ([int]$a.p)
  if((-not $a.opening) -and $a.p -le 0){
    $a.on = $false
    $script:drawerTimer.Stop()
    $drawer.Visible = $false
    $drawer.Size = New-Object Drawing.Size(0, $f.Height)
    [void](Build-Rows)   # 按收起态重排: 窗体几何还原/标题按钮变色
  }
  if($a.opening -and $a.p -ge $script:SBW){
    $a.on = $false
    $script:drawerTimer.Stop()
    [void](Build-Rows)
  }
})

function Get-RoundRect([int]$x,[int]$y,[int]$w,[int]$h,[int]$rad){
  if($w -lt 2){ $w=2 }; if($h -lt 2){ $h=2 }
  if($rad -gt ([int]($w/2))){ $rad=[int]($w/2) }
  if($rad -gt ([int]($h/2))){ $rad=[int]($h/2) }
  if($rad -lt 1){ $rad=1 }
  $d = $rad*2
  $p = New-Object System.Drawing.Drawing2D.GraphicsPath
  [void]$p.AddArc($x, $y, $d, $d, 180, 90)
  [void]$p.AddArc(($x+$w-$d), $y, $d, $d, 270, 90)
  [void]$p.AddArc(($x+$w-$d), ($y+$h-$d), $d, $d, 0, 90)
  [void]$p.AddArc($x, ($y+$h-$d), $d, $d, 90, 90)
  $p.CloseFigure()
  return $p
}

# 游戏风胶囊进度条: 深色凹槽 + 分段刻度 + 亮色填充(两端半圆) + 顶部内高光 + 细描边
function Draw-ProgressBar($g,[int]$x,[int]$y,[int]$w,[int]$h,[double]$frac,$fillC){
  $rad = [int]($h/2)
  $slot = Get-RoundRect $x $y $w $h $rad
  $g.FillPath((New-Object Drawing.SolidBrush([Drawing.Color]::FromArgb(16,18,22))),$slot)
  for($i=1; $i -lt 10; $i++){
    $tx = $x + [int]($w*$i/10)
    $g.DrawLine((New-Object Drawing.Pen([Drawing.Color]::FromArgb(58,64,74)),1), $tx, ($y+1), $tx, ($y+$h-1))
  }
  $g.DrawPath((New-Object Drawing.Pen([Drawing.Color]::FromArgb(70,76,86)),1),$slot)
  $fw = [int][Math]::Max($h, [Math]::Min(1.0,$frac)*$w)
  if($fw -ge $h){
    $fp = New-Object System.Drawing.Drawing2D.GraphicsPath
    [void]$fp.AddEllipse($x, $y, $fw, $h)
    $g.FillPath((New-Object Drawing.SolidBrush($fillC)),$fp)
    $hh = [int]($h/2)-1; if($hh -lt 1){ $hh=1 }
    $hl = Get-RoundRect ($x+2) ($y+1) ($fw-4) $hh ([int]($hh/2))
    $g.FillPath((New-Object Drawing.SolidBrush([Drawing.Color]::FromArgb(90,255,255,255))),$hl)
    $g.DrawPath((New-Object Drawing.Pen([Drawing.Color]::FromArgb(30,0,0,0)),1),$fp)
  }
}

# 产品化条目皮肤: 小圆角卡片(暗底+弱边界) + 左侧状态竖条 + 胶囊进度条
function Set-RowSkin([System.Windows.Forms.Control]$ctl,[double]$frac,$fillC,[int]$bx,[int]$by,[int]$bw,[int]$bh,$stateC){
  $ctl.BackColor=[Drawing.Color]::Transparent
  if(-not $ctl.Name){ $ctl.Name = 'row' + [Guid]::NewGuid().ToString('N') }
  $script:skinMeta[$ctl.Name]=[pscustomobject]@{frac=[double]$frac;fill=$fillC;bx=$bx;by=$by;bw=$bw;bh=$bh;state=$stateC}
  $ctl.Add_Paint({
    param($s,$e)
    $m = $script:skinMeta[[string]$s.Name]
    if($null -eq $m){ return }
    $g = $e.Graphics
    $g.SmoothingMode = [Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $body = Get-RoundRect 1 1 ($s.Width-3) ($s.Height-3) 6
    $g.FillPath((New-Object Drawing.SolidBrush([Drawing.Color]::FromArgb(35,39,48))),$body)
    $g.DrawPath((New-Object Drawing.Pen([Drawing.Color]::FromArgb(44,49,59)),1),$body)
    $sbH = 12; $sbY = [int](($s.Height-$sbH)/2)
    $sb = Get-RoundRect 3 $sbY 3 $sbH 2
    $g.FillPath((New-Object Drawing.SolidBrush([Drawing.Color]$m.state)),$sb)
    Draw-ProgressBar $g ([int]$m.bx) ([int]$m.by) ([int]$m.bw) ([int]$m.bh) ([double]$m.frac) ([Drawing.Color]$m.fill)
  })
}

function Add-Mouse([System.Windows.Forms.Control]$ctl,[string]$providerId){
  $ctl.Tag = $providerId
  $ctl.Add_MouseDown({
    param($s,$e)
    if($e.Button -ne [System.Windows.Forms.MouseButtons]::Left){ return }
    $script:dragState.on = $true
    $script:dragState.moved = $false
    $script:dragState.sx = [System.Windows.Forms.Cursor]::Position.X
    $script:dragState.sy = [System.Windows.Forms.Cursor]::Position.Y
    $script:dragState.fx = $f.Location.X
    $script:dragState.fy = $f.Location.Y
  })
  $ctl.Add_MouseMove({
    param($s,$e)
    if(-not $script:dragState.on){ return }
    $dx = [System.Windows.Forms.Cursor]::Position.X - $script:dragState.sx
    $dy = [System.Windows.Forms.Cursor]::Position.Y - $script:dragState.sy
    if(-not $script:dragState.moved -and ([Math]::Abs($dx) + [Math]::Abs($dy)) -gt 4){ $script:dragState.moved = $true }
    if($script:dragState.moved){ $f.Location = New-Object Drawing.Point(($script:dragState.fx + $dx), ($script:dragState.fy + $dy)) }
  })
  $ctl.Add_MouseUp({
    param($s,$e)
    if(-not $script:dragState.on){ return }
    $script:dragState.on = $false
    if(-not $script:dragState.moved -and $s.Tag){
      $id = [string]$s.Tag
      $script:expanded[$id] = -not [bool]$script:expanded[$id]
      $rebuild.Start()
    }
  })
}

function Format-Num([double]$n){
  if($n -ge 1e8){ return ('{0:0.##}亿' -f ($n/1e8)) }
  if($n -ge 1e4){ return ('{0:0.#}万' -f ($n/1e4)) }
  return ([string][int]$n)
}

function New-ProviderRow([string]$id,[string]$name,[string]$right,[double]$frac,$dotC,$fillC,[string]$tip,[int]$y,[bool]$expandable,[bool]$expanded,[Drawing.Color]$borderC){
  $rp = New-Object System.Windows.Forms.Panel
  $rp.Size=New-Object Drawing.Size($ROWW,$ROWH); $rp.Location=New-Object Drawing.Point($ROWX,$y)
  $rp.Name = 'row-' + [string]$id
  Set-RowSkin $rp $frac $fillC (Get-UINum 'barX' 140) (Get-UINum 'barY' 12) (Get-UINum 'barW' 110) (Get-UINum 'barH' 8) $dotC   # 2026-12-12: geometry from ui-tokens.json

  $ind = New-Object System.Windows.Forms.Label
  $ind.Text = if($expandable){ if($expanded){'▾'}else{'▸'} } else {''}
  $ind.AutoSize=$false; $ind.Size=New-Object Drawing.Size(14,20)
  $ind.Location=New-Object Drawing.Point(2,6)
  $ind.ForeColor=$C.dim; $ind.Font=New-Object Drawing.Font('Segoe UI Symbol',(8+1.6))
  $ind.BackColor=[Drawing.Color]::Transparent

  $dotL = New-Object System.Windows.Forms.Label
  $dotL.Size=New-Object Drawing.Size(8,8); $dotL.Location=New-Object Drawing.Point(18,12)
  $dotL.BackColor=$dotC

  $nm = New-Object System.Windows.Forms.Label
  $nm.Text=$name; $nm.AutoSize=$false; $nm.Size=New-Object Drawing.Size((Get-UINum 'nameW' 98),(Get-UINum 'nameH' 20))
  $nm.Location=New-Object Drawing.Point((Get-UINum 'nameX' 30),(Get-UINum 'nameY' 6)); $nm.ForeColor=$C.txt
  $nm.Font=New-Object Drawing.Font('Microsoft YaHei UI',(9+1.6)); $nm.BackColor=[Drawing.Color]::Transparent


  $rl = New-Object System.Windows.Forms.Label
  $rl.Text=$right; $rl.AutoSize=$false; $rl.Size=New-Object Drawing.Size((Get-UINum 'rightW' 176),(Get-UINum 'nameH' 20))
  $rl.Location=New-Object Drawing.Point((Get-UINum 'rightX' 204),(Get-UINum 'rightY' 6)); $rl.ForeColor=$C.dim   # 2026-12-14 右列宽度 180->176 给行尾 ⧉ 让位
  # 2026-12-07 右列可读性: 字号下限提到 8(不再缩到 6.5), 仍超则省略号
  $fit=8.25
  while($fit -gt 8.0){
    $tryF = New-Object Drawing.Font('Microsoft YaHei UI',$fit)
    if([System.Windows.Forms.TextRenderer]::MeasureText($right,$tryF).Width -le 174){ break }
    $fit -= 0.25
  }
  $rl.Font=New-Object Drawing.Font('Microsoft YaHei UI',$fit); $rl.TextAlign='MiddleRight'
  if([System.Windows.Forms.TextRenderer]::MeasureText($right,$rl.Font).Width -gt 180){ $rl.AutoEllipsis=$true }
  $rl.BackColor=[Drawing.Color]::Transparent

  # [2026-12-13] 「ⓘ 由来」按钮: 点击用浏览器打开该线路的由来说明（models-origin.md 对应小节）
  $ob = New-Object System.Windows.Forms.Label
  $ob.Text = '由来>'; $ob.AutoSize = $false; $ob.Size = New-Object Drawing.Size(52,20)   # 2026-12-13 用纯文本避免 ⓘ 在 WinForms 下变问号
  $obX = [int](Get-UINum 'nameX' 30) + [int](Get-UINum 'nameW' 98)
  $obY = [int](Get-UINum 'nameY' 6)
  $ob.Location = New-Object Drawing.Point($obX, $obY)
  $ob.ForeColor = [Drawing.Color]::FromArgb(102,192,244); $ob.Font = New-Object Drawing.Font('Microsoft YaHei UI',(8+1.6))
  $ob.TextAlign = 'MiddleLeft'; $ob.BackColor = [Drawing.Color]::Transparent; $ob.Cursor = [System.Windows.Forms.Cursors]::Hand
  $ob.Add_Click({ param($s2,$e) try{ Open-OriginLink ([string]$s2.Parent.Name -replace '^row-','') '' }catch{} })
  $tipTip.SetToolTip($ob, "由来: 这个模型的出处/额度规矩/官方链接`n点击用浏览器打开 models-origin.md 对应小节")

  # 2026-12-14: 线路行「复制」按钮(带图标 ⧉) —— 复制整条线的 服务商 + base_url + key
  $cpb = New-Object System.Windows.Forms.Label
  # 2026-12-14: 放行尾最右空白($ROWW-36 起), 避开 由来>(128-180) 与进度条(140-250) 和右列(204-384)
  $cpb.Text = [string][char]0x29C9; $cpb.AutoSize = $false; $cpb.Size = New-Object Drawing.Size(18,20)
  $cpb.Location = New-Object Drawing.Point(($ROWW - 36), $obY)
  # 2026-12-14: 必须用 Segoe UI Symbol —— Microsoft YaHei UI 缺 U+29C9 字形, 会显示成问号
  $cpb.ForeColor = [Drawing.Color]::FromArgb(255,182,72); $cpb.Font = New-Object Drawing.Font('Segoe UI Symbol',(10+1.6))
  $cpb.TextAlign = 'MiddleCenter'; $cpb.BackColor = [Drawing.Color]::Transparent
  $cpb.Cursor = [System.Windows.Forms.Cursors]::Hand
  $cpb.Tag = @([string]$id, '')
  $cpb.Add_Click({ param($s2,$e) try{ $tg=@($s2.Tag); Copy-LineEndpoint ([string]$tg[0]) ([string]$tg[1]) }catch{} })
  $tipTip.SetToolTip($cpb, "复制这条线的 服务商 / base_url / key 到剪贴板`n粘到别的客户端即可用")
  $rl.Location = New-Object Drawing.Point(204, (Get-UINum 'rightY' 6))   # 右列左移 52px 给「由来>」让位
  foreach($ctl in @($ind,$dotL,$nm,$ob,$cpb,$rl)){ $rp.Controls.Add($ctl) }
  foreach($ctl in @($rp,$ind,$dotL,$nm,$rl)){ Add-Mouse $ctl $id }
  if($tip){ $tipTip.SetToolTip($rp,$tip); $tipTip.SetToolTip($nm,$tip) }
  $list.Controls.Add($rp)
  $script:rowCtl += $rp
}

# ===== 2026-12-14: 复制「服务商 + base_url + key」=====
# 用途: 模型行/线路行右侧「复制」按钮用。按 TOKENS.json 的 key_location 去真源取 key:
#   ① opencode.json#provider.<id>.options.apiKey   ② env:NAME (User 级)   ③ 无 key 标注
# 安全: 只读不写; key 只进剪贴板, 不落任何文件, 不在界面常显。
function Get-LineSecret([string]$tokenId,[string]$keyLocation){
  # 取值顺序: ① provider_registry.json 真源 providers.<id>.options.apiKey
  #           ② key_location = env:NAME  ③ key_location = opencode.json#provider.<id>...
  # 用途: 台账 key_location 多条已过时, registry 才是 key 真源; 前两条兜底免 key 线路。
  $loc = [string]$keyLocation
  try{
    $reg = Get-ProviderRegistry
    if($reg -and $reg.providers -and $reg.providers.$tokenId -and $reg.providers.$tokenId.options){
      $rk = [string]$reg.providers.$tokenId.options.apiKey
      if($rk){ return @{ ok=$true; value=$rk; source=('provider_registry:' + $tokenId) } }
    }
  }catch{}
  try{
    if($loc -and ($loc -match '^env:\s*([A-Za-z0-9_]+)')){
      $ev = $Matches[1]
      $v = [Environment]::GetEnvironmentVariable($ev,'User')
      if(-not $v){ $v = [Environment]::GetEnvironmentVariable($ev,'Process') }
      if($v){ return @{ ok=$true; value=$v; source=('env:' + $ev) } }
      return @{ ok=$false; value=''; source=('env:' + $ev + ' 未设置') }
    }
    if($loc -and ($loc -match 'opencode\.json#provider\.([A-Za-z0-9_.\-]+)\.options\.apiKey')){
      $op = $Matches[1]
      $ocp = Join-Path $env:USERPROFILE '.config\opencode\opencode.json'
      if(Test-Path $ocp){
        $oc = Read-Utf8Json $ocp
        if($oc -and $oc.provider -and $oc.provider.$op -and $oc.provider.$op.options){
          $ak = [string]$oc.provider.$op.options.apiKey
          if($ak){ return @{ ok=$true; value=$ak; source=('opencode.json provider.' + $op) } }
        }
      }
      return @{ ok=$false; value=''; source='opencode.json 中未找到 apiKey' }
    }
    if($loc -and ($loc -match '^无需\s*key|无需key|内置')){ return @{ ok=$false; value=''; source='该线路无需 key' } }
  }catch{}
  return @{ ok=$false; value=''; source='未知来源' }
}

# provider_registry.json 真源缓存 (含明文 key, 只在内存, 不写回任何文件)
$script:_regCache = $null
function Get-ProviderRegistry(){
  if($script:_regCache){ return $script:_regCache }
  try{
    $rp = Join-Path $PSScriptRoot 'provider_registry.json'
    if(-not (Test-Path $rp)){ $rp = 'D:\Backup\Documents\deepseek-harness\TokenMeter\provider_registry.json' }
    if(Test-Path $rp){
      $script:_regCache = Read-Utf8Json $rp
      return $script:_regCache
    }
  }catch{ Write-Log ('registry read failed: ' + $_.Exception.Message) }
  return $null
}

# 拼「服务商名 / base_url / key / 模型」并写入剪贴板; 右下角轻提示 2 秒。
function Copy-LineEndpoint([string]$tokenId,[string]$modelName){
  try{
    $tokPath = Join-Path $TOKDIR 'TOKENS.json'
    $tok2 = Read-Utf8Json $tokPath
    if(-not $tok2 -or -not $tok2.tokens){ Write-Log 'copy endpoint: TOKENS.json 读取失败'; return }
    $t = @($tok2.tokens | Where-Object { [string]$_.id -eq $tokenId })[0]
    if(-not $t){ return }
    $prov = [string]$t.provider
    if(-not $prov){ $prov = $tokenId }
    $bu   = [string]$t.base_url
    if(-not $bu){ $bu = '(无 base_url)' }
    $sec  = Get-LineSecret $tokenId ([string]$t.key_location)
    $lines2 = @()
    $lines2 += ('服务商: ' + $prov)
    $lines2 += ('base_url: ' + $bu)
    if($sec.ok){ $lines2 += ('api' + '_key' + ': ' + [string]$sec.value) } else { $lines2 += ('api' + '_key' + ': (' + '取不到 - ' + [string]$sec.source + ')') }
    if($modelName){ $lines2 += ('模型: ' + $modelName) }
    [Windows.Forms.Clipboard]::SetText(($lines2 -join "`r`n"))
    $tail = ' (无key)'
    if($sec.ok){ $tail = ' + key' }
    Show-CopyToast ('已复制 ' + $prov + $tail)
    Write-Log ('copy endpoint: ' + $tokenId + ' / ' + $modelName)
  }catch{ Write-Log ('copy endpoint failed: ' + $_.Exception.Message) }
}

# 极简浮层提示: 短暂显示在面板右下, 不抢焦点。
function Show-CopyToast([string]$msg){
  try{
    $tt = New-Object System.Windows.Forms.Form
    $tt.FormBorderStyle='None'; $tt.StartPosition='Manual'; $tt.Size=New-Object Drawing.Size(228,32)
    $tt.BackColor=[Drawing.Color]::FromArgb(30,34,42); $tt.TopMost=$true; $tt.ShowInTaskbar=$false
    $lb = New-Object System.Windows.Forms.Label
    $lb.Text=$msg; $lb.Dock='Fill'; $lb.TextAlign='MiddleCenter'
    $lb.ForeColor=[Drawing.Color]::FromArgb(61,220,132); $lb.Font=New-Object Drawing.Font('Microsoft YaHei UI',(8.5+1.6))
    $tt.Controls.Add($lb)
    try{
      $scr = [Windows.Forms.Screen]::PrimaryScreen.WorkingArea
      $tt.Location = New-Object Drawing.Point(($scr.Right - 244), ($scr.Bottom - 84))
    }catch{}
    $tt.Show()
    $script:toastT = New-Object System.Windows.Forms.Timer
    $script:toastT.Interval = 1600
    $script:toastT.Add_Tick({ $script:toastT.Stop(); try{ $tt.Close(); $tt.Dispose() }catch{} })
    $script:toastT.Start()
  }catch{}
}

function New-ModelRow([string]$name,[string]$right,[double]$frac,$fillC,[string]$tip,[int]$y,[bool]$usable,$rightColor,[Drawing.Color]$borderC,[string]$lineId='',[string]$modelName=''){
  $rw = $ROWW - 24
  $rp = New-Object System.Windows.Forms.Panel
  $rp.Size=New-Object Drawing.Size($rw,$MODELH); $rp.Location=New-Object Drawing.Point(($ROWX+24),$y)
  $rp.Name = 'mdl-' + [Guid]::NewGuid().ToString('N')
  $rp.BackColor=$C.mrow

  $short = $name
  $slash = $short.LastIndexOf('/')
  if($slash -gt 0 -and $slash -le 26){ $short = $short.Substring($slash + 1) }
  if($short.Length -gt 34){ $short = $short.Substring(0,33) + '…' }

  $nm = New-Object System.Windows.Forms.Label
  $nm.Text=$short; $nm.AutoSize=$false; $nm.Size=New-Object Drawing.Size(162,18)
  $nm.Location=New-Object Drawing.Point(4,3)
  $nm.ForeColor = if($usable){ $C.txt } else { $C.gray }
  $nm.Font=New-Object Drawing.Font('Microsoft YaHei UI',(8.25+1.6)); $nm.BackColor=[Drawing.Color]::Transparent


  $rl = New-Object System.Windows.Forms.Label
  $rl.Text=$right; $rl.AutoSize=$false; $rl.Size=New-Object Drawing.Size(89,18)    # 385 宽: 右缘 361 = 模型行缘 373-12（原 70 宽右缘 336, 同步 +25）
  $rl.Location=New-Object Drawing.Point(272,3)
  $rl.ForeColor = $rightColor
  $rl.Font=New-Object Drawing.Font('Microsoft YaHei UI',(8.25+1.6)); $rl.TextAlign='MiddleRight'
  $rl.BackColor=[Drawing.Color]::Transparent

  # [2026-12-13] 模型行「ⓘ」: 打开该线路的由来说明
  $ob = New-Object System.Windows.Forms.Label
  $ob.Text = '>'; $ob.AutoSize = $false; $ob.Size = New-Object Drawing.Size(14,18)
  $ob.Location = New-Object Drawing.Point(($rw - 20), 3)
  $ob.ForeColor = [Drawing.Color]::FromArgb(102,192,244); $ob.Font = New-Object Drawing.Font('Microsoft YaHei UI',(9+1.6))
  $ob.TextAlign = 'MiddleCenter'; $ob.BackColor = [Drawing.Color]::Transparent; $ob.Cursor = [System.Windows.Forms.Cursors]::Hand
  $ob.Tag = $script:mdlOriginId
  $ob.Add_Click({ param($s2,$e) try{ Open-OriginLink ([string]$s2.Tag) ([string]$s2.Parent.Controls[0].Text) }catch{} })
  $tipTip.SetToolTip($ob, "由来: 打开出处/额度说明`n点击用浏览器打开 models-origin.md 对应小节")

  # 2026-12-14: 「复制」按钮 —— 点一下把 服务商 + base_url + key 写进剪贴板
  $cbtn = New-Object System.Windows.Forms.Label
  $cbtn.Text = [string][char]0x29C9 + ' 复'; $cbtn.AutoSize = $false; $cbtn.Size = New-Object Drawing.Size(30,18)
  $cbtn.Location = New-Object Drawing.Point(($rw - 52), 3)
  # 2026-12-14: Segoe UI Symbol 提供 U+29C9 字形; 中文「复」由字体回退渲染
  $cbtn.ForeColor = [Drawing.Color]::FromArgb(255,182,72); $cbtn.Font = New-Object Drawing.Font('Segoe UI Symbol',(8.5+1.6))
  $cbtn.TextAlign = 'MiddleCenter'; $cbtn.BackColor = [Drawing.Color]::Transparent
  $cbtn.Cursor = [System.Windows.Forms.Cursors]::Hand
  $cbtn.Tag = @($lineId, $modelName)
  $cbtn.Add_Click({ param($s2,$e) try{ $tg=@($s2.Tag); Copy-LineEndpoint ([string]$tg[0]) ([string]$tg[1]) }catch{} })
  $tipTip.SetToolTip($cbtn, ("复制该模型的服务商 / base_url / key 到剪贴板`n点一下就能粘到别的客户端里"))
  $rl.Size = New-Object Drawing.Size(89,18)   # 右列宽度不变, 复制按钮占最右 14px 的空隙
  foreach($ctl in @($nm,$rl,$ob,$cbtn)){ $rp.Controls.Add($ctl) }
  foreach($ctl in @($rp,$nm,$rl)){ Add-Mouse $ctl '' }  if($tip){ $tipTip.SetToolTip($rp,$tip); $tipTip.SetToolTip($nm,$tip) }
  $list.Controls.Add($rp)
  $script:rowCtl += $rp
}

$script:sortMode = 'recommend'
$script:recLines = @()
$lineKey = @{
  'zhipu'='zhipu'; 'moma-deepseek'='moma'; 'magpie-zen'='magpie'
  'free-amd'='amd'; 'qiniu-conatus'='qiniu'; 'modelscope'='modelscope'
  'apinex'='apinex'; 'tokenrouter'='tokenrouter'; 'scnet-tokenplan'='scnet-tokenplan'
}
# ===== 模型「由来」链接（2026-12-13 用户要求：所有模型加链接、允许检查由来）=====
# 用途: 额度条每行右侧一个「ⓘ 由来」小字，点击后用浏览器打开 models-origin.md 的对应小节
#       小节内写明: 模型是什么 / 官方出处链接 / 额度规矩 / 本机数据源；可自行上网复核。
# 维护: 新增线路在 $script:originSlug 里加一行 id -> md 里的 <a id>；md 正文在本目录 models-origin.md。
$script:originSlug = @{
  'autoclaw'          = 'autoclaw'
  'zcode-context'     = 'zcode-context'
  'zhipu'             = 'zhipu'
  'magpie-zen'        = 'magpie'
  'opencode-zen-builtin' = 'opencode-zen'
  'free-amd'          = 'amd'
  'modelscope'        = 'modelscope'
  'moma-deepseek'     = 'moma'
  'qiniu-conatus'     = 'qiniu'
  'deepseek-official' = 'deepseek-official'
  'groq'              = 'groq'
  'openai-gemini'     = 'openai-gemini'
  'scnet-token-plan'  = 'scnet'
  'scnet-maas'        = 'scnet'
  'scnet-tokenplan'   = 'scnet'
  'gitcode-codingplan' = 'gitcode'
  'baizhi'            = 'baizhi'
  'tokenrouter'       = 'tokenrouter'
  'apinex'            = 'apinex'
  'fulu'              = 'fulu'
  'ruizhixiong'       = 'ruizhixiong'
}
function Get-OriginUrl([string]$id, [string]$modelName){
  # 2026-12-13: 已移除线路(rm:xxx) 也能查到来由
  $oid = ([string]$id).Trim()
  $slug = $script:originSlug[$oid]
  if(-not $slug){ $slug = $script:originSlug[($oid -replace '^rm:','')] }
  $md = Join-Path $base 'models-origin.md'
  try{
    if($slug -and (Test-Path $md)){
      return ('file:///' + ($md.Replace('\','/')) + '#' + $slug)
    }
    # 没有小节: 退到台账在线文档手册（含全部线路由来/口径）
    return ('file:///' + ((Join-Path $TOKDIR 'FREE-LINES.md').Replace('\','/')))
  }catch{ return $null }
}
function Open-OriginLink([string]$id, [string]$modelName){
  try{
    $u = Get-OriginUrl $id $modelName
    if($u){
      # 2026-12-13 修: Start-Process 不支持 file:///...#锚点，改为取真实路径用系统默认程序打开
      $real = $u
      if($u.Contains('#')){ $real = $u.Substring(0, $u.IndexOf('#')) }
      $real = $real.Substring(8).Replace('/', [char]92)
      try{ Start-Process $real }catch{ try{ Start-Process notepad.exe $real }catch{ Write-Log ('open origin: no handler for ' + $real) } }
      Write-Log ('open origin: ' + $id + ' -> ' + $real)
    }
  }catch{ Write-Log ('open origin failed: ' + $_.Exception.Message) }
}
# ===== /模型「由来」链接 =====

# AutoClaw 实时采集（2026-12-12 修：AutoClaw 行此前只读手写缓存 autoclaw-credits.json，12-06 后从未更新，
# 且该文件被写成带 BOM，而 Read-Utf8Json 用 Encoding.UTF8 读取时 ConvertFrom-Json 会因 BOM 抛错返回 $null → 整行消失）
# 数据源: AutoClaw 应用日志 logs\model-token-usage.log（每次模型调用一行 JSON，含 model.global / usage.total）
#   模型名以日志实测为准（解决「设置写 Auto 最高、实际路由到别的模型」的显示错位）
#   本会话 token 取最后一条消息的上下文 total（累计单调增长，可当会话上下文用量）
#   今天 token 为当天全部调用 total 求和
function Update-AutoClawCreditsCore {
  $out = Join-Path $TOKDIR 'autoclaw-credits.json'
  $old = Read-Utf8Json $out
  # 1) 找日志（AutoClaw-official\logs 优先，其次 accounts\*\logs）
  $cands = @()
  # 2026-12-12 坑: powershell -File 模式下 $env:APPDATA 可能为空（同 alen-remote-panel up.ps1），必须回退
  $appdata = if($env:APPDATA){ $env:APPDATA } else { Join-Path $env:USERPROFILE 'AppData\Roaming' }
  $base1 = Join-Path $appdata 'AutoClaw-official\logs'
  if(Test-Path $base1){ $cands += Get-ChildItem $base1 -Filter 'model-token-usage.log' -File -ErrorAction SilentlyContinue }
  $base2 = Join-Path $appdata 'AutoClaw-official\accounts'
  if(Test-Path $base2){ $cands += Get-ChildItem $base2 -Directory -ErrorAction SilentlyContinue | ForEach-Object { Get-ChildItem (Join-Path $_.FullName 'logs') -Filter 'model-token-usage.log' -File -ErrorAction SilentlyContinue } }
  $lf = $cands | Sort-Object LastWriteTime -Descending | Select-Object -First 1
  if(-not $lf){ return }
  if($old -and $old.tokFile -eq $lf.FullName -and ([datetime]$old.updated) -ge $lf.LastWriteTime.AddSeconds(-2)){ return }  # 源未变不重复解析
  $obj = $null
  try{
    # 只读尾部 4MB
    $fs = [System.IO.File]::Open($lf.FullName, 'Open', 'Read', 'ReadWrite')
    try{
      $start = [Math]::Max(0, $fs.Length - 4MB)
      $fs.Seek($start, 'Begin') | Out-Null
      $buf = New-Object byte[] ($fs.Length - $start)
      $read = 0
      while($read -lt $buf.Length){ $n2 = $fs.Read($buf, $read, $buf.Length - $read); if($n2 -le 0){ break }; $read += $n2 }
      $text = [System.Text.Encoding]::UTF8.GetString($buf, 0, $read)
    } finally { $fs.Dispose() }
    $arr = $text -split "`n"
    $last = $null; $today = 0L; $calls = 0; $dayPrefix = (Get-Date).ToString('yyyy-MM-dd')
    foreach($ln in $arr){
      $s2 = ([string]$ln).Trim()
      if($s2.Length -lt 20){ continue }
      if($s2.IndexOf('"zwork.model.token_usage.record"') -lt 0){ continue }
      try{ $j = $s2 | ConvertFrom-Json }catch{ continue }
      if($j.level -ne 'info'){ continue }
      $c = $j.context
      if(-not $c -or -not $c.total){ continue }
      $last = $j
      if(([string]$j.timestamp).StartsWith($dayPrefix)){ $today += [int64]$c.total; $calls++ }
    }
    if(-not $last){ return }
    $lc = $last.context
    $mu = $lc.modelUsage
    $modelName = $null
    if($mu -and $mu.model -and $mu.model.global){ $modelName = [string]$mu.model.global }
    elseif($mu -and $mu.modelId){ $modelName = [string]$mu.modelId }
    elseif($lc.model){ $modelName = [string]$lc.model }
    $provider = if($lc.provider){ [string]$lc.provider } else { "custom" }
    $balance = $null
    if($old -and $null -ne $old.balance){ $balance = [double]$old.balance }
    $balAt = if($old -and $old.balanceSource -eq 'zcode-session'){ [string]$old.balanceUpdated } else { '' }
    $obj = [pscustomobject]@{
      balance        = $balance
      balanceSource  = if($balance -ne $null){ 'zcode-session' } else { 'none' }
      balanceUpdated = $balAt
      model          = if($modelName){ $modelName } else { 'Auto' }
      provider       = $provider
      sessionTokens  = [int64]$lc.total
      cacheRead      = [int64]$lc.cacheRead
      lastInput      = [int64]$lc.input
      lastOutput     = [int64]$lc.output
      msgItems       = [int64]$lc.messageItems
      todayTokens    = [int64]$today
      todayCalls     = [int]$calls
      lastAt         = [string]$last.timestamp
      updated        = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
      tokFile        = [string]$lf.FullName
    }
    [System.IO.File]::WriteAllText($out, ($obj | ConvertTo-Json -Depth 4), (New-Object System.Text.UTF8Encoding $false))
  } catch { Write-Log ("autoclaw-credits 采集失败: " + $_.Exception.Message) }
}
# ZCode 会话上下文容量（把 ZCode 界面的「上下文容量」合并进额度条）
# 数据源: ~/.zcode/cli/rollout/model-io-*.jsonl（每次模型调用一行, 取最近一次完整记录的 usage）
function Update-ZCodeContext {
  $out = Join-Path $TOKDIR 'zcode-context.json'
  try {
    $rc = Join-Path $env:USERPROFILE '.zcode\cli\rollout'
    if(-not (Test-Path $rc)){ return }
    $f = Get-ChildItem -Path $rc -Filter 'model-io-*.jsonl' -File | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if(-not $f){ return }
    # 源文件没更新就不重复解析（每次 Build-Rows 都会调用本函数）
    if((Test-Path $out) -and $f.LastWriteTime -le (Get-Item $out).LastWriteTime){ return }
    # 只读文件尾部 8MB（单行可达上百 KB，无需整读）
    $fs = [System.IO.File]::OpenRead($f.FullName)
    try {
      $fs.Seek([Math]::Max(0, $fs.Length - 8MB), 'Begin') | Out-Null
      $ms = New-Object System.IO.MemoryStream
      $buf = New-Object byte[] 65536
      while(($r = $fs.Read($buf,0,$buf.Length)) -gt 0){ $ms.Write($buf,0,$r) }
      $text = [System.Text.Encoding]::UTF8.GetString($ms.ToArray())
    } finally { $fs.Dispose() }
    $lines = $text -split "`n"
    $entry = $null
    $lo = [Math]::Max(0, $lines.Count - 8)
    for($i=$lines.Count-1; $i -ge $lo; $i--){
      $ln = ([string]$lines[$i]).Trim()
      if($ln.Length -lt 20){ continue }
      try{
        $j = $ln | ConvertFrom-Json
        if($j.response -and $j.response.usage){ $entry = $j; break }
      }catch{}
    }
    if(-not $entry){ return }
    $u = $entry.response.usage
    $win = 1000000   # 当前免费池/常用模型上下文容量均为 1M；如有不同容量的模型在此加映射
    $obj = [pscustomobject]@{
      used     = [int64]$u.inputTokens
      cache    = [int64]$u.cacheReadTokens
      output   = [int64]$u.outputTokens
      model    = "$($entry.model.providerId)/$($entry.model.modelId)"
      window   = [int64]$win
      msgCount = [int]$entry.request.messageCount
      at       = [string]$entry.completedAt
      file     = [string]$f.Name
    }
    [System.IO.File]::WriteAllText($out, ($obj | ConvertTo-Json -Depth 3), (New-Object System.Text.UTF8Encoding $false))
  } catch { Write-Log ("zcode-context 刷新失败: " + $_.Exception.Message) }
}

function Line-Ok([string]$id,$map){
  if($id -eq 'zcode-context'){ return $true }   # 监控行置顶, 不参与探活排序
  $k=$lineKey[$id]; if(-not $k){ return $true }
  if($map.ContainsKey($k)){ return [bool]$map[$k].ok }
  return $true
}

function Line-Lat([string]$id,$map){
  if($id -eq 'zcode-context'){ return 0 }
  $k=$lineKey[$id]; if(-not $k){ return 999999 }
  if($map.ContainsKey($k) -and $null -ne $map[$k].latency_ms){ return [double]$map[$k].latency_ms }
  return 999999
}

function Line-Rank([string]$id,$rankMap){
  if($id -eq 'zcode-context'){ return -1 }   # 推荐序模式下也置顶
  $k=$lineKey[$id]; if(-not $k){ return 900 }
  if($rankMap.ContainsKey($k)){ return [int]$rankMap[$k] }
  return 900
}

# 行沉底权重：不可用(红)=2 / 探活失败(橙)=1 / 正常=0；ZCode 监控行永远置顶(-1)
function Row-Sink($t,$lmap,$kmap){
  $id=[string]$t.id
  if($id -eq 'zcode-context'){ return -1 }
  $st=[string]$t.status
  if($st -like 'blocked*' -or $st -like 'disabled*' -or $st -like 'not-purchased*' -or $st -like 'expired*'){ return 2 }
  $k=$lineKey[$id]
  if(-not $k){ if($id -eq 'openai-gemini'){ $k='openai/gemini' } else { $k=$id } }
  if($kmap -and $kmap.ContainsKey($k) -and ([string]$kmap[$k].auth -ne 'ok')){ return 2 }
  if(-not (Line-Ok $id $lmap)){ return 1 }
  return 0
}

# 线路行右侧追加「探活延迟 + 模型数」详情（各分支都在天数/额度之后调用）
function Add-LineDetail([string]$id,[string]$right,[int]$modelCount,$map){
  if($id -eq 'zcode-context'){ return $right }
  # 2026-12-06 排版重整: 右列只留状态短语+型数, 探活毫秒/通断细节下沉到悬停提示
  $k=$lineKey[$id]
  if($k -and $map -and $map.ContainsKey($k)){
    $ln=$map[$k]
    if(-not [bool]$ln.ok){ $right = $right + '·断' }   # 判死才标注; 通的不再拼毫秒
  }
  if($modelCount -gt 0 -and $id -ne 'opencode-zen-builtin'){ $right += ('·{0}型' -f $modelCount) }
  return $right
}

function Build-Rows{
  [void](Update-ZCodeContext)   # 每次重建前刷新 ZCode 上下文数据（源文件未变则秒过）
[void](Update-AutoClawCreditsCore)   # 2026-12-12: 从 AutoClaw model-token-usage.log 采集模型名/积分/会话 token（源未变则秒过）
  foreach($r in $script:rowCtl){ try{ $r.Dispose() }catch{} }
  $script:rowCtl = @()
  $script:provIds = @()
  $script:removedBuf = @()
  if($null -eq $script:showRemoved){ $script:showRemoved = $false }
  $script:bzRowY = -1
  $script:bzDone = $false
  $script:dsRowY = -1

  $script:selLine = ''
  try{ $sl0 = Read-Utf8Json (Join-Path $TOKDIR 'selected-line.json'); if($sl0 -and $sl0.line){ $script:selLine = [string]$sl0.line } }catch{}
  $tok   = Read-Utf8Json $TOKJSON
  $lines = Read-Utf8Json $LINEJSON
  $keys  = Read-Utf8Json $KEYJSON
  $keyMap=@{}
  if($keys -and $keys.keys){ foreach($k in $keys.keys){ $keyMap[$k.name]=$k } }
  $lineMap=@{}
  if($lines -and $lines.lines){ foreach($p in $lines.lines.PSObject.Properties){ $lineMap[$p.Name]=$p.Value } }
  [void](Save-ProbeSnapshot $lines)   # v1.9: 探活轮次快照(FREE-LINES mtime 变化才追加, 探活历史持久化)

  $y = 0
  $now = [DateTimeOffset]::Now
  $n = 0
  if($tok -and $tok.tokens){
    $items = @()
    foreach($t in $tok.tokens){
      if($t.id -eq 'scnet-token-plan'){ continue }
      if($t.status -like 'removed*'){ $script:removedBuf += $t; continue }
      $items += $t
    }
    $rankMap = @{}
    $ri = 0
    if($lines.recommended_order){ foreach($ro in @($lines.recommended_order)){ if(-not $rankMap.ContainsKey([string]$ro)){ $rankMap[[string]$ro] = $ri; $ri++ } } }
    if($script:sortMode -eq 'auto'){
      $items = @($items | Sort-Object -Property @{Expression={ Row-Sink $_ $lineMap $keyMap }}, @{Expression={ -(Line-Ok $_.id $lineMap) }} , @{Expression={ Line-Lat $_.id $lineMap }})
    }else{
      $items = @($items | Sort-Object -Property @{Expression={ Row-Sink $_ $lineMap $keyMap }}, @{Expression={ Line-Rank $_.id $rankMap }})
    }
    $script:recLines = @()
    # [2026-12-13 面板重做 / 用户口径「保持 6 个红线左右」] 主条只显示前 maxRows 条(缺省 6),
    # 超出的线进底部明细面板「更多线路」段, 主条高度可控、椭圆不被挤压。
    $maxRows = [int]$script:cfg.maxRows
    if($maxRows -lt 3){ $maxRows = 3 }
    $script:overflowBuf = @()
    if($items.Count -gt $maxRows){
      $script:overflowBuf = @($items[$maxRows..($items.Count-1)])
      $items = @($items[0..($maxRows-1)])
    }
    foreach($t in $items){
      $nm = $shortNames[$t.id]; if(-not $nm){ $nm = $t.id }
      $tip = [string]$t.provider
      if($t.expiry_rule){ $tip += "`n" + $t.expiry_rule }
      if($t.quota_official){ $tip += "`n" + $t.quota_official }
      if($t.verified_at){ $tip += "`n实测: " + $t.verified_at }

      $dot=$C.gray; $fill=$C.gray; $frac=1.0; $right=''
      # 本行用于「警戒值归一化」的指标值(天/元/积分)与默认警戒值
      $metric=$null; $warnDef=$null; $warnLock=$false
      # 模型明细 + 探活汇总(提前算): 全部探活失败时不再冒充「长期免费」
      $mdl = @()
      if($t.model_details){ $mdl = @($t.model_details) }
      elseif($t.models){ foreach($m in @($t.models)){ $mdl += [pscustomobject]@{ name=[string]$m; tier='?'; usable=$true; quota=$null; note='' } } }
      $probeAll = @($mdl | Where-Object { $_.probe -and $_.probe.at })
      $probeOkCnt = @($probeAll | Where-Object { $_.probe.ok }).Count
      $allProbeRed = ($probeAll.Count -gt 0 -and $probeOkCnt -eq 0)

      $authCode = ''
      if($keyMap.ContainsKey($t.id) -and $keyMap[$t.id].auth){ $authCode = [string]$keyMap[$t.id].auth }
      $authOk = -not ($authCode -eq '401' -or $authCode -eq '402' -or $authCode -eq '403')

      if($t.id -eq 'deepseek-official'){
        $bal = $null
        if($keyMap.ContainsKey('deepseek-official') -and $keyMap['deepseek-official'].balance -match '(-?[\d.]+)'){ $bal=[double]$Matches[1] }
        $metric=$bal; $warnDef=5
        if($bal -ne $null -and $bal -lt 0){
          $right = ('余额 ¥{0}' -f $bal); $dot=$C.red; $fill=$C.red; $frac=0.04
          $tip += "`n充值 >= ¥0.04 原 key 即恢复 (GET /user/balance 200)"
        }else{
          if($bal -ne $null -and $bal -gt 0){ $right = ('余额 ¥{0}' -f $bal) } else { $right='可充值后用' }
          $dot=$C.green; $fill=$C.green
        }
      }
      elseif($t.id -eq 'groq' -or $t.id -eq 'openai-gemini'){
        $right='代理禁用中'; $dot=$C.gray; $fill=$C.gray; $frac=0.5
        $tip += "`nClash 127.0.0.1:7790 节点修复后从 disabled_providers 移除即恢复"
      }
      elseif($t.id -eq 'scnet-maas'){
        $right='待建通用key'; $dot=$C.yellow; $fill=$C.yellow; $frac=0.5
        $tip += "`n控制台-模型API-API Key管理 创建 sk- 通用 key (AK/SK 不是模型 key)"
      }
      elseif($t.id -eq 'apinex'){
        $right='需充值解锁'; $dot=$C.gray; $fill=$C.gray; $frac=0.3
        $tip += "`n402: 单次充值 >= $5 解锁每日2500万 free tokens(永久); 未充值前不可用"
      }
      elseif($t.id -eq 'free-amd'){
        $tomorrow = [DateTime]::Today.AddDays(1)
        $remH = ($tomorrow - [DateTime]::Now).TotalHours
        $frac = [Math]::Max(0.03, [Math]::Min(1.0, $remH/24))
        $metric = $remH/24.0; $warnDef = 0.25
        $right = ('{0}h后重置' -f [int]$remH)
        $ok = $true; if($lineMap.ContainsKey('amd') -and -not $lineMap['amd'].ok){ $ok=$false }
        if($ok){ $dot=$C.green; $fill=$C.green } else { $dot=$C.yellow; $fill=$C.yellow; $right='探活失败·'+$right }
        $tip += "`n每日 1 积分仅够最小探测, 编码活优先其他免费线"
      }
      elseif($t.id -eq 'baizhi'){
        $cr = $null
        $co = Read-Utf8Json $CREDITJSON
        if($co -and $null -ne $co.remaining){ $cr = [double]$co.remaining }
        elseif($t.credits -and $null -ne $t.credits.remaining){ $cr = [double]$t.credits.remaining }
        $metric=$cr; $warnDef=50
        $dot=$C.green; $fill=$C.green
        if($cr -ne $null){ $right = [string]([decimal]$cr) } else { $right = '积分计费' }
        $bs = Read-Utf8Json (Join-Path $TOKDIR 'baizhi-daily-claim.json')
        if($bs -and $bs.date -eq (Get-Date -Format 'yyyy-MM-dd') -and $bs.ok){ $right = '✓ ' + [string]([decimal]$cr); $script:bzDone=$true }
        else{ $dot=$C.yellow; $fill=$C.yellow; $warnLock=$true }   # 未领积分保持橙色, 不被警戒值改绿
        $tip += "`n积分余额只在控制台 baizhi.cloud/console/apps 可见（API key 查不到，需登录态）"
        $tip += "`n行右侧橙色按钮可领100积分（可能弹验证码）; 右键菜单亦有入口"
      }
      elseif($t.id -eq 'zhipu'){
        $right='免费档可用'; $dot=$C.green; $fill=$C.green
        $tip += "`n付费模型 4.5-air/4.6v 资源包已用完(429/1113); 按次包剩 18/99, 12-20 到期"
      }
      elseif($t.id -eq 'zcode-context'){
        # ZCode 会话上下文容量（数据由 Update-ZCodeContext 从 rollout 解析）
        $zc = Read-Utf8Json (Join-Path $TOKDIR 'zcode-context.json')
        if($zc -and $zc.used){
          $used=[double]$zc.used; $win=[double]$zc.window
          if($win -le 0){ $win=1 }
          $frac=[Math]::Max(0.02,[Math]::Min(1.0,$used/$win))
          $cacheRate=0
          if($used -gt 0 -and $zc.cache){ $cacheRate=[int][Math]::Round(100.0*([double]$zc.cache)/$used) }
          $fk = { param($n) if($n -ge 1000000){ '{0:N1}M' -f ($n/1000000.0) } elseif($n -ge 1000){ '{0:N0}K' -f ($n/1000.0) } else { [string][int64]$n } }
          $right = ('{0}/{1}·缓存{2}%' -f (& $fk $used), (& $fk $win), $cacheRate)
          if($frac -lt 0.5){ $dot=$C.green; $fill=$C.green }
          elseif($frac -lt 0.8){ $dot=$C.yellow; $fill=$C.yellow }
          else{ $dot=$C.red; $fill=$C.red }
          $tip += "`n模型 $($zc.model) · 消息 $($zc.msgCount) 条"
          $tip += "`n输入 $($zc.used) · 缓存读 $($zc.cache) · 输出 $($zc.output)（最近一次调用）"
          $tip += "`n来源 ~/.zcode/cli/rollout/$($zc.file) · 随额度条自动刷新"
        } else {
          $right='等待模型调用'; $dot=$C.gray; $fill=$C.gray; $frac=0.05
          $tip += "`nZCode 产生模型调用后自动显示（rollout/model-io-*.jsonl）"
        }
      }
      elseif($t.expires_at){
        $exp = [DateTimeOffset]::Parse($t.expires_at, [Globalization.CultureInfo]::InvariantCulture)
        $rem = $exp - $now
        if($rem.TotalSeconds -le 0){
          $right='已到期·待巡检清'; $dot=$C.red; $fill=$C.red; $frac=0.03
        }else{
          $st = $now
          if($winStart.ContainsKey($t.id)){ $st = $winStart[$t.id] }
          $tot = ($exp - $st).TotalSeconds
          if($tot -le 0){ $tot = 1 }
          $frac = [Math]::Max(0.03, [Math]::Min(1.0, $rem.TotalSeconds/$tot))
          $metric = $rem.TotalDays; $warnDef = 3
          $d = [int][Math]::Floor($rem.TotalDays); $h = $rem.Hours
          if($d -ge 1){ $right = ('剩{0}天' -f $d) } else { $right = ('剩{0}h' -f $h) }
          # 四色标准: 红=已到期/故障; 黄=预警(<=2天 或 <=30%); 绿=正常; 灰=停用
          if($rem.TotalDays -lt 0){ $dot=$C.red; $fill=$C.red }
          elseif($rem.TotalDays -lt 2 -or $frac -le 0.3){ $dot=$C.yellow; $fill=$C.yellow }
          else{ $dot=$C.green; $fill=$C.green }
        }
        $lk = $null
        if($t.id -eq 'qiniu-conatus' -and $lineMap.ContainsKey('qiniu')){ $lk=$lineMap['qiniu'] }
        if($t.id -eq 'moma-deepseek'  -and $lineMap.ContainsKey('moma')){ $lk=$lineMap['moma'] }
        if($lk -and -not $lk.ok){ $right='上游断·'+$right; if($dot -eq $C.green){ $dot=$C.yellow; $fill=$C.yellow }; $warnLock=$true }  # 判死线路不许被时限归一化刷回绿
        if($t.id -eq 'scnet-tokenplan' -and $keyMap.ContainsKey('scnet-tokenplan') -and $keyMap['scnet-tokenplan'].auth -ne 'ok'){
          $right='key异常'; $dot=$C.red; $fill=$C.red
        }
      }
      else{
        if($allProbeRed){
          # 检查全红: 台账/网页写着长期免费, 但所有模型实测均失败 -> 不冒充可用, 灰显「不可用」
          $right='不可用'; $dot=$C.gray; $fill=$C.gray; $frac=0.04
          $tip += ("`n网页/台账标注「长期免费」, 但 {0} 个模型实测全部失败(全红) -> 按「不可用」显示" -f $probeAll.Count)
        }
        elseif($t.id -eq 'opencode-zen-builtin'){
          # 官方入口通道: 只能用 `opencode run` 探活(HTTP 带 key 必 429), 结果写在台账 probe 里
          # 不再借用 magpie 网关的状态——那是另一条结构性走不通的转发线
          $zd  = @($t.model_details)
          $zpr = @($zd | ForEach-Object { $_.probe } | Where-Object { $_ })
          if($zpr.Count -gt 0){
            $zok = @($zpr | Where-Object { $_.ok }).Count
            $right = ('{0}/{1} 可用' -f $zok, $zd.Count)
            if($zok -eq 0){ $dot=$C.red; $fill=$C.red }
            elseif($zok -lt $zd.Count){ $dot=$C.yellow; $fill=$C.yellow }
          }
        }
        else{
          $lkN = $t.id
          if($lineMap.ContainsKey($lkN) -and -not $lineMap[$lkN].ok){
            $right='探活失败'; $dot=$C.yellow; $fill=$C.yellow; $warnLock=$true   # 同上: 判死优先于时限
          }
        }
      }
      # 全部分支统一补详情: 天数/额度 之后仍保留探活延迟与模型数
      $right = Add-LineDetail $t.id $right ($mdl.Count) $lineMap
      # 按警戒值归一化长条: 剩余/警戒值 满格; 低于警戒值 -> 按比例缩短并变红
      if($null -ne $metric -and $null -ne $warnDef){
        $wv = if($script:warnMap.ContainsKey([string]$t.id)){ [double]$script:warnMap[[string]$t.id] } else { [double]$warnDef }
        if($wv -gt 0){
          $mv = [double]$metric
          $frac = [Math]::Max(0.02, [Math]::Min(1.0, $mv/$wv))
          if(-not $warnLock){
            if($mv -ge $wv){ $dot=$C.green; $fill=$C.green } else { $dot=$C.yellow; $fill=$C.yellow }
          }
          $tip += ("`n警戒值 {0}（剩余低于它会变黄条）" -f $wv)
        }
      }
      if(-not $authOk){
        $dot=$C.red; $fill=$C.red
        if($t.id -eq 'deepseek-official'){ $right=$right+'·key'+$authCode }   # DS 行: 余额与 402 并显
        else{ $right=('key ' + $authCode) }
      }

      $provOk = ($t.status -eq 'active')
      # allProbeRed 时不在这里改红: 行按用户要求灰显「不可用」, 模型行才全红
      if($provOk -and $mdl.Count -gt 0 -and -not $allProbeRed){
        $anyOk = $false
        foreach($m in $mdl){
          $u = $true
          if($null -ne $m.usable){ $u = [bool]$m.usable }
          if($u){ $anyOk = $true; break }
        }
        if(-not $anyOk){ $dot=$C.red; $fill=$C.red; $frac=0.04; $right='全部不可用' }
      }

      $exp = [bool]$script:expanded[$t.id]
      $script:provIds += $t.id
      if($script:selLine -and $t.id -eq $script:selLine){ $right = '✓ 当前 · ' + $right }

      $script:recLines += [pscustomobject]@{ id=[string]$t.id; line=[string]$lineKey[$t.id]; name=[string]$nm; ok=(($dot -eq $C.green) -and $authOk -and $provOk); dot=$dot; right=$right }   # v1.9: dot/right 供 AIR-Sora 延伸抽屉同源渲染
      New-ProviderRow $t.id $nm $right $frac $dot $fill $tip $y ($mdl.Count -gt 0) $exp $C.rowBrd
      if($t.id -eq 'baizhi'){
        $script:bzRowY = $y
        foreach($cl in $script:rowCtl[-1].Controls){
          if($cl -is [System.Windows.Forms.Label] -and $cl.Width -ge 100 -and $cl.TextAlign -eq 'MiddleRight'){
            $cl.Location = New-Object Drawing.Point(194,6); $cl.Size = New-Object Drawing.Size(133,20)   # 给行末「领取」按钮让位（385 宽: 缩至 327, 按钮区 331 起）
          }
        }
      }
      if($t.id -eq 'deepseek-official'){
        $script:dsRowY = $y
        foreach($cl in $script:rowCtl[-1].Controls){
          if($cl -is [System.Windows.Forms.Label] -and $cl.Width -ge 100 -and $cl.TextAlign -eq 'MiddleRight'){
            $cl.Location = New-Object Drawing.Point(194,6); $cl.Size = New-Object Drawing.Size(133,20)   # 给行末「充值」按钮让位（385 宽: 缩至 327, 按钮区 331 起）
          }
        }
      }
      $y += $ROWH + $GAP

      if($exp -and $mdl.Count -gt 0){
        foreach($m in $mdl){
          $usable = $provOk
          if($null -ne $m.usable){ $usable = $usable -and [bool]$m.usable }
          if($allProbeRed){ $usable = $false }   # 全红: 模型行一律按不可用(红)显示
          if(-not $usable){ continue }   # [2026-12-07 合并] 展开时只列可用模型, 不可用/已用完/不启用不再单行占位 → 模型列表瘦身
          $q = $m.quota
          $mfrac=1.0; $mfill=$C.green; $mright='共享池'; $mrc=$C.dim
          if(-not $usable){
            $mrc=$C.gray; $mfill=$C.gray; $mfrac=0.02
            if($q -and $null -ne $q.total -and [double]$q.total -gt 0 -and [double]$q.remaining -le 0){
              $mright='已用完'; $mfill=$C.red; $mrc=$C.red
            }
            elseif($m.probe -and -not [bool]$m.probe.ok){
              $mright='不可用'; $mfill=$C.red; $mrc=$C.red
            }
            else{
              $mright='不启用'
            }
          }
          elseif($q -and [string]$q.unit -eq 'credits'){
            $mright='积分'; $mfrac=1.0; $mfill=$C.green
          }
          elseif($q -and [string]$q.unit -eq 'free'){
            $mright='免费'; $mfrac=1.0; $mfill=$C.green
          }
          elseif($q -and $null -ne $q.total -and [double]$q.total -gt 0){
            $remN = 0.0
            if($null -ne $q.remaining){ $remN = [double]$q.remaining }
            $mfrac = [Math]::Max(0.02, [Math]::Min(1.0, $remN/[double]$q.total))
            if($remN -le 0){ $mright='已用完'; $mfill=$C.red; $mfrac=0.02 }
            else{
              $mright = '剩' + (Format-Num $remN)
              if($mfrac -le 0.12){ $mfill=$C.red } elseif($mfrac -le 0.3){ $mfill=$C.yellow }
            }
          }
          $script:mdlOriginId = [string]$t.id
          $mtip = [string]$m.name
          if($m.tier){ $mtip += "`n档位: $($m.tier)" }
          if($m.note){ $mtip += "`n$($m.note)" }
          if($m.probe -and $m.probe.at){
            if($m.probe.ok){ $mtip += "`n探活: $($m.probe.at) OK $($m.probe.ms)ms" }
            else { $mtip += "`n探活: $($m.probe.at) 失败 [$($m.probe.status)] $($m.probe.error)" }
          }
          if(-not $provOk){ $mtip += "`n线路状态: $($t.status)" }
          New-ModelRow ([string]$m.name) $mright $mfrac $mfill $mtip $y $usable $mrc $C.mrowBrd ([string]$t.id) ([string]$m.name)
          $y += $MODELH + 2
        }
      }
      $n++
    }
  }

  # 自定义服务商接入（手写设置接口）
  $cust = Read-CustomProviders
  if($cust -and $cust.Count -gt 0){
    foreach($cp in $cust){
      try{
        $cid = 'custom:' + [string]$cp.id
        $cname = [string]$cp.name
        $cright = '自定义接入'
        $ctip = 'Base: ' + [string]$cp.base_url
        $ck = ''
        if($cp.key_env){ $ck = [string]$cp.key_env }
        if($ck -ne ''){
          $kv = [Environment]::GetEnvironmentVariable($ck)
          if($kv){ $ctip += "`nKey 环境变量 $ck : 已设置" } else { $ctip += "`nKey 环境变量 $ck : 未设置"; $cright='缺key' }
        }else{ $ctip += '`n未配置 Key 环境变量' }
        $cdot=$C.green; $cfill=$C.green; $cfrac=0.6
        if($cright -eq '缺key'){ $cdot=$C.yellow; $cfill=$C.yellow }
        if($cp.note){ $ctip += "`n" + [string]$cp.note }
        $mdl=@()
        if($cp.models){ foreach($m in @($cp.models)){ $mdl += [pscustomobject]@{ name=[string]$m; tier='自定义'; usable=$true; quota=$null; note='' } } }
        $cexp = [bool]$script:expanded[$cid]
        $script:provIds += $cid
        New-ProviderRow $cid $cname $cright $cfrac $cdot $cfill $ctip $y ($mdl.Count -gt 0) $cexp $C.rowBrd
        $y += $ROWH + $GAP
        if($cexp -and $mdl.Count -gt 0){
          foreach($mm in $mdl){
            $script:mdlOriginId = [string]$cid
            New-ModelRow ([string]$mm.name) '—' 0.0 $C.gray $ctip $y $true $C.dim $C.mrowBrd ([string]$cp.id) ([string]$mm.name)
            $y += $MODELH + 2
          }
        }
        $n++
      }catch{
        Write-Log ('自定义接入渲染失败 id=' + [string]$cp.id + ' :: ' + $_.Exception.Message)
      }
    }
  }

  # [2026-12-13 面板重做] 已移除/断线/需付费线路不再垫在额度条里(用户口径: 收起时只留 6 条左右),
  # 这些移到「面板」底部明细「断线/需付费」段, 是否显示由设置 showDead 控制; 这里只在主条末行放提示。
  if(@($script:removedBuf).Count -gt 0){
    $script:recLines += [pscustomobject]@{ id='__removed__'; line=''; name=('已移除 ' + @($script:removedBuf).Count + ' 条'); ok=$false; dot=$C.gray; right='点「面板」查看' }
    $rmTip = '这些线路已在 TOKENS.json 标记为 removed (断线/到期/需付费), 明细在「面板」底部; 续费/修复后去掉 removed 标记即恢复显示'
    New-ProviderRow '__removed__' ('断线/需付费 ' + @($script:removedBuf).Count + ' 条') '点面板查看' 0.0 $C.gray $C.gray $rmTip $y $false $false $C.rowBrd
    $y += $ROWH + $GAP
  }
  if(@($script:overflowBuf).Count -gt 0){
    $moreTip = '超出设置显示条数(' + [string][int]$script:cfg.maxRows + '): ' + ((@($script:overflowBuf) | ForEach-Object { [string]$_.id }) -join ', ') + $script:NL + '点「面板」在底部明细查看, 右键设置可改条数'
    New-ProviderRow '__more__' ('还有 ' + @($script:overflowBuf).Count + ' 条') '点面板查看' 0.0 $C.gray $C.gray $moreTip $y $false $false $C.rowBrd
    $y += $ROWH + $GAP
  }

  # [2026-12-06 建 / 2026-12-12 修] AutoClaw 当前模型 + 会话 tokens 行
  # 旧版只看 balance：缓存过期、为空或 JSON 带 BOM 解析失败时整行消失。
  # 新版只要有采集结果就显示；积分拿不到显示「积分待同步」，不再整行消失。
  $acFile = Join-Path $TOKDIR 'autoclaw-credits.json'
  $ac = Read-Utf8Json $acFile
  if($ac){
    try{
      $acModel = if($ac.model){ @([string]$ac.model)[0].Trim() } else { 'Auto' }   # 2026-12-13 修: model 字段若是数组，"$acModel·..." 会退化成 Object[] 相加报 op_Addition
      $acBal = $null
      if($null -ne $ac.balance -and "$($ac.balance)" -ne ''){ $acBal = [double]$ac.balance }
      $acModelStr = @($acModel)[0]
      $acRight = if($acBal -ne $null){ "$acModelStr·$([int]$acBal)积分" } else { "$acModelStr·积分待同步(缓存过期)" }
      $acFrac = if($acBal -ne $null){ [Math]::Max(0.02, [Math]::Min(1.0, $acBal/1000.0)) } else { 1.0 }
      $acFill = $C.green
      if($acBal -ne $null -and $acBal -le 100){ $acFill = $C.yellow }
      if($acBal -ne $null -and $acBal -le 30){ $acFill = $C.red }
      if($acBal -eq $null){ $acFill = $C.gray }
      $script:mdlOriginId = 'autoclaw'
      $acDot = [Drawing.Color]::FromArgb(186,140,255)   # AutoClaw 专属紫点
      $acSess = if($null -ne $ac.sessionTokens){ [int64]$ac.sessionTokens } else { 0 }
      $acTip = "AutoClaw 当前线路"
      if($ac.provider){ $acTip += "`n模型: $acModel ($($ac.provider))" } else { $acTip += "`n模型: $acModel" }
      if($acBal -ne $null){
        if($ac.balanceUpdated){ $acTip += "`n会话积分: $([int]$acBal) (缓存更新 $($ac.balanceUpdated))" } else { $acTip += "`n会话积分: $([int]$acBal)" }
      } else {
        $acTip += "`n会话积分: 未同步 (积分只在云端，自动采集抓不到；在 AutoClaw 顶部栏看到数值后写回 autoclaw-credits.json 的 balance 字段即可)"
      }
      $acTip += "`n本会话 tokens: $($acSess.ToString('N0')) · 消息 $($ac.msgItems) 条"
      if($null -ne $ac.todayTokens){ $acTip += "`n今日 tokens: $(([int64]$ac.todayTokens).ToString('N0')) · 调用 $($ac.todayCalls) 次" }
      $acTip += "`n最近一次调用: $($ac.lastAt)"
      $acTip += "`n采集: $($ac.updated) (数据源 model-token-usage.log，自动刷新)"
      $script:provIds += 'autoclaw'
      New-ProviderRow 'autoclaw' 'AutoClaw' $acRight $acFrac $acDot $acFill $acTip $y $false $false $C.rowBrd
      $n++   # 2026-12-12: AutoClaw 行原本漏计数，导致标题「N 条线」比实际少 1
      $script:recLines += [pscustomobject]@{ id='autoclaw'; line='autoclaw'; name='AutoClaw'; ok=$true; dot=$acDot; right=$acRight }
      $y += $ROWH + $GAP
    }catch{ Write-Log ('autoclaw row failed: ' + $_.Exception.Message + ' @ ' + $_.InvocationInfo.ScriptLineNumber) }
  }
  $contentH = [Math]::Max(0, $y)
  $wa = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
  $maxH = [Math]::Max(200, $wa.Height - 80)
  # v2.0: 侧边栏向左展开, 列表不再纵向下移（drawerExtra 已废除）; 窗体高度只由内容决定
  # [2026-11-30 整合令] 展开态窗体高度取「内容高 与 工作台高 SBH」的较大者，底部锚定上长
  if($script:drawerOpen){ $f.Height = [int][Math]::Min([Math]::Max(($HDR + $contentH + 10), $script:SBH), $maxH) }
  else{ $f.Height = [int][Math]::Min(($HDR + $contentH + 10), $maxH) }
  $list.Size = New-Object Drawing.Size($W, ($f.Height - $HDR))
  $list.AutoScrollMinSize = New-Object Drawing.Size(0, ($contentH + 6))
  # [2026-12-13 面板重做] 展开态 = 底部明细面板(同宽同左缘向下长), 主条始终在窗口顶部原位
  if($script:panelOpen){
    $f.Location = New-Object Drawing.Point(($wa.Right - $W - 8), $f.Top)
    $title.Location  = New-Object Drawing.Point(12, 9)
    $sub.Size        = New-Object Drawing.Size(212, 20)
    $sub.Location    = New-Object Drawing.Point(([int]$W - 104 - 6 - 212), 11)
    # 2026-12-14: webBtn 已移除
    $hdrBtn.Location = New-Object Drawing.Point(([int]$W - 104), 8)
    $list.Location   = New-Object Drawing.Point(0, $HDR)
    try{ [void](Update-MeterPanel) }catch{}
    Set-PanelGeometry
  }else{
    $f.Location = New-Object Drawing.Point(($wa.Right - $W - 8), ($wa.Bottom - $f.Height - 8))
        # [2026-12-13 面板重做] 收起态标题栏三段式: 标题(12..112) / 副标(中段右对齐) / 「▾ 面板」按钮(右端), 互不重叠
    $title.Location  = New-Object Drawing.Point(12, 9)
    $sub.Size        = New-Object Drawing.Size(212, 20)
    $sub.Location    = New-Object Drawing.Point(([int]$W - 104 - 6 - 212), 11)
    # 2026-12-14: webBtn 已移除
    $hdrBtn.Location = New-Object Drawing.Point(([int]$W - 104), 8)
    $list.Location   = New-Object Drawing.Point(0, $HDR)
  }
  $sub.Text = ('{0} 条线 · {1}' -f $n, [DateTime]::Now.ToString('HH:mm'))
  if($script:bzBtn){
    $script:bzBtn.Text = if((Get-BaizhiDailyText) -eq '待验证'){ '验证' }else{ '领取' }
    if(($script:bzRowY -ge 0) -and (-not $script:bzDone)){
      $script:bzBtn.Location = New-Object Drawing.Point(($ROWX+$ROWW-42), ($script:bzRowY+6))
      if($script:bzBtn.Parent -ne $list){ $list.Controls.Add($script:bzBtn) }
      $script:bzBtn.Visible = $true
      $script:bzBtn.BringToFront()
      $tipTip.SetToolTip($script:bzBtn,'百智云每日领积分：点一下领 100（可能弹验证码）')
    }else{
      $script:bzBtn.Visible = $false
    }
  }
  if($script:dsBtn){
    if($script:dsRowY -ge 0){
      $script:dsBtn.Location = New-Object Drawing.Point(($ROWX+$ROWW-42), ($script:dsRowY+6))   # 行末右缘, 文字栏(至308)之后
      if($script:dsBtn.Parent -ne $list){ $list.Controls.Add($script:dsBtn) }
      $script:dsBtn.Visible = $true
      $script:dsBtn.BringToFront()
      $tipTip.SetToolTip($script:dsBtn,'打开 DeepSeek 平台用量/充值页 platform.deepseek.com/usage')
    }else{
      $script:dsBtn.Visible = $false
    }
  }
  try{
    $sl = Read-Utf8Json (Join-Path $TOKDIR 'selected-line.json')
    if($sl -and $sl.opencode_model){
      $script:curModel = $sl.opencode_model
      if($script:i11){ $script:i11.Text = '当前线路: ' + $script:curModel }
    }
  }catch{}
  Write-Recommendation
  # v1.9: 独立异常提醒窗已取消(并入 AIR-Sora 延伸抽屉, 数据同源); 收起时由标题按钮变色承担提醒
  Set-HdrBtnAlert
  if($script:drawerOpen){ try{ Update-DrawerRows }catch{ Write-Log ('drawer rows failed: ' + $_.Exception.Message) } }
  return $n
}

$cm = New-Object System.Windows.Forms.ContextMenuStrip
$i1=$cm.Items.Add('立即刷新');        $i1.Add_Click({ [void](Build-Rows) })
$iAs=$cm.Items.Add('AIR-Sora 工作台'); $iAs.Add_Click({ Open-AirSoraWorkbench })   # 2026-12-06: 优先本机 5181, 兼容 8643, LAN 仅作回退
$iMap=$cm.Items.Add('任务星图');       $iMap.Add_Click({ try{ Start-Process 'http://127.0.0.1:8770/tasks'; Write-Log 'menu: open task map' }catch{} })
$i2=$cm.Items.Add('置顶 开/关');      $i2.Add_Click({ $f.TopMost = -not $f.TopMost })
$iR=$cm.Items.Add('面板底部显示断线/需付费线路 开/关'); $iR.Add_Click({ $script:cfg.showDead = -not [bool]$script:cfg.showDead; Save-MeterCfg; [void](Build-Rows); if($script:panelOpen){ [void](Update-MeterPanel) } })
# 2026-12-13: 面板高度占比快捷调整（屏幕工作区百分比）
# 2026-12-14 修: PS5.1 下 ToolStripMenuItem.DropDownItems.Add 抛 NotSupportedException,
#   改为「点一次循环切档 40→50→60→70→80→40」, 不用子菜单。
$iH = $cm.Items.Add('面板高度占比：点击切换 (40/50/60/70/80%)')
$iH.Add_Click({
  $seq = @(40,50,60,70,80)
  $cur = [int]$script:cfg.heightPct
  $idx = [Array]::IndexOf($seq, $cur)
  if($idx -lt 0){ $idx = 0 } else { $idx = ($idx + 1) % $seq.Count }
  $script:cfg.heightPct = $seq[$idx]
  Save-MeterCfg
  try{ [void](Build-Rows) }catch{}
  try{ if($script:panelOpen){ [void](Update-MeterPanel); Set-PanelGeometry } }catch{}
  Write-Log ('heightPct -> ' + $script:cfg.heightPct)
})
$i5=$cm.Items.Add('全部展开');        $i5.Add_Click({ foreach($id in $script:provIds){ $script:expanded[$id]=$true }; [void](Build-Rows) })
$i6=$cm.Items.Add('全部收起');        $i6.Add_Click({ $script:expanded=@{}; [void](Build-Rows) })
$i9=$cm.Items.Add('⚙ 设置（手写接入）…'); $i9.Add_Click({ Show-SettingsForm })
$iO=$cm.Items.Add('模型由来（全部模型的出处/额度说明）'); $iO.Add_Click({ try{ Start-Process ('file:///' + (Join-Path $base 'models-origin.md').Replace('\','/')); Write-Log 'menu: open models-origin.md' }catch{} })   # 2026-12-13 用途: 集中查看所有模型由来
$i3=$cm.Items.Add('打开台账目录');    $i3.Add_Click({ Start-Process explorer.exe $TOKDIR })
# 2026-12-07: 软件清理工具入口 (CleanupTool.ps1, 扫描/隔离/还原; 方案四=卸载但保留)
$iCl=$cm.Items.Add('🧹 软件清理（扫描/卸载）…')
$iCl.Add_Click({
  $ct = Join-Path $base 'CleanupTool.ps1'
  if(Test-Path $ct){
    try{
      $psi = New-Object Diagnostics.ProcessStartInfo 'powershell'; $psi.Arguments = '-NoProfile -ExecutionPolicy Bypass -STA -File ' + [char]34 + $ct + [char]34; $psi.UseShellExecute = $true; [void][Diagnostics.Process]::Start($psi)
      Write-Log 'menu: cleanup tool opened'
    }catch{ Write-Log ('cleanup tool failed: ' + $_.Exception.Message) }
  } else {
    [void][Windows.Forms.MessageBox]::Show("未找到 CleanupTool.ps1`r`n预期位置: $ct", '软件清理')
  }
})
$i7=$cm.Items.Add('复制推荐可用线路'); $i7.Add_Click({ try{ [Windows.Forms.Clipboard]::SetText((Get-Content (Join-Path $TOKDIR 'recommended-line.json') -Raw)) }catch{} })
$i8=$cm.Items.Add('排序: 推荐序/自动'); $i8.Add_Click({ if($script:sortMode -eq 'auto'){ $script:sortMode='recommend' }else{ $script:sortMode='auto' }; [void](Build-Rows) })
$i8b=$cm.Items.Add('警戒值配置（warn.json）'); $i8b.Add_Click({ try{ Start-Process notepad $WARNJSON }catch{} })
$i10=$cm.Items.Add('设置百智云积分…')
$i10.Add_Click({
  $df = New-Object System.Windows.Forms.Form
  $df.Text='百智云积分'; $df.FormBorderStyle='FixedDialog'; $df.StartPosition='CenterScreen'
  $df.Size=New-Object Drawing.Size(266,146); $df.TopMost=$true
  $lb = New-Object System.Windows.Forms.Label
  $lb.Text='当前积分'; $lb.AutoSize=$true; $lb.Location=New-Object Drawing.Point(16,22)
  $nu = New-Object System.Windows.Forms.NumericUpDown
  $nu.Minimum=0; $nu.Maximum=1000000; $nu.Location=New-Object Drawing.Point(96,18)
  $nu.Size=New-Object Drawing.Size(130,24)
  $cur = 0
  $co = Read-Utf8Json $CREDITJSON
  if($co -and $null -ne $co.remaining){ $cur = [int]$co.remaining }
  elseif($tok -and $tok.tokens){
    $bz = @($tok.tokens | Where-Object { $_.id -eq 'baizhi' })[0]
    if($bz -and $bz.credits -and $null -ne $bz.credits.remaining){ $cur = [int]$bz.credits.remaining }
  }
  if($cur -ge 0 -and $cur -le 1000000){ $nu.Value = [decimal]$cur }
  $ok = New-Object System.Windows.Forms.Button
  $ok.Text='保存'; $ok.Size=New-Object Drawing.Size(72,28); $ok.Location=New-Object Drawing.Point(50,68)
  $ok.Add_Click({
    $obj = @{ remaining = [int]$nu.Value; checked_at = [DateTimeOffset]::Now.ToString('yyyy-MM-ddTHH:mm:sszzz'); source = '控件手动' }
    [IO.File]::WriteAllText($CREDITJSON, ($obj | ConvertTo-Json), (New-Object Text.UTF8Encoding($false)))
    $df.Close()
    [void](Build-Rows)
  })
  $cn = New-Object System.Windows.Forms.Button
  $cn.Text='取消'; $cn.Size=New-Object Drawing.Size(72,28); $cn.Location=New-Object Drawing.Point(140,68)
  $cn.Add_Click({ $df.Close() })
  $df.Controls.AddRange(@($lb,$nu,$ok,$cn))
  [void]$df.ShowDialog()
})
$iBz=$cm.Items.Add('百智每日领积分（点此立即领）')
$iBz.Add_Click({ [void](Invoke-BaizhiDaily -Force); [void](Build-Rows) })
$script:curModel = '—'
try{
  $sl = Read-Utf8Json (Join-Path $TOKDIR 'selected-line.json')
  if($sl -and $sl.opencode_model){ $script:curModel = $sl.opencode_model }
}catch{}
$script:i11=$cm.Items.Add(('当前线路: ' + $script:curModel))
$script:i11.Add_Click({ try{ [Windows.Forms.Clipboard]::SetText($script:curModel) }catch{} })
$i12=$cm.Items.Add('重新选择可用线路')
$i12.Add_Click({
  $lk = Read-Utf8Json (Join-Path $TOKDIR 'model-lock.json')
  if($lk -and $lk.locked){ Write-Log 'reselect skipped (locked)'; return }
  try{
    $out = & python (Join-Path $base 'select_model.py') --apply --quiet 2>&1
    Write-Log ('reselect -> ' + (($out | Out-String).Trim()))
  }catch{ Write-Log ('reselect failed: ' + $_.Exception.Message) }
  $sl = Read-Utf8Json (Join-Path $TOKDIR 'selected-line.json')
  if($sl -and $sl.opencode_model){
    $script:curModel = $sl.opencode_model
    $script:i11.Text = '当前线路: ' + $script:curModel
  }
  [void](Build-Rows)
})
$i13=$cm.Items.Add('锁定/解锁自动切换')
$i13.Add_Click({
  $lp = Join-Path $TOKDIR 'model-lock.json'
  $lk = Read-Utf8Json $lp
  $new = -not [bool]($lk -and $lk.locked)
  $obj = @{ locked = $new; at = [DateTimeOffset]::Now.ToString('yyyy-MM-ddTHH:mm:sszzz') }
  [IO.File]::WriteAllText($lp, ($obj | ConvertTo-Json), (New-Object Text.UTF8Encoding($false)))
  Write-Log ('auto-select lock=' + $new)
})
$i4=$cm.Items.Add('退出');            $i4.Add_Click({ $f.Close() })
  # ---- 2026-12-07: 执行Agent自动选择（按Agent推选）+手动选择（推荐自动）----
  $iAg=$cm.Items.Add('执行Agent · 自动选择（按Agent推选）'); $iAg.Add_Click({
    try{
      $best = 'opencode'; $bestOk = $false
      try{ if(Test-Path $ROT_STATE){ $rs = Get-Content $ROT_STATE -Raw -Encoding UTF8 | ConvertFrom-Json } }catch{ $rs = $null }
      if($rs -and $rs.executor_stats){
        foreach($p in $rs.executor_stats.PSObject.Properties){
          $ok = $false
          try{ if([int64]$p.Value.last_ok_at -gt 0){ $ok = $true } }catch{}
          if($ok){ $best = [string]$p.Name; $bestOk = $true; break }
        }
      }
      if($bestOk){
        $obj = @{ mode='auto'; agent=$best; at=[DateTimeOffset]::Now.ToString('o') }
        [IO.File]::WriteAllText((Join-Path $TOKDIR 'agent-exec.json'), ($obj | ConvertTo-Json), (New-Object Text.UTF8Encoding($false)))
        $script:agentExec = $best; Write-Log ('agent auto-select -> ' + $best)
        [void](Build-Rows)
        return
      }
      [Windows.Forms.MessageBox]::Show('当前无可用执行Agent（全部执行器离线/失败）','执行Agent') | Out-Null
    }catch{ Write-Log ('agent auto-select failed: ' + $_.Exception.Message) }
  })
  $iAgM=$cm.Items.Add('执行Agent · 手动选择…'); $iAgM.Add_Click({
    try{
      $agf = New-Object System.Windows.Forms.Form
      $agf.Text='执行Agent · 手动选择'; $agf.FormBorderStyle='FixedDialog'; $agf.StartPosition='CenterScreen'
      $agf.Size=New-Object Drawing.Size(330,200); $agf.TopMost=$true; $agf.BackColor=[Drawing.Color]::FromArgb(24,26,31); $agf.Font=New-Object Drawing.Font('Microsoft YaHei UI',(9+1.6))
      $agLb = New-Object System.Windows.Forms.Label; $agLb.Text='选择执行Agent'; $agLb.Location=New-Object Drawing.Point(12,16); $agLb.Size=New-Object Drawing.Size(150,20); $agLb.ForeColor=[Drawing.Color]::FromArgb(154,160,168); $agf.Controls.Add($agLb)
      $agCb = New-Object System.Windows.Forms.ComboBox; $agCb.DropDownStyle='DropDownList'; $agCb.Location=New-Object Drawing.Point(12,44); $agCb.Size=New-Object Drawing.Size(150,24); $agCb.BackColor=[Drawing.Color]::FromArgb(32,35,42); $agCb.ForeColor=[Drawing.Color]::FromArgb(232,232,232)
      foreach($aEnt in @('opencode','hermes','zcode','微信Agent')){ $agCb.Items.Add([string]$aEnt) }
      $agCb.SelectedIndex = 0
      $agOk = New-Object System.Windows.Forms.Button; $agOk.Text='确定'; $agOk.Location=New-Object Drawing.Point(12,92); $agOk.Size=New-Object Drawing.Size(60,26); $agOk.BackColor=[Drawing.Color]::FromArgb(61,220,132); $agOk.ForeColor=[Drawing.Color]::FromArgb(12,20,16); $agOk.FlatStyle='Flat'; $agOk.Add_Click({
        $pick = [string]$agCb.Text
        $obj = @{ mode='manual'; agent=$pick; at=[DateTimeOffset]::Now.ToString('o') }
        [IO.File]::WriteAllText((Join-Path $TOKDIR 'agent-exec.json'), ($obj | ConvertTo-Json), (New-Object Text.UTF8Encoding($false)))
        $script:agentExec = $pick; Write-Log ('agent manual-select -> ' + $pick)
        $agf.Close(); [void](Build-Rows)
      })
      $agCn = New-Object System.Windows.Forms.Button; $agCn.Text='取消'; $agCn.Location=New-Object Drawing.Point(92,92); $agCn.Size=New-Object Drawing.Size(60,26); $agCn.BackColor=[Drawing.Color]::FromArgb(46,50,58); $agCn.ForeColor=[Drawing.Color]::FromArgb(232,232,232); $agCn.FlatStyle='Flat'; $agCn.Add_Click({ $agf.Close() })
      $agf.Controls.AddRange(@($agLb,$agCb,$agOk,$agCn))
      $null = $agf.ShowDialog(); $agf.Dispose()
    }catch{ Write-Log ('agent pick failed: ' + $_.Exception.Message) }
  })
$f.ContextMenuStrip = $cm
$list.ContextMenuStrip = $cm

# v1.9.1: 右键菜单深色化（替换默认白底「网吧样式」用户第一痛点；菜单项保持完全一致）
# 背景 32,36,44 · 文字 230,232,235 · 悬停 60,66,78 · 边框 70,76,88
try{
  if(-not ('ALENMenuColors' -as [type])){
    Add-Type -TypeDefinition @"
using System.Drawing;
using System.Windows.Forms;
public class ALENMenuColors : ProfessionalColorTable {
    public override Color ToolStripDropDownBackground { get { return Color.FromArgb(32,36,44); } }
    public override Color ImageMarginGradientBegin { get { return Color.FromArgb(32,36,44); } }
    public override Color ImageMarginGradientMiddle { get { return Color.FromArgb(32,36,44); } }
    public override Color ImageMarginGradientEnd { get { return Color.FromArgb(32,36,44); } }
    public override Color MenuBorder { get { return Color.FromArgb(70,76,88); } }
    public override Color MenuItemBorder { get { return Color.FromArgb(70,76,88); } }
    public override Color MenuItemSelected { get { return Color.FromArgb(60,66,78); } }
    public override Color MenuItemSelectedGradientBegin { get { return Color.FromArgb(60,66,78); } }
    public override Color MenuItemSelectedGradientEnd { get { return Color.FromArgb(60,66,78); } }
    public override Color MenuItemPressedGradientBegin { get { return Color.FromArgb(60,66,78); } }
    public override Color MenuItemPressedGradientEnd { get { return Color.FromArgb(60,66,78); } }
    public override Color CheckBackground { get { return Color.FromArgb(60,66,78); } }
    public override Color CheckSelectedBackground { get { return Color.FromArgb(60,66,78); } }
    public override Color CheckPressedBackground { get { return Color.FromArgb(60,66,78); } }
    public override Color SeparatorDark { get { return Color.FromArgb(70,76,88); } }
    public override Color SeparatorLight { get { return Color.FromArgb(70,76,88); } }
}
"@ -ReferencedAssemblies @('System.Windows.Forms','System.Drawing')
  }
  $alenMenuColors = New-Object ALENMenuColors
  $cm.Renderer = New-Object System.Windows.Forms.ToolStripProfessionalRenderer -ArgumentList $alenMenuColors
  foreach($mi in $cm.Items){ try{ $mi.ForeColor = [Drawing.Color]::FromArgb(230,232,235) }catch{} }
}catch{ Write-Log ('dark menu renderer failed: ' + $_.Exception.Message) }

$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 120000
$timer.Add_Tick({ [void](Build-Rows) })
$timer.Start()

$script:timer2 = New-Object System.Windows.Forms.Timer
$script:timer2.Interval = 25000
$script:timer2.Add_Tick({ $script:timer2.Stop(); Start-Baizhi3DayCheck; [void](Build-Rows) })   # 启动后 25s 也走「三日」节流检查
# key 到期提醒：任一线路 expires_at 在 7 天内（或已过期）时，每天弹一次
function Show-ExpiryReminders {
  try{
    $st = Read-Utf8Json (Join-Path $TOKDIR 'expiry-reminder.json')
    $today = [DateTime]::Now.ToString('yyyy-MM-dd')
    if($st -and $st.last -eq $today){ return }
    $tk = Read-Utf8Json $TOKJSON
    if(-not $tk -or -not $tk.tokens){ return }
    $now = [DateTimeOffset]::Now
    $due = @()
    foreach($x in $tk.tokens){
      if(-not $x.expires_at){ continue }
      if(-not ([string]$x.status).StartsWith('active')){ continue }
      try{
        $exp = [DateTimeOffset]::Parse([string]$x.expires_at, [Globalization.CultureInfo]::InvariantCulture)
      }catch{ continue }
      $days = ($exp - $now).TotalDays
      if($days -le 7){
        $nm = [string]$x.id
        if($x.provider){ $nm = (([string]$x.provider -split '[ ,（(]')[0]) }
        $d10 = ([string]$x.expires_at).Substring(0,10)
        if($days -lt 0){ $due += ('{0}：key 已过期 ({1})' -f $nm, $d10) }
        else{ $due += ('{0}：key 还有 {1} 天到期 ({2})' -f $nm, [int][Math]::Ceiling($days), $d10) }
      }
    }
    if($due.Count -eq 0){ return }
    [IO.File]::WriteAllText((Join-Path $TOKDIR 'expiry-reminder.json'),
      (@{ last = $today; lines = $due } | ConvertTo-Json),
      (New-Object Text.UTF8Encoding($false)))
    Write-Log ('expiry-reminder: ' + ($due -join ' / '))
    $msg = "以下 key 快到期了，请提前换新：`n`n" + ($due -join "`n") + "`n`n"
    $msg += "要换的两处：`n"
    $msg += "1. opencode.json  → 对应 provider 的 options.apiKey`n"
    $msg += "2. tokens/TOKENS.json → 该线路的 expires_at（改成新 key 的 +30 天）"
    $msg += "`n`n（当天只弹这一次；到期后 select_model.py 会自动把它踢出候选）"
    Show-RightPopup -Title 'ALEN 额度条 · key 到期提醒' -Message $msg -Kind warn
    # [2026-12-14] 同一条提醒同步发 QQ（PushPlus channel=qq）；后台进程发，不阻塞界面
    # 手机兜底由每日计划任务 run_expiry_notify.cmd 负责（额度条没开时才发）
    try{
      $pyExe = 'C:\Users\Administrator\AppData\Local\Programs\Python\Python311\python.exe'
      $notify = Join-Path $PSScriptRoot 'expiry_notify.py'
      if((Test-Path $pyExe) -and (Test-Path $notify)){
        Start-Process -FilePath $pyExe -ArgumentList @($notify,'--send') -WindowStyle Hidden | Out-Null
      }
    }catch{ Write-Log ('expiry-notify dispatch failed: ' + $_.Exception.Message) }
  }catch{ Write-Log ('expiry-reminder failed: ' + $_.Exception.Message) }
}

$script:timer2.Start()
$script:timer2.Add_Tick({ Show-ExpiryReminders })

$script:expTimer = New-Object System.Windows.Forms.Timer
$script:expTimer.Interval = 3600000
$script:expTimer.Add_Tick({ Show-ExpiryReminders })
$script:expTimer.Start()
# [2026-12-14] QQ 弹窗也是 TopMost，会盖住额度条；每 3 秒重申一次顶层 z-order。
try{
  if(-not ('ALENAlwaysTop' -as [type])){
    Add-Type @"
using System;
using System.Runtime.InteropServices;
public class ALENAlwaysTop {
  [DllImport("user32.dll", SetLastError=true)]
  public static extern bool SetWindowPos(IntPtr hWnd, IntPtr hWndInsertAfter,
    int X, int Y, int cx, int cy, uint uFlags);
}
"@
  }
  $script:topTimer = New-Object System.Windows.Forms.Timer
  $script:topTimer.Interval = 3000
  $script:topTimer.Add_Tick({
    try{
      if($f.TopMost){
        [void][ALENAlwaysTop]::SetWindowPos($f.Handle, [IntPtr](-1), 0,0,0,0, 0x0001 -bor 0x0002 -bor 0x0040)
      }
    }catch{}
  })
  $script:topTimer.Start()
}catch{ Write-Log ('always-on-top timer failed: ' + $_.Exception.Message) }


# [2026-12-06] 百智云改为「每三日核查一次」：不再每30分钟发一次，只在距上次核查满3天时触发。
# 用途: 核查百智云是否还有免费积分可领；遇登录墙/验证码由 baizhi_3day_check.ps1 写状态并弹窗告知用户。
function Test-Baizhi3DayDue {
  $p = Join-Path $TOKDIR 'baizhi-3day-check.json'
  $r = Read-Utf8Json $p
  if(-not $r -or -not $r.at){ return $true }
  try{
    $last = [DateTimeOffset]::Parse([string]$r.at)
    # 注: New-TimeSpan -Start 只接受 DateTime, 传 DateTimeOffset 会抛异常重而被 catch 吞成"到期" -> 曾导致节流失效
    $days = ([DateTimeOffset]::Now - $last).TotalDays
    return ($days -ge 3)
  }catch{ return $true }
}
function Start-Baizhi3DayCheck {
  if(-not (Test-Baizhi3DayDue)){ Write-Log 'baizhi 3day: not due yet, skip'; return }
  $ps3 = Join-Path $base 'baizhi_3day_check.ps1'
  if(-not (Test-Path $ps3)){ Write-Log 'baizhi_3day_check.ps1 missing'; return }
  try{
    Start-Process -FilePath 'powershell' -ArgumentList @('-NoProfile','-ExecutionPolicy','Bypass','-STA','-WindowStyle','Hidden','-File',$ps3) -WindowStyle Hidden | Out-Null
    Write-Log 'baizhi 3day check started (background)'
  }catch{ Write-Log ('baizhi 3day start failed: ' + $_.Exception.Message) }
}

# 每 30 分钟检查一次；内部按三天窗口节流（baizhi_3day_check.ps1 自己写 baizhi-3day-check.json）
$script:bzTimer = New-Object System.Windows.Forms.Timer
$script:bzTimer.Interval = 1800000
$script:bzTimer.Add_Tick({ Start-Baizhi3DayCheck; Invoke-ZcodePendingRetry; Invoke-WechatAlert; [void](Build-Rows) })
$script:bzTimer.Start()

# 每 2 小时把额度条线路状态同步进 opencode.json（导入可用/删除不可用），启动时先跑一次
$script:syncTimer = New-Object System.Windows.Forms.Timer
$script:syncTimer.Interval = 7200000
$script:syncTimer.Add_Tick({ Invoke-ModelSync })
$script:syncTimer.Start()
Invoke-ModelSync
Invoke-WechatAlert

# 每 5 分钟: 本地模型自扫描（发现/导入/待复测任务池）+ 额度不足时自动换模型+key（本地兜底）
$script:scanTimer = New-Object System.Windows.Forms.Timer
$script:scanTimer.Interval = 300000
$script:scanTimer.Add_Tick({ Invoke-LocalScan })
$script:scanTimer.Start()
Invoke-LocalScan

$rows = Build-Rows
Write-Log ('shown rows=' + $rows)

# 2026-12-13: 启动即展开面板到 890px（用户要求底部留空间放托盘快捷启动）
try{
  if(-not $script:panelOpen){ Toggle-MeterPanel }
}catch{ Write-Log ('auto-open panel failed: ' + $_.Exception.Message) }

# [2026-11-29 浮动窗退役] ScheduleFloat.ps1 / TaskPoolFloat.ps1 已下线（文件存档为 retired-*.ps1.txt），
# 活信息合并进 AirSoraPanel.ps1 标题下状态条；提示仅保留主条 ◀AIR-Sora 按钮变色（Set-HdrBtnAlert）
# [2026-11-30 整合令] AirSoraPanel.ps1 协作台 / WechatCollector.ps1 收集器 两个独立进程一并退役：
#   - 协作台功能（任务池状态条/知识库/任务列表/指派）已并入主条侧边栏（见上 Update-DrawerWorkbench）
#   - 收集器功能（排程+过滤+推送）已并入主条后台收集定时器 + wechat_collect_run.ps1 一次性工人
#   - 原文件已改名存档 retired-AirSoraPanel.ps1.txt / retired-WechatCollector.ps1.txt（防误启动）
#   - 因此不再拉起这两个独立进程；对应退出联动 Kill 一并删除。
# 主条启动即起后台收集定时器（每 60s 按排程检查，收起也照跑）
try{ $script:wcTimer.Start() }catch{ Write-Log ('wcTimer start failed: ' + $_.Exception.Message) }

# ===== 2026-11-24 奇门八卦阵 (用途: 在额度条上方绘制八门盘, 供用户手动推演; 死门红字, 生门留空) =====
$script:baguaForm = $null
$script:baguaHit  = $null      # 高亮中的门
$script:baguaDrag = @{ on=$false; sx=0; sy=0; fx=0; fy=0 }

# 八卦爻线: 从下爻往上(1=阳实线, 0=阴断线); 顺序 乾兑离震巽坎艮坤 (先天序)
$script:BG_TRI = @{
  qian = @(1,1,1); dui = @(1,1,0); li = @(1,0,1); zhen = @(1,0,0)
  xun  = @(0,1,1); kan = @(0,1,0); gen = @(0,0,1); kun  = @(0,0,0)
}
# 八门表: 门名/卦/方位角(屏幕角度, 0=正右, 顺时针)/是否生门/是否死门
$script:BG_GATES = @(
  @{ n='休门'; t='坎'; a=270; s=$false; d=$false; c='water' },
  @{ n='生门'; t='艮'; a=315; s=$true;  d=$false; c='earth' },
  @{ n='伤门'; t='震'; a=0;   s=$false; d=$false; c='wood'  },
  @{ n='杜门'; t='巽'; a=45;  s=$false; d=$false; c='wood'  },
  @{ n='景门'; t='离'; a=90;  s=$false; d=$false; c='fire'  },
  @{ n='死门'; t='坤'; a=135; s=$false; d=$true;  c='earth' },
  @{ n='惊门'; t='兑'; a=180; s=$false; d=$false; c='metal' },
  @{ n='开门'; t='乾'; a=225; s=$false; d=$false; c='metal' }
)

function Get-BaguaColor([string]$k){
  switch($k){
    'water' { return [Drawing.Color]::FromArgb(108,168,255) }
    'wood'  { return [Drawing.Color]::FromArgb(102,200,140) }
    'fire'  { return [Drawing.Color]::FromArgb(255,120,110) }
    'earth' { return [Drawing.Color]::FromArgb(226,190,110) }
    'metal' { return [Drawing.Color]::FromArgb(210,214,228) }
  }
  return [Drawing.Color]::FromArgb(180,190,210)
}

function Show-Bagua {
  if($script:baguaForm -and -not $script:baguaForm.IsDisposed){
    $script:baguaForm.Activate()
    return
  }
  $wa = [Windows.Forms.Screen]::PrimaryScreen.WorkingArea
  $availH = [int]($f.Top - $wa.Top - 8)
  $bw = [Math]::Min(460, [Math]::Max(300, ($availH - 34)))
  $bh = [Math]::Max(300, $bw - 30)
  if(($bh + 34) -gt ($f.Top - $wa.Top)){ $bw = [Math]::Max(280, $f.Top - $wa.Top - 34 + 30); $bh = [Math]::Max(280, $f.Top - $wa.Top - 34) }
  $bf = New-Object System.Windows.Forms.Form
  $bf.FormBorderStyle = 'None'
  $bf.BackColor = [Drawing.Color]::FromArgb(16,19,25)
  $bf.Size = New-Object Drawing.Size($bw, ($bh + 34))
  $bf.TopMost = $true; $bf.ShowInTaskbar = $false; $bf.StartPosition = 'Manual'
  $bf.Opacity = 0.96
  $bf.Text = 'ALEN 八卦阵'
  # 放在额度条窗口正上方; 上方不够就贴工作区顶
  $bx = 100; $by = 100
  try{
    $barTop = [int]$f.Top
    $bx = [int]$f.Left
    $by = [int]($barTop - $bf.Height - 6)
    if($by -lt $wa.Top){ $by = [int]$wa.Top }
  }catch{}
  $bf.Location = New-Object Drawing.Point($bx, $by)
  $script:baguaForm = $bf

  $bf.Add_Paint({
    param($s,$e)
    $g = $e.Graphics
    $g.SmoothingMode = [Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $g.TextRenderingHint = [Drawing.Text.TextRenderingHint]::ClearTypeGridFit
    $W2 = $s.Width; $H2 = $s.Height
    $cx = [int]($W2 / 2); $cy = [int](($H2 + 14) / 2)
    $R  = [int]([Math]::Min($cx - 12, $cy - 30))
    if($R -lt 120){ $R = 120 }
    $u  = $R / 172.0
    # 外框
    $penB = New-Object Drawing.Pen([Drawing.Color]::FromArgb(58,66,84), 1)
    $g.DrawRectangle($penB, 0, 0, ($W2-1), ($H2-1))
    # 标题
    $fontT = New-Object Drawing.Font('Microsoft YaHei UI', 10, [Drawing.FontStyle]::Bold)
    $brT = New-Object Drawing.SolidBrush([Drawing.Color]::FromArgb(200,208,224))
    $g.DrawString('奇门八卦阵', $fontT, $brT, 12, 7)
    $fontS = New-Object Drawing.Font('Microsoft YaHei UI', 7.5)
    $brS = New-Object Drawing.SolidBrush([Drawing.Color]::FromArgb(120,132,152))
    $g.DrawString('双击关闭 · 拖动移动 · 点门高亮', $fontS, $brS, 96, 10)
    # 外圆 中圆 内圆
    $penC1 = New-Object Drawing.Pen([Drawing.Color]::FromArgb(70,80,100), 1)
    $penC2 = New-Object Drawing.Pen([Drawing.Color]::FromArgb(52,60,76), 1)
    $g.DrawEllipse($penC1, ($cx-$R), ($cy-$R), ($R*2), ($R*2))
    $g.DrawEllipse($penC2, ($cx-[int](128*$u)), ($cy-[int](128*$u)), [int](256*$u), [int](256*$u))
    $g.DrawEllipse($penC2, ($cx-[int](62*$u)), ($cy-[int](62*$u)), [int](124*$u), [int](124*$u))
    # 八方分隔线
    for($i = 0; $i -lt 8; $i++){
      $a = ($i * 45 + 22.5) * [Math]::PI / 180.0
      $x1 = $cx + [Math]::Cos($a) * [int](62*$u);  $y1 = $cy + [Math]::Sin($a) * [int](62*$u)
      $x2 = $cx + [Math]::Cos($a) * [int](128*$u); $y2 = $cy + [Math]::Sin($a) * [int](128*$u)
      $g.DrawLine($penC2, [single]$x1, [single]$y1, [single]$x2, [single]$y2)
    }
    # 八卦爻线 (外环 R~172 与 128 之间)
    $tri = @(
      @{k='qian'; a=225}, @{k='dui'; a=180}, @{k='li'; a=90}, @{k='zhen'; a=0},
      @{k='xun';  a=45},  @{k='kan'; a=270}, @{k='gen'; a=315}, @{k='kun'; a=135}
    )
    $penYao = New-Object Drawing.Pen([Drawing.Color]::FromArgb(180,190,214), 3)
    $penYao. StartCap = [Drawing.Drawing2D.LineCap]::Round
    $penYao. EndCap   = [Drawing.Drawing2D.LineCap]::Round
    foreach($tt in $tri){
      $arr = $script:BG_TRI[$tt.k]
      $ang = $tt.a * [Math]::PI / 180.0
      $ux = [Math]::Cos($ang); $uy = [Math]::Sin($ang)
      # 切向
      $tx = -$uy; $ty = $ux
      $baseR = [int](158 * $u)
      $r0 = $baseR
      for($yi = 0; $yi -lt 3; $yi++){
        $rr = $r0 - ($yi * 9)
        $mx = $cx + $ux * $rr; $my = $cy + $uy * $rr
        $half = 15
        if($arr[$yi] -eq 1){
          $g.DrawLine($penYao, [single]($mx-$tx*$half), [single]($my-$ty*$half), [single]($mx+$tx*$half), [single]($my+$ty*$half))
        } else {
          $g.DrawLine($penYao, [single]($mx-$tx*$half), [single]($my-$ty*$half), [single]($mx-$tx*4), [single]($my-$ty*4))
          $g.DrawLine($penYao, [single]($mx+$tx*4), [single]($my+$ty*4), [single]($mx+$tx*$half), [single]($my+$ty*$half))
        }
      }
    }
    # 八门文字 (半径 ~92)
    $fontG = New-Object Drawing.Font('Microsoft YaHei UI', 11.5, [Drawing.FontStyle]::Bold)
    $fontG2 = New-Object Drawing.Font('Microsoft YaHei UI', 7.5)
    $fontGua = New-Object Drawing.Font('Microsoft YaHei UI', 8)
    foreach($gt in $script:BG_GATES){
      $ang = $gt.a * [Math]::PI / 180.0
      $gx = $cx + [Math]::Cos($ang) * [int](94*$u)
      $gy = $cy + [Math]::Sin($ang) * [int](94*$u)
      $isHit = ($script:baguaHit -eq $gt.n)
      $col = Get-BaguaColor $gt.c
      if($gt.d){ $col = [Drawing.Color]::FromArgb(255,72,72) }   # 死门: 红
      if($isHit){ $col = [Drawing.Color]::FromArgb(255,214,96) }
      $brush = New-Object Drawing.SolidBrush($col)
      # 生门: 只画一个空心圈, 不写字
      if($gt.s){
        $penS = New-Object Drawing.Pen([Drawing.Color]::FromArgb(120,220,150), 1.6)
        $g.DrawEllipse($penS, [single]($gx-9), [single]($gy-9), 18, 18)
      } else {
        $g.DrawString($gt.n, $fontG, $brush, [single]($gx-20), [single]($gy-11))
      }
      # 卦名 (更靠外)
      $qx = $cx + [Math]::Cos($ang) * [int](118*$u)
      $qy = $cy + [Math]::Sin($ang) * [int](118*$u)
      $brQ = New-Object Drawing.SolidBrush([Drawing.Color]::FromArgb(120,132,152))
      $g.DrawString($gt.t, $fontGua, $brQ, [single]($qx-6), [single]($qy-8))
      # 方位小字 (最外)
      $dirMap = @{ 270='北'; 315='东北'; 0='东'; 45='东南'; 90='南'; 135='西南'; 180='西'; 225='西北' }
      $dn = $dirMap[[int]$gt.a]
      $dx2 = $cx + [Math]::Cos($ang) * [int](140*$u)
      $dy2 = $cy + [Math]::Sin($ang) * [int](140*$u)
      $brD = New-Object Drawing.SolidBrush([Drawing.Color]::FromArgb(96,106,124))
      $g.DrawString($dn, $fontG2, $brD, [single]($dx2-9), [single]($dy2-7))
    }
    # 中心太极
    $RR = [int](40 * $u)
    $brW = New-Object Drawing.SolidBrush([Drawing.Color]::FromArgb(236,240,248))
    $brK = New-Object Drawing.SolidBrush([Drawing.Color]::FromArgb(26,30,40))
    $g.FillEllipse($brW, ($cx-$RR), ($cy-$RR), ($RR*2), ($RR*2))
    $g.FillPie($brK, ($cx-$RR), ($cy-$RR), ($RR*2), ($RR*2), 90, 180)
    $g.FillEllipse($brK, ($cx-$RR/2), ($cy-$RR), $RR, $RR)
    $g.FillEllipse($brW, ($cx-$RR/2), $cy, $RR, $RR)
    $g.FillEllipse($brW, ($cx-[int](8*$u)), ($cy+$RR/2-[int](8*$u)), [int](16*$u), [int](16*$u))
    $g.FillEllipse($brK, ($cx-[int](8*$u)), ($cy-$RR/2-[int](8*$u)), [int](16*$u), [int](16*$u))
    $penTj = New-Object Drawing.Pen([Drawing.Color]::FromArgb(80,90,110), 1)
    $g.DrawEllipse($penTj, ($cx-$RR), ($cy-$RR), ($RR*2), ($RR*2))
  })

  # 点击: 命中哪一门 -> 高亮; 双击空白 -> 关闭
  $bf.Add_MouseDown({
    param($s,$e)
    $script:baguaDrag.on = $true; $script:baguaDrag.sx = $e.X; $script:baguaDrag.sy = $e.Y
    $script:baguaDrag.fx = $s.Left; $script:baguaDrag.fy = $s.Top
  })
  $bf.Add_MouseMove({
    param($s,$e)
    if(-not $script:baguaDrag.on){ return }
    $s.Left = $script:baguaDrag.fx + ($e.X - $script:baguaDrag.sx)
    $s.Top  = $script:baguaDrag.fy + ($e.Y - $script:baguaDrag.sy)
  })
  $bf.Add_MouseUp({
    param($s,$e)
    $script:baguaDrag.on = $false
    $cx = [int]($s.Width / 2); $cy = [int](($s.Height + 14) / 2)
    $u = [int]([Math]::Min($cx - 12, $cy - 30)) / 172.0
    if($u -lt (120/172.0)){ $u = 120/172.0 }
    $dx = $e.X - $cx; $dy = $e.Y - $cy
    $dist = [Math]::Sqrt($dx*$dx + $dy*$dy)
    $hitN = $null
    if($dist -ge [int](60*$u) -and $dist -le [int](130*$u)){
      $deg = [Math]::Atan2($dy, $dx) * 180.0 / [Math]::PI
      if($deg -lt 0){ $deg += 360 }
      foreach($gt in $script:BG_GATES){
        $d = [Math]::Abs((($deg - $gt.a + 540) % 360) - 180)
        if($d -gt 180){ $d = 360 - $d }
        if($d -le 22.5){ $hitN = $gt.n; break }
      }
    }
    $script:baguaHit = $hitN
    $s.Invalidate()
    Write-Log ('bagua pick: ' + $(if($hitN){$hitN}else{'(none)'}))
  })
  $bf.Add_DoubleClick({ param($s,$e) try{ $s.Close(); $s.Dispose() }catch{} })

  $bf.Show()
  Write-Log 'bagua shown'
}



[System.Windows.Forms.Application]::Run($f)
# [2026-11-29 浮动窗退役] 原两段浮动窗退出联动 Kill 已删除（ScheduleFloat/TaskPoolFloat 已下线）
# [2026-11-30 整合令] AIR-Sora 协作台退出 Kill 已删除（该独立进程已退役，功能并入主条侧边栏）
Write-Log 'closed'

# DIAG-EXIT-20261213
$f.Add_FormClosed({ param($s,$e) ; try{ [IO.File]::AppendAllText('D:\Backup\Documents\deepseek-harness\TokenMeter\_diag.log', ("FormClosed " + (Get-Date -f "HH:mm:ss") + " reason=" + $e.CloseReason + "`r`n")) }catch{} })
$f.Add_FormClosing({ param($s,$e) ; try{ [IO.File]::AppendAllText('D:\Backup\Documents\deepseek-harness\TokenMeter\_diag.log', ("FormClosing " + (Get-Date -f "HH:mm:ss") + " reason=" + $e.CloseReason + "`r`n")) }catch{} })
try{ [IO.File]::AppendAllText('D:\Backup\Documents\deepseek-harness\TokenMeter\_diag.log', ("script-end " + (Get-Date -f "HH:mm:ss") + "`r`n")) }catch{}

