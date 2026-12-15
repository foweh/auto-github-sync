#requires -Version 5.1
<#
  每 5 分钟检查一次工作区内容哈希。
  - 哈希没变：直接退出，不产生提交。
  - 哈希变了：本地 git commit，再通过 GitHub API 同步到远程 main。
  - 不依赖 git push（本机 github.com:443 会被重置，api.github.com 可用）。
  - Token 只从 Windows 凭据管理器或 GITHUB_TOKEN 环境变量读取，不写入仓库。

  手动运行：
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts\auto-github.ps1
  试跑不提交：
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File scripts\auto-github.ps1 -DryRun
#>
[CmdletBinding()]
param(
  [string]$RepoPath = 'H:\小程序设计\paper-ruler-miniapp',
  [string]$Owner = '',
  [string]$Repo = '',
  [string]$Branch = 'main',
  [string]$GitExe = 'C:\Program Files\Git\cmd\git.exe',
  [switch]$DryRun,
  [switch]$NoRemote
)

$ErrorActionPreference = 'Stop'

$StateRoot = Join-Path $env:LOCALAPPDATA 'PaperRulerAutoGit'
if (-not (Test-Path -LiteralPath $StateRoot)) {
  New-Item -ItemType Directory -Path $StateRoot -Force | Out-Null
}
$LogPath = Join-Path $StateRoot 'auto-github.log'

function Write-Log {
  param([string]$Message)
  $line = '[{0}] {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Message
  Write-Output $line
  Add-Content -LiteralPath $LogPath -Value $line -Encoding UTF8
}

if ((Test-Path -LiteralPath $LogPath) -and ((Get-Item -LiteralPath $LogPath).Length -gt 2MB)) {
  Move-Item -LiteralPath $LogPath -Destination ($LogPath + '.1') -Force
}

function Get-HttpStatus {
  param($ErrorRecord)
  try {
    if ($ErrorRecord.Exception.Response) {
      return [int]$ErrorRecord.Exception.Response.StatusCode
    }
  } catch { }
  return 0
}

function Get-GitHubToken {
  if ($env:GITHUB_TOKEN) { return $env:GITHUB_TOKEN.Trim() }
  if ($env:GH_TOKEN) { return $env:GH_TOKEN.Trim() }

  $typeName = 'PaperRulerAutoGitCred'
  if (-not ($typeName -as [type])) {
    $source = @'
using System;
using System.Runtime.InteropServices;
public class PaperRulerAutoGitCred {
  [DllImport("advapi32.dll", SetLastError=true, CharSet=CharSet.Unicode)]
  public static extern bool CredRead(string target, int type, int flags, out IntPtr credential);
  [DllImport("advapi32.dll")]
  public static extern void CredFree(IntPtr cred);
  [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Unicode)]
  public struct CREDENTIAL {
    public uint Flags; public uint Type; public string TargetName; public string Comment;
    public System.Runtime.InteropServices.ComTypes.FILETIME LastWritten;
    public uint CredentialBlobSize; public IntPtr CredentialBlob; public uint Persist;
    public uint AttributeCount; public IntPtr Attributes; public string TargetAlias; public string UserName;
  }
}
'@
    Add-Type -TypeDefinition $source
  }

  $targets = @('git:https://github.com', 'git:https://foweh@github.com')
  foreach ($target in $targets) {
    $ptr = [IntPtr]::Zero
    if ([PaperRulerAutoGitCred]::CredRead($target, 1, 0, [ref]$ptr)) {
      try {
        $cred = [Runtime.InteropServices.Marshal]::PtrToStructure($ptr, [type]'PaperRulerAutoGitCred+CREDENTIAL')
        $bytes = New-Object byte[] $cred.CredentialBlobSize
        [Runtime.InteropServices.Marshal]::Copy($cred.CredentialBlob, $bytes, 0, $bytes.Length)
        $token = [Text.Encoding]::Unicode.GetString($bytes).Trim([char]0)
        if ($token) { return $token }
      } finally {
        [PaperRulerAutoGitCred]::CredFree($ptr)
      }
    }
  }
  throw '没有找到 GitHub Token：请先登录 git，或设置 GITHUB_TOKEN 环境变量。'
}

function Invoke-GitHub {
  param(
    [string]$Method,
    [string]$Path,
    $Body = $null
  )
  $params = @{
    Uri = $ApiBase + $Path
    Headers = $Headers
    Method = $Method
    TimeoutSec = 60
    UseBasicParsing = $true
  }
  if ($null -ne $Body) {
    $json = $Body | ConvertTo-Json -Depth 12 -Compress
    # PowerShell 5.1 默认按 ANSI 发字符串，会把中文路径变成 ????；这里显式发 UTF-8 字节。
    $params.Body = [Text.Encoding]::UTF8.GetBytes($json)
    $params.ContentType = 'application/json; charset=utf-8'
  }
  return Invoke-RestMethod @params
}

