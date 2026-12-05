<#
.SYNOPSIS
    记忆库安装的逐项诊断 —— 不会中断，把每一步的真实报错都抓出来。

.DESCRIPTION
    跑这一份就能定位问题：每一项都独立执行，失败不中断，
    并原样打印【命令 / 退出码 / stdout / stderr】。

    重点查：
      1. 手上的是不是最新版 memory-server.js（看 build 标记）
      2. Node 版本与 node:sqlite 是否可用
      3. DSH_HOME 是否可写
      4. 注册命令的真实报错
      5. 数据库能否建起来
      6. MCP 协议握手能否成功

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\diag-memory.ps1
    powershell -ExecutionPolicy Bypass -File .\diag-memory.ps1 -Dir F:\
#>

[CmdletBinding()]
param(
    [string] $Dir = '.'
)

try {
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
} catch {
}
$OutputEncoding = [System.Text.Encoding]::UTF8

# 注意：这里故意不用 'Stop' —— 诊断脚本要跑完所有项，不能被第一处错误打断。
$ErrorActionPreference = 'Continue'

function Write-Step {
    param([string]$m)
    Write-Host ""
    Write-Host ("=== $m ") -ForegroundColor Cyan
    Write-Host ("-" * 66) -ForegroundColor DarkGray
}
function Write-Ok {
    param([string]$m)
    Write-Host "  [OK]   $m" -ForegroundColor Green
}
function Write-Bad {
    param([string]$m)
    Write-Host "  [X]    $m" -ForegroundColor Red
}
function Write-Warn {
    param([string]$m)
    Write-Host "  [!]    $m" -ForegroundColor Yellow
}
function Write-Info {
    param([string]$m)
    Write-Host "         $m" -ForegroundColor DarkGray
}

# 原生命令包装：不因为 stderr 就把脚本干掉
function Invoke-Native {
    param(
        [Parameter(Mandatory = $true)][string] $Exe,
        [string[]] $NativeArgs = @(),
        [string] $Cwd = ''
    )
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    $oldLoc = (Get-Location).Path
    try {
        if ($Cwd) { Set-Location -LiteralPath $Cwd }
        $out = & $Exe @NativeArgs 2>&1
        $code = $LASTEXITCODE
    } catch {
        $out = $_
        $code = -1
    } finally {
        $ErrorActionPreference = $prev
        if ($Cwd) { Set-Location -LiteralPath $oldLoc }
    }
    $text = @()
    foreach ($o in @($out)) {
        if ($null -eq $o) { continue }
        if ($o -is [System.Management.Automation.ErrorRecord]) { $text += ('[stderr] ' + $o.ToString()) }
        else { $text += ('[stdout] ' + [string]$o) }
    }
    return [pscustomobject]@{ Output = ($text -join "`n"); ExitCode = $code }
}

function Show-Result {
    param([string]$Label, $Res)
    Write-Info ("命令: " + $Label)
    Write-Info ("退出码: " + $Res.ExitCode)
    if ($Res.Output) {
        $lines = $Res.Output -split "`n"
        foreach ($l in $lines) { if ($l.Trim() -ne '') { Write-Host ("    " + $l) -ForegroundColor DarkGray } }
    }
}

$root = $Dir
if (-not [System.IO.Path]::IsPathRooted($root)) { $root = Join-Path (Get-Location).Path $root }
$root = [System.IO.Path]::GetFullPath($root)
$serverJs = Join-Path $root 'memory-server.js'
$setupPs1 = Join-Path $root 'setup-memory.ps1'
$dshHome = Join-Path $env:USERPROFILE '.dsh'
$patchFile = Join-Path $dshHome 'profiles\web\cordis.patch.yml'

Write-Host ""
Write-Host "  记忆库安装诊断" -ForegroundColor White
Write-Host "  目录: $root" -ForegroundColor DarkGray
Write-Host "  DSH_HOME: $dshHome" -ForegroundColor DarkGray
Write-Host ""

# --------------------------------------------------------------------------
Write-Step "1/7  文件"

if (Test-Path -LiteralPath $serverJs) {
    Write-Ok ("memory-server.js  (" + (Get-Item -LiteralPath $serverJs).Length + " bytes)")
} else {
    Write-Bad ("找不到 memory-server.js -> " + $serverJs)
    Write-Info "请确认它和本脚本在同一个目录。"
}
if (Test-Path -LiteralPath $setupPs1) { Write-Ok "setup-memory.ps1  在" }
else { Write-Warn "setup-memory.ps1 不在（诊断不影响）" }

# --------------------------------------------------------------------------
Write-Step "2/7  Node.js"

