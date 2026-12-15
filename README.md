# auto-github-sync

一个不依赖 `git push` 的 Windows 自动提交工具：**工作区内容哈希变了才提交**，本地 `git commit` 后通过 GitHub Git Data API 同步到远程分支。

适合这种网络环境：`github.com:443` 被重置/超时，但 `api.github.com` 可以正常访问。

## 它做什么

1. 每 5 分钟检查一次工作区（由计划任务触发）。
2. `git add -A` 后用 `git write-tree` 算内容哈希；和上次记录的哈希一样就直接退出，不产生空提交。
3. 有变化时先做安全检查：疑似密钥、单文件超过 50MB，直接停止。
4. 本地 `git commit`（消息 `auto: yyyy-MM-dd HH:mm (N files)`）。
5. 通过 GitHub API 创建 blob / tree / commit，再更新远程分支引用。
6. 只上传远程缺失或内容不同的文件，其余复用远程 blob，节省时间和 API 配额。

## 快速开始

要求：Windows 10/11、PowerShell 5.1+、Git、已登录过 GitHub（凭据管理器里有 `git:https://github.com`）。

> 远程仓库必须已经有一个初始提交（新建仓库时勾选 “Add a README file”）。GitHub 不允许通过 API 往完全空的仓库写第一个提交。

```powershell
# 1. 进入你的项目目录
cd D:\code\my-project

# 2. 确认已经是 git 仓库，并且有 origin
git remote -v

# 3. 试跑，不提交、不推送
powershell -NoProfile -ExecutionPolicy Bypass -File H:\tools\auto-github-sync\auto-github.ps1 -RepoPath . -DryRun

# 4. 真跑一次
powershell -NoProfile -ExecutionPolicy Bypass -File H:\tools\auto-github-sync\auto-github.ps1 -RepoPath .
```

## 安装成计划任务

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File H:\tools\auto-github-sync\install-task.ps1 `
  -RepoPath D:\code\my-project `
  -TaskName MyProject-AutoGitHub `
  -Minutes 5
```

默认任务名 `AutoGitHubSync`。安装后可以手动触发：

```powershell
schtasks /run /tn MyProject-AutoGitHub
```

卸载：

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File H:\tools\auto-github-sync\uninstall-task.ps1 -TaskName MyProject-AutoGitHub
```

## 参数

| 参数 | 默认 | 说明 |
| --- | --- | --- |
| `-RepoPath` | 当前目录 | 要监控的 git 仓库 |
| `-Owner` | 从 `origin` 解析 | GitHub 用户/组织 |
| `-Repo` | 从 `origin` 解析 | GitHub 仓库名 |
| `-Branch` | `main` | 远程分支 |
| `-GitExe` | `git` | git 可执行文件 |
| `-StateRoot` | `%LOCALAPPDATA%\AutoGitHubSync` | 状态、日志、锁文件目录 |
| `-CommitName` / `-CommitEmail` | 仓库 owner | 本地提交身份 |
| `-DryRun` | 关 | 只报告变化，不 commit、不推送 |
| `-NoRemote` | 关 | 只做本地 commit |

## Token 从哪来

按优先级：

1. 环境变量 `GITHUB_TOKEN`
2. 环境变量 `GH_TOKEN`
3. Windows 凭据管理器 `git:https://github.com`
4. Windows 凭据管理器 `git:https://<owner>@github.com`

Token 需要 `repo` 权限。**脚本不会把 token 写进任何文件。**

## 日志与状态

- 日志：`%LOCALAPPDATA%\AutoGitHubSync\auto-github.log`
- 状态：`%LOCALAPPDATA%\AutoGitHubSync\state-<owner>-<repo>.json`
- 锁：`%LOCALAPPDATA%\AutoGitHubSync\auto-github.lock`
- 计划任务日志：`%LOCALAPPDATA%\AutoGitHubSync\scheduler.log`

## 安全边界

- 不执行 `git push`，不依赖 22/443 的 git 协议。
- 检测到 `sk-`、`ghp_`、`github_pat_`、私钥、明文 `api_key/password` 会停止并报错。
- 单文件超过 50MB 会停止，避免 GitHub API 失败。
- 远程分支被别处改过（和上次记录的 `remoteCommit` 不一致）时停止，避免覆盖别人的提交。
- 只适合个人仓库或你有写权限的仓库；多人同时提交请改用正常 `git push` 流程。

## 已知限制

- 本地 git 历史和远程 API 历史是两条独立历史，文件树一致但 commit 父子关系不同。**不要在同一分支上再手工 `git push`**，否则会被“远程已被别处修改”拦住。
- 不支持 Git LFS、子模块、文件删除以外的复杂合并。
- 计划任务默认只在用户登录时运行，因为需要读取当前用户的凭据管理器。

## License

MIT