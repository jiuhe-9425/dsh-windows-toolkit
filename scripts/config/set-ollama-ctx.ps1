#Requires -Version 5.1
<#
    set-ollama-ctx.ps1  ——  把 Ollama 的 num_ctx 跟 dsh 的 contextWindow 对齐

    为什么必须同步：
      dsh 的 contextWindow 是「请求 + 响应合计」的 token 上限，
      Ollama 的 num_ctx（由 OLLAMA_CONTEXT_LENGTH 控制）才是真正喂给模型的窗口。
      两边不一致时的失败现象极其难查：
        - dsh 以为还有空间，Ollama 那边悄悄截断 -> 模型回答到一半断掉
        - dsh 的 num_ctx 比 Ollama 大 -> 压缩插件算出来的预算全部作废

      规则：OLLAMA_CONTEXT_LENGTH 必须 【>=】 dsh 的 contextWindow。

    本脚本改三处（都改，避免"从不同入口启动 Ollama"时对不上）：
      1) 用户级环境变量   OLLAMA_CONTEXT_LENGTH
      2) 机器级环境变量   OLLAMA_CONTEXT_LENGTH（需要管理员，没权限就跳过并提示）
      3) %USERPROFILE%\start-ollama-gpu.cmd 里的 set OLLAMA_CONTEXT_LENGTH=...

    跑法：
        powershell -ExecutionPolicy Bypass -File .\set-ollama-ctx.ps1
        powershell -ExecutionPolicy Bypass -File .\set-ollama-ctx.ps1 -ContextWindow 16384
        powershell -ExecutionPolicy Bypass -File .\set-ollama-ctx.ps1 -WhatIf
#>

[CmdletBinding()]
param(
    [int]    $ContextWindow = 32768,
    [string] $CmdPath       = '',
    [ValidateSet('User', 'Machine', 'Both')]
    [string] $Scope         = 'Both',
    [switch] $WhatIf
)

try {
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
} catch { }
$OutputEncoding = [System.Text.Encoding]::UTF8
$ErrorActionPreference = 'Continue'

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

if (-not $CmdPath) { $CmdPath = Join-Path $env:USERPROFILE 'start-ollama-gpu.cmd' }

Write-Host ''
Write-Host '  Ollama 上下文窗口（num_ctx）对齐' -ForegroundColor White
Write-Info ("目标 OLLAMA_CONTEXT_LENGTH = " + $ContextWindow)

# ===========================================================================
Write-Step '1/4  当前值'
# ===========================================================================
$curUser = ''
$curMachine = ''
try { $curUser = [Environment]::GetEnvironmentVariable('OLLAMA_CONTEXT_LENGTH', 'User') } catch { }
try { $curMachine = [Environment]::GetEnvironmentVariable('OLLAMA_CONTEXT_LENGTH', 'Machine') } catch { }
Write-Info ("用户级   OLLAMA_CONTEXT_LENGTH = " + $(if ($curUser) { $curUser } else { '(未设置)' }))
Write-Info ("机器级   OLLAMA_CONTEXT_LENGTH = " + $(if ($curMachine) { $curMachine } else { '(未设置)' }))
$procVal = ''
try { $procVal = [Environment]::GetEnvironmentVariable('OLLAMA_CONTEXT_LENGTH', 'Process') } catch { }
Write-Info ("当前进程 OLLAMA_CONTEXT_LENGTH = " + $(if ($procVal) { $procVal } else { '(未设置)' }))

# ===========================================================================
Write-Step '2/4  写环境变量'
# ===========================================================================
if ($Scope -eq 'User' -or $Scope -eq 'Both') {
    if ($WhatIf) {
        Write-Warn2 ("-WhatIf：跳过用户级写入（目标 " + $ContextWindow + "）")
    } else {
        try {
            [Environment]::SetEnvironmentVariable('OLLAMA_CONTEXT_LENGTH', [string]$ContextWindow, 'User')
            Write-Ok ("用户级已设为 " + $ContextWindow)
        } catch {
            Write-Bad ("用户级写入失败：" + $_.Exception.Message)
        }
    }
}
if ($Scope -eq 'Machine' -or $Scope -eq 'Both') {
    if ($WhatIf) {
        Write-Warn2 ("-WhatIf：跳过机器级写入（目标 " + $ContextWindow + "）")
    } else {
        try {
            [Environment]::SetEnvironmentVariable('OLLAMA_CONTEXT_LENGTH', [string]$ContextWindow, 'Machine')
            Write-Ok ("机器级已设为 " + $ContextWindow)
        } catch {
            Write-Warn2 ("机器级写入失败（多半是没有管理员权限）：" + $_.Exception.Message)
            Write-Info "用管理员 PowerShell 再跑一次本脚本即可；用户级已经生效，日常够用"
        }
    }
}

