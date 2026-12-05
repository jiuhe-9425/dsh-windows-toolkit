#Requires -Version 5.1
<#
    verify-memory.ps1  ——  记忆库权威验收（不经过模型）

    为什么不用聊天界面判断：
        会话B 答出"F 盘"有两种可能：
          a) 模型真的从 memory_search 工具里读到了 -> 记忆库工作正常
          b) 模型从上下文里猜的 / 幻觉              -> 记忆库其实没写进去
        聊天界面【区分不了这两种】。
        本脚本直接查 memory.db —— 库里有没有那条记忆，是唯一的事实。

    跑法：
        powershell -ExecutionPolicy Bypass -File .\verify-memory.ps1
        powershell -ExecutionPolicy Bypass -File .\verify-memory.ps1 -Search "F 盘"

    前提：memory-server.js 里有 --list / --stats / --search 三个模式。

    2026-11-27 修复：第 3/4/5 步之前没有给 node 子进程传 MEMORY_DB，
        memory-server.js 回落到默认路径 %LOCALAPPDATA%\dsh-memory\memory.db，
        那是另一个空库 -> 误判成"库里是空的"。
        现在显式传 MEMORY_DB，并在第 4 步做双库一致性校验。
#>

param([string]$Search = '')

[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$OutputEncoding = [System.Text.Encoding]::UTF8
$ErrorActionPreference = 'Continue'

$ScriptRoot = $PSScriptRoot
if (-not $ScriptRoot) { $ScriptRoot = Split-Path -Parent $MyInvocation.MyCommand.Path }


# 安全拼接：底座为空就返回 $null，不抛 Join-Path 的参数绑定错误
function Join-Safe {
    param([string]$Base, [string]$Leaf)
    if (-not $Base) { return $null }
    if (-not $Leaf) { return $null }
    return (Join-Path $Base $Leaf)
}

function Write-Head([string]$t) {
    Write-Host ''
    Write-Host "=== $t " -ForegroundColor Cyan -NoNewline
    Write-Host ('-' * 60) -ForegroundColor DarkCyan
}
function Write-Ok([string]$t)   { Write-Host "  [OK]   $t" -ForegroundColor Green }
function Write-Bad([string]$t)  { Write-Host "  [X]    $t" -ForegroundColor Red }
function Write-Warn2([string]$t){ Write-Host "  [!]    $t" -ForegroundColor Yellow }
function Write-Info([string]$t) { Write-Host "         $t" -ForegroundColor Gray }

# node 的噪音行（不影响功能，但会污染输出）
$NoisePattern = 'ExperimentalWarning|MODULE_TYPELESS_PACKAGE_JSON|trace-warnings|Reparsing as ES module|To eliminate this warning'

function Invoke-Node {
    param(
        [string]$Js,
        [string[]]$NodeArgs,
        [int]$TimeoutSec = 30,
        [hashtable]$EnvVars = $null
    )
    # 关键：不能直接用 & node ... | Out-String
    #   1) 管道要等进程【退出】才结束 -> 不支持的参数会让它掉进 MCP 服务端模式，
    #      然后永远等 stdin -> 整个脚本卡死（用户实机就是这么挂的）
    #   2) 没有超时
    # 这里改用 Process：显式超时 + 立刻关掉 stdin（就算掉进服务端模式也会退出）
    $lines = @()
    $proc = $null
    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = 'node'
        $psi.UseShellExecute = $false
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.RedirectStandardInput = $true
        $psi.CreateNoWindow = $true
        $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
        $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8

        # ---- 关键：把 MEMORY_DB 透传给子进程 ----
        # 不透传的话，memory-server.js 会回落到它的【默认路径】
        #     %LOCALAPPDATA%\dsh-memory\memory.db
        # 那是【另一个库】，dsh 根本不用它（dsh 用的是 .dsh\memory\memory.db）。
        # 症状：第 1 步明明显示 .dsh 下有 memory.db，第 3/4/5 步却全是 0。
        if ($EnvVars) {
            foreach ($k in @($EnvVars.Keys)) {
                $v = [string]$EnvVars[$k]
                if ($v) { $psi.EnvironmentVariables[$k] = $v }
            }
        }

        $argStr = '"' + $Js + '"'
        foreach ($a in $NodeArgs) { $argStr += ' "' + $a + '"' }
        $psi.Arguments = $argStr

        $proc = New-Object System.Diagnostics.Process
        $proc.StartInfo = $psi
        [void]$proc.Start()
        try { $proc.StandardInput.Close() } catch { }
        $tOut = $proc.StandardOutput.ReadToEndAsync()
        $tErr = $proc.StandardError.ReadToEndAsync()

        if (-not $proc.WaitForExit($TimeoutSec * 1000)) {
            try { $proc.Kill() } catch { }
            try { [void]$proc.WaitForExit(3000) } catch { }
            $script:NodeTimedOut = $true
            Write-Warn2 ("node 调用超时（" + $TimeoutSec + " 秒）已中止")
            Write-Info "最可能的原因：这份 memory-server.js 【不认识 --list】"
            Write-Info "（--list 是 v1.3 才加的），于是掉进 MCP 服务端模式永远等 stdin"
            Write-Info "-> 把最新的 memory-server.js 重新拷到 F:\ 覆盖旧的"
            return @()
        }
        try { $proc.WaitForExit() } catch { }
        $raw = ''
        try { $raw = $tOut.Result } catch { }
        $err = ''
        try { $err = $tErr.Result } catch { }
        $raw = $raw + "`n" + $err
    } catch {
        $raw = ''
    } finally {
        if ($proc) { try { $proc.Dispose() } catch { } }
    }
    foreach ($l in ($raw -split "`r?`n")) {
        if ($l -match $NoisePattern) { continue }
        if ($l.Trim() -eq '') { continue }
        $lines += $l
    }
    # 必须用 ",$lines"：只有一个元素时，return $lines 会被展开成【标量字符串】，
    # 调用方 $x[0] 就会取到第一个字符而不是首元素（这个坑我栽过三次）
    return ,$lines
}

