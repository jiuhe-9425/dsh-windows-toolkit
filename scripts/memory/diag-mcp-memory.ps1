#Requires -Version 5.1
<#
    diag-mcp-memory.ps1  ——  诊断 dsh 拉不起 MCP 记忆服务的原因

    症状（dsh Web UI 里看到的）：
        工具调用 · Error: mcp-client(memory): server is disconnected
        然后 dsh 的 agent 弹出「Confirm Action」问你
        「是否希望我继续尝试连接 MCP 服务器 'memory'」。

    这说明：
        - 模型侧是好的（它主动去调 memory_write 了）
        - 但 dsh 拉起的那个 memory-server.js 进程【没能活下来】

    本脚本六层，从配置到真实拉起逐层剥：
        1. 把 dsh patch 里 mcp-memory 的配置原样打印出来
        2. 逐个路径体检（command / args / cwd / MEMORY_DB）
        3. 【关键】完全按 patch 的 command+args+env+cwd 原样拉起一次，
           抓 stdout / stderr / 退出码 —— 真实报错就在这里
        4. 再试一次：把 patch 的 env 合并进父进程环境（模拟 dsh 是合并而非替换）
        5. 从 dsh 日志里捞 MCP 相关线索
        6. 【验收】按 patch 的配置真做一次 MCP 握手，看工具列表出不出来了

    跑法：
        powershell -ExecutionPolicy Bypass -File .\diag-mcp-memory.ps1
        powershell -ExecutionPolicy Bypass -File .\diag-mcp-memory.ps1 -Profile web

    只读，不改任何配置。
#>

[CmdletBinding()]
param(
    [string] $Profile = 'web',
    [string] $DshHome = '',
    [int]    $TimeoutSec = 15
)

try {
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
} catch { }
$OutputEncoding = [System.Text.Encoding]::UTF8
$ErrorActionPreference = 'Continue'

if (-not $DshHome) { $DshHome = Join-Path $env:USERPROFILE '.dsh' }

function Write-Step {
    param([string]$t)
    Write-Host ''
    Write-Host ("=== " + $t + " ") -ForegroundColor Cyan -NoNewline
    Write-Host ('-' * 55) -ForegroundColor DarkCyan
}
function Write-Ok([string]$t)    { Write-Host "  [OK]   $t" -ForegroundColor Green }
function Write-Bad([string]$t)   { Write-Host "  [X]    $t" -ForegroundColor Red }
function Write-Warn2([string]$t) { Write-Host "  [!]    $t" -ForegroundColor Yellow }
function Write-Info([string]$t)  { Write-Host "         $t" -ForegroundColor Gray }
function Write-Src([string]$t)   { Write-Host ("    > " + $t) -ForegroundColor White }

function Join-Safe {
    param([string]$Base, [string]$Leaf)
    if (-not $Base) { return $null }
    if (-not $Leaf) { return $null }
    return (Join-Path $Base $Leaf)
}

function Unquote {
    param([string]$v)
    if (-not $v) { return $v }
    $t = $v.Trim()
    if ($t.Length -ge 2) {
        if (($t.StartsWith("'") -and $t.EndsWith("'")) -or ($t.StartsWith('"') -and $t.EndsWith('"'))) {
            $t = $t.Substring(1, $t.Length - 2)
        }
    }
    return $t
}

