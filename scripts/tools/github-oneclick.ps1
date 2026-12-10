[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$OutputEncoding = [System.Text.Encoding]::UTF8

# github-oneclick.ps1  --  一键把整个仓库传到 GitHub
#
# 这个脚本替你干掉的麻烦
# --------------------
#   1. token 不用手打：生成后你只要点「复制」，脚本从**剪贴板**里读
#      （40 位随机字符手打必错，而且打错了自己也看不出来）
#   2. 不用记命令顺序：脚本自己找 upload-to-github.mjs、自己找仓库根
#   3. 不用判断网络行不行：脚本自己决定能不能干
#   4. 传完不用自己验收：脚本逐个文件回读比对字节
#
# 你要做的只有 3 件事
# --------------------
#   1. 运行这个脚本
#   2. 在弹出来的网页上生成 token，点「复制」
#   3. 回到黑窗口按回车
#
# 关于 token 到底是什么
# --------------------
#   它是 GitHub 发给你的一串「一次性密码」，长这样：
#       ghp_后面跟 36 个随机字符
#   作用：证明「上传这个仓库的人确实是你」，不然 GitHub 不让陌生人往你账号里塞东西。
#   特性：GitHub **只显示一次**，关掉页面就再也看不到了。
#         所以生成后必须**立刻复制**。
#   安全：它等价于你的账号密码。存在你自己的机器上，用完可以随时删掉。
#         **不要发到任何聊天窗口里。**

$ErrorActionPreference = 'Continue'

function Write-Step {
    param([string]$Text)
    Write-Output ''
    Write-Output ('=== ' + $Text + ' ===')
}

function Write-Say {
    param([string]$Text)
    Write-Output ('  ' + $Text)
}

# ---------------------------------------------------------------------------
# 读剪贴板（PS 5.1 的 Get-Clipboard 没有 -Raw，而且多行时返回数组）
# ---------------------------------------------------------------------------
function Get-ClipText {
    $t = ''
    try {
        $items = Get-Clipboard -ErrorAction Stop
        foreach ($it in $items) { $t = $t + [string]$it }
    }
    catch {
        try {
            Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop
            $t = [System.Windows.Forms.Clipboard]::GetText()
        }
        catch {
            $t = ''
        }
    }
    return $t.Trim()
}

# ---------------------------------------------------------------------------
# 找 upload-to-github.mjs
# ---------------------------------------------------------------------------
function Find-Uploader {
    $cands = @()
    if ($PSScriptRoot) {
        $cands += (Join-Path $PSScriptRoot 'upload-to-github.mjs')
        $cands += (Join-Path $PSScriptRoot 'scripts\tools\upload-to-github.mjs')
    }
    $cands += (Join-Path (Get-Location).Path 'upload-to-github.mjs')
    $cands += (Join-Path (Get-Location).Path 'scripts\tools\upload-to-github.mjs')
    foreach ($c in $cands) {
        if (Test-Path -LiteralPath $c) { return (Resolve-Path -LiteralPath $c).Path }
    }
    return ''
}

# ---------------------------------------------------------------------------
# 找仓库根（往上找同时有 README.md 和 scripts 的那层）
# ---------------------------------------------------------------------------
function Find-RepoRoot {
    param([string]$UploaderPath)

    # 先从上传脚本所在位置往上找 —— 它通常就在仓库的 scripts\tools\ 下,
    # 这个位置比「当前目录」可靠得多(用户可能在外层目录里跑这个脚本)。
    if ($UploaderPath) {
        $dir = Split-Path -Parent $UploaderPath
        for ($i = 0; $i -lt 6; $i++) {
            if ((Test-Path (Join-Path $dir 'README.md')) -and (Test-Path (Join-Path $dir 'scripts'))) {
                return $dir
            }
            $up = Split-Path -Parent $dir
            if (-not $up -or $up -eq $dir) { break }
            $dir = $up
        }
    }

    $dir = (Get-Location).Path
    for ($i = 0; $i -lt 6; $i++) {
        if ((Test-Path (Join-Path $dir 'README.md')) -and (Test-Path (Join-Path $dir 'scripts'))) {
            return $dir
        }
        $up = Split-Path -Parent $dir
        if (-not $up -or $up -eq $dir) { break }
        $dir = $up
    }

    # 3) 前面都没找到, 就从当前目录**往下**搜两层。
    #    解压出来的结构常常是 外层目录\dsh-windows-toolkit\dsh-windows-toolkit\ ,
    #    站在外层跑也能找到真正的仓库根。
    $base = (Get-Location).Path
    $stack = @($base)
    for ($depth = 0; $depth -lt 2; $depth++) {
        $next = @()
        foreach ($d in $stack) {
            $kids = @()
            try { $kids = @(Get-ChildItem -LiteralPath $d -Directory -ErrorAction SilentlyContinue) } catch { $kids = @() }
            foreach ($k in $kids) {
                if ((Test-Path (Join-Path $k.FullName 'README.md')) -and (Test-Path (Join-Path $k.FullName 'scripts'))) {
                    return $k.FullName
                }
                $next += $k.FullName
            }
        }
        $stack = $next
        if ($stack.Count -eq 0) { break }
    }

    return ''
}

Write-Output ''
Write-Output '############################################'
Write-Output '#   一键上传到 GitHub                    #'
Write-Output '############################################'

# --- 1. node 在不在 ---
Write-Step '第 1 步：检查环境'
$nodeExe = ''
try {
    $nodeExe = (Get-Command node -ErrorAction Stop).Source
    Write-Say ('Node.js : ' + $nodeExe)
}
catch {
    Write-Say 'Node.js : **没找到**'
    Write-Output ''
    Write-Output '  这个脚本需要 Node.js。你的电脑上应该已经有了'
    Write-Output '  (dsh 就是用 npm 装的, npm 必须先有 Node)。'
    Write-Output '  如果真没有, 去 https://nodejs.org 装 LTS 版, 装完重开 PowerShell。'
    exit 1
}

$uploader = Find-Uploader
if ($uploader -eq '') {
    Write-Say 'upload-to-github.mjs : **没找到**'
    Write-Output ''
    Write-Output '  请把 upload-to-github.mjs 放到下面任意一个位置, 然后重新运行本脚本:'
    Write-Output '    1) 本脚本所在的文件夹'
    Write-Output '    2) 当前文件夹'
    Write-Output '    3) 当前文件夹\scripts\tools\'
    exit 1
}
Write-Say ('上传脚本 : ' + $uploader)

$root = Find-RepoRoot -UploaderPath $uploader
if ($root -eq '') {
    Write-Output ''
    Write-Output '  **没找到仓库内容。**'
    Write-Output ''
    Write-Output '  脚本要找的是「一个同时有 README.md 和 scripts 文件夹的目录」。'
    Write-Output '  你现在所在的目录里没有 —— 多半是**只下载了这两个脚本, 还没解压仓库**。'
    Write-Output ''
    Write-Output '  怎么办:'
    Write-Output '    1) 把 dsh-windows-toolkit.zip 解压到任意位置'
    Write-Output '       (解压出来一般有两层: xxx\dsh-windows-toolkit\dsh-windows-toolkit\, 里面那层才是仓库根)'
    Write-Output '    2) 把 github-oneclick.ps1 和 upload-to-github.mjs 复制到**那个内层文件夹**里'
    Write-Output '    3) 在那个文件夹里重新运行本脚本'
    Write-Output ''
    Write-Output '  (如果仓库确实在别的地方, 直接 cd 过去再运行本脚本就行)'
    exit 1
}
Write-Say ('仓库根目录 : ' + $root)

# --- 2. token ---
Write-Step '第 2 步：拿 token'
$token = ''
if ($env:GITHUB_TOKEN) {
    $token = ([string]$env:GITHUB_TOKEN).Trim()
    Write-Say '已经检测到环境变量 GITHUB_TOKEN, 直接用它。'
}

if ($token -eq '') {
    Write-Say '现在给你打开 GitHub 的 token 生成页。'
    Write-Say ''
    Write-Say '在那个网页上:'
    Write-Say '  1) Note 随便填个名字, 比如 dsh'
    Write-Say '  2) Expiration 选 90 days'
    Write-Say '  3) **勾上 repo** 这一项 (在列表中间偏上, 权限最大的那个)'
    Write-Say '  4) 拉到底, 点 Generate token'
    Write-Say '  5) 页面上会出现一串 ghp_ 开头的字符, 点旁边的复制按钮'
    Write-Say ''
    Write-Say '注意: 它**只显示一次**, 关掉页面就再也看不到了, 所以立刻复制。'
    Write-Say ''

    $null = Start-Process 'https://github.com/settings/tokens/new'
    Write-Say '浏览器已经打开。生成并复制后, 回到这个窗口按回车。'
    Write-Say '(如果浏览器没弹出来, 手动打开 https://github.com/settings/tokens/new )'
    Write-Say ''
    Write-Say '小提示: 你可以直接把 token 粘在这一行上, 也可以只按回车(脚本会自己去剪贴板拿)。'

    # 这里刻意做成「两种输入都收」:
    #   - 粘了 token 进来 -> 直接用, 不用再操作剪贴板
    #   - 只按回车       -> 去读剪贴板(这样 token 不会显示在屏幕上)
    $typed = ([string](Read-Host '复制好了就按回车（或直接把 token 粘上来）')).Trim()
    if ($typed -ne '') {
        $token = $typed
    }
    else {
        $token = Get-ClipText
        if ($token -eq '') {
            Write-Say '剪贴板里也没读到。'
            Write-Say '请把 token 粘贴到下面这行(会显示在屏幕上, 这是你自己的机器没关系):'
            $token = ([string](Read-Host '粘贴 token')).Trim()
        }
    }
}

# --- 3. 校验 token 长得对不对 ---
Write-Step '第 3 步：检查 token'
$tokenLen = ([string]$token).Length
Write-Say ('长度 : ' + [string]$tokenLen + ' 个字符')
if ($tokenLen -lt 20) {
    Write-Say '**太短了, 这不像 token。**'
    Write-Say '正常应该是 ghp_ 开头 + 36 个字符, 共 40 个。'
    Write-Say '请重新复制一次, 或者检查是不是复制少了。'
    exit 1
}
if ($token -like 'ghp_*' -or $token -like 'github_pat_*') {
    Write-Say '开头 : 正常'
}
else {
    Write-Say '开头 : 看着不像 ghp_ 开头, 但先往下走'
}
$masked = ('*' * [Math]::Min(8, $tokenLen)) + '...' + ([string]$token).Substring([Math]::Max(0, $tokenLen - 4))
Write-Say ('完整内容 : ' + $masked)

# --- 4. 用 API 验 token，顺便认出你的 GitHub 用户名 ---
Write-Step '第 4 步：验证 token（顺便认出你的 GitHub 用户名）'
$apiBase = 'https://api.github.com'
if ($env:GITHUB_API_BASE) { $apiBase = [string]$env:GITHUB_API_BASE }

$owner = ''
$sw3 = [System.Diagnostics.Stopwatch]::StartNew()
try {
    $me = Invoke-RestMethod -Uri ($apiBase + '/user') -Headers @{ 'Authorization' = 'Bearer ' + $token; 'User-Agent' = 'dsh-toolkit'; 'Accept' = 'application/vnd.github+json' } -TimeoutSec 30
    $sw3.Stop()
    $owner = [string]$me.login
    Write-Say ('token 有效, 验证用掉 ' + [string][int]$sw3.ElapsedMilliseconds + ' 毫秒')
    Write-Say ('你的 GitHub 用户名 : ' + $owner + '   <- 自动认出来的, 不用手输')
}
catch {
    $sw3.Stop()
    $statusCode = 0
    try {
        if ($_.Exception.Response -and $_.Exception.Response.StatusCode) {
            $statusCode = [int]$_.Exception.Response.StatusCode
        }
    } catch { $statusCode = 0 }
    Write-Say ('**验证失败** : HTTP ' + [string]$statusCode + '  ' + [string]$_.Exception.Message)
    Write-Say ''
    if ($statusCode -eq 401) {
        Write-Say '=> token 不对或已过期。回网页重新生成一个(记得勾 repo)。'
        Write-Say '   旧 token 如果还在, 去 https://github.com/settings/tokens 删掉。'
    }
    elseif ($statusCode -eq 403) {
        Write-Say '=> token 权限不够, 或者 GitHub 让你验证邮箱。'
        Write-Say '   重新生成 token 时把 repo 勾上; 顺便去邮箱点一下 GitHub 的验证邮件。'
    }
    elseif ($statusCode -eq 0) {
        Write-Say '=> 这是**网络问题**, 不是 token 的问题。'
        Write-Say '   token 大概率是好的, 直接重跑本脚本就行(剪贴板里还有 token)。'
    }
    else {
        Write-Say '=> 换个网络环境再试, 或者检查 API 地址。'
    }
    exit 1
}

# --- 5. 上传 ---
Write-Step '第 5 步：上传（仓库不存在时会先建一个私有的）'
$repoName = 'dsh-windows-toolkit'
if ($env:GITHUB_REPO_NAME) {
    $repoName = [string]$env:GITHUB_REPO_NAME
}
else {
    Write-Say '如果你已经在网页上建好了一个库, 名字要跟这里**完全一样**。'
    Write-Say '没建过就直接按回车(用默认名, 脚本会帮你建一个)。'
    $typedName = ([string](Read-Host '仓库名（只填名字，别粘整条网址）')).Trim()
    if ($typedName -ne '') {
        # 用户很可能把整条仓库网址粘进来了 —— 自动只取最后一段，并说明
        # （2026-12-09 真实踩过：仓库名变成 "https://github.com/xxx/yyy"，
        #   建库被 422 跳过，上传 blob 时 404，错误信息完全指不到真凶）
        if ($typedName -match '^https?://' -or $typedName -match 'github\.com/') {
            $last = ($typedName.TrimEnd('/') -split '/')[-1]
            Write-Say ('  你粘的是网址 —— 自动只取最后一段当仓库名: ' + $last)
            $typedName = $last
        }
        $repoName = $typedName
    }
}
Write-Say ('仓库名 : ' + $repoName)
Write-Say '可见性 : 仓库不存在时建成 Private（私有）；已存在则跳过建库，可见性保持原样'
Write-Say ''
Write-Say '下面会打印每一个 blob 的进度, 等它跑完...'
Write-Say ''

$env:GITHUB_TOKEN = $token

# **空字符串参数在 Windows PowerShell 5.1 里会被丢掉**, 导致后面所有参数左移一位,
# 表现为「owner 变成仓库名、--create-repo 变成仓库名」, 然后报一个毫无头绪的 404。
# 所以这里逐个挡一道: 有空的就不许往下走。
foreach ($need in @(@('root', $root), @('owner', $owner), @('repo', $repoName))) {
    if ([string]::IsNullOrEmpty([string]$need[1])) {
        Write-Output ''
        Write-Output ('  **参数 ' + $need[0] + ' 是空的**, 停下来别传了(空参数会被 PowerShell 丢掉, 后面全部错位)。')
        exit 1
    }
}

$nodeArgs = @($uploader, $root, $owner, $repoName, '--create-repo', '--verify')

# GitHub Enterprise Server 用的是 https://<公司域名>/api/v3，所以留个口子
if ($env:GITHUB_API_BASE) {
    $nodeArgs += '--api'
    $nodeArgs += [string]$env:GITHUB_API_BASE
}

# 把 node 的输出**收下来** —— 失败时才能告诉你到底哪一行出的问题
$nodeOut = @()
& $nodeExe @nodeArgs 2>&1 | ForEach-Object {
    $line = [string]$_
    Write-Output $line
    $nodeOut += $line
}
$exitCode = $LASTEXITCODE
if ($null -eq $exitCode) { $exitCode = 0 }

# 顺手存一份日志，万一还失败，至少有完整现场
$logDir = $env:TEMP
if (-not $logDir) { $logDir = $env:TMP }
if (-not $logDir) { $logDir = (Get-Location).Path }
$logFile = Join-Path $logDir 'github-upload-log.txt'
try {
    Set-Content -LiteralPath $logFile -Value $nodeOut -Encoding UTF8
} catch { }

Write-Output ''
if ($exitCode -eq 0) {
    Write-Step '完成'
    Write-Say ('仓库地址: https://github.com/' + $owner + '/' + $repoName)
    Write-Say ''
    Write-Say '下一步 (做 1 和 3 就行):'
    Write-Say '  1) 打开上面的地址, 看一眼 README 渲染正常不正常'
    Write-Say '  2) 想转公开: Settings -> General -> Danger Zone -> Change visibility -> Public'
    Write-Say '  3) **把 token 删掉**: https://github.com/settings/tokens'
    Write-Say '     既然上传完了, 这个 token 就没有用了, 删掉最安全。'
}
else {
    Write-Step '没成功'
    Write-Say ('退出码 : ' + [string]$exitCode)

    # 把真正的错误行挑出来 —— 这一段是关键:
    # 以前只给退出码, 等于什么都没说, 用户只能截图来问。
    $errLines = @()
    foreach ($l in $nodeOut) {
        if ($l -match '\[X\]' -or $l -match '❌' -or $l -match '-> ' -or $l -match 'Error:' -or $l -match 'fetch failed' -or $l -match 'ETIMEDOUT' -or $l -match 'ECONNRESET' -or $l -match 'ENOTFOUND') {
            $errLines += $l
        }
    }
    if ($errLines.Count -gt 0) {
        Write-Say ''
        Write-Say '**真正的错误是这几行:**'
        foreach ($e in $errLines) { Write-Say ('  ' + $e) }
    }
    else {
        Write-Say ''
        Write-Say '没挑出明确的错误行, 看上面 node 的完整输出。'
    }

    Write-Say ''
    Write-Say '常见原因:'
    Write-Say '  - 401 / Bad credentials : token 不对或已过期, 重新生成一个'
    Write-Say '  - 403                  : token 少了 repo 权限, 回网页把 repo 勾上重新生成'
    Write-Say '  - 404 Not Found        : 仓库名被别人占了, 换个名字'
    Write-Say '  - 超时 / ECONNRESET    : 网络抖动, 重跑一次本脚本'
    Write-Say ''
    Write-Say ('上面那几行就是原因, 不用截图。完整日志在: ' + $logFile)
}

Write-Output ''
exit $exitCode