# ---------------------------------------------------------------------------
# 定位 memory-server.js —— 优先用 dsh 的 patch 里登记的那个（那才是真正被加载的）
# ---------------------------------------------------------------------------
function Find-MemoryServer {
    $same = Join-Path $ScriptRoot 'memory-server.js'
    if (Test-Path -LiteralPath $same) { return $same }
    $patch = Join-Safe $env:USERPROFILE '.dsh\profiles\web\cordis.patch.yml'
    if ($patch -and (Test-Path -LiteralPath $patch)) {
        $txt = Get-Content -LiteralPath $patch -Raw -Encoding UTF8 -ErrorAction SilentlyContinue
        if ($txt) {
            $m = [regex]::Match($txt, '(?m)^\s*-\s*(.+memory-server\.js)\s*$')
            if ($m.Success) {
                $p = $m.Groups[1].Value.Trim()
                if (Test-Path -LiteralPath $p) { return $p }
            }
        }
    }
    foreach ($d in @('F:\', (Join-Path $env:USERPROFILE ''), $ScriptRoot)) {
        if (-not $d) { continue }
        $c = Join-Path $d 'memory-server.js'
        if (Test-Path -LiteralPath $c) { return $c }
    }
    return $null
}

# 路径归一化：把 / 和 \ 统一成 \ 再小写，只用于【比较】两个路径是不是同一个
function Norm-DbPath {
    param([string]$x)
    if (-not $x) { return '' }
    $t = $x.Replace('/', '\')
    # 把连续的多个分隔符压成一个，防止 "C:\\Users" 和 "C:\Users" 判成不同
    $t = $t -replace '\\+', '\'
    return $t.ToLowerInvariant()
}

# 从 dsh patch 里取 MEMORY_DB（和 dsh 用的绝对一致）
function Find-MemoryDb {
    # 扫描 .dsh\profiles\*\cordis.patch.yml（不只 'web' 这一个 profile）
    $cands = @()
    $profDir = Join-Safe $env:USERPROFILE '.dsh\profiles'
    if ($profDir -and (Test-Path -LiteralPath $profDir)) {
        foreach ($pp in @(Get-ChildItem -LiteralPath $profDir -Directory -ErrorAction SilentlyContinue)) {
            $pf = Join-Path $pp.FullName 'cordis.patch.yml'
            if (Test-Path -LiteralPath $pf) { $cands += $pf }
        }
    }
    foreach ($pf in $cands) {
        $txt = Get-Content -LiteralPath $pf -Raw -Encoding UTF8 -ErrorAction SilentlyContinue
        if ($txt) {
            $m = [regex]::Match($txt, '(?m)^\s*MEMORY_DB:\s*(\S+)\s*$')
            if ($m.Success) {
                # 原样值优先：node 收到的必须和 dsh 传给 MCP 客户端的完全一致
                $p = $m.Groups[1].Value.Trim().Trim('"').Trim("'")
                if ($p -and (Test-Path -LiteralPath $p)) { return $p }
                # 备选：只把 / 换成 \ 再试一次（Windows 上等价，Linux 上无效）
                $alt = $p.Replace('/', '\')
                if ($alt -and (Test-Path -LiteralPath $alt)) { return $alt }
            }
        }
    }
    if ($env:MEMORY_DB) { return $env:MEMORY_DB }
    $def = Join-Safe $env:USERPROFILE '.dsh\memory\memory.db'
    if ($def) { return $def }
    return (Join-Safe $env:HOME '.dsh\memory\memory.db')
}

Write-Host ''
Write-Host '  记忆库权威验收（直接查库，不经过模型）' -ForegroundColor White

# ===========================================================================
Write-Head '1/5  定位记忆库文件'
# ===========================================================================
$js = Find-MemoryServer
if (-not $js) {
    Write-Bad "找不到 memory-server.js"
    Write-Info "把它放在和本脚本同一个目录，或在 dsh 的 patch 里登记"
    exit 1
}
Write-Ok "memory-server.js = $js"

$db = Find-MemoryDb
if (-not $db) {
    Write-Bad "找不到 dsh 正在用的记忆库路径（patch 里没有 MEMORY_DB）"
    Write-Info "先跑 setup-memory.ps1 重新注册记忆库"
    exit 1
}
# 这一行是本次修复的核心：后面 3/4/5 步全都用这个路径查库
$script:MemEnv = @{ MEMORY_DB = $db }
$dbDir = Split-Path -Parent $db
if (Test-Path -LiteralPath $db) {
    $sz = 0
    try {
        $sum = (Get-ChildItem -LiteralPath $dbDir -Filter 'memory.db*' -File -Force -ErrorAction SilentlyContinue |
                Measure-Object -Property Length -Sum)
        $sz = [double]$sum.Sum
    } catch { }
    # 显示用 Windows 形态更好读；但传给 node 的必须是原样值（见上）
    $dbShow = $db
    if ($db -match '^[A-Za-z]:') { $dbShow = $db.Replace('/', '\') }
    Write-Ok ("memory.db = " + $dbShow + "  (" + [math]::Round($sz / 1048576, 2) + " MB)")
    Write-Info "后面第 3/4/5 步都会带着 MEMORY_DB 查询【这个】库" 
} else {
    Write-Warn2 ("数据库还不存在：" + $db)
    Write-Info "先在 dsh 里说一句话触发写入"
}

# ===========================================================================
Write-Head '2/5  检查 memory-server.js 版本'
# ===========================================================================
$script:NodeTimedOut = $false
$verLines = Invoke-Node -Js $js -NodeArgs @('--version') -TimeoutSec 20
if ($verLines.Count -gt 0) {
    Write-Host ("    " + $verLines[0]) -ForegroundColor White
    $hasList = $false
    foreach ($v in $verLines) {
        if ($v -match '--list') { $hasList = $true }
    }
    if ($hasList) {
        Write-Ok "这份支持 --list，可以继续"
    } else {
        Write-Bad "这份【不支持 --list】（--list 是 v1.3 才加的）"
        Write-Info "把最新的 memory-server.js 重新拷到 F:\ 覆盖旧的，然后再跑本脚本"
        Write-Info "不然命令会掉进 MCP 服务端模式，永远等 stdin -> 卡死"
    }
} else {
    Write-Warn2 "读不到版本号（同目录没有 memory-server.js，后面会从 dsh patch 里找）"
}

# ===========================================================================
Write-Head '3/5  库里的实际内容（这是事实，不经过模型）'
# ===========================================================================
$listLines = Invoke-Node -Js $js -NodeArgs @('--list') -TimeoutSec 30 -EnvVars $script:MemEnv
if ($listLines.Count -eq 0) {
    Write-Bad "没能读到内容（node 可能没装，或路径不对）"
} else {
    foreach ($l in $listLines) { Write-Host ("    " + $l) -ForegroundColor White }
    $first = $listLines[0]
    if ($first -match '共\s+(\d+)\s+条记忆') {
        $cnt = 0
        if ($matches -and $matches.Count -gt 1) { $cnt = [int]$matches[1] }
        if ($cnt -gt 0) { Write-Ok ("库里有 " + $cnt + " 条记忆") }
        else { Write-Warn2 "库里还是空的 —— 写入没成功" }
    }
}

# ===========================================================================
Write-Head '4/5  统计与向量化状态'
# ===========================================================================
$statLines = Invoke-Node -Js $js -NodeArgs @('--stats') -TimeoutSec 60 -EnvVars $script:MemEnv
$statTxt = ($statLines -join "`n")
foreach ($l in $statLines) { Write-Host ("    " + $l) -ForegroundColor Gray }

# 双库一致性：stats 回报的 dbPath 必须等于第 1 步定位的 db
# 不等 = 又查错库了（历史上就是这么误判成"库里是空的"）
# ---- 解析 stats 的 JSON ----
# 坑：dbPath 是 JSON 字符串，反斜杠被转义成了 \\。
# 用正则抓 JSON 原文抓到的是 "C:\\Users\\..."（双反斜杠），
# 而 dsh 用的路径是单反斜杠 —— 明明是同一个文件，却被判成"不是同一个库"。
# 必须交给 JSON 解析器来反转义。
$statObj = $null
$jStart = $statTxt.IndexOf('{')
$jEnd = $statTxt.LastIndexOf('}')
if ($jStart -ge 0 -and $jEnd -gt $jStart) {
    try {
        $statObj = ($statTxt.Substring($jStart, $jEnd - $jStart + 1)) | ConvertFrom-Json
    } catch {
        $statObj = $null
    }
}
$childDb = ''
if ($statObj) { $childDb = [string]$statObj.dbPath }
if (-not $childDb -and $statTxt -match '"dbPath"\s*:\s*"([^"]*)"') {
    # 兜底：正则抓到的也必须先反转义
    $childDb = $matches[1] -replace '\\\\', '\'
}
if ($childDb) {
    $a = $childDb
    $b = $db
    if ((Norm-DbPath $a) -eq (Norm-DbPath $b)) {
        Write-Ok "路径一致：查的就是 dsh 正在用的那个库"
    } else {
        Write-Bad "查的库和 dsh 用的库不是同一个！下面这个数字不作数"
        Write-Info ("  实际查的：" + $a)
        Write-Info ("  dsh 用的：" + $b)
    }
}

if ($statTxt -match '"embedState"\s*:\s*"(\w+)"') {
    $es = $matches[1]
    if ($es -eq 'ok') { Write-Ok "embedState = ok -> 向量通路可用（写入时自动向量化）" }
    else { Write-Warn2 ("embedState = " + $es + " -> 没向量，只有关键词检索") }
}
if ($statTxt -match '"total"\s*:\s*(\d+)') {
    $tot = 0
    if ($matches -and $matches.Count -gt 1) { $tot = [int]$matches[1] }
    Write-Info ("总条数 = " + $tot)
}

# ===========================================================================
Write-Head '5/5  检索命中测试'
# ===========================================================================
if ($Search) {
    $q = $Search
} else {
    $q = ''
    # 优先用标题（短、准）
    foreach ($l in $listLines) {
        if ($l -match '^#\d+\s+\[\w+\]\s+(.+?)\s{2,}') { $q = $matches[1].Trim(); break }
    }
    # 没有标题就用第一条正文的前 8 个字（中文 trigram 至少要 3 个字）
    if (-not $q) {
        foreach ($l in $listLines) {
            if ($l -match '^\s{4}(\S.*)$') {
                $c = $matches[1].Trim()
                if ($c.Length -gt 8) { $c = $c.Substring(0, 8) }
                $q = $c
                break
            }
        }
    }
    if (-not $q) { $q = '记忆' }
}
Write-Info ("检索词：" + $q)
$sr = Invoke-Node -Js $js -NodeArgs (@('--search') + @($q)) -TimeoutSec 60 -EnvVars $script:MemEnv
foreach ($l in $sr) { Write-Host ("    " + $l) -ForegroundColor White }
if ($sr.Count -gt 0) {
    $head = $sr[0]
    if ($head -match '命中=(\d+)') {
        $n = 0
        if ($matches -and $matches.Count -gt 1) { $n = [int]$matches[1] }
        if ($n -gt 0) { Write-Ok ("检索命中 " + $n + " 条") }
        else { Write-Warn2 "检索没命中" }
    }
}

# ===========================================================================
Write-Host ''
Write-Host '  ---------------- 判定 ----------------' -ForegroundColor White
Write-Host ''
Write-Info '记忆库工作正常的标志：'
Write-Info '  1) 第 3 步能列出至少 1 条带内容的记忆'
Write-Info '  2) 第 4 步 embedState = ok（向量通路可用）'
Write-Info '  3) 第 5 步检索能命中'
Write-Info ''
Write-Info '如果 1、3 都过了，跨会话记忆就是真的通了 ——'
Write-Info '会话B 答出"F 盘"就不是猜的，是从库里读出来的。'
Write-Host ''
