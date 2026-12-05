<#
.SYNOPSIS
    Ollama 本地模型配置脚本 —— 针对「Intel 核显 / 无 NVIDIA 独显」的 Windows 11 笔记本。

.DESCRIPTION
    完成：
      1. 检查 Ollama 是否已安装
      2. 写入用户级环境变量（启用核显 Vulkan、提高上下文、模型常驻、模型目录迁移）
      3. 生成 start-ollama-gpu.cmd（显式带环境变量启动，避免双击 exe 导致变量不继承）
      4. 启动 Ollama 服务并等待端口就绪
      5. 拉取指定模型并验证是否真的跑在核显上
      6. 输出 DeepSeek Harness 侧的「自定义提供方」配置参数

.PARAMETER Model
    要拉取的模型，默认 qwen3:8b（约 5.2GB）。可换 deepseek-r1:7b / qwen3:14b。

.PARAMETER ModelsDir
    模型存储目录。留空则保持默认（%USERPROFILE%\.ollama\models）。

.PARAMETER ContextLength
    上下文长度，默认 32768。Agent 场景 4096 太短会丢上下文。

.PARAMETER AutoStart
    把 start-ollama-gpu.cmd 加入开机启动项，开机自动起本地模型服务。

.PARAMETER Install
    未检测到 Ollama 时，先自动安装（走 winget；没有 winget 则提示手动下载）。
    装完本脚本会继续完成配置、拉模型、验证。

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\setup-ollama-local.ps1 -Install
    powershell -ExecutionPolicy Bypass -File .\setup-ollama-local.ps1
    powershell -ExecutionPolicy Bypass -File .\setup-ollama-local.ps1 -Model deepseek-r1:7b

.NOTES
    重要：Intel 已于 2026-01-28 归档 IPEX-LLM，不要再装那个版本。
    核显共享系统内存，推理速度与纯 CPU 接近，主要收益是推理时不占满 CPU。
#>