# ---------------------------------------------------------------------------
# 解析 patch 里 mcp-memory 那一块
# ---------------------------------------------------------------------------
function Read-McpBlock {
    param([string]$PatchPath)

    $res = @{
        Found    = $false
        Command  = ''
        Args     = @()
        Env      = @{}
        Cwd      = ''
        Raw      = @()
    }

    if (-not (Test-Path -LiteralPath $PatchPath)) { return $res }

    $lines = @(Get-Content -LiteralPath $PatchPath -Encoding UTF8 -ErrorAction SilentlyContinue)
    if ($lines.Count -eq 0) { return $res }

    $startIdx = -1
    $idIndent = 0
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $t = ($lines[$i] -replace '\s+$', '')
        if ($t -match '^(\s*)-\s*id:\s*["'']?mcp-memory["'']?\s*$') {
            $startIdx = $i
            $idIndent = $matches[1].Length
            break
        }
    }
    if ($startIdx -lt 0) { return $res }

    $res.Found = $true
    $block = @()
    for ($i = $startIdx; $i -lt $lines.Count; $i++) {
        $line = $lines[$i]
        $trim = ($line -replace '\s+$', '')
        if ($i -gt $startIdx) {
            # 遇到同级的新列表项就收工
            if ($trim -match '^(\s*)-\s') {
                $ind = $matches[1].Length
                if ($ind -le $idIndent) { break }
            }
        }
        $block += $line
    }
    $res.Raw = $block

    # args / env 是"块"，块里的子项缩进比块本身【更深】。
    # 下一个同级的键（cwd / toolCallTimeoutMs / failOnStartupError）
    # 缩进和块头一样深 -> 到这里块就结束了。
    # 不看缩进的话，cwd 会被当成 env 变量吞掉（这个坑我栽过）。
    $mode = ''
    $modeIndent = -1
    foreach ($line in $block) {
        $trim = ($line -replace '\s+$', '')
        if (-not $trim.Trim()) { continue }

        $ind = 0
        if ($trim -match '^(\s*)') { $ind = $matches[1].Length }

        if ($mode -eq 'args') {
            if (($ind -gt $modeIndent) -and ($trim -match '^\s*-\s+(.+?)\s*$')) {
                $res.Args += (Unquote $matches[1])
                continue
            }
            $mode = ''
        }
        if ($mode -eq 'env') {
            if (($ind -gt $modeIndent) -and ($trim -match '^\s*([A-Za-z_][A-Za-z0-9_]*):\s*(.*?)\s*$')) {
                $res.Env[$matches[1]] = (Unquote $matches[2])
                continue
            }
            $mode = ''
        }

        if ($trim -match '^\s*command:\s*(.*?)\s*$')      { $res.Command = (Unquote $matches[1]); continue }
        if ($trim -match '^\s*cwd:\s*(.*?)\s*$')          { $res.Cwd     = (Unquote $matches[1]); continue }
        if ($trim -match '^\s*args:\s*$')                 { $mode = 'args'; $modeIndent = $ind; continue }
        if ($trim -match '^\s*env:\s*$')                  { $mode = 'env';  $modeIndent = $ind; continue }
    }
    return $res
}

# ---------------------------------------------------------------------------
# 按 patch 的配置真拉一次进程
# ---------------------------------------------------------------------------
function Invoke-McpSpawn {
    param(
        [string]   $Command,
        [string[]] $McpArgs,
        [hashtable]$EnvVars,
        [string]   $Cwd,
        [string]   $EnvMode,       # 'replace' = 只给 patch 里的（模拟 dsh 整体替换）
        [int]      $TimeoutSec
    )

    $out = @{
        ExitCode = $null
        Stdout   = ''
        Stderr   = ''
        SpawnErr = ''
        TimedOut = $false
    }

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.RedirectStandardInput = $true
    $psi.CreateNoWindow = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
    $psi.FileName = $Command

    $argStr = ''
    foreach ($a in $McpArgs) { $argStr += ' "' + $a + '"' }
    $psi.Arguments = $argStr

    if ($Cwd) {
        try { $psi.WorkingDirectory = $Cwd } catch { }
    }

    try {
        if ($EnvMode -eq 'replace') {
            # 模拟"子进程环境 = patch 里写的那些"，不带 PATH/SystemRoot 等
            $psi.EnvironmentVariables.Clear()
        }
        if ($EnvVars) {
            foreach ($k in @($EnvVars.Keys)) {
                $v = [string]$EnvVars[$k]
                if ($v) { $psi.EnvironmentVariables[$k] = $v }
            }
        }
    } catch {
        $out.SpawnErr = "设置环境变量失败：" + $_.Exception.Message
        return $out
    }

    $proc = $null
    try {
        $proc = New-Object System.Diagnostics.Process
        $proc.StartInfo = $psi
        try {
            [void]$proc.Start()
        } catch {
            $out.SpawnErr = $_.Exception.Message
            return $out
        }
        try { $proc.StandardInput.Close() } catch { }
        $tOut = $proc.StandardOutput.ReadToEndAsync()
        $tErr = $proc.StandardError.ReadToEndAsync()
        if (-not $proc.WaitForExit($TimeoutSec * 1000)) {
            $out.TimedOut = $true
            try { $proc.Kill() } catch { }
            try { [void]$proc.WaitForExit(3000) } catch { }
        } else {
            try { $proc.WaitForExit() } catch { }
        }
        try { $out.Stdout = $tOut.Result } catch { }
        try { $out.Stderr = $tErr.Result } catch { }
        try { $out.ExitCode = $proc.ExitCode } catch { }
    } catch {
        $out.SpawnErr = $_.Exception.Message
    } finally {
        if ($proc) { try { $proc.Dispose() } catch { } }
    }
    return $out
}

