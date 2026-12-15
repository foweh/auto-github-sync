#requires -Version 5.1
<#
  auto-github-sync
  每 N 分钟检查一次工作区内容哈希：
  - 哈希没变：直接退出，不产生提交。
  - 哈希变了：本地 git commit，再通过 GitHub API 同步到远程分支。
  - 不依赖 git push（适合 github.com:443 被重置、api.github.com 可用的环境）。
  - Token 只从 Windows 凭据管理器或 GITHUB_TOKEN/GH_TOKEN 读取，不写入仓库。

  手动运行：
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File auto-github.ps1
  试跑不提交：
    powershell.exe -NoProfile -ExecutionPolicy Bypass -File auto-github.ps1 -DryRun
#>
[CmdletBinding()]
param(
  [string]$RepoPath = (Get-Location).Path,
  [string]$Owner = '',
  [string]$Repo = '',
  [string]$Branch = 'main',
  [string]$GitExe = 'git',
  [string]$StateRoot = '',
  [string]$CommitName = '',
  [string]$CommitEmail = '',
  [switch]$DryRun,
  [switch]$NoRemote
)

$ErrorActionPreference = 'Stop'

if (-not $StateRoot) { $StateRoot = Join-Path $env:LOCALAPPDATA 'AutoGitHubSync' }
if (-not (Test-Path -LiteralPath $RepoPath)) { throw "仓库目录不存在：$RepoPath" }
$RepoPath = (Resolve-Path -LiteralPath $RepoPath).Path
$stateFull = [IO.Path]::GetFullPath($StateRoot)
if ($stateFull.TrimEnd('\') -like ($RepoPath.TrimEnd('\') + '\*')) {
  throw "StateRoot 不能放在仓库内部（否则锁文件和日志会被自动提交）：$StateRoot"
}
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

function Resolve-GitExe {
  param([string]$Candidate)
  if ($Candidate -and (Test-Path -LiteralPath $Candidate)) { return $Candidate }
  $cmd = Get-Command $Candidate -ErrorAction SilentlyContinue
  if ($cmd) { return $cmd.Source }
  foreach ($fallback in @(
    'C:\Program Files\Git\cmd\git.exe',
    'C:\Program Files (x86)\Git\cmd\git.exe'
  )) {
    if (Test-Path -LiteralPath $fallback) { return $fallback }
  }
  throw "找不到 git：$Candidate"
}
$GitExe = Resolve-GitExe $GitExe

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

  $typeName = 'AutoGitHubSyncCred'
  if (-not ($typeName -as [type])) {
    $source = @'
using System;
using System.Runtime.InteropServices;
public class AutoGitHubSyncCred {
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

  $targets = @('git:https://github.com')
  if ($Owner) { $targets += "git:https://$Owner@github.com" }
  foreach ($target in $targets) {
    $ptr = [IntPtr]::Zero
    if ([AutoGitHubSyncCred]::CredRead($target, 1, 0, [ref]$ptr)) {
      try {
        $cred = [Runtime.InteropServices.Marshal]::PtrToStructure($ptr, [type]'AutoGitHubSyncCred+CREDENTIAL')
        $bytes = New-Object byte[] $cred.CredentialBlobSize
        [Runtime.InteropServices.Marshal]::Copy($cred.CredentialBlob, $bytes, 0, $bytes.Length)
        $token = [Text.Encoding]::Unicode.GetString($bytes).Trim([char]0)
        if ($token) { return $token }
      } finally {
        [AutoGitHubSyncCred]::CredFree($ptr)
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
  return @('.js', '.json', '.wxml', '.wxss', '.md', '.ps1', '.cmd', '.bat', '.yml', '.yaml', '.txt', '.html', '.css', '.py', '.sh', '.xml', '.csv', '.ts', '.tsx', '.vue', '.go', '.rs', '.java', '.c', '.h', '.cpp') -contains $ext
}

function Get-GitBlobBytes {
  param([string]$Sha)
  # 从 git 对象库取“规范化后的字节”，避免工作区 CRLF 与索引 LF 不一致导致每次重复上传。
  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $psi.FileName = $GitExe
  $psi.Arguments = "cat-file blob $Sha"
  $psi.RedirectStandardOutput = $true
  $psi.RedirectStandardError = $true
  $psi.UseShellExecute = $false
  $psi.CreateNoWindow = $true
  $process = [System.Diagnostics.Process]::Start($psi)
  $memory = New-Object System.IO.MemoryStream
  $process.StandardOutput.BaseStream.CopyTo($memory)
  $stderr = $process.StandardError.ReadToEnd()
  $process.WaitForExit()
  if ($process.ExitCode -ne 0) {
    throw "git cat-file 失败：$Sha $stderr"
  }
  return $memory.ToArray()
}

function Get-GitBlobSize {
  param([string]$Sha)
  $text = Invoke-GitUtf8 -GitArgs @('cat-file', '-s', $Sha)
  return [int64]$text.Trim()
}

function Invoke-GitUtf8 {
  param([string[]]$GitArgs)
  # 直接读 stdout 字节再按 UTF-8 解码，避免 Windows PowerShell 5.1 把中文路径读成 ????。
  $psi = New-Object System.Diagnostics.ProcessStartInfo
  $psi.FileName = $GitExe
  $psi.Arguments = ($GitArgs -join ' ')
  $psi.RedirectStandardOutput = $true
  $psi.RedirectStandardError = $true
  $psi.UseShellExecute = $false
  $psi.CreateNoWindow = $true
  $process = [System.Diagnostics.Process]::Start($psi)
  $memory = New-Object System.IO.MemoryStream
  $process.StandardOutput.BaseStream.CopyTo($memory)
  $stderr = $process.StandardError.ReadToEnd()
  $process.WaitForExit()
  if ($process.ExitCode -ne 0) {
    throw "git $($GitArgs -join ' ') 失败：$stderr"
  }
  return [Text.Encoding]::UTF8.GetString($memory.ToArray())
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
  Set-Location -LiteralPath $RepoPath

  $inside = (& $GitExe rev-parse --is-inside-work-tree 2>$null)
  if ($LASTEXITCODE -ne 0 -or $inside.Trim() -ne 'true') {
    throw "不是 git 仓库：$RepoPath"
  }

  $remoteUrl = ''
  try { $remoteUrl = (& $GitExe config --get remote.origin.url) } catch { }
  if ((-not $Owner) -or (-not $Repo)) {
    if ($remoteUrl -match 'github\.com[:/]([^/]+)/(.+?)(?:\.git)?$') {
      $Owner = $Matches[1]
      $Repo = $Matches[2]
    }
  }
  if ((-not $Owner) -or (-not $Repo)) { throw '无法识别 GitHub owner/repo，请传 -Owner 和 -Repo。' }

  if (-not $CommitName) { $CommitName = $Owner }
  if (-not $CommitEmail) { $CommitEmail = "$Owner@users.noreply.github.com" }

  $safeOwner = $Owner -replace '[^\w.-]', '_'
  $safeRepo = $Repo -replace '[^\w.-]', '_'
  $StatePath = Join-Path $StateRoot ("state-{0}-{1}.json" -f $safeOwner, $safeRepo)
  $state = $null
  if (Test-Path -LiteralPath $StatePath) {
    try { $state = Get-Content -LiteralPath $StatePath -Raw | ConvertFrom-Json } catch { $state = $null }
  }

  # 先把工作区变更放进索引，用 git 自己的 tree 哈希判断“内容有没有变”。
  & $GitExe add -A
  if ($LASTEXITCODE -ne 0) { throw 'git add -A 失败。' }
  $tree = (& $GitExe write-tree).Trim()
  if ($LASTEXITCODE -ne 0 -or -not $tree) { throw 'git write-tree 失败。' }

  if ($state -and $state.tree -eq $tree -and ($NoRemote -or $state.remoteCommit)) {
    Write-Log "无变化（tree $($tree.Substring(0,8))），跳过。"
    exit 0
  }

  $hasHead = $true
  & $GitExe rev-parse --verify --quiet HEAD | Out-Null
  if ($LASTEXITCODE -ne 0) { $hasHead = $false }

  if ($hasHead) {
    $changed = ((Invoke-GitUtf8 -GitArgs @('-c', 'core.quotepath=false', 'diff', '--cached', '--name-only', '-z', 'HEAD')) -split "`0") | Where-Object { $_ }
  } else {
    $changed = ((Invoke-GitUtf8 -GitArgs @('-c', 'core.quotepath=false', 'ls-files', '-z')) -split "`0") | Where-Object { $_ }
  }
  $changed = $changed | Sort-Object -Unique

  Write-Log ("检测到变化：{0} 个文件（tree {1}）" -f $changed.Count, $tree.Substring(0,8))
  foreach ($rel in $changed | Select-Object -First 20) { Write-Log "  · $rel" }

  Assert-NoSecrets -Files $changed

  foreach ($rel in $changed) {
    $full = Join-Path $RepoPath ($rel -replace '/', '\')
    if (Test-Path -LiteralPath $full) {
      $size = (Get-Item -LiteralPath $full).Length
      if ($size -gt 50MB) { throw "文件超过 50MB，已停止：$rel（$([math]::Round($size/1MB,1)) MB）" }
    }
  }

  $headTree = ''
  $localHead = ''
  if ($hasHead) {
    $headTree = (& $GitExe rev-parse --verify --quiet 'HEAD^{tree}').Trim()
    $localHead = (& $GitExe rev-parse --verify --quiet HEAD).Trim()
  }

  $message = "auto: $(Get-Date -Format 'yyyy-MM-dd HH:mm') ($($changed.Count) files)"

  if ($DryRun) {
    Write-Log "DryRun：本应提交 $($changed.Count) 个文件，消息：$message"
    exit 0
  }

  if ($headTree -ne $tree) {
    & $GitExe -c "user.name=$CommitName" -c "user.email=$CommitEmail" commit -m $message | Out-Null
    if ($LASTEXITCODE -ne 0) { throw 'git commit 失败。' }
    $localHead = (& $GitExe rev-parse HEAD).Trim()
    Write-Log "本地已提交：$localHead"
  } else {
    Write-Log '本地 HEAD 已包含当前内容，跳过 git commit。'
  }

  if ($NoRemote) {
    Save-State -Tree $tree -RemoteCommit '' -LocalHead $localHead
    Write-Log 'NoRemote：只做本地提交，不同步远程。'
    exit 0
  }

  $token = Get-GitHubToken
  $Headers = @{
    Authorization = "token $token"
    'User-Agent' = 'auto-github-sync'
    Accept = 'application/vnd.github+json'
  }
  $ApiBase = "https://api.github.com/repos/$Owner/$Repo"

  # 远程分支不存在时，先用 Contents API 建一个初始提交（空仓库不能直接建 blob）。
  try {
    $ref = Invoke-GitHub -Method GET -Path "/git/ref/heads/$Branch"
  } catch {
    $status = Get-HttpStatus $_
    if ($status -eq 409) {
      # 空仓库：GET ref 返回 409，Contents API 也不能直接建首个文件；用 Git Data API 建初始提交。
      Write-Log '远程是空仓库，先创建初始提交。'
      $readmePath = Join-Path $RepoPath 'README.md'
      $readmeText = if (Test-Path -LiteralPath $readmePath) { Get-Content -LiteralPath $readmePath -Raw } else { "# $Repo" }
      $initBlob = Invoke-GitHub -Method POST -Path '/git/blobs' -Body @{
        content = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($readmeText))
        encoding = 'base64'
      }
      $initTree = Invoke-GitHub -Method POST -Path '/git/trees' -Body @{
        tree = @(@{ path = 'README.md'; mode = '100644'; type = 'blob'; sha = $initBlob.sha })
      }
      $initCommit = Invoke-GitHub -Method POST -Path '/git/commits' -Body @{
        message = 'chore: init repository'
        tree = $initTree.sha
        parents = @()
        author = @{ name = $CommitName; email = $CommitEmail }
        committer = @{ name = $CommitName; email = $CommitEmail }
      }
      Invoke-GitHub -Method POST -Path '/git/refs' -Body @{
        ref = "refs/heads/$Branch"
        sha = $initCommit.sha
      } | Out-Null
      $ref = Invoke-GitHub -Method GET -Path "/git/ref/heads/$Branch"
    } elseif ($status -eq 404) {
      Write-Log '远程分支不存在，先初始化 README。'
      $readmePath = Join-Path $RepoPath 'README.md'
      $readmeText = if (Test-Path -LiteralPath $readmePath) { Get-Content -LiteralPath $readmePath -Raw } else { "# $Repo" }
      $readmeB64 = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes($readmeText))
      Invoke-GitHub -Method PUT -Path '/contents/README.md' -Body @{
        message = 'chore: init repository'
        content = $readmeB64
      } | Out-Null
      $ref = Invoke-GitHub -Method GET -Path "/git/ref/heads/$Branch"
    } else {
      throw
    }
  }

  $remoteHead = $ref.object.sha
  if ($state -and $state.remoteCommit -and $remoteHead -ne $state.remoteCommit) {
    throw "远程 $Branch 已被别处修改（期望 $($state.remoteCommit.Substring(0,8))，实际 $($remoteHead.Substring(0,8))），已停止，避免覆盖。"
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
      $size = Get-GitBlobSize -Sha $sha
      if ($size -gt 50MB) { throw "文件超过 50MB，已停止：$rel（$([math]::Round($size/1MB,1)) MB）" }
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
    author = @{ name = $CommitName; email = $CommitEmail }
    committer = @{ name = $CommitName; email = $CommitEmail }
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