$nodeExe = $null
$nv = Invoke-Native -Exe 'node' -NativeArgs @('-v')
if ($nv.ExitCode -eq 0) {
    $nodeVer = ($nv.Output -replace '\[stdout\] ', '').Trim()
    $nodeExe = (Get-Command node -ErrorAction SilentlyContinue).Source
    Write-Ok ("Node.js " + $nodeVer + "  ->  " + $nodeExe)
} else {
    Write-Bad ("node 不可用：" + $nv.Output)
    exit 1
}

# --------------------------------------------------------------------------
Write-Step "3/7  是不是最新版（build 标记）"

$verRes = Invoke-Native -Exe $nodeExe -NativeArgs @('--disable-warning=ExperimentalWarning', $serverJs, '--version')
Show-Result ("node " + $serverJs + " --version") $verRes
$verText = $verRes.Output
if ($verText -match 'build=2026-11-22T18:05') {
    Write-Ok "这是最新版（已含 ensureDir + 懒加载 + stderr 修复）"
} elseif ($verText -match 'build=') {
    Write-Bad ("这是【旧版】（build=" + ([regex]::Match($verText, 'build=(\S+)').Groups[1].Value) + "），需要重新下载替换！")
    Write-Info "旧版在 Windows 上会报 mkdir 'F:\\' 的 EPERM。"
} else {
    Write-Bad "连 --version 都没输出 —— 这份 memory-server.js 可能损坏或不是新版。"
}

# --------------------------------------------------------------------------
Write-Step "4/7  DSH_HOME 可写性"

if (-not (Test-Path -LiteralPath $dshHome)) {
    Write-Warn ("DSH_HOME 不存在：" + $dshHome + "（注册时会自动创建）")
} else {
    Write-Ok ("DSH_HOME 存在：" + $dshHome)
}
$probeFile = Join-Path $dshHome ('.__probe-' + [guid]::NewGuid().ToString('N') + '.tmp')
try {
    Set-Content -LiteralPath $probeFile -Value 'probe' -Encoding ASCII -ErrorAction Stop
    Write-Ok "DSH_HOME 可写"
    Remove-Item -LiteralPath $probeFile -Force -ErrorAction SilentlyContinue
} catch {
    Write-Bad ("DSH_HOME 不可写：" + $_.Exception.Message)
}
$profileDir = Join-Path $dshHome 'profiles\web'
if (-not (Test-Path -LiteralPath $profileDir)) {
    Write-Warn ("profile 目录不存在（注册时会创建）：" + $profileDir)
} else {
    Write-Ok ("profile 目录在：" + $profileDir)
}

# --------------------------------------------------------------------------
Write-Step "5/7  注册命令（真实跑一遍，看完整报错）"

$regArgs = @(
    '--disable-warning=ExperimentalWarning'
    $serverJs
    '--register'
    '--profile', 'web'
    '--dsh-home', $dshHome
    '--db', (Join-Path $dshHome 'memory\memory.db')
    '--embed-model', 'nomic-embed-text'
    '--ollama', 'http://127.0.0.1:11434'
)
$regRes = Invoke-Native -Exe $nodeExe -NativeArgs $regArgs
Show-Result ("node " + $serverJs + " --register ...") $regRes
if ($regRes.ExitCode -eq 0) {
    Write-Ok "注册成功"
} else {
    Write-Bad ("注册失败，退出码 " + $regRes.ExitCode)
}

if (Test-Path -LiteralPath $patchFile) {
    Write-Host ""
    Write-Info "当前 cordis.patch.yml 内容："
    # 关键：必须按 UTF-8 读。PS 5.1 的 Get-Content 默认按 ANSI(936) 读，
    # 会把 UTF-8 的中文路径显示成乱码 —— 那是【显示问题】，不是文件坏了。
    $txt = Get-Content -LiteralPath $patchFile -Raw -Encoding UTF8
    foreach ($l in ($txt -split "`r?`n")) { if ($l.Trim() -ne '') { Write-Host ("    " + $l) -ForegroundColor DarkGray } }
    if ($txt -match 'mcp-memory') { Write-Ok "里面已经有 mcp-memory 条目" }
    else { Write-Warn "里面没有 mcp-memory 条目" }

    # 用 Node 按 UTF-8 读回来复核：确认文件里是真中文，不是乱码
    Write-Host ""
    Write-Info "用 Node 按 UTF-8 复核文件内容："
    $js = "const fs=require('fs');const t=fs.readFileSync(process.argv[1],'utf8');const m=t.match(/MEMORY_DB:\s*(.+)/);console.log('  MEMORY_DB = '+(m?m[1]:'(没找到)'));const bad=/\uFFFD|\?\?/.test(m?m[1]:'');console.log('  含替换字符/问号乱码: '+(bad?'是（文件有问题）':'否（文件正常）'));"
    $chk = Invoke-Native -Exe $nodeExe -NativeArgs @('-e', $js, $patchFile)
    if ($chk.Output) { Write-Host $chk.Output -ForegroundColor DarkGray }
    if ($chk.Output -match '否（文件正常）') { Write-Ok "配置文件里的中文路径是完好的" }
    else { Write-Warn "配置里的路径有乱码，需要重新注册" }
}

