#Requires -Version 5.1
<#
    fix-mcp-memory.ps1  ——  修 dsh 连不上 MCP 记忆服务（server is disconnected）

    症状（dsh Web UI）：
        工具调用 · Error: mcp-client(memory): server is disconnected
        agent 随后弹出「Confirm Action」问你是否继续重连。

    根因：dsh 拉起 memory-server.js 时用的那套配置（command / args / env / cwd）
         有问题，进程一启动就死了 —— 表现就是"连不上"。

    本脚本的修法【不手改 YAML】：
        直接调用 memory-server.js 自带的 --register 模式重新生成这一条。
        它的好处：
          - command 写的是【当前这个 node 的绝对路径】（process.execPath）
            -> 一定是带 node:sqlite 的那个，不会指到旧版本
          - args / cwd 按 memory-server.js 实际所在位置生成
          - MEMORY_DB 用 dsh 家目录下的标准路径
          - 幂等：会先删掉旧的 mcp-memory 条目再插入新的
          - 自带备份（cordis.patch.yml.bak-*）

    跑法：
        powershell -ExecutionPolicy Bypass -File .\fix-mcp-memory.ps1
        powershell -ExecutionPolicy Bypass -File .\fix-mcp-memory.ps1 -Profile web -ServerJs F:\memory-server.js
        powershell -ExecutionPolicy Bypass -File .\fix-mcp-memory.ps1 -SkipRestart

    默认会重启 dsh（配置是启动时加载的，不重启等于没修）。
#>

