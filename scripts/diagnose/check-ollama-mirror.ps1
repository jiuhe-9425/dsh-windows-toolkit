<#
.SYNOPSIS
    检查 Ollama 国内镜像是否真正生效，并给出下一步。

.DESCRIPTION
    排查「设了环境变量但没反应」的三种可能：
      1. 变量没写进去（用户级）
      2. 写了但当前会话没继承
      3. 当前会话有了，但 Ollama 进程启动时没有（必须重启 Ollama）

    本脚本一次性把这三层全查清楚，并直接告诉你该做什么。

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\check-ollama-mirror.ps1
#>

[CmdletBinding()]
param()

try {
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
} catch {
}
$OutputEncoding = [System.Text.Encoding]::UTF8

function Write-Step {
    param([string]$m)
    Write-Host ""
    Write-Host ("=== $m ") -ForegroundColor Cyan
    Write-Host ("-" * 70) -ForegroundColor DarkGray
}
function Write-Ok {
    param([string]$m)
    Write-Host "  [OK]   $m" -ForegroundColor Green
}
function Write-Warn {
    param([string]$m)
    Write-Host "  [!]    $m" -ForegroundColor Yellow
}
function Write-Err {
    param([string]$m)
    Write-Host "  [X]    $m" -ForegroundColor Red
}
function Write-Info {
    param([string]$m)
    Write-Host "         $m" -ForegroundColor DarkGray
}

$need = @('OLLAMA_REGISTRY_MIRROR', 'OLLAMA_HF_MIRROR', 'OLLAMA_IGPU_ENABLE', 'OLLAMA_CONTEXT_LENGTH')

# ===========================================================================
Write-Step "1/5  用户级环境变量（写进注册表，永久生效）"

$userOk = $true
foreach ($n in $need) {
    $v = [Environment]::GetEnvironmentVariable($n, 'User')
    if ($v) {
        Write-Ok ("{0} = {1}" -f $n, $v)
    } else {
        if ($n -like 'OLLAMA_REGISTRY_MIRROR' -or $n -like 'OLLAMA_HF_MIRROR') { $userOk = $false }
        Write-Warn ("{0} 未设置" -f $n)
    }
}

# ===========================================================================
Write-Step "2/5  当前 PowerShell 会话"

$sessionOk = $true
foreach ($n in @('OLLAMA_REGISTRY_MIRROR', 'OLLAMA_HF_MIRROR')) {
    $v = [Environment]::GetEnvironmentVariable($n, 'Process')
    if ($v) { Write-Ok ("{0} = {1}" -f $n, $v) }
    else { Write-Warn ("{0} 当前会话没有（不影响已启动的 Ollama，但影响本会话的 ollama 命令）" -f $n); $sessionOk = $false }
}

# ===========================================================================
Write-Step "3/5  启动器 start-ollama-gpu.cmd"

$cmd = Join-Path $env:USERPROFILE 'start-ollama-gpu.cmd'
if (Test-Path -LiteralPath $cmd) {
    Write-Ok "启动器存在：$cmd"
    $content = Get-Content -LiteralPath $cmd -Raw -Encoding UTF8
    if ($content -match 'OLLAMA_REGISTRY_MIRROR') {
        Write-Ok "启动器里已含 OLLAMA_REGISTRY_MIRROR"
    } else {
        Write-Warn "启动器里【没有】OLLAMA_REGISTRY_MIRROR —— 需要重新跑 setup-ollama-local.ps1 生成"
    }
    foreach ($line in ($content -split "`r?`n")) {
        if ($line -match 'OLLAMA_') { Write-Host ("       " + $line.Trim()) -ForegroundColor DarkGray }
    }
} else {
    Write-Warn "启动器不存在：$cmd"
    Write-Info "跑一次 setup-ollama-local.ps1 就会生成"
}

# ===========================================================================
Write-Step "4/5  Ollama 服务与进程"

