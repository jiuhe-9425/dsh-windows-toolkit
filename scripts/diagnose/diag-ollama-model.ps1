<#
.SYNOPSIS
    Ollama 本地模型注册诊断 —— 把「注册失败」的完整原因一次性挖出来。

.DESCRIPTION
    单文件自包含，拷到任意目录运行。针对以下场景：
      · ollama create 报错（模型名非法 / GGUF 版本太老 / 分片模型 / 路径有中文…）
      · 想确认天禧的 GGUF 到底能不能给 Ollama 用
      · 想看 Ollama / llama.cpp 版本是否支持该 GGUF

    只读诊断（不改任何配置）；只有显式加 -TryCreate 才会尝试注册。

.PARAMETER Gguf
    指定要诊断的 .gguf 文件。留空则自动扫描常见目录。

.PARAMETER TryCreate
    真的执行一次 ollama create，把完整报错打出来。

.PARAMETER ModelName
    注册用的模型名（默认从文件名生成，只用 ASCII 小写）。

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\diag-ollama-model.ps1
    powershell -ExecutionPolicy Bypass -File .\diag-ollama-model.ps1 -TryCreate
#>

[CmdletBinding()]
param(
    [string] $Gguf      = '',
    [string] $ModelName = '',
    [switch] $TryCreate
)

try {
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
} catch {
}
$OutputEncoding = [System.Text.Encoding]::UTF8

$ErrorActionPreference = 'Continue'
$ProgressPreference    = 'SilentlyContinue'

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

# ===========================================================================
Write-Step "1/6  Ollama 状态"

$ollama = $null
$c = Get-Command ollama -ErrorAction SilentlyContinue
if ($c) { $ollama = $c.Source }
if (-not $ollama) {
    foreach ($p in @((Join-Path $env:LOCALAPPDATA 'Programs\Ollama\ollama.exe'),
                     'C:\Program Files\Ollama\ollama.exe')) {
        if (Test-Path -LiteralPath $p) { $ollama = $p; break }
    }
}
if (-not $ollama) {
    Write-Err "没找到 ollama.exe"
    exit 1
}
Write-Ok "ollama: $ollama"
try { Write-Info ((& $ollama --version 2>&1) -join ' ') } catch { }

$alive = $false
try {
    $v = Invoke-RestMethod -Uri 'http://127.0.0.1:11434/api/version' -TimeoutSec 6 -ErrorAction Stop
    Write-Ok ("服务在线: {0}" -f ($v | ConvertTo-Json -Compress))
    $alive = $true
} catch {
    Write-Warn "服务没在跑（11434 不通）: $($_.Exception.Message)"
    Write-Info ('启动： & "' + $env:USERPROFILE + '\start-ollama-gpu.cmd"')
}
if ($alive) {
    Write-Info "已装模型："
    try { (& $ollama list 2>&1) | Out-Host } catch { }
}

# ===========================================================================
Write-Step "2/6  找 GGUF 文件"

$files = @()
if ($Gguf) {
    if (-not (Test-Path -LiteralPath $Gguf)) { Write-Err "指定的文件不存在：$Gguf"; exit 1 }
    $files = @(Get-Item -LiteralPath $Gguf)
} else {
    $roots = @((Join-Path $env:ProgramData 'Lenovo'),
               (Join-Path $env:LOCALAPPDATA 'Lenovo'),
               (Join-Path $env:LOCALAPPDATA 'Programs'),
               (Join-Path $env:ProgramFiles 'Lenovo'),
               (Join-Path $env:APPDATA 'Lenovo'),
               'D:\', 'E:\', 'F:\',
               (Join-Path $env:USERPROFILE 'Downloads'))
    foreach ($r in $roots) {
        if (-not $r -or -not (Test-Path -LiteralPath $r)) { continue }
        try {
            $files += Get-ChildItem -LiteralPath $r -Recurse -File -Force -ErrorAction SilentlyContinue |
                      Where-Object { $_.Extension -eq '.gguf' -and $_.Length -gt 10485760 }
        } catch { }
    }
    $files = @($files | Sort-Object FullName -Unique)
}
if ($files.Count -eq 0) {
    Write-Warn "没找到 .gguf 文件（> 10MB）"
    Write-Info "可以用 -Gguf <路径> 直接指定"
    exit 1
}
Write-Ok ("找到 {0} 个 gguf" -f $files.Count)
foreach ($f in $files) {
    Write-Host ("    {0,9:N1} MB  {1}" -f ($f.Length / 1048576), $f.FullName) -ForegroundColor DarkGray
}

# ===========================================================================
Write-Step "3/6  分片模型检测（重要）"