function Test-TextFile {
  param([string]$Path)
  $ext = [IO.Path]::GetExtension($Path).ToLowerInvariant()
  return @('.js', '.json', '.wxml', '.wxss', '.md', '.ps1', '.cmd', '.bat', '.yml', '.yaml', '.txt', '.html', '.css', '.py', '.sh', '.xml', '.csv') -contains $ext
}

function Get-GitBlobBytes {
  param([string]$Sha)
  # 从 git 对象库取“规范化后的字节”，避免工作区 CRLF 与索引 LF 不一致导致每次重复上传。
  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $psi.FileName = $GitExe
  $psi.Arguments = "cat-file blob $Sha"
  $psi.WorkingDirectory = $RepoPath
  $psi.RedirectStandardOutput = $true
  $psi.RedirectStandardError = $true
  $psi.UseShellExecute = $false
  $psi.CreateNoWindow = $true
  $process = [System.Diagnostics.Process]::Start($psi)
  $memory = New-Object System.IO.MemoryStream
  # 必须并发读 stdout/stderr，否则 stderr 写满管道后 git 会阻塞，父进程等 stdout 也一起卡死。
  $copyTask = $process.StandardOutput.BaseStream.CopyToAsync($memory)
  $stderrTask = $process.StandardError.ReadToEndAsync()
  $process.WaitForExit()
  $copyTask.Wait()
  $stderr = $stderrTask.Result
  if ($process.ExitCode -ne 0) {
    throw "git cat-file 失败：$Sha $stderr"
  }
  return $memory.ToArray()
}

function Invoke-GitUtf8 {
  param([string[]]$GitArgs)
  # 直接读 stdout 字节再按 UTF-8 解码，避免 Windows PowerShell 5.1 把中文路径读成 ????。
  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $psi.FileName = $GitExe
  $psi.Arguments = ($GitArgs -join ' ')
  $psi.WorkingDirectory = $RepoPath
  $psi.RedirectStandardOutput = $true
  $psi.RedirectStandardError = $true
  $psi.StandardOutputEncoding = [Text.Encoding]::UTF8
  $psi.StandardErrorEncoding = [Text.Encoding]::UTF8
  $psi.UseShellExecute = $false
  $psi.CreateNoWindow = $true
  $process = [System.Diagnostics.Process]::Start($psi)
  # 并发读两个流：git 的 CRLF 警告会持续写 stderr，串行读会死锁。
  $stdoutTask = $process.StandardOutput.ReadToEndAsync()
  $stderrTask = $process.StandardError.ReadToEndAsync()
  $process.WaitForExit()
  $stdout = $stdoutTask.Result
  $stderr = $stderrTask.Result
  if ($process.ExitCode -ne 0) {
    throw "git $($GitArgs -join ' ') 失败：$stderr"
  }
  return $stdout
}

