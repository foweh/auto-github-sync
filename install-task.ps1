#requires -Version 5.1
<#
  把 auto-github.ps1 注册成 Windows 计划任务。
  示例：
    powershell -NoProfile -ExecutionPolicy Bypass -File install-task.ps1 `
      -RepoPath D:\code\my-project `
      -TaskName MyProject-AutoGitHub `
      -Minutes 5
#>
[CmdletBinding()]
param(
  [string]$RepoPath = (Get-Location).Path,
  [string]$TaskName = 'AutoGitHubSync',
  [int]$Minutes = 5,
  [string]$Branch = 'main',
  [string]$Owner = '',
  [string]$Repo = ''
)

$ErrorActionPreference = 'Stop'

if (-not (Test-Path -LiteralPath $RepoPath)) { throw "仓库目录不存在：$RepoPath" }
$RepoPath = (Resolve-Path -LiteralPath $RepoPath).Path
if (-not (Test-Path -LiteralPath (Join-Path $RepoPath '.git'))) { throw "不是 git 仓库：$RepoPath" }
if ($Minutes -lt 1) { throw '-Minutes 必须大于 0' }

$scriptPath = Join-Path $PSScriptRoot 'auto-github.ps1'
if (-not (Test-Path -LiteralPath $scriptPath)) { throw "找不到脚本：$scriptPath" }

$argList = @(
  '-NoProfile',
  '-WindowStyle', 'Hidden',
  '-ExecutionPolicy', 'Bypass',
  '-File', ('"{0}"' -f $scriptPath),
  '-RepoPath', ('"{0}"' -f $RepoPath),
  '-Branch', $Branch
)
if ($Owner) { $argList += @('-Owner', $Owner) }
if ($Repo) { $argList += @('-Repo', $Repo) }
$arguments = $argList -join ' '

$action = New-ScheduledTaskAction `
  -Execute "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" `
  -Argument $arguments `
  -WorkingDirectory $RepoPath

$trigger = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) `
  -RepetitionInterval (New-TimeSpan -Minutes $Minutes) `
  -RepetitionDuration (New-TimeSpan -Days 3650)

$principal = New-ScheduledTaskPrincipal -UserId $env:USERNAME -LogonType Interactive -RunLevel Limited
$settings = New-ScheduledTaskSettingsSet `
  -StartWhenAvailable `
  -MultipleInstances IgnoreNew `
  -ExecutionTimeLimit (New-TimeSpan -Minutes 15) `
  -AllowStartIfOnBatteries `
  -DontStopIfGoingOnBatteries

Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger -Principal $principal -Settings $settings -Force | Out-Null

Write-Output "已注册计划任务：$TaskName"
Write-Output "仓库：$RepoPath"
Write-Output "频率：每 $Minutes 分钟"
Write-Output "手动触发：schtasks /run /tn `"$TaskName`""
Write-Output "查看状态：schtasks /query /tn `"$TaskName`" /fo LIST"
Write-Output "日志：$env:LOCALAPPDATA\AutoGitHubSync\auto-github.log"