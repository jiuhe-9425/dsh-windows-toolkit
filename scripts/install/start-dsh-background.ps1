<#
.SYNOPSIS
    在后台启动 DeepSeek Harness Web UI —— 关掉 PowerShell 也不受影响。

.DESCRIPTION
    dsh 没有内置的 daemon/后台模式（官方只有 --host / --trusted-host / --public-url /
    --no-open / --port / --patch），它是前台进程，宿主终端一关它就没了。

    本脚本用 Windows 的 Win32_Process.Create（CIM/WMI）启动 dsh：
      · 进程**不继承任何控制台** → PowerShell 关掉、窗口关掉，它照跑
      · 不占用任务栏/终端 → 不会不小心被关
      · 全部输出重定向到日志文件 → **以后再看日志就知道它为什么退出**

    启动后脚本会等端口就绪，并从日志里抓出带 token 的完整地址。

.PARAMETER Stop
    停掉后台实例（按命令行匹配 dsh web 进程）。

.PARAMETER Port
    端口，默认 3080；被占会自动顺延。

.PARAMETER Open
    启动后自动打开浏览器。

.PARAMETER DshExe
    指定 dsh.cmd 路径；默认取 %APPDATA%\npm\dsh.cmd。

.EXAMPLE
    # 启动（后台，关终端不受影响）
    powershell -ExecutionPolicy Bypass -File .\start-dsh-background.ps1

    # 停掉
    powershell -ExecutionPolicy Bypass -File .\start-dsh-background.ps1 -Stop
#>

[CmdletBinding()]
param(
    [switch] $Stop,
    [int]    $Port = 3080,
    [switch] $Open,
    [string] $DshExe = ''
)

# ---------------------------------------------------------------------------
# 编码修正：Windows PowerShell 5.1 按 ANSI(936) 解码原生命令输出，会把中文路径
# 解成乱码（表现为「目录不存在」这类假故障）。把控制台输出编码切到 UTF-8。
# 本文件以 UTF-8 with BOM 保存，保证 5.1 能正确读出中文字面量。
# ---------------------------------------------------------------------------
try {
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
} catch {
}
$OutputEncoding = [System.Text.Encoding]::UTF8

$ErrorActionPreference = 'Continue'
$dshHome = Join-Path $env:USERPROFILE '.dsh'
$logDir = Join-Path $dshHome 'logs'
$logFile = Join-Path $logDir 'dsh-web.log'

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

function Get-DshProcs {
    $out = @()
    try {
        $out = @(Get-CimInstance Win32_Process -ErrorAction Stop | Where-Object {
            $_.CommandLine -and
            $_.CommandLine -match 'dsh(\.cmd)?\b' -and
            $_.CommandLine -match '\bweb\b' -and
            $_.ProcessId -ne $PID
        })
    } catch { }
    return $out
}

Write-Host ""
Write-Host "  DeepSeek Harness 后台启动器" -ForegroundColor White
Write-Host "  ------------------------------------------------" -ForegroundColor DarkGray
Write-Host ""

# ======================= 停止模式 =======================
if ($Stop) {
    $procs = Get-DshProcs
    if ($procs.Count -eq 0) {
        Write-Ok "没有正在运行的 dsh web 实例"
    } else {
        foreach ($p in $procs) {
            try {
                Stop-Process -Id $p.ProcessId -Force -ErrorAction Stop
                Write-Ok "已停止 PID $($p.ProcessId)"
            } catch {
                Write-Warn "停不掉 PID $($p.ProcessId)：$($_.Exception.Message)"
            }
        }
    }
    exit 0
}

# ======================= 定位 dsh =======================
if (-not $DshExe) {
    $cands = @()
    if ($env:APPDATA) { $cands += (Join-Path $env:APPDATA 'npm\dsh.cmd') }
    $cands += (Join-Path $env:ProgramFiles 'nodejs\dsh.cmd')
    foreach ($c in $cands) { if ($c -and (Test-Path -LiteralPath $c)) { $DshExe = $c; break } }
    if (-not $DshExe) {
        $g = Get-Command 'dsh.cmd' -ErrorAction SilentlyContinue
        if ($g) { $DshExe = $g.Source }
    }
}
if (-not $DshExe -or -not (Test-Path -LiteralPath $DshExe)) {
    Write-Err "找不到 dsh.cmd"
    Write-Info "重装： npm.cmd install -g '@deepseek-ai/dsh'"
    exit 1
}
Write-Ok "dsh：$DshExe"

# ======================= 停掉旧实例 =======================
$old = Get-DshProcs
if ($old.Count -gt 0) {
    Write-Info "发现 $($old.Count) 个旧实例，先停掉"
    foreach ($p in $old) {
        try { Stop-Process -Id $p.ProcessId -Force -ErrorAction Stop } catch { }
    }
    Start-Sleep -Seconds 2
}

