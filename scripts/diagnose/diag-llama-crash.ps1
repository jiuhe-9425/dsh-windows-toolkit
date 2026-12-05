#Requires -Version 5.1
<#
    diag-llama-crash.ps1  ——  llama-server.exe 崩溃诊断（0xe06d7363）

    背景：
        Ollama 0.40.x 在 Intel 核显 / AMD 核显上走 Vulkan 后端时，
        llama-server.exe 会在加载张量阶段抛未捕获的 C++ 异常 ->
        Windows 弹"应用程序发生异常 未知的软件异常 (0xe06d7363)"。
        上游 issue: ollama#19558 (AMD Renoir) / ollama#19158 (Intel Arc)

        0xe06d7363 = MSVC 的 C++ 异常码（"msc"+异常号），
        【不是】访问冲突、【不是】系统错误码、
        【不要】去重装 VC++ 运行库或跑 sfc /scannow。

    本脚本【只读不改】，负责找出：
        1) 服务现在还活着吗
        2) Ollama 日志里的真实崩溃点（load_tensors? device lost? OOM?）
        3) 事件查看器里的故障模块名
        4) 内存/显存余量（排除 OOM）
        5) 显卡型号与驱动版本（排除驱动更新导致）
        6) 有没有开 Flash Attention（已知的触发条件之一）

    跑法：
        powershell -ExecutionPolicy Bypass -File .\diag-llama-crash.ps1
#>