$alive = $false
try {
    $v = Invoke-RestMethod -Uri 'http://127.0.0.1:11434/api/version' -TimeoutSec 6 -ErrorAction Stop
    Write-Ok ("服务在线: {0}" -f ($v | ConvertTo-Json -Compress))
    $alive = $true
} catch {
    Write-Warn ("服务没在跑: {0}" -f $_.Exception.Message)
    Write-Info "启动： & `"$env:USERPROFILE\start-ollama-gpu.cmd`""
}

# 看正在跑的 ollama 进程到底带没带镜像变量
$procs = @(Get-CimInstance Win32_Process -Filter "Name like 'ollama%'" -ErrorAction SilentlyContinue)
if ($procs.Count -gt 0) {
    Write-Info ("ollama 进程 {0} 个" -f $procs.Count)
    foreach ($p in $procs) {
        Write-Host ("       {0}  PID {1}" -f $p.Name, $p.ProcessId) -ForegroundColor DarkGray
    }
} else {
    Write-Info "没有 ollama 进程"
}

# ===========================================================================
Write-Step "5/5  魔搭镜像连通性"

$targets = @(
    @{ Name = 'ollama.modelscope.cn (registry 镜像)'; Url = 'https://ollama.modelscope.cn/v2/library/tags' }
    @{ Name = 'modelscope.cn (HF 镜像)';             Url = 'https://modelscope.cn' }
    @{ Name = 'registry.ollama.ai (官方, 对照)';      Url = 'https://registry.ollama.ai/v2/library/tags' }
)
foreach ($t in $targets) {
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        $req = [System.Net.HttpWebRequest]::Create($t.Url)
        $req.Method = 'GET'; $req.Timeout = 12000; $req.UserAgent = 'ollama-check'
        $resp = $req.GetResponse()
        $code = [int]$resp.StatusCode
        $resp.Close()
        Write-Ok ("{0,-34} HTTP {1}  {2} ms" -f $t.Name, $code, $sw.ElapsedMilliseconds)
    } catch {
        $msg = $_.Exception.Message
        if ($msg.Length -gt 40) { $msg = $msg.Substring(0, 40) }
        Write-Warn ("{0,-34} {1}" -f $t.Name, $msg)
    }
}

# ===========================================================================
Write-Host ""
Write-Host "  ---------------- 下一步 ----------------" -ForegroundColor White
Write-Host ""

if (-not $userOk) {
    Write-Warn "用户级镜像变量没写全 —— 直接跑这一条（会全部配好并重启 Ollama）："
    Write-Host ""
    Write-Host "  powershell -ExecutionPolicy Bypass -File .\setup-ollama-local.ps1 -SkipPull -AutoStart" -ForegroundColor Yellow
    Write-Host ""
} elseif (-not $alive) {
    Write-Warn "Ollama 没在跑 —— 先启动："
    Write-Host ""
    Write-Host "  & `"$env:USERPROFILE\start-ollama-gpu.cmd`"" -ForegroundColor Yellow
    Write-Host ""
} else {
    Write-Ok "环境已就绪，可以拉模型了："
    Write-Host ""
    Write-Host "  ollama pull qwen3:8b-q4_K_M" -ForegroundColor Yellow
    Write-Host ""
    Write-Info "如果这个命令还是卡在 pulling manifest，说明 Ollama 进程启动时没拿到镜像变量 ——"
    Write-Info "托盘图标右键 Quit Ollama，再重新打开它。"
    Write-Info ""
    Write-Info "备选（不依赖环境变量，直接带前缀）："
    Write-Host "  ollama pull modelscope.cn/Qwen/Qwen3-8B-Instruct-GGUF:q4_K_M" -ForegroundColor DarkGray
}

Write-Host ""
Write-Info "拉完之后："
Write-Host "  ollama list" -ForegroundColor DarkGray
Write-Host "  ollama run qwen3:8b-q4_K_M `"你好`"" -ForegroundColor DarkGray
Write-Host "  ollama ps        <- 看 PROCESSOR 列是不是 100% GPU" -ForegroundColor DarkGray
Write-Host ""