foreach ($f in $files) {
    $stem = $f.BaseName -replace '-\d{5}-of-\d{5}$', ''
    $shards = @(Get-ChildItem -LiteralPath (Split-Path -Parent $f.FullName) -File -Filter '*.gguf' -ErrorAction SilentlyContinue |
                Where-Object { ($_.BaseName -replace '-\d{5}-of-\d{5}$', '') -eq $stem })
    if ($shards.Count -gt 1) {
        Write-Warn ("{0} 是【分片模型】，共 {1} 个分片" -f $f.Name, $shards.Count)
        Write-Info "Ollama 不能直接加载分片 GGUF，需要先用 llama.cpp 的 gguf-merge 合并"
        Write-Info "分片文件："
        foreach ($s in $shards) { Write-Host ("       {0}" -f $s.FullName) -ForegroundColor DarkGray }
    }
}

# ===========================================================================
Write-Step "4/6  路径可移植性检查"

foreach ($f in $files) {
    $p = $f.FullName
    $hasCJK = ($p -match '[^\x00-\x7F]')
    $hasSpace = ($p -match '\s')
    if ($hasCJK) {
        Write-Warn "路径含中文/非 ASCII，Ollama 的 FROM 指令可能出问题："
        Write-Host "       $p" -ForegroundColor DarkGray
        Write-Info "建议：把模型复制到纯 ASCII 路径，例如 D:\models\xxx.gguf"
    } elseif ($hasSpace) {
        Write-Warn "路径含空格，Modelfile 的 FROM 建议加引号："
        Write-Host "       $p" -ForegroundColor DarkGray
    } else {
        Write-Ok "路径是纯 ASCII 且无空格"
    }
}

# ===========================================================================
Write-Step "5/6  生成 Modelfile 并检查"

$target = $files[0]
$base = [System.IO.Path]::GetFileNameWithoutExtension($target.FullName)
$modelName = $ModelName
if (-not $modelName) {
    $modelName = ($base -replace '[^0-9A-Za-z._-]', '-') -replace '-+', '-'
    $modelName = $modelName.Trim('-').ToLower()
    $modelName = $modelName -replace '^[^0-9a-z]+', ''
    if (-not $modelName) { $modelName = 'tianxi-local' }
}
Write-Ok "模型名：$modelName"

$mfDir = Join-Path $PSScriptRoot 'modelfiles'
if (-not (Test-Path -LiteralPath $mfDir)) { New-Item -ItemType Directory -Path $mfDir -Force | Out-Null }
$mfPath = Join-Path $mfDir "$modelName.Modelfile"
$from = $target.FullName -replace '\\', '/'
$mf = @(
    "# 由 diag-ollama-model.ps1 生成",
    "FROM $from",
    "",
    "PARAMETER temperature 0.6",
    "PARAMETER top_p 0.9",
    "PARAMETER num_ctx 32768"
) -join "`n"
[System.IO.File]::WriteAllText($mfPath, $mf, (New-Object System.Text.UTF8Encoding($false)))
Write-Ok "Modelfile: $mfPath"
Write-Info "内容："
Get-Content -LiteralPath $mfPath -Encoding UTF8 | ForEach-Object { Write-Host "       $_" -ForegroundColor DarkGray }

# ===========================================================================
Write-Step "6/6  注册测试"

if (-not $TryCreate) {
    Write-Info "加 -TryCreate 参数才会真的执行 ollama create"
    exit 0
}
if (-not $alive) {
    Write-Err "Ollama 服务没起，先启动它"
    exit 1
}

Write-Info "执行： ollama create $modelName -f `"$mfPath`""
Write-Host ""
& $ollama create $modelName -f $mfPath 2>&1 | Out-Host
$rc = $LASTEXITCODE
Write-Host ""
if ($rc -eq 0) {
    Write-Ok "注册成功"
    Write-Host ""
    & $ollama list 2>&1 | Out-Host
    Write-Host ""
    Write-Info "测试运行： ollama run $modelName `"你好`""
} else {
    Write-Err "注册失败，退出码 $rc"
    Write-Host ""
    Write-Info "常见原因对照："
    Write-Info "  'invalid magic' / 'invalid model'  -> 文件不是 GGUF，或头损坏"
    Write-Info "  'unsupported GGUF version'          -> Ollama 版本太老，升级到最新版"
    Write-Info "  'unknown model architecture'       -> 该架构 llma.cpp 还不支持"
    Write-Info "  'model requires more system memory' -> 模型太大，调小 num_ctx 或换小模型"
    Write-Info "  'invalid model name'                -> 模型名含非法字符（必须小写 ASCII）"
    Write-Info "  一直卡住不动                        -> 分片模型，需要 gguf-merge 合并"
    Write-Info "  'no such file'                      -> FROM 路径写错（中文路径是常见原因）"
}

Write-Host ""
Write-Host "  以上输出可以整段贴给别人看，不含任何密钥。" -ForegroundColor Green
Write-Host ""
