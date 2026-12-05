<#
.SYNOPSIS
    天禧AI 本地模型识别与复用 —— 单文件自包含版（直接放任意目录运行）。

.DESCRIPTION
    这是 identify-local-models.ps1 的独立副本：把 GGUF 头解析器直接用 PowerShell 实现，
    不再依赖同目录的 gguf-info.js，也不需要 Node.js。拷一个文件就能跑。

    做四件事：
      1. 扫描联想/天禧相关进程与 Windows 服务（判断本地模型后端是否在跑）
      2. 扫描本机端口，找 OpenAI 兼容端点（天禧自带的推理服务）
      3. 全盘扫描 .gguf 文件，用纯 PowerShell 解析 GGUF 头（架构/量化/参数量/上下文）
      4. -Register：自动生成 Modelfile 并注册到 Ollama（**模型零下载**）

.PARAMETER Register
    生成 Modelfile 并执行 ollama create，把本地 GGUF 注册成 Ollama 模型。
    需要 Ollama 已安装且服务已启动。

.PARAMETER ModelName
    指定注册后的模型名。留空则从文件名自动生成（只用 ASCII，小写）。

.PARAMETER ContextLength
    Modelfile 里写入的 num_ctx，默认 32768。

.PARAMETER Deep
    扫描范围更大（会遍历更多目录，更慢）。

.PARAMETER MinSizeMB
    只关注大于这个大小的模型文件，默认 50MB。

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\identify-local-models.ps1
    powershell -ExecutionPolicy Bypass -File .\identify-local-models.ps1 -Register

.NOTES
    完全只读（除 -Register 会写 Modelfile 和注册模型）。
    建议在「联想小天」已经启动、并且你刚跟它聊过两句之后再跑，
    这样本地模型才可能已经被加载起来、端口才会监听。
#>

[CmdletBinding()]
param(
    [switch] $Register,
    [string] $ModelName    = '',
    [int]    $ContextLength = 32768,
    [switch] $Deep,
    [int]    $MinSizeMB = 50
)