# ======================= 建日志目录 =======================
try {
    if (-not (Test-Path -LiteralPath $logDir)) { New-Item -ItemType Directory -Force -Path $logDir | Out-Null }
    if (Test-Path -LiteralPath $logFile) { Remove-Item -LiteralPath $logFile -Force -ErrorAction SilentlyContinue }
    Write-Ok "日志：$logFile"
} catch {
    Write-Warn "日志目录建不了，改用 TEMP：$($_.Exception.Message)"
    $logFile = Join-Path $env:TEMP 'dsh-web.log'
}

# ======================= 选端口 =======================
function Test-PortBusy {
    param([int]$P)
    try { return (@(Get-NetTCPConnection -LocalPort $P -State Listen -ErrorAction Stop)).Count -gt 0 }
    catch { return $false }
}
$chosen = $Port
if (Test-PortBusy $chosen) {
    for ($i = $Port + 1; $i -le $Port + 20; $i++) {
        if (-not (Test-PortBusy $i)) { $chosen = $i; break }
    }
    if ($chosen -eq $Port) { Write-Err ("$Port~" + ($Port+20) + " 都被占了"); exit 1 }
    Write-Ok "端口 $Port 被占，改用 $chosen"
} else {
    Write-Ok "端口 $chosen"
}

# ======================= 启动（脱离控制台） =======================
# 关键：用 Win32_Process.Create 启动 —— 不继承控制台，父进程退出后照常运行
$cmdLine = 'cmd /c ""{0}" web --port {1} --no-open > "{2}" 2>&1"' -f $DshExe, $chosen, $logFile
Write-Info "启动命令：$cmdLine"

try {
    $res = Invoke-CimMethod -ClassName Win32_Process -MethodName Create -Arguments @{ CommandLine = $cmdLine }
} catch {
    Write-Err "启动失败：$($_.Exception.Message)"
    Write-Info "退化方案：自己开一个 cmd 窗口跑 dsh.cmd web（但那样关窗口就会停）"
    exit 1
}

if ($res.ReturnValue -ne 0) {
    Write-Err "Win32_Process.Create 返回 $($res.ReturnValue)"
    exit 1
}
Write-Ok "已创建后台进程 PID $($res.ProcessId)"

# ======================= 等就绪 + 抓 URL ======================
$url = ''
$ready = $false
for ($i = 0; $i -lt 40; $i++) {
    Start-Sleep -Seconds 1
    if (Test-Path -LiteralPath $logFile) {
        try {
            $txt = Get-Content -LiteralPath $logFile -Raw -Encoding UTF8 -ErrorAction SilentlyContinue
            if ($txt) {
                $m = [regex]::Match($txt, 'https?://[^\s"'']+')
                if ($m.Success -and $txt -match 'dsh web:') { $url = $m.Value; $ready = $true; break }
            }
        } catch { }
    }
    # 进程死了就别等了
    if (-not (Get-Process -Id $res.ProcessId -ErrorAction SilentlyContinue)) {
        Write-Err "dsh 进程已退出（PID $($res.ProcessId)）"
        Write-Host ""
        Write-Host "  ---- 日志内容 ----" -ForegroundColor Yellow
        if (Test-Path -LiteralPath $logFile) {
            Get-Content -LiteralPath $logFile -Encoding UTF8 -ErrorAction SilentlyContinue |
                Select-Object -Last 40 | ForEach-Object { Write-Host ("  | " + $_) -ForegroundColor DarkGray }
        } else {
            Write-Host "  (没有日志文件)" -ForegroundColor DarkGray
        }
        Write-Host "  ------------------" -ForegroundColor Yellow
        exit 1
    }
}

if ($ready) {
    Write-Ok "dsh Web UI 已就绪"
    Write-Host ""
    Write-Host "  地址：" -ForegroundColor White
    Write-Host "    $url" -ForegroundColor Cyan
    Write-Host ""
    Write-Host "  现在可以关掉这个 PowerShell 窗口了 —— dsh 在后台跑，不受影响。" -ForegroundColor Green
    Write-Info "日志随时可看： Get-Content '$logFile' -Tail 40 -Encoding UTF8"
    Write-Info "停止服务：     powershell -ExecutionPolicy Bypass -File .\start-dsh-background.ps1 -Stop"
    if ($Open) {
        try { Start-Process $url | Out-Null; Write-Ok "已打开浏览器" } catch { }
    }
} else {
    Write-Warn "40 秒内没抓到地址，可能启动中或已异常。查日志："
    Write-Info "Get-Content '$logFile' -Tail 40 -Encoding UTF8"
}
Write-Host ""
