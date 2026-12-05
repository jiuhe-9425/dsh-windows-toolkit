#Requires -Version 5.1
<#
    diag-context-err.ps1  ——  改完窗口参数后模型报错：一站式定位

    它比的是两个数：
      dsh 侧的   contextWindow   （patch 里 provider 的配置）
      Ollama 侧的 num_ctx        （OLLAMA_CONTEXT_LENGTH 实际生效的值）

    两边必须满足：OLLAMA_CONTEXT_LENGTH >= dsh 的 contextWindow。

    不一致时的故障链：
      dsh 按 32768 算预算 -> 会话被放任涨到 26000+ token
      -> Ollama 只有 16384 -> 直接拒绝或截断
      -> 现象：模型答到一半断掉 / 报 context limit / 400

    只读，不改任何东西。

    跑法：
        powershell -ExecutionPolicy Bypass -File .\diag-context-err.ps1
#>

[CmdletBinding()]
param(
    [string] $Profile       = 'web',
    [string] $DshHome       = '',
    [string] $ProviderId    = 'ollama-local',
    [string] $OllamaUrl     = 'http://127.0.0.1:11434',
    [string] $OllamaCmdPath = '',
    [switch] $SkipLog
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

if (-not $DshHome) {
    if ($env:DSH_HOME) { $DshHome = $env:DSH_HOME }
    else { $DshHome = Join-Path $env:USERPROFILE '.dsh' }
}
$patchFile = Join-Path $DshHome ('profiles\' + $Profile + '\cordis.patch.yml')
if (-not $OllamaCmdPath) { $OllamaCmdPath = Join-Path $env:USERPROFILE 'start-ollama-gpu.cmd' }

Write-Host ''
Write-Host '  上下文窗口错配诊断' -ForegroundColor White
Write-Info ("profile=" + $Profile + "  ollama=" + $OllamaUrl)

# ===========================================================================
Write-Step '1/6  dsh 侧配置（从 patch 读）'
# ===========================================================================
$ctx = 0; $max = 0; $headroom = 0; $model = ''
if (Test-Path -LiteralPath $patchFile) {
    $raw = [System.IO.File]::ReadAllText($patchFile, [System.Text.Encoding]::UTF8)
    $lines = @($raw -split "`r?`n")
    foreach ($l in $lines) {
        if ($l -match '^\s*-\s+id:\s*(\S*:\S+)\s*$' -and -not $model) { $model = $matches[1] }
        if ($l -match '^\s*contextWindow:\s*(\d+)\s*$') { $ctx = [int]$matches[1] }
        if ($l -match '^\s*maxTokens:\s*(\d+)\s*$') { $max = [int]$matches[1] }
    }
    # headroom 只认 preset 里那份（宿主层那份是禁用的）
    $inPreset = $false
    foreach ($l in $lines) {
        if ($l -match '^\s*-\s+id:\s*preset-standard\s*$') { $inPreset = $true }
        if ($inPreset -and $l -match '^\s*headroomTokens:\s*(\d+)\s*$') { $headroom = [int]$matches[1]; break }
    }
    Write-Ok ("patch: " + $patchFile)
    Write-Info ("模型 = " + $model)
    Write-Info ("contextWindow = " + $ctx + "   maxTokens = " + $max + "   headroomTokens(preset) = " + $headroom)
} else {
    Write-Bad ("找不到 " + $patchFile)
}

# ===========================================================================
Write-Step '2/6  Ollama 侧：实际生效的 num_ctx'
# ===========================================================================
$ollamaCtx = 0
$loaded = @()
try {
    $ps = Invoke-RestMethod -Uri ($OllamaUrl + '/api/ps') -Method Get -TimeoutSec 8
    $models = @($ps.models)
    if ($models.Count -gt 0) {
        foreach ($m in $models) {
            $nm = $m.name
            $cl = 0
            if ($m.PSObject.Properties.Name -contains 'context_length') { $cl = [int]$m.context_length }
            Write-Info ("已加载: " + $nm + "  context_length = " + $(if ($cl -gt 0) { $cl } else { '(这个 Ollama 版本没报)' }))
            if ($m.PSObject.Properties.Name -contains 'size_vram') { Write-Info ("  占用显存/共享内存 = " + $m.size_vram + " 字节") }
            if ($cl -gt 0) { $ollamaCtx = $cl }
            $loaded += $m
        }
    } else {
        Write-Warn2 "Ollama 起来了，但当前没有加载的模型"
    }
} catch {
    Write-Bad ("连不上 Ollama：" + $_.Exception.Message)
    Write-Info "先确认 Ollama 在跑（托盘图标 / ollama serve）"
}

# ===========================================================================
Write-Step '3/6  Ollama 侧：模型原生支持多大窗口'
# ===========================================================================
if ($model) {
    try {
        $body = @{ name = $model; model = $model } | ConvertTo-Json
        $show = Invoke-RestMethod -Uri ($OllamaUrl + '/api/show') -Method Post -Body $body -ContentType 'application/json' -TimeoutSec 10
        $native = 0
        if ($show.model_info) {
            foreach ($p in $show.model_info.PSObject.Properties) {
                if ($p.Name -like '*.context_length') { $native = [int]$p.Value }
            }
        }
        if ($native -gt 0) { Write-Info ("模型架构原生窗口 = " + $native + " token") }
        else { Write-Warn2 "没读到模型原生窗口（model_info 里没有 context_length）" }
    } catch {
        Write-Warn2 ("读 /api/show 失败：" + $_.Exception.Message)
    }
}

# ===========================================================================
Write-Step '4/6  配置来源：环境变量 / 启动脚本 / 进程启动时间'
# ===========================================================================
$uEnv = ''; $mEnv = ''; $pEnv = ''
try { $uEnv = [Environment]::GetEnvironmentVariable('OLLAMA_CONTEXT_LENGTH', 'User') } catch { }
try { $mEnv = [Environment]::GetEnvironmentVariable('OLLAMA_CONTEXT_LENGTH', 'Machine') } catch { }
try { $pEnv = [Environment]::GetEnvironmentVariable('OLLAMA_CONTEXT_LENGTH', 'Process') } catch { }
Write-Info ("用户级环境变量 OLLAMA_CONTEXT_LENGTH = " + $(if ($uEnv) { $uEnv } else { '(未设置)' }))
Write-Info ("机器级环境变量 OLLAMA_CONTEXT_LENGTH = " + $(if ($mEnv) { $mEnv } else { '(未设置)' }))
Write-Info ("当前进程     OLLAMA_CONTEXT_LENGTH = " + $(if ($pEnv) { $pEnv } else { '(未设置)' }))

$cmdVal = ''
if (Test-Path -LiteralPath $OllamaCmdPath) {
    $cr = [System.IO.File]::ReadAllText($OllamaCmdPath, [System.Text.Encoding]::UTF8)
    foreach ($l in ($cr -split "`r?`n")) {
        $mv = [regex]::Match($l, '(?i)^\s*set\s+OLLAMA_CONTEXT_LENGTH\s*=\s*(\d+)')
        if ($mv.Success) { $cmdVal = $mv.Groups[1].Value }
    }
    $cmdTime = (Get-Item -LiteralPath $OllamaCmdPath).LastWriteTime
    Write-Info ("启动脚本 " + (Split-Path -Leaf $OllamaCmdPath) + " 里 = " + $(if ($cmdVal) { $cmdVal } else { '(没有这一行)' }) + "（改于 " + $cmdTime.ToString('MM-dd HH:mm:ss') + "）")
} else {
    Write-Warn2 ("找不到 " + $OllamaCmdPath)
    $cmdTime = $null
}

$proc = Get-Process -Name 'ollama' -ErrorAction SilentlyContinue
$llamaProc = Get-Process -Name 'llama-server' -ErrorAction SilentlyContinue
if ($proc) {
    $st = $proc.StartTime
    Write-Info ("ollama 进程启动于 " + $st.ToString('MM-dd HH:mm:ss'))
    if ($cmdTime -and $st -lt $cmdTime) {
        Write-Bad ("ollama 进程比启动脚本【旧】—— 它还在用旧的 num_ctx！")
        Write-Info "必须完全退出 Ollama（托盘 -> 退出）再启动；托盘自己又起来就重启电脑"
    }
} else {
    Write-Warn2 "没找到 ollama 进程（可能没在跑，或换了进程名）"
}
if ($llamaProc) {
    $lt = $llamaProc.StartTime
    Write-Info ("llama-server 进程启动于 " + $lt.ToString('MM-dd HH:mm:ss'))
    $ws = 0
    try { $ws = [math]::Round($llamaProc.WorkingSet64 / (1GB), 2) } catch { }
    Write-Info ("  llama-server 工作集 = " + $ws + " GB")
} else {
    Write-Warn2 "没找到 llama-server 进程（模型没加载，或者已经崩了）"
}

# ===========================================================================
Write-Step '5/6  判定'
# ===========================================================================
Write-Host ''
if ($ctx -gt 0 -and $ollamaCtx -gt 0) {
    if ($ctx -gt $ollamaCtx) {
        Write-Bad ("【错配】dsh 的 contextWindow = " + $ctx + "  >  Ollama 的 num_ctx = " + $ollamaCtx)
        Write-Host ''
        Write-Host ('    这就是报错的原因：dsh 按 ' + $ctx + ' 算预算，把会话放任涨到') -ForegroundColor Red
        Write-Host ('    ' + [math]::Floor($ctx * 0.8) + ' token，而 Ollama 只有 ' + $ollamaCtx + ' —— 直接超限。') -ForegroundColor Red
        Write-Host ''
        Write-Info '修法 A（推荐，保住 32768）：把 Ollama 的 num_ctx 同步上去'
        Write-Info ('     powershell -ExecutionPolicy Bypass -File .\set-ollama-ctx.ps1 -ContextWindow ' + $ctx)
        Write-Info '     然后【完全退出 Ollama】再启动（托盘 -> 退出），或直接重启电脑'
        Write-Info ''
        Write-Info '修法 B（保守，退回能跑的 16384）：'
        Write-Info '     powershell -ExecutionPolicy Bypass -File .\tune-local-profile.ps1 -ContextWindow 16384 -MaxTokens 4096'
        Write-Info '     （headroom 会留在 1024 —— 这部分是修好的，不影响）'
    } else {
        Write-Ok ("没有错配：dsh " + $ctx + " <= Ollama " + $ollamaCtx)
        Write-Info '那报错多半是别的方向：'
        Write-Info '  - 显存不够（32768 的 KV cache 约 4.7GB，共享内存扛不住就会崩 llama-server）'
        Write-Info '  - 压缩插件配置（看下面第 4 步的 headroom）'
        Write-Info '  - 上面第 4 步抓到的报错原文'
    }
} elseif ($ctx -gt 0 -and $ollamaCtx -eq 0) {
    Write-Warn2 "读不到 Ollama 实际生效的 num_ctx（模型没加载，或这个版本不报这个字段）"
    Write-Info ("按配置推断，Ollama 侧应该是 " + $(if ($cmdVal) { $cmdVal } elseif ($uEnv) { $uEnv } elseif ($mEnv) { $mEnv } else { '未知' }) + "，dsh 要 " + $ctx)
    Write-Info "跑 ollama ps 看 CONTEXT SIZE；或者先完全退出 Ollama 再启动一次"
} else {
    Write-Warn2 "信息不足"
}

if ($headroom -gt 0 -and $ctx -gt 0) {
    $press = ($ctx - $max) - $headroom
    Write-Host ''
    if ($press -le 0) {
        Write-Bad ("压缩策略仍然有问题：pressureBudget = " + $press + "（<=0，插件会抛 TargetPressureConfigError）")
    } else {
        Write-Ok ("压缩策略正常：pressureBudget = " + $press + "，threshold = " + [math]::Floor([math]::Min($ctx * 0.8, $press)))
    }
}

# ===========================================================================
Write-Step '6/6  会话日志里的报错原文'
# ===========================================================================
if ($SkipLog) {
    Write-Warn2 "-SkipLog：跳过"
} else {
    $nodeCmd = $null
    $g = Get-Command 'node' -ErrorAction SilentlyContinue
    if ($g) { $nodeCmd = $g.Source }
    $script = Join-Path $PSScriptRoot 'diag-session-err.mjs'
    if (-not $nodeCmd) { Write-Warn2 "找不到 node，跳过" }
    elseif (-not (Test-Path -LiteralPath $script)) { Write-Warn2 ("找不到 " + $script) }
    else {
        try {
            $out = & $nodeCmd $script --home $DshHome 2>&1 | Out-String
            Write-Host ($out -replace "`r", '')
        } catch {
            Write-Warn2 ("跑 diag-session-err.mjs 失败：" + $_.Exception.Message)
        }
    }
}

Write-Host ''
Write-Host '  ---------------- 结论 ----------------' -ForegroundColor White
Write-Host ''
Write-Info ("dsh contextWindow = " + $ctx + " / maxTokens = " + $max + " / headroom = " + $headroom)
Write-Info ("Ollama 实际 num_ctx = " + $(if ($ollamaCtx -gt 0) { $ollamaCtx } else { '(未知)' }))
Write-Info ("启动脚本里写的是 = " + $(if ($cmdVal) { $cmdVal } else { '(没有)' }))
Write-Host ''
Write-Info '改完参数后【必须完全退出 Ollama 再启动】，否则它还带着旧的 num_ctx。'
Write-Host ''
exit 0