# ---------------------------------------------------------------------------
# 编码修正：Windows PowerShell 5.1 按 ANSI(936) 解码原生命令输出，
# 中文路径会被解成乱码（表现为「目录不存在」这类假故障）。
# 本文件以 UTF-8 with BOM 保存。
# ---------------------------------------------------------------------------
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
function Write-Head {
    param([string]$m)
    Write-Host ""
    Write-Host ("  -- $m") -ForegroundColor White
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
Write-Step "1/4  联想 / 天禧相关进程与服务"

$lenovoPat = 'Lenovo|LenovoAI|Tianxi|Xiaotian|LeSEE|Xiaotian|LSTService|AINow|AI Now|ThinkBook'
$hit = @()
try {
    $hit = Get-CimInstance Win32_Process -ErrorAction Stop | Where-Object {
        ($_.Name -match $lenovoPat) -or
        ($_.ExecutablePath -and $_.ExecutablePath -match 'Lenovo') -or
        ($_.CommandLine -and $_.CommandLine -match 'Lenovo|Tianxi|LeSEE')
    }
} catch {
    Write-Warn "无法枚举进程（需要 WMI/CIM）：$($_.Exception.Message)"
}
if ($hit.Count -gt 0) {
    foreach ($p in $hit) {
        $path = if ($p.ExecutablePath) { $p.ExecutablePath } else { '(无权限读取路径)' }
        Write-Host ("    {0,-26} PID {1,-7}" -f $p.Name, $p.ProcessId) -ForegroundColor DarkCyan
        Write-Info $path
    }
} else {
    Write-Warn "没有发现联想/天禧相关进程"
    Write-Info "可能：① 天禧AI 没启动 ② 进程名不含 Lenovo 字样"
    Write-Info "建议先打开「联想小天」并跟它聊两句，再重跑本脚本"
}

$svcHit = @()
try {
    $svcHit = Get-CimInstance Win32_Service -ErrorAction Stop | Where-Object {
        ($_.Name -match $lenovoPat) -or ($_.DisplayName -match '联想|天禧|Lenovo AI') -or
        ($_.PathName -and $_.PathName -match 'Lenovo|Tianxi|LeSEE')
    }
} catch { }
if ($svcHit.Count -gt 0) {
    Write-Head "联想/AI 相关 Windows 服务"
    foreach ($s in $svcHit) {
        Write-Host ("    {0,-32} 状态={1}" -f $s.Name, $s.State) -ForegroundColor DarkCyan
    }
}

# ===========================================================================
Write-Step "2/4  扫描本地 OpenAI 兼容端点"

$foundEndpoints = @()
try {
    $listeners = @(Get-NetTCPConnection -State Listen -ErrorAction Stop |
                   Where-Object { $_.LocalPort -in @(11434, 1234, 8080, 8000, 5000, 3000, 7860, 5001) })
    foreach ($l in $listeners) {
        foreach ($path in @('/v1/models', '/api/tags')) {
            $u = "http://127.0.0.1:$($l.LocalPort)$path"
            try {
                $r = Invoke-RestMethod -Uri $u -TimeoutSec 3 -ErrorAction Stop
                $ids = @()
                if ($r.data) { $ids = @($r.data | ForEach-Object { $_.id }) }
                if ($r.models) { $ids = @($r.models | ForEach-Object { $_.name }) }
                Write-Ok ("{0}  ->  {1}" -f $u, ($ids -join ', '))
                $foundEndpoints += $u
            } catch { }
        }
    }
} catch {
    Write-Warn "端口扫描失败：$($_.Exception.Message)"
}
if ($foundEndpoints.Count -eq 0) {
    Write-Info "没找到本地 OpenAI 兼容端点（天禧的推理服务可能没常驻）"
}

# ===========================================================================
Write-Step "3/4  扫描 GGUF 模型文件"

# ---------------------------------------------------------------------------
# 纯 PowerShell 的 GGUF 头解析器
#   布局：magic 'GGUF' | version u32 | tensor_count | kv_count | KV... | tensor_infos...
#   ⚠️ 长度字段按版本走：v1 用 uint32，v2/v3 用 uint64。读错版本会整盘错位。
#   KV： key(string) | type(u32) | value
#   type： 0 u8 1 i8 2 u16 3 i16 4 u32 5 i32 6 f32 7 bool 8 string
#          9 array 10 u64 11 i64 12 f64
# ---------------------------------------------------------------------------
function Read-GGUFString {
    param($br, [bool]$Small)
    $len = if ($Small) { [int64]$br.ReadUInt32() } else { [int64]$br.ReadUInt64() }
    if ($len -gt 1048576) { throw 'GGUF 字符串长度异常' }
    $bytes = $br.ReadBytes([int]$len)
    return [System.Text.Encoding]::UTF8.GetString($bytes)
}

function Read-GGUFValue {
    param($br, [int]$type, [bool]$Small)
    switch ($type) {
        0  { return [int64]$br.ReadByte() }
        1  { return [int64]$br.ReadSByte() }
        2  { return [int64]$br.ReadUInt16() }
        3  { return [int64]$br.ReadInt16() }
        4  { return [int64]$br.ReadUInt32() }
        5  { return [int64]$br.ReadInt32() }
        6  { return [double]$br.ReadSingle() }
        7  { return ($br.ReadByte() -ne 0) }
        8  { return (Read-GGUFString $br $Small) }
        9  {
            $elemType = [int]$br.ReadUInt32()
            $count = if ($Small) { [int64]$br.ReadUInt32() } else { [int64]$br.ReadUInt64() }
            if ($count -gt 200000) { throw 'GGUF 数组长度异常' }
            $arr = New-Object System.Collections.ArrayList
            for ($i = 0; $i -lt $count; $i++) {
                [void]$arr.Add((Read-GGUFValue $br $elemType $Small))
            }
            return $arr.ToArray()
        }
        10 { return [int64]$br.ReadUInt64() }
        11 { return [int64]$br.ReadInt64() }
        12 { return [double]$br.ReadDouble() }
        default { throw "未知的 GGUF 值类型 $type" }
    }
}

function Read-GgufHeader {
    param([string]$Path)
    $fs = $null
    try {
        $fs = [System.IO.File]::OpenRead($Path)
        $br = New-Object System.IO.BinaryReader($fs)

        $magic = $br.ReadUInt32()
        if ($magic -ne 0x46554747) { return $null }     # 'GGUF' 小端
        $version = [int]$br.ReadUInt32()
        $small = ($version -eq 1)                       # v1 用 u32 长度，其余用 u64

        $tensorCount = if ($small) { [int64]$br.ReadUInt32() } else { [int64]$br.ReadUInt64() }
        $kvCount     = if ($small) { [int64]$br.ReadUInt32() } else { [int64]$br.ReadUInt64() }
        if ($kvCount -gt 200000) { return $null }

        $meta = @{}
        for ($i = 0; $i -lt $kvCount; $i++) {
            $key = Read-GGUFString $br $small
            $type = [int]$br.ReadUInt32()
            $meta[$key] = Read-GGUFValue $br $type $small
        }

        # tensor infos：用来估算参数量
        $params = [int64]0
        for ($i = 0; $i -lt $tensorCount; $i++) {
            $null = Read-GGUFString $br $small
            $nDims = [int]$br.ReadUInt32()
            $n = [int64]1
            for ($d = 0; $d -lt $nDims; $d++) {
                $dim = if ($small) { [int64]$br.ReadUInt32() } else { [int64]$br.ReadUInt64() }
                $n *= $dim
            }
            $params += $n
            $null = $br.ReadUInt32()                                  # tensor type
            if ($small) { $null = $br.ReadUInt32() } else { $null = $br.ReadUInt64() }  # offset
        }

        return @{
            Version     = $version
            TensorCount = $tensorCount
            KvCount     = $kvCount
            Meta        = $meta
            Params      = $params
            FileSize    = $fs.Length
        }
    } catch {
        return $null
    } finally {
        if ($fs) { try { $fs.Close() } catch { } }
    }
}

# llama.cpp 现行 GGMLFileType 编号（注意：老版本把 Q4_K 等当成单一类型，编号不同）
$quantMap = @{
    0='F32'; 1='F16'; 2='Q4_0'; 3='Q4_1'
    6='Q5_0'; 7='Q5_1'; 8='Q8_0'; 9='Q8_1'
    10='Q2_K'; 11='Q3_K_S'; 12='Q3_K_M'; 13='Q3_K_L'
    14='Q4_K_S'; 15='Q4_K_M'; 16='Q5_K_S'; 17='Q5_K_M'; 18='Q6_K'
    19='IQ2_XXS'; 20='IQ2_XS'; 21='IQ3_XXS'; 22='IQ1_S'; 23='IQ4_NL'
    24='IQ3_S'; 25='IQ2_S'; 26='IQ4_XS'; 27='I8'; 28='IQ1_M'; 29='BF16'
}

function Format-Params {
    param([int64]$n)
    if ($n -le 0) { return '未知' }
    if ($n -ge 1000000000) { return ('{0:N2}B' -f ($n / 1000000000)) }
    if ($n -ge 1000000)    { return ('{0:N1}M' -f ($n / 1000000)) }
    return [string]$n
}

function Show-GgufInfo {
    param([string]$Path)
    $h = Read-GgufHeader -Path $Path
    if (-not $h) {
        Write-Warn "不是有效的 GGUF 文件（或头部损坏）：$Path"
        return $null
    }
    $m = $h.Meta
    $arch = if ($m['general.architecture']) { $m['general.architecture'] } else { '?' }
    $name = if ($m['general.name']) { $m['general.name'] }
            elseif ($m['general.basename']) { $m['general.basename'] }
            else { [System.IO.Path]::GetFileNameWithoutExtension($Path) }
    $ft   = if ($null -ne $m['general.file_type']) { [int]$m['general.file_type'] } else { -1 }
    $quant = if ($quantMap.ContainsKey($ft)) { $quantMap[$ft] } else { "type$ft" }

    Write-Host ("    文件: {0}" -f $Path) -ForegroundColor White
    Write-Host ("    架构: {0}    量化: {1}    参数量: {2}" -f $arch, $quant, (Format-Params $h.Params)) -ForegroundColor DarkCyan
    Write-Host ("    名称: {0}" -f $name) -ForegroundColor DarkCyan
    Write-Host ("    大小: {0:N1} MB    GGUF v{1}    张量数: {2}" -f ($h.FileSize / 1048576), $h.Version, $h.TensorCount) -ForegroundColor DarkCyan

    $ctx = $null
    foreach ($k in @("$arch.context_length", 'qwen3.context_length', 'qwen2.context_length', 'llama.context_length')) {
        if ($m[$k]) { $ctx = $m[$k]; break }
    }
    if ($ctx) { Write-Info ("上下文长度: {0}" -f $ctx) }
    foreach ($k in @("$arch.block_count", "$arch.embedding_length", "$arch.expert_count", "$arch.expert_used_count")) {
        if ($m[$k]) { Write-Info ("{0} = {1}" -f ($k -replace "^$arch\.", ''), $m[$k]) }
    }
    $tpl = @($m.Keys | Where-Object { $_ -like '*.chat_template' -and $_ -notlike 'tokenizer.*' })
    if ($tpl.Count -gt 0) { Write-Info ("对话模板: {0}" -f ($tpl -join ', ')) }

    return @{ Path = $Path; Arch = $arch; Name = $name; Quant = $quant; Context = $ctx; Params = $h.Params }
}

# --- 扫描目录 ---
$roots = @(
    (Join-Path $env:ProgramData 'Lenovo'),
    (Join-Path $env:LOCALAPPDATA 'Lenovo'),
    (Join-Path $env:LOCALAPPDATA 'Programs'),
    (Join-Path $env:ProgramFiles 'Lenovo'),
    (Join-Path $env:APPDATA 'Lenovo'),
    'C:\ProgramData\Lenovo',
    'D:\', 'E:\', 'F:\'
)
if ($Deep) {
    $roots += (Join-Path $env:USERPROFILE 'Downloads')
    $roots += (Join-Path $env:USERPROFILE 'Desktop')
}

$minBytes = [int64]$MinSizeMB * 1048576
$files = @()
foreach ($r in $roots) {
    if (-not $r) { continue }
    if (-not (Test-Path -LiteralPath $r)) { continue }
    try {
        $found = Get-ChildItem -LiteralPath $r -Recurse -File -Force -ErrorAction SilentlyContinue |
                 Where-Object {
                     $_.Length -ge $minBytes -and
                     ($_.Extension -in @('.gguf', '.safetensors', '.onnx', '.int8', '.pt'))
                 }
        $files += $found
    } catch { }
}
# 去重
$files = @($files | Sort-Object FullName -Unique)

$ggufs = @($files | Where-Object { $_.Extension -eq '.gguf' })
$others = @($files | Where-Object { $_.Extension -ne '.gguf' })

Write-Info ("扫描到模型文件：{0} 个（gguf {1}，其它 {2}）" -f $files.Count, $ggufs.Count, $others.Count)

$parsed = @()
# Intel AI Boost (IA3) 格式检测：文件名里带 ia_q4_0 / ia_q40 / ia_ 前缀
$ia3 = @($ggufs | Where-Object { $_.Name -match '(?i)(^|[_\-])ia[_-]?q' })
if ($ia3.Count -gt 0) {
    Write-Host ""
    Write-Warn "检测到 Intel AI Boost (IA3) 格式模型："
    foreach ($f in $ia3) { Write-Host ("    " + $f.FullName) -ForegroundColor DarkYellow }
    Write-Info "IA3 是给 Intel NPU / OpenVINO 用的量化格式，Ollama 的 GGUF 读取器不认识它的 tensor type，"
    Write-Info "会报 'unsupported tensor ... size overflows'（不是内存不足，也不是文件损坏）。"
    Write-Info "解法：改拉标准 GGUF（下面脚本会自动配好魔搭镜像）。"
    Write-Host ""
}
$ggufs = @($ggufs | Where-Object { $ia3 -notcontains $_ })

if ($ggufs.Count -eq 0) {
    Write-Warn "没有 .gguf 文件 —— 说明天禧用的不是 llama.cpp 系格式"
    Write-Info "常见情况：① safetensors（HF 原生）② ONNX（Intel NPU/OpenVINO 专用）③ 打包在 .pak/.bin 里"
} else {
    foreach ($g in $ggufs) {
        $info = Show-GgufInfo -Path $g.FullName
        if ($info) { $parsed += $info }
        Write-Host ""
    }
}

if ($others.Count -gt 0) {
    Write-Head "其它格式的模型文件"
    foreach ($o in $others | Select-Object -First 20) {
        Write-Host ("    {0:N1} MB  {1}" -f ($o.Length / 1048576), $o.FullName) -ForegroundColor DarkGray
    }
}

# ===========================================================================
Write-Step "4/4  结论与行动建议"

if ($foundEndpoints.Count -gt 0) {
    Write-Ok "路线 A：把探测到的端点填进 DeepSeek Harness"
    Write-Info "Settings -> Models -> Add custom provider"
    Write-Info ("Base URL = " + ($foundEndpoints[0] -replace '/v1/models$|/api/tags$|/models$', '/v1'))
    Write-Info "协议 = openai-completions；API Key 填任意非空字符串"
    Write-Info "模型 ID 必须与端点返回的一字不差"
}
Write-Ok "路线 B（推荐）：把 GGUF 据为己有，本地跑一个 OpenAI 兼容服务"
Write-Info "1) 用 -Register 自动生成 Modelfile 并注册到 Ollama（模型零下载）"
Write-Info "2) 在 DSH 里注册为「自定义提供方」，Base URL 填 http://127.0.0.1:11434/v1"
Write-Info "3) 想要中文语义检索，另拉一个嵌入模型： ollama pull nomic-embed-text"

# ===========================================================================
# -Register：生成 Modelfile 并注册
# ===========================================================================
if ($Register) {
    Write-Host ""
    Write-Step "注册到 Ollama（零下载）"

    if ($parsed.Count -eq 0) {
        Write-Err "没有解析到可用的 .gguf，无法生成 Modelfile"
        Write-Info "请先跑不带 -Register 的版本，看第 3 步输出"
    } else {
        # 找 ollama
        $ollamaExe = Get-Command ollama -ErrorAction SilentlyContinue
        $ollamaPath = $null
        if ($ollamaExe) { $ollamaPath = $ollamaExe.Source }
        if (-not $ollamaPath) {
            foreach ($c in @(
                    (Join-Path $env:LOCALAPPDATA 'Programs\Ollama\ollama.exe'),
                    'C:\Program Files\Ollama\ollama.exe')) {
                if (Test-Path -LiteralPath $c) { $ollamaPath = $c; break }
            }
        }
        if (-not $ollamaPath) {
            Write-Err "没找到 ollama.exe —— 先装 Ollama"
            Write-Info "  .\install-ollama-cn.ps1"
            exit 1
        }
        Write-Ok "ollama：$ollamaPath"

        # 检查服务
        $alive = $false
        try {
            Invoke-RestMethod -Uri 'http://127.0.0.1:11434/api/tags' -TimeoutSec 6 -ErrorAction Stop | Out-Null
            $alive = $true
        } catch { }
        if (-not $alive) {
            Write-Warn "Ollama 服务没在跑（11434 不通）"
            Write-Info ('请先启动： & "' + $env:USERPROFILE + '\start-ollama-gpu.cmd"')
            Start-Sleep -Seconds 3
            try {
                Invoke-RestMethod -Uri 'http://127.0.0.1:11434/api/tags' -TimeoutSec 6 -ErrorAction Stop | Out-Null
                $alive = $true
                Write-Ok "Ollama 服务已就绪"
            } catch { }
        } else {
            Write-Ok "Ollama 服务在线"
        }

        $mfDir = Join-Path $PSScriptRoot 'modelfiles'
        if (-not (Test-Path -LiteralPath $mfDir)) {
            New-Item -ItemType Directory -Path $mfDir -Force | Out-Null
        }

        $idx = 0
        foreach ($p in $parsed) {
            $idx++
            if ($ModelName -and $parsed.Count -eq 1) {
                $modelName = $ModelName
            } else {
                $base = [System.IO.Path]::GetFileNameWithoutExtension($p.Path)
                # Ollama 模型名只接受 ASCII：字母/数字/下划线/点/连字符
                $modelName = ($base -replace '[^0-9A-Za-z._-]', '-') -replace '-+', '-'
                $modelName = $modelName.Trim('-').ToLower()
                $modelName = $modelName -replace '^[^0-9a-z]+', ''
                if (-not $modelName) { $modelName = 'tianxi-local' }
                if ($parsed.Count -gt 1) { $modelName = "$modelName-$idx" }
            }

            $mfPath = Join-Path $mfDir "$modelName.Modelfile"
            $ggufPath = $p.Path -replace '\\', '/'
            $mf = @(
                "# 由 identify-local-models.ps1 自动生成",
                "# 来源: $ggufPath",
                "FROM $ggufPath",
                "",
                "PARAMETER temperature 0.6",
                "PARAMETER top_p 0.9",
                "PARAMETER num_ctx $ContextLength",
                "PARAMETER repeat_penalty 1.05"
            ) -join "`n"
            [System.IO.File]::WriteAllText($mfPath, $mf, (New-Object System.Text.UTF8Encoding($false)))
            Write-Ok "Modelfile -> $mfPath"

            if ($alive) {
                Write-Info "注册模型：ollama create $modelName -f `"$mfPath`""
                try {
                    & $ollamaPath create $modelName -f $mfPath 2>&1 | Out-Host
                    if ($LASTEXITCODE -eq 0) {
                        Write-Ok "注册成功：$modelName"
                    } else {
                        Write-Warn "注册返回非零退出码 $LASTEXITCODE"
                    }
                } catch {
                    Write-Warn "注册失败：$($_.Exception.Message)"
                }
            }
        }

        if ($alive) {
            Write-Host ""
            Write-Ok "已注册模型列表："
            & $ollamaPath list 2>&1 | Out-Host
            Write-Host ""
            Write-Info "在 DSH 里配置（Settings -> Models -> Add custom provider）："
            Write-Info "  Base URL = http://127.0.0.1:11434/v1   （必须带 /v1）"
            Write-Info "  API 协议 = openai-completions"
            Write-Info "  API Key  = ollama        （Ollama 不校验，但 DSH 要求非空）"
            Write-Info "  Models   = 上面的模型名"
        }
    }
}

Write-Host ""
Write-Host "  完成。" -ForegroundColor Green
Write-Host ""