function Assert-NoSecrets {
  param([string[]]$Files)
  $patterns = @(
    'sk-[A-Za-z0-9]{20,}',
    'ghp_[A-Za-z0-9]{20,}',
    'github_pat_[A-Za-z0-9_]{20,}',
    '-----BEGIN (RSA |EC |OPENSSH )?PRIVATE KEY-----',
    '(?i)(api[_-]?key|secret|password)\s*[:=]\s*["''][^"'']{8,}'
  )
  foreach ($rel in $Files) {
    if (-not $rel) { continue }
    $full = Join-Path $RepoPath ($rel -replace '/', '\')
    if (-not (Test-Path -LiteralPath $full)) { continue }
    if (-not (Test-TextFile $full)) { continue }
    $text = Get-Content -LiteralPath $full -Raw -ErrorAction SilentlyContinue
    if (-not $text) { continue }
    foreach ($pattern in $patterns) {
      if ($text -match $pattern) {
        throw "检测到疑似密钥，已停止自动提交：$rel（模式 $pattern）。请先移出仓库或改用环境变量。"
      }
    }
  }
}

function Save-State {
  param([string]$Tree, [string]$RemoteCommit, [string]$LocalHead)
  $obj = @{
    tree = $Tree
    remoteCommit = $RemoteCommit
    localHead = $LocalHead
    at = (Get-Date).ToString('o')
  }
  $obj | ConvertTo-Json -Compress | Set-Content -LiteralPath $StatePath -Encoding UTF8
}

$lockPath = Join-Path $StateRoot 'auto-github.lock'
$lock = $null
try {
  $lock = [IO.File]::Open($lockPath, [IO.FileMode]::OpenOrCreate, [IO.FileAccess]::ReadWrite, [IO.FileShare]::None)
} catch {
  Write-Log '已有一次检查在运行，本次跳过。'
  exit 0
}

try {
  if (-not (Test-Path -LiteralPath $RepoPath)) { throw "仓库目录不存在：$RepoPath" }
  if (-not (Test-Path -LiteralPath $GitExe)) { throw "找不到 git.exe：$GitExe" }
  Set-Location -LiteralPath $RepoPath

  $inside = (& $GitExe rev-parse --is-inside-work-tree 2>$null)
  if ($LASTEXITCODE -ne 0 -or $inside.Trim() -ne 'true') {
    throw "不是 git 仓库：$RepoPath"
  }

  $remoteUrl = ''
  try { $remoteUrl = (& $GitExe remote get-url origin 2>$null) } catch { }
  if ((-not $Owner) -or (-not $Repo)) {
    if ($remoteUrl -match 'github\.com[:/]([^/]+)/(.+?)(?:\.git)?$') {
      $Owner = $Matches[1]
      $Repo = $Matches[2]
    }
  }
  if ((-not $Owner) -or (-not $Repo)) { throw '无法识别 GitHub owner/repo，请传 -Owner 和 -Repo。' }

  $StatePath = Join-Path $StateRoot ("state-{0}-{1}.json" -f $Owner, $Repo)
  $state = $null
  if (Test-Path -LiteralPath $StatePath) {
    try { $state = Get-Content -LiteralPath $StatePath -Raw | ConvertFrom-Json } catch { $state = $null }
  }

  # 先把工作区变更放进索引，用 git 自己的 tree 哈希判断“内容有没有变”。
  & $GitExe add -A
  if ($LASTEXITCODE -ne 0) { throw 'git add -A 失败。' }
  $tree = (& $GitExe write-tree).Trim()
  if ($LASTEXITCODE -ne 0 -or -not $tree) { throw 'git write-tree 失败。' }

  if ($state -and $state.tree -eq $tree) {
    Write-Log "无变化（tree $($tree.Substring(0,8))），跳过。"
    exit 0
  }

  $changed = @()
  $changed += ((Invoke-GitUtf8 -GitArgs @('diff', '--name-only')) -split "`r?`n")
  $changed += ((Invoke-GitUtf8 -GitArgs @('diff', '--cached', '--name-only')) -split "`r?`n")
  $changed += ((Invoke-GitUtf8 -GitArgs @('ls-files', '-o', '--exclude-standard')) -split "`r?`n")
  $changed = $changed | Where-Object { $_ } | Sort-Object -Unique

  Write-Log ("检测到变化：{0} 个文件（tree {1}）" -f $changed.Count, $tree.Substring(0,8))
  foreach ($rel in $changed | Select-Object -First 20) { Write-Log "  · $rel" }

  Assert-NoSecrets -Files $changed

  # 超过 50MB 的文件会让 GitHub API 变慢甚至失败，先拦下来。
  foreach ($rel in $changed) {
    $full = Join-Path $RepoPath ($rel -replace '/', '\')
    if (Test-Path -LiteralPath $full) {
      $size = (Get-Item -LiteralPath $full).Length
      if ($size -gt 50MB) { throw "文件超过 50MB，已停止：$rel（$([math]::Round($size/1MB,1)) MB）" }
    }
  }

  $headTree = (& $GitExe rev-parse 'HEAD^{tree}' 2>$null).Trim()
  if ($LASTEXITCODE -ne 0) { $headTree = '' }
  $localHead = (& $GitExe rev-parse HEAD 2>$null).Trim()
  if ($LASTEXITCODE -ne 0) { $localHead = '' }

  $message = "auto: $(Get-Date -Format 'yyyy-MM-dd HH:mm') ($($changed.Count) files)"

  if ($DryRun) {
    Write-Log "DryRun：本应提交 $($changed.Count) 个文件，消息：$message"
    exit 0
  }

  if ($headTree -ne $tree) {
    & $GitExe -c user.name=foweh -c user.email=foweh@users.noreply.github.com commit -m $message | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'git commit 失败。' }
    $localHead = (& $GitExe rev-parse HEAD).Trim()
    Write-Log "本地已提交：$localHead"
  } else {
    Write-Log '本地 HEAD 已包含当前内容，跳过 git commit。'
  }

  if ($NoRemote) {
    Write-Log 'NoRemote：只做本地提交，不同步远程。'
    exit 0
  }

  $token = Get-GitHubToken
  $Headers = @{
    Authorization = "token $token"
    'User-Agent' = 'paper-ruler-auto-github'
    Accept = 'application/vnd.github+json'
  }
  $ApiBase = "https://api.github.com/repos/$Owner/$Repo"

  # 远程分支不存在时，先用 Contents API 建一个初始提交（空仓库不能直接建 blob）。
  try {
    $ref = Invoke-GitHub -Method GET -Path "/git/ref/heads/$Branch"
  } catch {
    if ((Get-HttpStatus $_) -ne 404) { throw }
    Write-Log '远程分支不存在，先初始化 README。'
    $readmePath = Join-Path $RepoPath 'README.md'
    $readmeText = if (Test-Path -LiteralPath $readmePath) { Get-Content -LiteralPath $readmePath -Raw } else { "# $Repo" }
    $readmeB64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($readmeText))
    Invoke-GitHub -Method PUT -Path '/contents/README.md' -Body @{
      message = 'chore: init repository'
      content = $readmeB64
    } | Out-Null
    $ref = Invoke-GitHub -Method GET -Path "/git/ref/heads/$Branch"
  }

  $remoteHead = $ref.object.sha
  if ($state -and $state.remoteCommit -and $remoteHead -ne $state.remoteCommit) {
    # 远程可能被手动 push 过。只要远程提交已经在本地历史里，就可以安全继续；
    # 只有远程出现本地没有的提交时才停下，避免覆盖别人的改动。
    & $GitExe merge-base --is-ancestor $remoteHead HEAD 2>$null
    if ($LASTEXITCODE -ne 0) {
      throw "远程 main 已被别处修改（期望 $($state.remoteCommit.Substring(0,8))，实际 $($remoteHead.Substring(0,8))），且本地不包含该提交，已停止，避免覆盖。"
    }
    Write-Log "远程 main 已前进到 $($remoteHead.Substring(0,8))，本地已包含该提交，继续同步。"
  }

  $remoteCommit = Invoke-GitHub -Method GET -Path "/git/commits/$remoteHead"
  $remoteTreeSha = $remoteCommit.tree.sha

  if ($remoteTreeSha -eq $tree) {
    Save-State -Tree $tree -RemoteCommit $remoteHead -LocalHead $localHead
    Write-Log "远程内容已一致（tree $($tree.Substring(0,8))），只记录状态。"
    exit 0
  }

  $remoteTree = Invoke-GitHub -Method GET -Path "/git/trees/${remoteTreeSha}?recursive=1"
  $remoteMap = @{}
  foreach ($entry in $remoteTree.tree) {
    if ($entry.type -eq 'blob') { $remoteMap[$entry.path] = $entry.sha }
  }

  $rawTree = Invoke-GitUtf8 -GitArgs @('-c', 'core.quotepath=false', 'ls-tree', '-r', '-z', 'HEAD')
  $records = ($rawTree -split "`0") | Where-Object { $_ }
  $entries = @()
  $uploaded = 0

  foreach ($record in $records) {
    if ($record -notmatch '^(\d+)\s+(\w+)\s+([0-9a-f]{40})\t(.+)$') { continue }
    $mode = $Matches[1]
    $type = $Matches[2]
    $sha = $Matches[3]
    $rel = $Matches[4]
    if ($type -ne 'blob') { continue }

    if ($remoteMap[$rel] -ne $sha) {
      Write-Log "  上传 $rel"
      $content = [Convert]::ToBase64String((Get-GitBlobBytes -Sha $sha))
      $blob = Invoke-GitHub -Method POST -Path '/git/blobs' -Body @{
        content = $content
        encoding = 'base64'
      }
      if ($blob.sha -ne $sha) {
        Write-Log ("警告：远程 blob {0} 与本地 {1} 不一致（{2}）" -f $blob.sha.Substring(0,8), $sha.Substring(0,8), $rel)
      }
      $sha = $blob.sha
      $uploaded += 1
    }

    $entries += @{
      path = $rel
      mode = $mode
      type = 'blob'
      sha = $sha
    }
  }

  Write-Log ("上传 blob：{0} 个，复用远程 blob：{1} 个" -f $uploaded, ($entries.Count - $uploaded))

  $newTree = Invoke-GitHub -Method POST -Path '/git/trees' -Body @{ tree = @($entries) }
  $commit = Invoke-GitHub -Method POST -Path '/git/commits' -Body @{
    message = $message
    tree = $newTree.sha
    parents = @($remoteHead)
    author = @{ name = 'foweh'; email = 'foweh@users.noreply.github.com' }
    committer = @{ name = 'foweh'; email = 'foweh@users.noreply.github.com' }
  }
  Invoke-GitHub -Method PATCH -Path "/git/refs/heads/$Branch" -Body @{ sha = $commit.sha; force = $true } | Out-Null

  Save-State -Tree $tree -RemoteCommit $commit.sha -LocalHead $localHead
  Write-Log "已同步 GitHub：$($commit.sha.Substring(0,8)) -> https://github.com/$Owner/$Repo"
  exit 0
} catch {
  Write-Log ("失败：{0}" -f $_.Exception.Message)
  exit 1
} finally {
  if ($lock) {
    $lock.Close()
    $lock.Dispose()
  }
}