# ---------------------------------------------------------------------------
# 真握手：按 patch 的配置拉起来，发 initialize + tools/list，
# 看服务端到底答不答、答什么工具。
#
# 手法：把两条 JSON-RPC 写进 stdin，然后【等 400ms】再关掉 stdin。
# 服务端是"换行分隔 JSON"的 stdio 协议，收完就回包；
# 关掉 stdin 它就会退出，ReadToEndAsync 才能拿到全部输出。
# 那 400ms 是给回包留的余量 —— 少了会偶发拿不到。
# ---------------------------------------------------------------------------
function Invoke-McpHandshake {
    param(
        [string]   $Command,
        [string[]] $McpArgs,
        [hashtable]$EnvVars,
        [string]   $Cwd,
        [int]      $TimeoutSec
    )

    $out = @{
        Ok        = $false
        Reply     = ''
        Tools     = @()
        ExitCode  = $null
        SpawnErr  = ''
        Stderr    = ''
    }

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.RedirectStandardInput = $true
    $psi.CreateNoWindow = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
    $psi.FileName = $Command

    $argStr = ''
    foreach ($a in $McpArgs) { $argStr += ' "' + $a + '"' }
    $psi.Arguments = $argStr
    if ($Cwd) { try { $psi.WorkingDirectory = $Cwd } catch { } }
    if ($EnvVars) {
        foreach ($k in @($EnvVars.Keys)) {
            $v = [string]$EnvVars[$k]
            if ($v) { $psi.EnvironmentVariables[$k] = $v }
        }
    }

    $proc = $null
    try {
        $proc = New-Object System.Diagnostics.Process
        $proc.StartInfo = $psi
        try {
            [void]$proc.Start()
        } catch {
            $out.SpawnErr = $_.Exception.Message
            return $out
        }

        $tOut = $proc.StandardOutput.ReadToEndAsync()
        $tErr = $proc.StandardError.ReadToEndAsync()

        $initJson = '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"diag","version":"1.0"}}}'
        $toolsJson = '{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}'
        try {
            $proc.StandardInput.WriteLine($initJson)
            $proc.StandardInput.WriteLine($toolsJson)
            $proc.StandardInput.Flush()
        } catch { }

        # 给服务端留回包时间，再关 stdin 让它退出
        Start-Sleep -Milliseconds 600
        try { $proc.StandardInput.Close() } catch { }

        if (-not $proc.WaitForExit($TimeoutSec * 1000)) {
            try { $proc.Kill() } catch { }
            try { [void]$proc.WaitForExit(3000) } catch { }
        } else {
            try { $proc.WaitForExit() } catch { }
        }

        $raw = ''
        try { $raw = $tOut.Result } catch { }
        try { $out.Stderr = $tErr.Result } catch { }
        try { $out.ExitCode = $proc.ExitCode } catch { }

        foreach ($line in @($raw -split "`r?`n")) {
            $t = $line.Trim()
            if (-not $t) { continue }
            if ($t -match '^\s*\{') {
                try {
                    $j = $t | ConvertFrom-Json
                    if ($j.id -eq 1) { $out.Reply = $t }
                    if ($j.id -eq 2 -and $j.result -and $j.result.tools) {
                        foreach ($tl in @($j.result.tools)) { $out.Tools += ([string]$tl.name) }
                    }
                } catch { }
            }
        }
        $out.Ok = ($out.Tools.Count -gt 0)
    } catch {
        $out.SpawnErr = $_.Exception.Message
    } finally {
        if ($proc) { try { $proc.Dispose() } catch { } }
    }
    return $out
}

function Show-SpawnResult {
    param([hashtable]$R, [string]$Label)

    Write-Host ''
    Write-Info ("[" + $Label + "]")
    if ($R.SpawnErr) {
        Write-Bad ("进程根本拉不起来：" + $R.SpawnErr)
        return
    }
    if ($R.TimedOut) {
        Write-Warn2 "进程活过了超时（说明它【启动成功】并在等 stdin）"
    }
    if ($R.ExitCode -ne $null) {
        Write-Info ("退出码 = " + $R.ExitCode)
    }
    $lines = @(($R.Stdout + "`n" + $R.Stderr) -split "`r?`n" | Where-Object { $_.Trim() -ne '' })
    if ($lines.Count -eq 0) {
        Write-Warn2 "没有任何输出"
    }
    $shown = 0
    foreach ($l in $lines) {
        if ($shown -ge 18) { Write-Info ("... 还有 " + ($lines.Count - $shown) + " 行"); break }
        $col = 'Gray'
        if ($l -match '已启动|Listening|ready') { $col = 'Green' }
        if ($l -match 'Error|error|Cannot find|MODULE_NOT_FOUND|ERR_|throw|at ' ) { $col = 'Red' }
        Write-Host ("    " + $l.Trim()) -ForegroundColor $col
        $shown++
    }
}

