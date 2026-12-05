<#
.SYNOPSIS
    DeepSeek Harness (dsh) 一键部署 / 自检脚本 —— Windows 11 专用。

.DESCRIPTION
    按顺序完成：
      1. 体检本机（OS / CPU / GPU / 内存），判断本地模型可行性
      2. 检查 Node.js（dsh 0.2.2-rc.5 要求 node >= 24.9.0），缺失时提示 winget 安装
      3. 检查端口占用与 Windows 排除端口段（Hyper-V/WSL2/Docker 常见占用 3080）
      4. 创建独立工作区目录（避开 C:\ 与用户主目录，防止触发 Windows ACL 沙箱限制）
      5. 检查 TEMP 是否落在工作区内，是则给出隔离建议
      6. 全局安装 @deepseek-ai/dsh 并启动 Web UI

.PARAMETER Port
    Web UI 端口，默认 3080；若被占用会自动改用 3088。

.PARAMETER Workspace
    Agent 工作区目录，默认 $env:USERPROFILE\dsh-work。

.PARAMETER SkipInstall
    跳过 npm 全局安装（已装过时使用）。

.PARAMETER NoLaunch
    只做检查与安装，不启动 Web UI。

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\setup-dsh.ps1

.NOTES
    以普通用户身份运行即可，不需要管理员权限。
    官方文档：https://github.com/deepseek-ai/deepseek-harness
#>