[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$OutputEncoding = [System.Text.Encoding]::UTF8
$ErrorActionPreference = 'Continue'

$BaseUrl   = 'http://127.0.0.1:11434'
$HoursBack = 12

function Write-Head([string]$t) {
    Write-Host ''
    Write-Host "=== $t " -ForegroundColor Cyan -NoNewline
    Write-Host ('-' * 60) -ForegroundColor DarkCyan
}
function Write-Ok([string]$t)   { Write-Host "  [OK]   $t" -ForegroundColor Green }
function Write-Bad([string]$t)  { Write-Host "  [X]    $t" -ForegroundColor Red }
function Write-Warn2([string]$t){ Write-Host "  [!]    $t" -ForegroundColor Yellow }
function Write-Info([string]$t) { Write-Host "         $t" -ForegroundColor Gray }

function Join-Safe {
    param([string]$Base, [string]$Leaf)
    if (-not $Base) { return $null }
    if (-not $Leaf) { return $null }
    return (Join-Path $Base $Leaf)
}

# ---------------------------------------------------------------------------
function Invoke-JsonGet {
    param([string]$Url, [int]$TimeoutSec = 10)
    $req = [System.Net.HttpWebRequest]::Create($Url)
    $req.Method = 'GET'
    $req.Timeout = $TimeoutSec * 1000
    $resp = $req.GetResponse()
    try {
        $stream = $resp.GetResponseStream()
        $ms = New-Object System.IO.MemoryStream
        $stream.CopyTo($ms)
        $text = [System.Text.Encoding]::UTF8.GetString($ms.ToArray())
    } finally {
        $resp.Close()
    }
    return ($text | ConvertFrom-Json)
}

Write-Host ''
Write-Host '  llama-server.exe 崩溃诊断（0xe06d7363）' -ForegroundColor White

# ===========================================================================
Write-Head '1/6  服务现在还活着吗'
# ===========================================================================
$alive = $false
try {
    $v = Invoke-JsonGet -Url "$BaseUrl/api/version" -TimeoutSec 8
    if ($v -and $v.version) {
        Write-Ok ("服务在跑，版本 " + $v.version)
        $alive = $true
    }
} catch {
    Write-Bad "连不上 $BaseUrl —— 服务挂了"
    Write-Info "这很正常：llama-server 崩了之后要【完全退出 Ollama】才能恢复"
    Write-Info "托盘图标右键 -> Quit Ollama（或直接重启电脑）"
}
if ($alive) {
    try {
        $ps = Invoke-JsonGet -Url "$BaseUrl/api/ps" -TimeoutSec 8
        if ($ps -and $ps.models) {
            Write-Info ("当前驻留 " + @($ps.models).Count + " 个模型：")
            foreach ($m in @($ps.models)) {
                Write-Host ("         - " + $m.name + "   size=" + $m.size + "   expires=" + $m.expires_at) -ForegroundColor White
            }
            if (@($ps.models).Count -eq 0) { Write-Warn2 "没有驻留模型（说明上次崩在加载阶段）" }
        }
    } catch { }
}

# ===========================================================================
Write-Head '2/6  显卡型号与驱动（排除驱动更新导致）'
# ===========================================================================
$gpu = @()
try {
    $gpu = @(Get-CimInstance Win32_VideoController -ErrorAction SilentlyContinue)
} catch { }
foreach ($g in $gpu) {
    Write-Host ("         " + $g.Name + "   驱动 " + $g.DriverVersion) -ForegroundColor White
}
$isIntel = $false
foreach ($g in $gpu) {
    if ($g.Name -match 'Intel') { $isIntel = $true }
}
if ($isIntel) {
    Write-Info "Intel 核显 -> Ollama 走 Vulkan 后端，这正是 #19158 / #19558 的命中环境"
}

# ===========================================================================
Write-Head '3/6  内存余量（排除 OOM）'
# ===========================================================================
try {
    $os = Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue
    $totalG = [math]::Round($os.TotalVisibleMemorySize / 1048576, 2)
    $freeG = [math]::Round($os.FreePhysicalMemory / 1048576, 2)
    Write-Ok ("物理内存 " + $freeG + " GB 可用 / 共 " + $totalG + " GB")
    if ($freeG -lt 4) {
        Write-Warn2 ("可用内存偏少（" + $freeG + " GB）—— 加载 8B + 32768 上下文可能要 " +
                     [math]::Round(10.0 + (32768 * 36 * 2 / 1073741824), 1) + " GB 左右")
    }
} catch {
    Write-Warn2 "读不到内存信息"
}

# ===========================================================================
Write-Head '4/6  Ollama 日志里的真实崩溃点'
# ===========================================================================
# 上一版只找 *.log，联想商店版没命中（它可能用别的扩展名或放在子目录里）。
# 这次：递归扫安装目录 + .ollama 目录，取最近修改的文本类文件，不限扩展名。
$logDirs = @()
foreach ($d in @(
    (Join-Safe $env:USERPROFILE '.ollama'),
    (Join-Safe $env:LOCALAPPDATA 'Ollama'),
    (Join-Safe $env:LOCALAPPDATA 'Programs\Ollama'),
    (Join-Safe $env:ProgramData 'Ollama'),
    (Join-Safe $env:TEMP 'ollama')
)) {
    if ($d -and (Test-Path -LiteralPath $d)) { $logDirs += $d }
}
$logs = @()
foreach ($d in $logDirs) {
    try {
        $fs = Get-ChildItem -LiteralPath $d -Recurse -File -Force -ErrorAction SilentlyContinue -Depth 4 |
              Where-Object { $_.Length -lt 67108864 } |
              Where-Object { $_.Extension -notmatch '^\.(exe|dll|pdb|bin|gguf|safetensors|onnx|zip|7z)$' }
        foreach ($f in $fs) { $logs += $f }
    } catch { }
}
if ($logs.Count -eq 0) {
    Write-Warn2 "没找到 *.log 文件"
    Write-Info "查找过的目录："
    foreach ($d in $logDirs) { Write-Host ("         " + $d) -ForegroundColor DarkGray }
    Write-Info "也可能在 %LOCALAPPDATA%\Ollama 或托盘图标右键 -> View logs"
} else {
    $logs = @($logs | Sort-Object LastWriteTime -Descending)
    Write-Info ("找到 " + $logs.Count + " 个候选文件，最近 3 个：")
    $recent = @($logs | Select-Object -First 3)
    foreach ($f in $recent) {
        Write-Host ("         " + $f.FullName + "   " + $f.LastWriteTime + "   " + $f.Length + " B") -ForegroundColor White
    }
    $target = $recent[0]
    Write-Info "抓取最新文件里的关键行："
    $txt = ''
    try { $txt = Get-Content -LiteralPath $target.FullName -Raw -Encoding UTF8 -ErrorAction SilentlyContinue } catch { }
    if ($txt) {
        $keys = 'device lost|Load failed|0xe06d7363|out of memory|failed to allocate|load_tensors|flash-attn|flash_attn|Vulkan|ggml_vulkan|error|panic|invalid'
        $hits = @(($txt -split "`r?`n") | Where-Object { $_ -match $keys })
        $show = @($hits | Select-Object -Last 45)
        foreach ($h in $show) {
            $col = 'Gray'
            if ($h -match 'device lost|Load failed|0xe06d7363|out of memory|failed to allocate|panic') { $col = 'Red' }
            elseif ($h -match 'flash-attn|Vulkan|vulkan') { $col = 'Yellow' }
            Write-Host ("    " + $h) -ForegroundColor $col
        }
        Write-Host ''
        if ($txt -match 'device lost') {
            Write-Bad "日志里有 'device lost' -> 确认是 Vulkan 后端的 device lost（对应上游 #19158）"
        }
        if ($txt -match 'Load failed' -and $txt -match '0xe06d7363') {
            Write-Bad "日志里有 'Load failed ... 0xe06d7363' -> 和弹窗完全对上了"
        }
        if ($txt -match 'out of memory|failed to allocate') {
            Write-Warn2 "日志里像是有内存分配失败 -> 方向是 OOM，不是 Vulkan"
        }
        if ($txt -match 'flash-attn auto|flash_attn') {
            Write-Info "日志显示 Flash Attention 是开的 -> 这是已知的触发条件之一"
            Write-Info "修法：给 Ollama 加 OLLAMA_FLASH_ATTENTION=0"
        }
    }
}

# ===========================================================================
Write-Head '5/6  Windows 事件查看器（故障模块名）'
# ===========================================================================
$evts = @()
try {
    $evts = @(Get-WinEvent -FilterHashtable @{ LogName = 'Application'; Id = 1000; StartTime = (Get-Date).AddHours(-$HoursBack) } -ErrorAction SilentlyContinue |
              Where-Object { $_.Message -match 'llama-server' })
} catch { }
if ($evts.Count -eq 0) {
    Write-Warn2 ("最近 " + $HoursBack + " 小时没有 llama-server 的 Application Error 记录")
    Write-Info "（也可能是普通用户权限看不到，或者崩在子进程里没上报）"
} else {
    $e = $evts[0]
    Write-Ok ("找到 " + $evts.Count + " 条记录，最新一条：")
    Write-Info ("时间：" + $e.TimeCreated)

    # 崩溃到底复没复发？跟【本次开机时间】比一比就一眼看清。
    # 事件查看器里的旧记录不会自己消失，重启前的崩溃会一直显示在那里。
    $boot = $null
    try {
        $boot = (Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue).LastBootUpTime
    } catch { }
    if ($boot) {
        Write-Info ("本次开机时间：" + $boot)
        if ($e.TimeCreated -gt $boot) {
            Write-Bad "这次崩溃发生在【本次开机之后】-> 崩溃已经复发！"
            Write-Info "L1 那套参数（关 Flash Attention / 降上下文 / 降并行）没能挡住，得上 L2/L3"
        } else {
            Write-Ok "这次崩溃早于本次开机 -> 是【重启前的旧账】，这一轮还没复发"
        }
    }
    $msg = $e.Message -split "`r?`n"
    foreach ($l in ($msg | Where-Object { $_.Trim() -ne '' } | Select-Object -First 12)) {
        Write-Host ("    " + $l.Trim()) -ForegroundColor Gray
    }
    $joined = ($msg -join "`n")
    if ($joined -match '(?im)故障模块名称[:：]\s*(\S+)') {
        $mod = $matches[1]
        Write-Host ''
        Write-Bad ("故障模块：" + $mod)
        if ($mod -match 'vulkan|ig[a-z0-9]+umd|igc|intel') {
            Write-Info "指向 Intel 显卡驱动 / Vulkan -> 和上游 issue 一致"
        } elseif ($mod -match 'KERNELBASE|ucrtbase|vcruntime') {
            Write-Info "KERNELBASE 只是报信的（C++ 运行时在这抛异常），不是它坏了，别去修它"
        }
    }
}

# ===========================================================================
Write-Head '6/6  当前 Ollama 的环境变量'
# ===========================================================================
foreach ($k in @('OLLAMA_VULKAN', 'OLLAMA_NUM_GPU', 'OLLAMA_FLASH_ATTENTION', 'OLLAMA_CONTEXT_LENGTH', 'OLLAMA_IGPU_ENABLE', 'OLLAMA_KV_CACHE_TYPE', 'OLLAMA_NUM_PARALLEL', 'OLLAMA_MAX_LOADED_MODELS')) {
    $uv = [Environment]::GetEnvironmentVariable($k, 'User')
    $sv = [Environment]::GetEnvironmentVariable($k, 'Process')
    if ($uv) { Write-Host ("    " + $k.PadRight(24) + " 用户级=" + $uv + $(if ($sv) { "   当前会话=" + $sv } else { "" })) -ForegroundColor White }
    elseif ($sv) { Write-Host ("    " + $k.PadRight(24) + " 当前会话=" + $sv) -ForegroundColor Yellow }
    else { Write-Host ("    " + $k.PadRight(24) + " (未设置)") -ForegroundColor DarkGray }
}
$cmd = Join-Safe $env:USERPROFILE 'start-ollama-gpu.cmd'
if ($cmd -and (Test-Path -LiteralPath $cmd)) {
    Write-Info ("启动脚本：" + $cmd)
    $ctxt = Get-Content -LiteralPath $cmd -Raw -Encoding UTF8 -ErrorAction SilentlyContinue
    foreach ($l in ($ctxt -split "`r?`n")) {
        if ($l -match '^\s*set\s+"OLLAMA_') { Write-Host ("    " + $l.Trim()) -ForegroundColor Gray }
    }
} else {
    Write-Warn2 "没找到 start-ollama-gpu.cmd"
}

# ===========================================================================
Write-Host ''
Write-Host '  ---------------- 结论 ----------------' -ForegroundColor White
Write-Host ''
Write-Info '已知上游 bug 的修法（按优先级）：'
Write-Info '  L1  关 Flash Attention + 降上下文到 16384   （保留 GPU，改动最小）'
Write-Info '  L2  部分卸载到 CPU（num_gpu 20）            （牺牲速度保稳定）'
Write-Info '  L3  完全禁用 Vulkan（纯 CPU）                （最稳但最慢）'
Write-Host ''
Write-Info '改完必须【完全退出 Ollama 再重开】，否则 Vulkan device 坏状态不会清。'
Write-Host ''