# --------------------------------------------------------------------------
Write-Step "6/7  数据库 / 查询"

$testDb = Join-Path $env:TEMP ('diag-mem-' + [guid]::NewGuid().ToString('N') + '.db')
$oldDb = $env:MEMORY_DB
$env:MEMORY_DB = $testDb
try {
    $st = Invoke-Native -Exe $nodeExe -NativeArgs @('--disable-warning=ExperimentalWarning', $serverJs, '--stats')
    Show-Result ("MEMORY_DB=" + $testDb + " node memory-server.js --stats") $st
    if ($st.ExitCode -eq 0) { Write-Ok "--stats 正常（node:sqlite 可用）" }
    else { Write-Bad "--stats 失败 —— node:sqlite 有问题" }

    $sr = Invoke-Native -Exe $nodeExe -NativeArgs @('--disable-warning=ExperimentalWarning', $serverJs, '--search', 'diag-probe')
    Show-Result ("node memory-server.js --search diag-probe") $sr
    if ($sr.ExitCode -eq 0) { Write-Ok "--search 正常" }
    else { Write-Bad "--search 失败" }
} finally {
    if ($null -eq $oldDb) { Remove-Item Env:\MEMORY_DB -ErrorAction SilentlyContinue }
    else { $env:MEMORY_DB = $oldDb }
    Remove-Item -LiteralPath $testDb -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath ($testDb + '-wal') -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath ($testDb + '-shm') -ErrorAction SilentlyContinue
}

# --------------------------------------------------------------------------
Write-Step "7/7  MCP 协议握手（最关键的一步）"

$initJson = '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"diag","version":"1.0"}}}'
$tmpIn = Join-Path $env:TEMP ('diag-mcp-in-' + [guid]::NewGuid().ToString('N') + '.txt')
$tmpOut = Join-Path $env:TEMP ('diag-mcp-out-' + [guid]::NewGuid().ToString('N') + '.txt')
try {
    Set-Content -LiteralPath $tmpIn -Value $initJson -Encoding ASCII
    $mcpDb = Join-Path $env:TEMP ('diag-mcp-' + [guid]::NewGuid().ToString('N') + '.db')
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $nodeExe
    $psi.Arguments = '--disable-warning=ExperimentalWarning "' + $serverJs + '"'
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.UseShellExecute = $false
    $psi.EnvironmentVariables['MEMORY_DB'] = $mcpDb
    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    [void]$proc.Start()
    $proc.StandardInput.WriteLine($initJson)
    $proc.StandardInput.Flush()
    $reply = $null
    for ($i = 0; $i -lt 25; $i++) {
        Start-Sleep -Milliseconds 200
        if ($proc.HasExited) { break }
        if ($proc.StandardOutput.Peek() -ge 0) {
            $reply = $proc.StandardOutput.ReadLine()
            if ($reply) { break }
        }
    }
    try { if (-not $proc.HasExited) { $proc.Kill() } } catch { }
    if ($reply) {
        Write-Ok "握手成功，服务端回了："
        Write-Host ("    " + $reply.Substring(0, [Math]::Min(300, $reply.Length))) -ForegroundColor DarkGray
    } else {
        Write-Bad "没有任何回包 —— MCP 协议层有问题"
        Write-Info "服务端 stderr："
        try { Write-Host ("    " + $proc.StandardError.ReadToEnd()) -ForegroundColor DarkGray } catch { }
    }
    Remove-Item -LiteralPath $mcpDb -ErrorAction SilentlyContinue
} catch {
    Write-Bad ("握手测试异常：" + $_.Exception.Message)
} finally {
    Remove-Item -LiteralPath $tmpIn -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $tmpOut -ErrorAction SilentlyContinue
}

# --------------------------------------------------------------------------
Write-Host ""
Write-Host "  ---------------- 汇总 ----------------" -ForegroundColor White
Write-Host ""
Write-Info ("如果第 2/3 项显示【旧版】，先把新的 memory-server.js 覆盖到 " + $root)
Write-Info "如果第 5 项失败，看它上面打印的 stderr 原文，那就是真正的错因。"
Write-Info "如果第 7 项失败但第 5/6 项成功 -> 是 MCP 协议层的问题，不是配置问题。"
Write-Host ""