# ===========================================================================
Write-Step '3/4  写 start-ollama-gpu.cmd'
# ===========================================================================
if (-not (Test-Path -LiteralPath $CmdPath)) {
    Write-Warn2 ("找不到 " + $CmdPath + " —— 跳过")
    Write-Info "开机自启脚本不在预期位置；如果你是手动启动 Ollama，环境变量那一步就够了"
} else {
    $raw = [System.IO.File]::ReadAllText($CmdPath, [System.Text.Encoding]::UTF8)
    $lines = New-Object System.Collections.ArrayList
    foreach ($ln in ($raw -split "`r?`n")) { [void]$lines.Add($ln) }

    $hit = -1
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match '(?i)^\s*set\s+OLLAMA_CONTEXT_LENGTH\s*=') { $hit = $i; break }
    }
    if ($hit -lt 0) {
        # 可能是被写坏的那一行（例如曾经的 '$132768'）—— 找到就整行重写
        for ($i = 0; $i -lt $lines.Count; $i++) {
            if ($lines[$i] -match '(?i)OLLAMA_CONTEXT_LENGTH') { $hit = $i; break }
        }
        if ($hit -lt 0) {
            # 坏成 "$132768" 这种形状的行（变量名都丢了）—— 唯一的特征就是"裸美元数字"
            for ($i = 0; $i -lt $lines.Count; $i++) {
                if ($lines[$i] -match '^\s*\$\d+\s*$') { $hit = $i; break }
            }
        }
        if ($hit -ge 0) {
            Write-Warn2 ("发现一行疑似写坏的 OLLAMA_CONTEXT_LENGTH：'" + $lines[$hit].Trim() + "' —— 整行重写")
        }
    }
    if ($hit -ge 0) {
        $old = $lines[$hit]
        # 注意：不能用 -replace 的 '$1' + 数字 —— .NET 会把 '$132768' 当成一个
        # 不存在的组号而原样输出。这里用 Match 取分组，绕开替换串的转义规则。
        $mv = [regex]::Match($old, '(?i)^(\s*set\s+OLLAMA_CONTEXT_LENGTH\s*=\s*)(\d+)(.*)$')
        if (-not $mv.Success) {
            $lines[$hit] = 'set OLLAMA_CONTEXT_LENGTH=' + $ContextWindow
        } else {
            $lines[$hit] = $mv.Groups[1].Value + $ContextWindow + $mv.Groups[3].Value
        }
        if ($WhatIf) {
            Write-Warn2 ("-WhatIf：本来要把 '" + $old.Trim() + "' 改成 " + $lines[$hit].Trim())
        } else {
            $stamp = (Get-Date -Format 'yyyyMMdd-HHmmss')
            $bak = $CmdPath + '.bak-' + $stamp
            Copy-Item -LiteralPath $CmdPath -Destination $bak -Force
            $enc = New-Object System.Text.UTF8Encoding($false)   # UTF-8 无 BOM（cmd.exe 对 BOM 敏感）
            [System.IO.File]::WriteAllText($CmdPath, ($lines -join "`r`n"), $enc)
            Write-Ok ("已改 " + (Split-Path -Leaf $CmdPath) + "（备份 " + (Split-Path -Leaf $bak) + "）")
            Write-Info ("  " + $old.Trim() + "  ->  " + $lines[$hit].Trim())
        }
    } else {
        if ($WhatIf) {
            Write-Warn2 ("-WhatIf：本来要加一行 set OLLAMA_CONTEXT_LENGTH=" + $ContextWindow)
        } else {
            $stamp = (Get-Date -Format 'yyyyMMdd-HHmmss')
            $bak = $CmdPath + '.bak-' + $stamp
            Copy-Item -LiteralPath $CmdPath -Destination $bak -Force
            $new = New-Object System.Collections.ArrayList
            foreach ($x in $lines) { [void]$new.Add($x) }
            [void]$new.Add('set OLLAMA_CONTEXT_LENGTH=' + $ContextWindow)
            $enc = New-Object System.Text.UTF8Encoding($false)
            [System.IO.File]::WriteAllText($CmdPath, ($new -join "`r`n"), $enc)
            Write-Ok ("已在 " + (Split-Path -Leaf $CmdPath) + " 里加 set OLLAMA_CONTEXT_LENGTH=" + $ContextWindow)
        }
    }
}

# ===========================================================================
Write-Step '4/4  核对'
# ===========================================================================
$newUser = ''
try { $newUser = [Environment]::GetEnvironmentVariable('OLLAMA_CONTEXT_LENGTH', 'User') } catch { }
if ($newUser -eq [string]$ContextWindow) { Write-Ok ("用户级现在是 " + $newUser) }
else { Write-Warn2 ("用户级现在是 '" + $newUser + "'（新开的进程才会读到；当前进程还是旧的）") }

if (Test-Path -LiteralPath $CmdPath) {
    $r2 = [System.IO.File]::ReadAllText($CmdPath, [System.Text.Encoding]::UTF8)
    $found = $false
    foreach ($l in ($r2 -split "`r?`n")) {
        $mv = [regex]::Match($l, '(?i)^\s*set\s+OLLAMA_CONTEXT_LENGTH\s*=\s*(\d+)')
        if ($mv.Success) {
            $found = $true
            if ([int]$mv.Groups[1].Value -eq $ContextWindow) { Write-Ok ("cmd 文件里是 " + $mv.Groups[1].Value) }
            else { Write-Bad ("cmd 文件里是 " + $mv.Groups[1].Value + "，和目标不一致") }
        }
    }
    if (-not $found) { Write-Bad "cmd 文件里没找到 set OLLAMA_CONTEXT_LENGTH=... 这一行（可能被写坏了）" }
}

Write-Host ''
Write-Host '  ---------------- 接下来 ----------------' -ForegroundColor White
Write-Host ''
Write-Info '1) 必须【完全退出】Ollama 再启动（托盘图标 -> 退出），否则旧进程还带着旧 num_ctx'
Write-Info '2) 退出托盘后如果它自己又起来了，就重启电脑 —— 最稳'
Write-Info '3) 回来跑一下体检确认：'
Write-Info '     powershell -ExecutionPolicy Bypass -File .\test-local-model.ps1'
Write-Host ''
Write-Info '4) 想确认 Ollama 真的用上了新窗口：'
Write-Info '     ollama ps        （看 PROCESSOR 里的 100% 上下文长度）'
Write-Host ''
exit 0