Write-Host ''
Write-Host '  MCP 记忆服务拉起诊断（server is disconnected）' -ForegroundColor White

# ===========================================================================
Write-Step '1/6  dsh patch 里的 mcp-memory 配置'
# ===========================================================================
$patchPath = Join-Safe $DshHome ("profiles\" + $Profile + "\cordis.patch.yml")
if (-not (Test-Path -LiteralPath $patchPath)) {
    Write-Bad ("找不到 patch：" + $patchPath)
    $dir = Join-Safe $DshHome 'profiles'
    if ($dir -and (Test-Path -LiteralPath $dir)) {
        Write-Info "实际存在的 profile："
        foreach ($p in @(Get-ChildItem -LiteralPath $dir -Directory -ErrorAction SilentlyContinue)) {
            Write-Info ("  " + $p.Name)
        }
    }
    exit 1
}
Write-Ok ("patch = " + $patchPath)

$blk = Read-McpBlock -PatchPath $patchPath
if (-not $blk.Found) {
    Write-Bad "patch 里【没有】mcp-memory 这一段"
    Write-Info "（可能注册用的 id 不叫 mcp-memory，或者被写成了裸 - id: 被 dsh 静默跳过）"
    Write-Info "patch 原样内容："
    foreach ($l in @(Get-Content -LiteralPath $patchPath -Encoding UTF8 -ErrorAction SilentlyContinue)) {
        Write-Src $l
    }
    exit 1
}

Write-Ok "找到了 mcp-memory 段"
Write-Info "原样内容："
foreach ($l in $blk.Raw) { Write-Src $l }
Write-Host ''
Write-Info ("command = " + $blk.Command)
$argList = @()
foreach ($a in $blk.Args) { $argList += ("  " + $a) }
Write-Info ("args    = " + ($argList -join "`n         "))
$envList = @()
foreach ($k in @($blk.Env.Keys)) { $envList += ($k + '=' + $blk.Env[$k]) }
Write-Info ("env     = " + ($envList -join '   '))
Write-Info ("cwd     = " + $blk.Cwd)

# ===========================================================================
Write-Step '2/6  路径体检'
# ===========================================================================
$cmdOk = $false
if ($blk.Command -match '[/\\]') {
    $cmdOk = (Test-Path -LiteralPath $blk.Command)
    if ($cmdOk) {
        Write-Ok ("command 存在：" + $blk.Command)
        try {
            $vi = (Get-Item -LiteralPath $blk.Command).VersionInfo
            $fv = $vi.FileVersion
            if ($fv) { Write-Info ("  文件版本：" + $fv) }
        } catch { }
    } else {
        Write-Bad ("command 不存在：" + $blk.Command)
    }
} else {
    Write-Warn2 ("command 是裸名 [" + $blk.Command + "]，不是绝对路径")
    Write-Info "  裸名意味着子进程必须自己有 PATH 才能找到它 —— 这是常见的失败点"
    $onPath = $null
    try { $onPath = (Get-Command $blk.Command -ErrorAction SilentlyContinue).Source } catch { }
    if ($onPath) { Write-Ok ("  你当前 PATH 里能找到它：" + $onPath) }
    else { Write-Bad ("  你当前 PATH 里【找不到】" + $blk.Command) }
}

if ($blk.Args.Count -gt 0) {
    $a0 = $blk.Args[0]
    if (Test-Path -LiteralPath $a0) {
        Write-Ok ("args[0] 存在：" + $a0)
        try {
            $sz = [math]::Round((Get-Item -LiteralPath $a0).Length / 1024, 1)
            Write-Info ("  大小 " + $sz + " KB")
        } catch { }
    } else {
        Write-Bad ("args[0] 不存在：" + $a0)
    }
} else {
    Write-Bad "args 是空的"
}

if ($blk.Cwd) {
    if (Test-Path -LiteralPath $blk.Cwd) {
        Write-Ok ("cwd 存在：" + $blk.Cwd)
    } else {
        Write-Bad ("cwd 不存在：" + $blk.Cwd)
        Write-Info "  cwd 不存在 -> spawn 会直接失败（ENOENT），dsh 就报 disconnected"
    }
} else {
    Write-Warn2 "patch 里没有 cwd"
}

if ($blk.Env.ContainsKey('MEMORY_DB')) {
    $mdb = $blk.Env['MEMORY_DB']
    if (Test-Path -LiteralPath $mdb) {
        Write-Ok ("MEMORY_DB 存在：" + $mdb)
    } else {
        Write-Warn2 ("MEMORY_DB 还不存在（首次运行会自动建）：" + $mdb)
    }
} else {
    Write-Bad "patch 里没有 MEMORY_DB"
    Write-Info "  没有它，memory-server.js 会用默认路径 %LOCALAPPDATA%\\dsh-memory\\memory.db"
}

# node:sqlite 能不能用 —— 这是最常见的"秒退"原因
$nodeExe = $blk.Command
if ($nodeExe -notmatch '[/\\]') {
    try { $nodeExe = (Get-Command $nodeExe -ErrorAction SilentlyContinue).Source } catch { }
}
if ($nodeExe -and (Test-Path -LiteralPath $nodeExe)) {
    try {
        $v = & $nodeExe -v 2>&1 | Select-Object -First 1
        Write-Info ("node 版本：" + $v)
        $verTxt = [string]$v
        if ($verTxt -match 'v(\d+)\.(\d+)') {
            $maj = [int]$matches[1]; $min = [int]$matches[2]
            if ($maj -lt 22 -or ($maj -eq 22 -and $min -lt 5)) {
                Write-Bad "这个 node 太老，【没有 node:sqlite】-> memory-server.js 会秒退"
                Write-Info "  node:sqlite 需要 Node >= 22.5；22.x 还要加 --experimental-sqlite"
            } else {
                Write-Ok ("这个 node 版本 >= 22.5，理论上有 node:sqlite（以第 3 步实测为准）")
                if ($maj -eq 22) {
                    Write-Warn2 "Node 22.x 早期版本要加 --experimental-sqlite 开关，确认 patch 的 args 里带了"
                }
            }
        }
    } catch {
        Write-Warn2 ("跑不动 node -v：" + $_.Exception.Message)
    }
}

# ===========================================================================
Write-Step '3/6  原样复现：完全按 patch 拉起（env 只给 patch 里那些）'
# ===========================================================================
if ($blk.Command) {
    $r1 = Invoke-McpSpawn -Command $blk.Command -McpArgs $blk.Args -EnvVars $blk.Env -Cwd $blk.Cwd -EnvMode 'replace' -TimeoutSec $TimeoutSec
    Show-SpawnResult -R $r1 -Label 'env = 只给 patch 里那些'
    if ($r1.SpawnErr -or ($r1.Stderr -match 'Cannot find module|ERR_UNKNOWN|No such built-in|Error')) {
        Write-Bad "这就是 dsh 报 disconnected 的真正原因（见上面红色行）"
    } elseif ($r1.TimedOut -or ($r1.Stderr -match '已启动')) {
        Write-Ok "服务能起来 —— 说明问题出在【dsh 那一侧怎么拉它】，不是服务端"
    }
} else {
    Write-Warn2 "没有 command，跳过"
}

# ===========================================================================
Write-Step '4/6  再试一次：env 合并进父进程环境'
# ===========================================================================
if ($blk.Command) {
    $r2 = Invoke-McpSpawn -Command $blk.Command -McpArgs $blk.Args -EnvVars $blk.Env -Cwd $blk.Cwd -EnvMode 'merge' -TimeoutSec $TimeoutSec
    Show-SpawnResult -R $r2 -Label 'env = 父进程 + patch 合并'

    if ($r1.SpawnErr -and (-not $r2.SpawnErr)) {
        Write-Bad "只有【env 全替换】会失败，合并就正常"
        Write-Info "-> 说明 dsh 是整体替换子进程环境的，patch 的 env 里必须补齐 PATH / SystemRoot 等"
    }
    if ((-not $r1.SpawnErr) -and $r1.SpawnErr -ne '' -and (-not $r2.SpawnErr)) {
        Write-Ok "env 合并后就能起来了"
        Write-Info "-> 修法：在 patch 的 env 里补上 PATH 和 SystemRoot（或把 command 改成绝对路径）"
    }
} else {
    Write-Warn2 "没有 command，跳过"
}

# ===========================================================================
Write-Step '5/6  dsh 日志里的 MCP 线索'
# ===========================================================================
$logDir = Join-Safe $DshHome 'logs'
if ($logDir -and (Test-Path -LiteralPath $logDir)) {
    $logs = @(Get-ChildItem -LiteralPath $logDir -File -ErrorAction SilentlyContinue |
              Sort-Object LastWriteTime -Descending | Select-Object -First 3)
    foreach ($lg in $logs) {
        Write-Info ("--- " + $lg.Name + "  (" + $lg.LastWriteTime + ", " + [math]::Round($lg.Length / 1024, 1) + " KB) ---")
        try {
            $hits = @(Get-Content -LiteralPath $lg.FullName -Tail 400 -Encoding UTF8 -ErrorAction SilentlyContinue |
                      Where-Object { $_ -match 'mcp|memory|spawn|ENOENT|disconnect|sqlite' })
            if ($hits.Count -eq 0) {
                Write-Info "（没有匹配的行）"
            } else {
                $n = 0
                foreach ($h in $hits) {
                    if ($n -ge 15) { Write-Info ("... 还有 " + ($hits.Count - $n) + " 行"); break }
                    $col = 'Gray'
                    if ($h -match 'Error|error|ENOENT|disconnect') { $col = 'Red' }
                    Write-Host ("    " + $h.Trim()) -ForegroundColor $col
                    $n++
                }
            }
        } catch {
            Write-Warn2 ("读日志失败：" + $_.Exception.Message)
        }
    }
} else {
    Write-Warn2 ("找不到日志目录：" + $logDir)
}

# ===========================================================================
Write-Step '6/6  MCP 真握手（initialize + tools/list）'
# ===========================================================================
if ($blk.Command) {
    $hs = Invoke-McpHandshake -Command $blk.Command -McpArgs $blk.Args -EnvVars $blk.Env -Cwd $blk.Cwd -TimeoutSec $TimeoutSec
    if ($hs.SpawnErr) {
        Write-Bad ("握手失败（进程拉不起来）：" + $hs.SpawnErr)
    } elseif ($hs.Tools.Count -gt 0) {
        Write-Ok ("握手成功，服务端暴露了 " + $hs.Tools.Count + " 个工具：")
        foreach ($t in $hs.Tools) { Write-Host ("    " + $t) -ForegroundColor White }
        Write-Ok "这台机器上的 MCP 记忆服务是好的 —— dsh 侧连不上，问题在 dsh 怎么拉它"
    } else {
        Write-Bad "握手失败：没拿到工具列表"
        if ($hs.Reply) {
            Write-Info "initialize 的回包："
            Write-Host ("    " + $hs.Reply.Substring(0, [Math]::Min(400, $hs.Reply.Length))) -ForegroundColor DarkGray
        } else {
            Write-Info "连 initialize 都没回包"
        }
        if ($hs.Stderr) {
            Write-Info "服务端 stderr："
            foreach ($l in @($hs.Stderr -split "`r?`n" | Where-Object { $_.Trim() -ne '' } | Select-Object -First 12)) {
                Write-Host ("    " + $l.Trim()) -ForegroundColor Red
            }
        }
    }
} else {
    Write-Warn2 "没有 command，跳过"
}

# ===========================================================================
Write-Host ''
Write-Host '  ---------------- 判定 ----------------' -ForegroundColor White
Write-Host ''
Write-Info '第 3 / 4 / 6 步的输出里，红色行就是真凶。常见结论与对策：'
Write-Host ''
Write-Info '  A) ERR_UNKNOWN_BUILTIN_MODULE / Cannot find module "node:sqlite"'
Write-Info '     -> patch 里的 command 指向了一个太老的 node'
Write-Info '     -> 改成你正在用的那个 node 的绝对路径（node -v 确认 >= 22.5）'
Write-Host ''
Write-Info '  B) ENOENT / 系统找不到指定的文件'
Write-Info '     -> command、args[0] 或 cwd 有个路径不存在'
Write-Info '     -> 按第 2 步的红字逐个修正'
Write-Host ''
Write-Info '  C) 只在【env 全替换】时失败'
Write-Info '     -> patch 的 env 要补齐 PATH、SystemRoot、TEMP'
Write-Host ''
Write-Info '  D) 三层都正常，但 dsh 仍报 disconnected'
Write-Info '     -> 服务端没问题，是 dsh 的 patch 没被真正加载'
Write-Info '     -> 用 check-memory-tools.ps1 验证（它查的是真 dsh 的 --dump-config）'
Write-Host ''
Write-Host ''
exit 0
