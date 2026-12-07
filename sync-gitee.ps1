# sync-gitee.ps1  --  一键同步：额度条 + 工作台 ALEN 同时推 GitHub 与 Gitee
# 用途: 以后改完代码跑一次，两边仓库都对齐；某个远端连不上就跳过并报出来，不阻断另一个。
# 用法:
#   powershell -NoProfile -ExecutionPolicy Bypass -File sync-gitee.ps1
#   powershell -NoProfile -ExecutionPolicy Bypass -File sync-gitee.ps1 -Commit "改了什么"
#   powershell -NoProfile -ExecutionPolicy Bypass -File sync-gitee.ps1 -WhatIf   (只看状态不推)

[CmdletBinding()]
param(
  [string]$Commit = '',
  [switch]$WhatIf
)

$ErrorActionPreference = 'Continue'
$env:GIT_TERMINAL_PROMPT = '0'

$Repos = @(
  @{ Name = '额度条 TokenMeter'; Path = 'D:\Backup\Documents\deepseek-harness\TokenMeter' },
  @{ Name = '工作台 ALEN';       Path = 'D:\alen-workbench' }
)
$Remotes = @('origin', 'gitee')

function Write-Step($msg){ Write-Host "  - $msg" }
function Write-Ok($msg){ Write-Host "  [OK] $msg" -ForegroundColor Green }
function Write-Warn2($msg){ Write-Host "  [SKIP] $msg" -ForegroundColor Yellow }
function Write-Err2($msg){ Write-Host "  [FAIL] $msg" -ForegroundColor Red }

$summary = New-Object System.Collections.Generic.List[string]

foreach($r in $Repos){
  Write-Host ""
  Write-Host "=== $($r.Name) ===" -ForegroundColor Cyan
  if(-not (Test-Path $r.Path)){ Write-Err2 "目录不存在: $($r.Path)"; $summary.Add("$($r.Name): 目录缺失"); continue }
  Push-Location $r.Path
  try{
    $branch = (git branch --show-current).Trim()
    if(-not $branch){ Write-Err2 'detached HEAD, 先切回分支'; $summary.Add("$($r.Name): detached HEAD"); continue }
    Write-Step "分支 $branch"

    $dirty = git status --porcelain
    if($dirty){
      Write-Step "未提交改动 $((($dirty | Measure-Object).Count)) 项"
      if($Commit -and -not $WhatIf){
        git add -A 2>&1 | Out-Null
        $msg = $Commit
        git commit -m $msg 2>&1 | Select-Object -Last 2 | ForEach-Object { Write-Step $_ }
      } elseif(-not $WhatIf){
        Write-Warn2 "有未提交改动但没给 -Commit, 这些不会进仓库(先自己 commit, 或加 -Commit)"
      }
    } else { Write-Step '工作区干净' }

    foreach($rem in $Remotes){
      $exists = (git remote) -contains $rem
      if(-not $exists){ Write-Warn2 "$rem 未配置，跳过"; continue }
      if($WhatIf){
        $ahead = git rev-list --count "$rem/$branch..$branch" 2>$null
        if(-not $ahead){ $ahead = '?' }
        Write-Step "$rem 待推 $ahead 个提交"
        continue
      }
      $out = git push $rem $branch 2>&1
      if($LASTEXITCODE -eq 0){
        Write-Ok "$rem 已推送"
        $summary.Add("$($r.Name) -> $rem : OK")
      } else {
        $line = ($out | Where-Object { $_ -match 'fatal|error|rejected' } | Select-Object -First 1)
        Write-Err2 "$rem 推送失败: $line"
        $summary.Add("$($r.Name) -> $rem : FAIL")
      }
    }
  } finally { Pop-Location }
}

Write-Host ""
Write-Host '=== 汇总 ===' -ForegroundColor Cyan
$summary | ForEach-Object { Write-Host "  $_" }
Write-Host ""
Write-Host 'Gitee:  https://gitee.com/cielciel/alen-tokenmeter  |  https://gitee.com/cielciel/alen-workbench'
Write-Host 'GitHub: https://github.com/ZeroCiel/alen-tokenmeter  |  https://github.com/ZeroCiel/alen-workbench'