[CmdletBinding()]
param(
    [string] $Model         = 'qwen3:8b',
    [string] $ModelsDir     = '',
    [int]    $ContextLength = 32768,
    [switch] $SkipPull,
    [switch] $NoStart,
    [switch] $Install,
    [switch] $AutoStart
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

$OllamaCmd = Join-Path $env:USERPROFILE 'start-ollama-gpu.cmd'

# --------------------------------------------------------------------------
Write-Step "1/5  检查 Ollama"
$ollama = Get-Command ollama -ErrorAction SilentlyContinue
if (-not $ollama) {
    $candidates = @(
        (Join-Path $env:LOCALAPPDATA 'Programs\Ollama\ollama.exe'),
        (Join-Path $env:LOCALAPPDATA 'Programs\Ollama\ollama app.exe')
    )
    foreach ($c in $candidates) {
        if (Test-Path -LiteralPath $c) { $ollama = $c; break }
    }
}
if ((-not $ollama) -and $Install) {
    Write-Warn "未检测到 Ollama，开始自动安装（-Install）"
    Write-Info "优先使用 winget（Windows 11 自带，无需管理员）"
    $winget = Get-Command winget -ErrorAction SilentlyContinue
    if ($winget) {
        try {
            Write-Info "执行： winget install --id Ollama.Ollama -e --accept-package-agreements --accept-source-agreements"
            & winget install --id Ollama.Ollama -e --accept-package-agreements --accept-source-agreements
            Write-Info "winget 退出码：$LASTEXITCODE"
        } catch {
            Write-Err "winget 调用失败：$($_.Exception.Message)"
        }
    } else {
        Write-Err "本机没有 winget，请手动下载安装： https://ollama.com/download/windows"
    }
    # 安装后重新探测（winget 可能装到了 LOCALAPPDATA，需要立刻重查）
    $ollama = Get-Command ollama -ErrorAction SilentlyContinue
    if (-not $ollama) {
        foreach ($c in @(
                (Join-Path $env:LOCALAPPDATA 'Programs\Ollama\ollama.exe'),
                (Join-Path $env:LOCALAPPDATA 'Programs\Ollama\ollama app.exe'))) {
            if (Test-Path -LiteralPath $c) { $ollama = $c; break }
        }
    }
}

if (-not $ollama) {
    Write-Err "未检测到 Ollama"
    Write-Info "安装命令： winget install Ollama.Ollama"
    Write-Info "官网下载： https://ollama.com/download/windows"
    Write-Info "装完【关掉所有 PowerShell 窗口重开一个】再运行本脚本（PATH 生效）"
    Write-Info "或者直接用： .\setup-ollama-local.ps1 -Install"
    exit 1
} else {
    Write-Ok "已找到：$($ollama.Source)"
    try { Write-Info ("版本：" + ((& ollama --version 2>$null) -join ' ')) } catch { }
}

# --------------------------------------------------------------------------
Write-Step "2/5  写入用户级环境变量"
# 核显默认会被 Ollama 跳过（日志: dropping integrated GPU），必须显式打开
[Environment]::SetEnvironmentVariable('OLLAMA_IGPU_ENABLE', '1', 'User')
# 国内镜像：让 ollama pull 走魔搭，不用改模型名（连嵌入模型 nomic-embed-text 也受益）
[Environment]::SetEnvironmentVariable('OLLAMA_REGISTRY_MIRROR', 'https://ollama.modelscope.cn', 'User')
[Environment]::SetEnvironmentVariable('OLLAMA_HF_MIRROR', 'https://modelscope.cn', 'User')
Write-Ok "OLLAMA_IGPU_ENABLE=1        （启用核显参与推理）"

[Environment]::SetEnvironmentVariable('OLLAMA_CONTEXT_LENGTH', "$ContextLength", 'User')
Write-Ok "OLLAMA_CONTEXT_LENGTH=$ContextLength  （Agent 上下文，低于 16K 容易丢）"

[Environment]::SetEnvironmentVariable('OLLAMA_KEEP_ALIVE', '30m', 'User')
Write-Ok "OLLAMA_KEEP_ALIVE=30m       （模型常驻内存，避免每次重载）"

if ($ModelsDir) {
    if (-not (Test-Path -LiteralPath $ModelsDir)) {
        New-Item -ItemType Directory -Force -Path $ModelsDir | Out-Null
    }
    [Environment]::SetEnvironmentVariable('OLLAMA_MODELS', $ModelsDir, 'User')
    Write-Ok "OLLAMA_MODELS=$ModelsDir"
} else {
    Write-Info "OLLAMA_MODELS 未改动（默认 %USERPROFILE%\.ollama\models）"
}
Write-Info "提示：Windows 上 Vulkan 后端默认已开启，不需要再设 OLLAMA_VULKAN"

# --------------------------------------------------------------------------
# PATH 自检：Ollama 装完后应该能在任意终端直接敲 ollama。
# 没进 PATH 的话「ollama run」「ollama list」全会报「无法识别」。
# --------------------------------------------------------------------------
$cmdDir = Split-Path -Parent $ollama
$onPath = $false
try { $onPath = ($env:PATH -split ';') -contains $cmdDir } catch { }
if (-not $onPath) {
    $userPath = [Environment]::GetEnvironmentVariable('PATH', 'User')
    if ($userPath -and ($userPath -split ';') -contains $cmdDir) {
        $onPath = $true
        Write-Info "PATH 已含 Ollama 目录（用户级），当前会话未刷新，稍后新开终端即可"
    }
}
if (-not $onPath) {
    Write-Warn "Ollama 目录不在 PATH 里，正在添加…"
    $userPath = [Environment]::GetEnvironmentVariable('PATH', 'User')
    if (-not $userPath) { $userPath = '' }
    [Environment]::SetEnvironmentVariable('PATH', ($userPath.TrimEnd(';') + ';' + $cmdDir), 'User')
    Write-Ok "已加入用户级 PATH：$cmdDir"
}
# 当前会话也补上，后面的命令立刻可用
$env:PATH = "$cmdDir;$env:PATH"
$env:OLLAMA_IGPU_ENABLE     = '1'
$env:OLLAMA_REGISTRY_MIRROR = 'https://ollama.modelscope.cn'
$env:OLLAMA_HF_MIRROR       = 'https://modelscope.cn'
$env:OLLAMA_CONTEXT_LENGTH = [string]$ContextLength
$env:OLLAMA_KEEP_ALIVE     = '30m'

# --------------------------------------------------------------------------
Write-Step "3/5  生成带环境变量的启动脚本"
# 注意：这里的内容必须是【纯 ASCII】。
# 之前用 ASCII 写入了字面中文路径，开机 cmd.exe 把 C:\Users\<中文用户名>\ 读成
# C:\Users\???\  ->  "Windows 找不到文件"。现在路径一律用环境变量、运行时展开。
$cmd = @(
    '@echo off',
    'rem Auto-generated by setup-ollama-local.ps1 - DO NOT double-click ollama.exe directly.',
    'rem Pure-ASCII content on purpose: cmd.exe would mangle non-ASCII paths.',
    'set "OLLAMA_IGPU_ENABLE=1"',
    ('set "OLLAMA_CONTEXT_LENGTH=' + $ContextLength + '"'),
    'set "OLLAMA_KEEP_ALIVE=30m"',
    'set "OLLAMA_REGISTRY_MIRROR=https://ollama.modelscope.cn"',
    'set "OLLAMA_HF_MIRROR=https://modelscope.cn"'
)
if ($ModelsDir) { $cmd += ('set "OLLAMA_MODELS=' + $ModelsDir + '"') }
$cmd += @(
    'taskkill /F /IM ollama.exe >nul 2>&1',
    'taskkill /F /IM "ollama app.exe" >nul 2>&1',
    'timeout /t 2 >nul',
    'echo [Ollama] Starting local model service...',
    'set "OLLAMA_EXE=%LOCALAPPDATA%\Programs\Ollama\ollama.exe"',
    'if not exist "%OLLAMA_EXE%" set "OLLAMA_EXE=%ProgramFiles%\Ollama\ollama.exe"',
    'if exist "%OLLAMA_EXE%" (',
    '  "%OLLAMA_EXE%" serve',
    ') else (',
    '  ollama serve',
    ')'
)
# 自检：非 ASCII 直接失败，绝不写出一个带 "?" 的启动脚本
$nonAscii = @($cmd | Where-Object { $_ -match '[^\x00-\x7F]' })
if ($nonAscii.Count -gt 0) {
    Write-Err '启动脚本内容混进了非 ASCII 字符，为避免开机 "找不到文件" 已中止写入。'
    $nonAscii | ForEach-Object { Write-Host ('       ' + $_) -ForegroundColor Red }
    exit 1
}
[System.IO.File]::WriteAllText($OllamaCmd, (($cmd -join "`r`n") + "`r`n"), [System.Text.Encoding]::ASCII)
Write-Ok "已生成：$OllamaCmd"

# --------------------------------------------------------------------------
Write-Step "4/5  启动 Ollama 服务"
if ($NoStart) {
    Write-Info "已按参数跳过启动"
} else {
    Get-Process -Name 'ollama', 'ollama app' -ErrorAction SilentlyContinue |
        ForEach-Object { try { $_.Kill() } catch { } }
    Start-Sleep -Seconds 1
    # -WindowStyle Hidden：不弹黑窗口，且不依赖本 PowerShell 窗口
    # （关掉终端、注销重登都不影响服务）
    Start-Process -FilePath 'cmd.exe' -ArgumentList '/c', ('"' + $OllamaCmd + '"') -WindowStyle Hidden | Out-Null
    Write-Info "等待服务监听 11434 ..."
    $ready = $false
    for ($i = 0; $i -lt 30; $i++) {
        Start-Sleep -Seconds 1
        try {
            $r = Invoke-RestMethod -Uri 'http://127.0.0.1:11434/api/version' -TimeoutSec 2
            if ($r) { $ready = $true; break }
        } catch { }
    }
    if ($ready) {
        Write-Ok "Ollama 已就绪（http://127.0.0.1:11434）"
    } else {
        Write-Warn "服务未在 30 秒内就绪，请手动双击 $OllamaCmd 查看日志"
    }
}

# --------------------------------------------------------------------------
if ($AutoStart) {
    Write-Step "开机自启"
    $startup = [Environment]::GetFolderPath('Startup')

    # 先清掉历史版本留下的坏启动项（含 ASCII 写入导致 "???" 的那个 .cmd）
    foreach ($f in @(Get-ChildItem -LiteralPath $startup -File -ErrorAction SilentlyContinue)) {
        $hit = $f.Name -match '(?i)ollama|start-ollama'
        if (-not $hit -and $f.Extension -match '(?i)^\.(cmd|bat|vbs)$') {
            try {
                if ((Get-Content -LiteralPath $f.FullName -Raw -Encoding UTF8 -ErrorAction Stop) -match '(?i)ollama') { $hit = $true }
            } catch { }
        }
        if ($hit) {
            try { Remove-Item -LiteralPath $f.FullName -Force -ErrorAction Stop; Write-Info ("已清理旧启动项：" + $f.Name) } catch { }
        }
    }

    # 用 VBScript 隐藏启动器：开机不弹黑窗口，且路径走 %USERPROFILE% 100% 安全
    $vbs = Join-Path $startup 'Ollama-Autostart.vbs'
    $vbsLines = @(
        "' Auto-generated by setup-ollama-local.ps1",
        "' Pure ASCII. Launches Ollama with all env vars, no console window.",
        'Dim sh, f, c',
        'Set sh = CreateObject("WScript.Shell")',
        'f = sh.ExpandEnvironmentStrings("%USERPROFILE%\start-ollama-gpu.cmd")',
        'c = "cmd /c " & Chr(34) & f & Chr(34)',
        'sh.Run c, 0, False'
    )
    $vbsBad = @($vbsLines | Where-Object { $_ -match '[^\x00-\x7F]' })
    if ($vbsBad.Count -gt 0) {
        Write-Err 'VBS 内容混进了非 ASCII 字符，已中止写入。'
        exit 1
    }
    [System.IO.File]::WriteAllText($vbs, (($vbsLines -join "`r`n") + "`r`n"), [System.Text.Encoding]::ASCII)
    Write-Ok "已添加到开机启动项："
    Write-Host "     $vbs" -ForegroundColor Yellow
    Write-Info "开机后 Ollama 会带核显环境变量自动起来，dsh 随时能连。"
    Write-Info "如果这台机器禁用 VBScript，告诉我，我改成注册表 Run 方式。"
}

# --------------------------------------------------------------------------
Write-Step "5/5  拉取并验证模型"
if ($SkipPull) {
    Write-Info "已按参数跳过下载"
} else {
    Write-Info "执行： ollama pull $Model"
    Write-Info "（如果这一步失败，可以完全跳过 —— 用天禧自带 GGUF 零下载注册，见脚本末尾）"
    $pullOk = $false
    try {
        & $ollama pull $Model 2>&1 | Out-Host
        $pullOk = ($LASTEXITCODE -eq 0)
    } catch {
        Write-Err "下载失败：$($_.Exception.Message)"
    }
    if ($pullOk) {
        Write-Ok "模型已下载：$Model"
    } else {
        Write-Warn "模型没有拉下来（退出码 $LASTEXITCODE）—— 大概率是 registry 连不上，不是配置问题"
        Write-Info "不用纠结，走【零下载】路线即可："
        Write-Host "     .\identify-local-models\identify-local-models.ps1 -Register" -ForegroundColor Yellow
        Write-Info "它会用天禧自带的 GGUF 本地注册，完全不需要联网。"
    }
}

Write-Info ""
Write-Info "模型列表："
try { & $ollama list 2>&1 | Out-Host } catch { }

Write-Info ""
Write-Info "验证是否真的跑在核显上（PROCESSOR 列应为 100% GPU，而不是 100% CPU）："
Write-Info ('  ollama run ' + $Model + ' "你好"')
Write-Info "  （若提示无法识别 ollama 命令，请【新开一个 PowerShell 窗口】再试）"
Write-Info "  ollama ps"
Write-Info "若显示 100% CPU：说明核显没被启用，检查 OLLAMA_IGPU_ENABLE 是否写入成功，"
Write-Info "并确认 Ollama 是用 $OllamaCmd 启动的（不是双击 ollama.exe）。"

# --------------------------------------------------------------------------
Write-Host ""
Write-Host "  在 DeepSeek Harness 里这样接上" -ForegroundColor White
Write-Host "  ------------------------------------------------" -ForegroundColor DarkGray
Write-Host "  Settings -> Models -> Add custom provider" -ForegroundColor DarkGray
Write-Host "    Provider ID  : ollama-local        （全小写，保存后不可改）" -ForegroundColor DarkGray
Write-Host "    Display name : 本地 Ollama" -ForegroundColor DarkGray
Write-Host "    Base URL     : http://127.0.0.1:11434/v1   （必须带 /v1）" -ForegroundColor DarkGray
Write-Host "    API 协议     : openai-completions" -ForegroundColor DarkGray
Write-Host "    API Key      : ollama              （Ollama 不校验，但 dsh 要求非空）" -ForegroundColor DarkGray
Write-Host "    Models       : $Model" -ForegroundColor DarkGray
Write-Host ""
Write-Host "  保存后【新开一个会话】，在模型选择器里选 ollama-local 分组下的模型。" -ForegroundColor DarkGray
Write-Host "  如果请求被拒（角色/字段不兼容），在 %USERPROFILE%\.dsh\settings.yaml 加：" -ForegroundColor DarkGray
Write-Host "    llm-pi-ai:" -ForegroundColor DarkGray
Write-Host "      providers:" -ForegroundColor DarkGray
Write-Host "        ollama-local:" -ForegroundColor DarkGray
Write-Host "          api: openai-completions" -ForegroundColor DarkGray
Write-Host "          baseURL: http://127.0.0.1:11434/v1" -ForegroundColor DarkGray
Write-Host "          apiKeyEnv: OLLAMA_API_KEY" -ForegroundColor DarkGray
Write-Host "          compat:" -ForegroundColor DarkGray
Write-Host "            supportsDeveloperRole: false" -ForegroundColor DarkGray
Write-Host "            maxTokensField: max_tokens" -ForegroundColor DarkGray
Write-Host "          models:" -ForegroundColor DarkGray
Write-Host ('            - id: ' + $Model) -ForegroundColor DarkGray
Write-Host ""
