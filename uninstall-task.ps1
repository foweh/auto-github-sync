#requires -Version 5.1
<#
  卸载 auto-github-sync 计划任务。
  示例：
    powershell -NoProfile -ExecutionPolicy Bypass -File uninstall-task.ps1 -TaskName MyProject-AutoGitHub
#>
[CmdletBinding()]
param(
  [string]$TaskName = 'AutoGitHubSync'
)

$ErrorActionPreference = 'Stop'

$task = Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
if (-not $task) {
  Write-Output "没有找到计划任务：$TaskName"
  exit 0
}

Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false
Write-Output "已删除计划任务：$TaskName"
Write-Output "日志和状态文件保留在：$env:LOCALAPPDATA\AutoGitHubSync"