[CmdletBinding()]
param(
    [int]    $Port       = 3080,
    [string] $Workspace  = (Join-Path $env:USERPROFILE 'dsh-work'),
    [switch] $SkipInstall,
    [switch] $NoLaunch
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

$ErrorActionPreference = 'Stop'

function Write-Step {
    param([string]$m)
    Write-Host ""
    Write-Host ("=== " + $m + " ") -ForegroundColor Cyan
    Write-Host ("-" * 58) -ForegroundColor DarkGray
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

# --------------------------------------------------------------------------
# 端口工具
# --------------------------------------------------------------------------
function Test-PortFree {
    param([int]$PortNumber)
    $client = New-Object System.Net.Sockets.TcpClient
    try {
        $async = $client.BeginConnect('127.0.0.1', $PortNumber, $null, $null)
        $ok = $async.AsyncWaitHandle.WaitOne(600, $false)
        if ($ok -and $client.Connected) { return $false }
        return $true
    } catch {
        return $true
    } finally {
        try { $client.Close() } catch { }
    }
}

function Get-ExcludedPortRanges {
    # Hyper-V / WSL2 / Docker 会预留一段 TCP 端口，导致 EADDRINUSE
    try {
        $out = netsh interface ipv4 show excludedportrange protocol=tcp 2>$null
        $rows = @()
        foreach ($line in $out) {
            if ($line -match '^\s*(\d+)\s+(\d+)\s*\*') {
                $rows += [pscustomobject]@{ Start = [int]$Matches[1]; End = [int]$Matches[2] }
            }
        }
        return $rows
    } catch {
        return @()
    }
}

function Test-PathInside {
    # 判断 $Child 是否位于 $Parent 之内（用于 TEMP / 工作区包含关系检查）
    param([string]$Child, [string]$Parent)
    if (-not $Child -or -not $Parent) { return $false }
    try {
        $c = [System.IO.Path]::GetFullPath($Child).TrimEnd('\')
        $p = [System.IO.Path]::GetFullPath($Parent).TrimEnd('\')
        if ($c.Equals($p, [System.StringComparison]::OrdinalIgnoreCase)) { return $true }
        return $c.StartsWith($p + '\', [System.StringComparison]::OrdinalIgnoreCase)
    } catch {
        return $false
    }
}

# --------------------------------------------------------------------------
# 解析 npm / dsh 的可执行入口
# Windows 上 npm 有 npm.cmd（批处理）和 npm.ps1（PowerShell 脚本）两个入口，
# PowerShell 会优先挑 .ps1；若系统执行策略禁止运行脚本，npm.ps1 会直接抛
# UnauthorizedAccess。所以这里一律优先用 .cmd，不受执行策略影响。
# --------------------------------------------------------------------------
function Get-CmdShim {
    param([string]$Name)
    $cmd = Get-Command ($Name + '.cmd') -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    $cmd = Get-Command $Name -ErrorAction SilentlyContinue
    if ($cmd) { return $cmd.Source }
    return $null
}

# ==========================================================================
Write-Host ""
Write-Host "  DeepSeek Harness (dsh) 部署助手" -ForegroundColor White
Write-Host "  目标机型：ThinkBook 14+ / Windows 11 / 32GB" -ForegroundColor DarkGray
Write-Host ""

# --------------------------------------------------------------------------
Write-Step "1/6  本机体检"
$os = $null
try { $os = Get-CimInstance Win32_OperatingSystem } catch { }
if ($os) {
    Write-Info ("操作系统 : {0} (Build {1})" -f $os.Caption, $os.BuildNumber)
    Write-Info ("内存     : {0} GB" -f [math]::Round($os.TotalVisibleMemorySize / 1048576, 1))
}
try {
    $cpu = Get-CimInstance Win32_Processor | Select-Object -First 1
    Write-Info ("CPU      : {0}" -f $cpu.Name)
} catch {
    Write-Warn "CPU 信息读取失败（不影响安装）"
}

$gpuNames = @()
try { $gpuNames = @(Get-CimInstance Win32_VideoController | ForEach-Object { $_.Name }) } catch { }
if ($gpuNames.Count -gt 0) { Write-Info ("GPU      : {0}" -f ($gpuNames -join ' | ')) }

$hasNvidia = ($gpuNames -join ' ') -match 'NVIDIA'
$hasArc    = ($gpuNames -join ' ') -match 'Arc|Intel'
if ($hasNvidia) {
    Write-Ok "检测到 NVIDIA 独显：本地模型可走 CUDA，速度好"
} elseif ($hasArc) {
    Write-Warn "检测到 Intel 核显（无独显）：本地模型请用 Ollama + Vulkan"
    Write-Info "必须设置 OLLAMA_IGPU_ENABLE=1，否则 Ollama 会跳过核显退回 CPU"
    Write-Info "请继续执行同目录下的 setup-ollama-local.ps1"
} else {
    Write-Warn "未检测到受支持的 GPU：本地模型只能跑 CPU，建议以云端 API 为主力"
}

$ramGB = 0
if ($os) { $ramGB = [math]::Round($os.TotalVisibleMemorySize / 1048576, 1) }
if ($ramGB -ge 32) {
    Write-Ok "内存充足：可本地跑 14B（Q4 约 10GB），32B 也放得下但会很慢"
} elseif ($ramGB -ge 16) {
    Write-Ok "内存够用：本地建议 8B 以内"
} else {
    Write-Warn "内存偏小：建议以云端 API 为主"
}

# --------------------------------------------------------------------------
Write-Step "2/6  Node.js 运行时检查"
$nodeVer = $null
try { $nodeVer = (& node -v 2>$null) } catch { $nodeVer = $null }
$nodeOk = $false
if ($nodeVer) {
    Write-Info "检测到 Node.js $nodeVer"
    $clean = ($nodeVer -replace '^v', '')
    $parts = $clean.Split('.')
    $major = [int]$parts[0]
    $minor = 0
    if ($parts.Count -ge 2) { $minor = [int]$parts[1] }
    if ($major -gt 24) {
        $nodeOk = $true
    } elseif ($major -eq 24 -and $minor -ge 9) {
        $nodeOk = $true
    }
    if ($nodeOk) {
        Write-Ok "版本满足要求（需 >= 24.9.0）"
    } else {
        Write-Err "版本过低：$nodeVer，dsh 0.2.2-rc.5 要求 node >= 24.9.0"
        Write-Info "升级命令： winget install OpenJS.NodeJS.LTS"
        Write-Info "升级后需重开 PowerShell 窗口"
    }
} else {
    Write-Err "未检测到 Node.js"
    Write-Info "安装命令： winget install OpenJS.NodeJS.LTS"
    Write-Info "国内网络慢可先设镜像： npm config set registry https://registry.npmmirror.com"
}

# --------------------------------------------------------------------------
Write-Step "3/6  端口检查"
$chosen = $Port
if (Test-PortFree -PortNumber $chosen) {
    Write-Ok "端口 $chosen 可用"
} else {
    $excluded = Get-ExcludedPortRanges
    $hit = $null
    foreach ($range in $excluded) {
        if ($chosen -ge $range.Start -and $chosen -le $range.End) { $hit = $range; break }
    }
    if ($hit) {
        Write-Warn "端口 $chosen 落在 Windows 排除端口段 $($hit.Start)-$($hit.End)（Hyper-V/WSL2/Docker 预留）"
    } else {
        Write-Warn "端口 $chosen 已被其他进程占用"
    }
    $chosen = 3088
    while (-not (Test-PortFree -PortNumber $chosen)) { $chosen++ }
    Write-Ok "自动改用端口 $chosen"
}

# --------------------------------------------------------------------------
Write-Step "4/6  工作区目录"
try {
    if (-not (Test-Path -LiteralPath $Workspace)) {
        New-Item -ItemType Directory -Force -Path $Workspace | Out-Null
        Write-Ok "已创建工作区：$Workspace"
    } else {
        Write-Ok "工作区已存在：$Workspace"
    }
} catch {
    Write-Err "创建工作区失败：$($_.Exception.Message)"
}

$tempPath = [System.IO.Path]::GetTempPath()
if (Test-PathInside -Child $tempPath -Parent $Workspace) {
    Write-Warn "系统 TEMP 落在工作区内部，会触发 Windows 沙箱报错："
    Write-Info "Windows ACL temp root must be outside the workspace"
    Write-Info "请执行： setx TMP D:\dsh-temp   （先创建该目录）"
    Write-Info "然后完全退出 dsh 再重新启动（setx 不影响已运行的进程）"
} else {
    Write-Ok "TEMP 与工作区分离：$tempPath"
}

if (Test-PathInside -Child $Workspace -Parent $env:USERPROFILE) {
    Write-Warn "工作区位于用户主目录下（沙箱 ACL 授权更容易失败）"
    Write-Info "更稳的做法：放在 D:\dsh-work 这类独立目录"
}

# --------------------------------------------------------------------------
Write-Step "5/6  安装 @deepseek-ai/dsh"
if ($SkipInstall) {
    Write-Info "已按参数跳过安装"
} elseif (-not $nodeOk) {
    Write-Warn "Node.js 版本不满足要求，跳过安装。请先升级 Node.js 再重跑本脚本。"
} else {
    try {
        $npmExe = Get-CmdShim -Name 'npm'
        if (-not $npmExe) {
            Write-Err "找不到 npm 可执行入口，请确认 Node.js 已安装且 PATH 已刷新"
            exit 1
        }
        Write-Info ("执行： " + $npmExe + " install -g '@deepseek-ai/dsh'")
        & $npmExe install -g '@deepseek-ai/dsh' 2>&1 | Out-Host
        $dshExe = Get-CmdShim -Name 'dsh'
        $ver = if ($dshExe) { (& $dshExe --version 2>$null) } else { $null }
        if ($ver) {
            Write-Ok "安装完成，版本：$ver"
        } else {
            Write-Warn "安装命令已执行，但 dsh 命令暂不可用（PATH 未刷新，请重开终端）"
        }
    } catch {
        Write-Err "安装失败：$($_.Exception.Message)"
        Write-Info "可先设置镜像重试： npm config set registry https://registry.npmmirror.com"
    }
}

# --------------------------------------------------------------------------
Write-Step "6/6  启动 Web UI"
if ($NoLaunch) {
    Write-Info "已按参数跳过启动"
} elseif (-not $nodeOk) {
    Write-Warn "Node.js 未就绪，跳过启动"
} else {
    $dshExe = Get-CmdShim -Name 'dsh'
    if (-not $dshExe) {
        Write-Warn "未找到 dsh 命令，跳过启动（请重开终端后执行： dsh.cmd web --port $chosen）"
    } else {
        Write-Info "启动： dsh web --port $chosen"
        Start-Process -FilePath 'cmd.exe' `
            -ArgumentList '/k', "`"$dshExe`" web --port $chosen" | Out-Null
        Write-Ok "已在独立窗口启动，浏览器打开： http://127.0.0.1:$chosen"
        Write-Info "提示：若在 PowerShell 里直接敲 dsh 报『禁止运行脚本』，请用 dsh.cmd"
    }
}

# --------------------------------------------------------------------------
Write-Host ""
Write-Host "  接下来要做的三件事" -ForegroundColor White
Write-Host "  ------------------------------------------------" -ForegroundColor DarkGray
Write-Host "  1) 浏览器打开 http://127.0.0.1:$chosen" -ForegroundColor DarkGray
Write-Host "  2) Settings -> Models 填 DeepSeek API Key" -ForegroundColor DarkGray
Write-Host "     申请地址： https://platform.deepseek.com" -ForegroundColor DarkGray
Write-Host "     模型选 deepseek-flash（日常）或 deepseek-v4-pro（复杂任务）" -ForegroundColor DarkGray
Write-Host "  3) Select workspace -> 添加并【选中】$Workspace" -ForegroundColor DarkGray
Write-Host "     不选中目录，输入框是灰的，任务发不出去" -ForegroundColor DarkGray
Write-Host ""
Write-Host "  可选：本地模型 -> 运行同目录 setup-ollama-local.ps1" -ForegroundColor DarkGray
Write-Host "  完整说明见同目录《DeepSeek-Harness-部署指南.md》" -ForegroundColor DarkGray
Write-Host ""