[CmdletBinding()]
param(
    [string] $Profile = 'web',
    [string] $DshHome = '',
    [string] $ServerJs = '',
    [switch] $SkipRestart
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

function Join-Safe {
    param([string]$Base, [string]$Leaf)
    if (-not $Base) { return $null }
    if (-not $Leaf) { return $null }
    return (Join-Path $Base $Leaf)
}

Write-Host ''
Write-Host '  修复 MCP 记忆服务（server is disconnected）' -ForegroundColor White

# ===========================================================================
Write-Step '1/4  体检'
# ===========================================================================
$nodeExe = $null
try { $nodeExe = (Get-Command node -ErrorAction SilentlyContinue).Source } catch { }
if (-not $nodeExe) {
    Write-Bad "PATH 里找不到 node"
    Write-Info "先装 Node（>= 22.5），或者把 -NodeExe 指向它的绝对路径"
    exit 1
}
Write-Ok ("node = " + $nodeExe)
$verTxt = ''
try { $verTxt = (& $nodeExe -v 2>&1 | Select-Object -First 1) } catch { }
Write-Info ("版本  = " + $verTxt)
if ($verTxt -match 'v(\d+)\.(\d+)') {
    $maj = [int]$matches[1]; $min = [int]$matches[2]
    if ($maj -lt 22 -or ($maj -eq 22 -and $min -lt 5)) {
        Write-Bad "这个 node 太老，【没有 node:sqlite】"
        Write-Info "  memory-server.js 顶层 import { DatabaseSync } from 'node:sqlite'"
        Write-Info "  没有它 -> 进程一起来就死 -> dsh 报 server is disconnected"
        exit 1
    }
    Write-Ok "版本满足 node:sqlite 要求（>= 22.5）"
}

# 找 memory-server.js
if (-not $ServerJs) {
    $cands = @()
    $root = Split-Path -Parent $MyInvocation.MyCommand.Path
    if ($root) { $cands += (Join-Path $root 'memory-server.js') }
    $cands += 'F:\memory-server.js'
    $cands += (Join-Path $env:USERPROFILE 'memory-server.js')
    foreach ($c in $cands) {
        if ($c -and (Test-Path -LiteralPath $c)) { $ServerJs = $c; break }
    }
}
if (-not $ServerJs -or -not (Test-Path -LiteralPath $ServerJs)) {
    Write-Bad "找不到 memory-server.js"
    Write-Info "用 -ServerJs 指定绝对路径"
    exit 1
}
Write-Ok ("memory-server.js = " + $ServerJs)
try {
    $sz = [math]::Round((Get-Item -LiteralPath $ServerJs).Length / 1024, 1)
    Write-Info ("  大小 " + $sz + " KB")
} catch { }

$patchPath = Join-Safe $DshHome ("profiles\" + $Profile + "\cordis.patch.yml")
if (Test-Path -LiteralPath $patchPath) {
    Write-Ok ("patch = " + $patchPath)
    Write-Info ("  改前大小 " + [math]::Round((Get-Item -LiteralPath $patchPath).Length / 1024, 1) + " KB")
} else {
    Write-Warn2 ("patch 还不存在（会自动新建）：" + $patchPath)
}

# ===========================================================================
Write-Step '2/4  重新注册（幂等，自带备份）'
# ===========================================================================
Write-Info ("调用： node memory-server.js --register --profile " + $Profile)
Write-Info "这一步会用【当前这个 node 的绝对路径】重写 command，"
Write-Info "并按 memory-server.js 的实际位置重写 args / cwd。"
Write-Host ''

$regOut = ''
$regErr = ''
try {
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $nodeExe
    $psi.Arguments = '"' + $ServerJs + '" --register --profile "' + $Profile + '"'
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.RedirectStandardInput = $true
    $psi.CreateNoWindow = $true
    $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
    $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
    $psi.WorkingDirectory = (Split-Path -Parent $ServerJs)

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    [void]$proc.Start()
    try { $proc.StandardInput.Close() } catch { }
    $tOut = $proc.StandardOutput.ReadToEndAsync()
    $tErr = $proc.StandardError.ReadToEndAsync()
    if (-not $proc.WaitForExit(120000)) {
        try { $proc.Kill() } catch { }
        Write-Bad "register 跑满 120 秒没结束"
    } else {
        try { $proc.WaitForExit() } catch { }
        try { $regOut = $tOut.Result } catch { }
        try { $regErr = $tErr.Result } catch { }
    }
    $proc.Dispose()
} catch {
    Write-Bad ("跑 register 出错：" + $_.Exception.Message)
}

foreach ($l in @(($regOut + "`n" + $regErr) -split "`r?`n" | Where-Object { $_.Trim() -ne '' })) {
    $col = 'Gray'
    if ($l -match 'Error|error|失败') { $col = 'Red' }
    Write-Host ("    " + $l.Trim()) -ForegroundColor $col
}
Write-Host ''

if (-not (Test-Path -LiteralPath $patchPath)) {
    Write-Bad "register 之后 patch 还是不存在，说明注册失败了"
    exit 1
}
Write-Ok "patch 已写入"

# ===========================================================================
Write-Step '3/4  核对新条目'
# ===========================================================================
$lines = @(Get-Content -LiteralPath $patchPath -Encoding UTF8 -ErrorAction SilentlyContinue)
$inBlk = $false
$idIndent = 0
$blkLines = @()
foreach ($l in $lines) {
    if ($l -match '^(\s*)-\s*id:\s*["'']?mcp-memory["'']?\s*$') {
        $inBlk = $true
        $idIndent = $matches[1].Length
        $blkLines += $l
        continue
    }
    if ($inBlk) {
        # 只在遇到【同级】的新列表项时收工；
        # args 里的 "- xxx" 缩进更深，不能被当成结束标志
        if ($l -match '^(\s*)-\s') {
            if ($matches[1].Length -le $idIndent) { break }
        }
        $blkLines += $l
    }
}
if ($blkLines.Count -eq 0) {
    Write-Bad "patch 里【没有】mcp-memory 条目"
    Write-Info "把 patch 原文贴给我"
    exit 1
}
Write-Ok "新的 mcp-memory 条目："
foreach ($l in $blkLines) { Write-Host ("    " + $l) -ForegroundColor White }

$newCmd = ''
$newCwd = ''
$newArg0 = ''
foreach ($l in $blkLines) {
    if ($l -match '^\s*command:\s*(.+?)\s*$') { $newCmd = $matches[1].Trim().Trim('"').Trim("'") }
    if ($l -match '^\s*cwd:\s*(.+?)\s*$')     { $newCwd = $matches[1].Trim().Trim('"').Trim("'") }
}
$argIdx = -1
for ($i = 0; $i -lt $blkLines.Count; $i++) {
    if ($blkLines[$i] -match '^\s*args:\s*$') { $argIdx = $i; break }
}
if ($argIdx -ge 0 -and ($argIdx + 1) -lt $blkLines.Count) {
    if ($blkLines[$argIdx + 1] -match '^\s*-\s+(.+?)\s*$') { $newArg0 = $matches[1].Trim().Trim('"').Trim("'") }
}

Write-Host ''
if ($newCmd) {
    if (Test-Path -LiteralPath $newCmd) {
        Write-Ok ("command 存在：" + $newCmd)
        $same = $false
        try { $same = ([System.IO.Path]::GetFullPath($newCmd) -eq [System.IO.Path]::GetFullPath($nodeExe)) } catch { }
        if ($same) {
            Write-Ok "就是当前这个 node —— 带 node:sqlite，不会再秒退"
        } else {
            Write-Warn2 "和当前 node 不是同一个路径（不影响，只要它版本 >= 22.5）"
        }
    } else {
        Write-Bad ("command 不存在：" + $newCmd)
    }
}
if ($newArg0) {
    if (Test-Path -LiteralPath $newArg0) { Write-Ok ("args[0] 存在：" + $newArg0) }
    else { Write-Bad ("args[0] 不存在：" + $newArg0) }
}
if ($newCwd) {
    if (Test-Path -LiteralPath $newCwd) { Write-Ok ("cwd 存在：" + $newCwd) }
    else { Write-Bad ("cwd 不存在：" + $newCwd) }
}

# ===========================================================================
Write-Step '4/4  重启 dsh（配置是启动时加载的）'
# ===========================================================================
if ($SkipRestart) {
    Write-Warn2 "跳过了重启（-SkipRestart）"
    Write-Info "记住：必须完全退出 dsh 再启动，新配置才生效"
} else {
    $killed = 0
    try {
        $procs = @(Get-CimInstance Win32_Process -Filter "Name='node.exe'" -ErrorAction SilentlyContinue |
                   Where-Object { $_.CommandLine -and $_.CommandLine -match 'dsh' -and $_.CommandLine -match 'web' })
        foreach ($p in $procs) {
            Write-Info ("停止 dsh web，PID " + $p.ProcessId)
            try { Stop-Process -Id $p.ProcessId -Force -ErrorAction Stop; $killed++ } catch { }
        }
        if ($killed -eq 0) {
            Write-Info "没有找到在跑的 dsh web 进程（可能没开，或已经关了）"
        } else {
            Start-Sleep -Seconds 2
            Write-Ok ("已停止 " + $killed + " 个 dsh web 进程")
        }
    } catch {
        Write-Warn2 ("找 dsh 进程失败：" + $_.Exception.Message)
    }

    $starter = Join-Safe (Split-Path -Parent $MyInvocation.MyCommand.Path) 'start-dsh-background.ps1'
    if ($starter -and (Test-Path -LiteralPath $starter)) {
        Write-Info "重新启动 dsh web ..."
        try {
            & $starter
        } catch {
            Write-Warn2 ("启动器报错：" + $_.Exception.Message)
        }
    } else {
        Write-Info "手动启动（命令行）："
        Write-Info '  dsh.cmd web --port 3080 --no-open'
        Write-Info "（用 dsh.cmd，不要用 dsh —— .cmd 不受 PowerShell 执行策略管）"
    }
}

# ===========================================================================
Write-Host ''
Write-Host '  ---------------- 验收 ----------------' -ForegroundColor White
Write-Host ''
$diag = Join-Safe (Split-Path -Parent $MyInvocation.MyCommand.Path) 'diag-mcp-memory.ps1'
if ($diag -and (Test-Path -LiteralPath $diag)) {
    Write-Info "现在跑 diag-mcp-memory.ps1 验收（第 6 层要出现 6 个工具）："
    Write-Host ''
    try {
        & $diag -Profile $Profile -DshHome $DshHome
    } catch {
        Write-Warn2 ("诊断脚本异常：" + $_.Exception.Message)
    }
} else {
    Write-Info "把 diag-mcp-memory.ps1 放到同一个目录再跑一次，第 6 层要出现 6 个工具"
}
Write-Host ''
