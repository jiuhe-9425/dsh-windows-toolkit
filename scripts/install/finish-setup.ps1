<#
.SYNOPSIS
    记忆库收尾：体检 + 自动选源 + 拉嵌入模型 + 重启 dsh。

.DESCRIPTION
    背景（实测结论）：
      * 魔搭的 Ollama 镜像 `https://ollama.modelscope.cn` 是可用的，blob 速度很快。
      * 但它用的是【ModelScope 的 org/model 命名】，不是官方的 library/ 命名。
        也就是说 设了 OLLAMA_REGISTRY_MIRROR 之后，标准模型名会 404 "record not found"。
      * 嵌入模型候选：
            官方  library/nomic-embed-text                  261.6 MB
            魔搭  nomic-ai/nomic-embed-text-v1.5-GGUF         80.2 MB   （最小）
            魔搭  Qwen/Qwen3-Embedding-0.6B-GGUF             609.5 MB

    本脚本会：逐个候选探 manifest + 实测 8MB 速度，挑出【能下且最快】的一个，
    拉下来后 cp 成 nomic-embed-text 别名（这样配置里就用默认名），
    最后校验并给出重启 dsh 的命令。

.PARAMETER SkipPull
    只体检不下载。

.PARAMETER CleanPartials
    删掉上次中断留下的 *-partial 文件。

.PARAMETER EmbedModel
    最终在本地的模型名（默认 nomic-embed-text）。

.PARAMETER MinMB
    测速时每个源取多少 MB。

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\finish-setup.ps1
#>

[CmdletBinding()]
param(
    [switch] $SkipPull,
    [switch] $CleanPartials,
    [string] $EmbedModel = 'nomic-embed-text',
    [int]    $MinMB = 8
)

try {
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
} catch {
}
$OutputEncoding = [System.Text.Encoding]::UTF8

$ErrorActionPreference = 'Continue'

$MB = 1048576
$GB = 1073741824

function Write-Step {
    param([string]$m)
    Write-Host ""
    Write-Host ("=== $m ") -ForegroundColor Cyan
    Write-Host ("-" * 68) -ForegroundColor DarkGray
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

function Invoke-Native {
    param(
        [Parameter(Mandatory = $true)][string] $Exe,
        [string[]] $NativeArgs = @()
    )
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = & $Exe @NativeArgs 2>&1
        $code = $LASTEXITCODE
    } catch {
        $out = $_
        $code = -1
    } finally {
        $ErrorActionPreference = $prev
    }
    $text = @()
    foreach ($o in @($out)) {
        if ($null -eq $o) { continue }
        if ($o -is [System.Management.Automation.ErrorRecord]) { $text += ('[stderr] ' + $o.ToString()) }
        else { $text += ('[stdout] ' + [string]$o) }
    }
    return [pscustomobject]@{ Output = ($text -join "`n"); ExitCode = $code }
}

# ---------------------------------------------------------------------------
# 候选源。PullName 是直接给 ollama pull 用的名字。
# ---------------------------------------------------------------------------
$Candidates = @(
    [pscustomobject]@{
        Label     = '魔搭 nomic-embed-text-v1.5'
        Registry  = 'https://ollama.modelscope.cn'
        Path      = 'nomic-ai/nomic-embed-text-v1.5-GGUF'
        PullName  = 'modelscope.cn/nomic-ai/nomic-embed-text-v1.5-GGUF'
    },
    [pscustomobject]@{
        Label     = '官方 nomic-embed-text'
        Registry  = 'https://registry.ollama.ai'
        Path      = 'library/nomic-embed-text'
        PullName  = 'nomic-embed-text'
    },
    [pscustomobject]@{
        Label     = '魔搭 Qwen3-Embedding-0.6B'
        Registry  = 'https://ollama.modelscope.cn'
        Path      = 'Qwen/Qwen3-Embedding-0.6B-GGUF'
        PullName  = 'modelscope.cn/Qwen/Qwen3-Embedding-0.6B-GGUF'
    }
)

$modelsDir = $env:OLLAMA_MODELS
if (-not $modelsDir) { $modelsDir = Join-Path $env:USERPROFILE '.ollama\models' }
$blobsDir = Join-Path $modelsDir 'blobs'

Write-Host ""
Write-Host "  记忆库收尾体检" -ForegroundColor White
Write-Host "  模型目录: $modelsDir" -ForegroundColor DarkGray
Write-Host ""

# --------------------------------------------------------------------------
Write-Step "1/6  磁盘空间"

try {
    $drv = Get-PSDrive -Name 'C' -ErrorAction Stop
    $freeGB = [math]::Round($drv.Free / $GB, 1)
    if ($freeGB -ge 3) { Write-Ok ("C 盘剩余 {0} GB" -f $freeGB) }
    else { Write-Bad ("C 盘只剩 {0} GB —— 不够" -f $freeGB) }
} catch {
    Write-Warn "读不到磁盘剩余空间"
}

# --------------------------------------------------------------------------
Write-Step "2/6  Ollama 服务与镜像设置"

$ollama = Get-Command ollama -ErrorAction SilentlyContinue
if (-not $ollama) {
    Write-Bad "找不到 ollama 命令"
    Write-Info "先跑： powershell -ExecutionPolicy Bypass -File .\setup-ollama-local.ps1 -SkipPull -AutoStart"
} else {
    Write-Ok ("ollama -> " + $ollama.Source)
    try {
        $api = Invoke-RestMethod -Uri 'http://127.0.0.1:11434/api/version' -TimeoutSec 6 -ErrorAction Stop
        Write-Ok ("服务在线 -> http://127.0.0.1:11434  (v" + $api.version + ")")
    } catch {
        Write-Warn ("服务没在跑: " + $_.Exception.Message)
        Write-Info "启动： & `"$env:USERPROFILE\start-ollama-gpu.cmd`""
    }
}

$mirror = [Environment]::GetEnvironmentVariable('OLLAMA_REGISTRY_MIRROR', 'User')
if (-not $mirror) { $mirror = $env:OLLAMA_REGISTRY_MIRROR }
if ($mirror) {
    Write-Ok ("当前镜像设置：OLLAMA_REGISTRY_MIRROR = " + $mirror)
    Write-Info "注意：魔搭镜像是 org/model 命名，【标准模型名会 404】，"
    Write-Info "      本脚本会自动用带前缀的名字拉，不受影响。"
} else {
    Write-Info "没设 OLLAMA_REGISTRY_MIRROR —— 标准模型名可用"
}

# --------------------------------------------------------------------------
Write-Step "3/6  嵌入模型状态"

$modelPresent = $false
if ($ollama) {
    $l = Invoke-Native -Exe $ollama.Source -NativeArgs @('list')
    if ($l.Output) { Write-Info $l.Output.Trim() }
    if ($l.Output -match [regex]::Escape($EmbedModel)) {
        Write-Ok ("本地已有 " + $EmbedModel + " —— 不用再下了")
        $modelPresent = $true
    } else {
        Write-Warn ("本地还没有 " + $EmbedModel)
    }
}

# --------------------------------------------------------------------------
Write-Step "4/6  上次中断的残留（*-partial）"

$partials = @()
if (Test-Path -LiteralPath $blobsDir) {
    $partials = @(Get-ChildItem -LiteralPath $blobsDir -File -Filter '*-partial' -ErrorAction SilentlyContinue)
}
if ($partials.Count -eq 0) {
    Write-Ok "没有残留 partial 文件"
} else {
    Write-Warn ("有 " + $partials.Count + " 个中断残留：")
    foreach ($p in $partials) {
        Write-Host ("       {0}   {1} MB   {2}" -f $p.Name, [math]::Round($p.Length / $MB, 1), $p.LastWriteTime) -ForegroundColor DarkGray
    }
    Write-Info "partial 是 pull 中断留下的临时文件，删掉最保险（下次从头下）。"
    if ($CleanPartials) {
        foreach ($p in $partials) {
            try { Remove-Item -LiteralPath $p.FullName -Force -ErrorAction Stop; Write-Ok ("已删除：" + $p.Name) }
            catch { Write-Bad ("删除失败：" + $p.Name) }
        }
    } else {
        Write-Info "要清就加参数重跑： -CleanPartials"
    }
}

# --------------------------------------------------------------------------
Write-Step "5/6  候选源探测 + 实测速度"

$scanned = @()
foreach ($c in $Candidates) {
    $mfUrl = $c.Registry + '/v2/' + $c.Path + '/manifests/latest'
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        $mf = Invoke-RestMethod -Uri $mfUrl -TimeoutSec 20 -ErrorAction Stop
        if (-not $mf.layers -or $mf.layers.Count -eq 0) { throw "manifest 里没有 layer" }
        $layerSize = $mf.layers[0].size
        $blobUrl = $c.Registry + '/v2/' + $c.Path + '/blobs/' + $mf.layers[0].digest
    } catch {
        Write-Warn ("{0,-30} 不可用（{1}）" -f $c.Label, $_.Exception.Message)
        continue
    }
    $sw.Restart()
    $bytes = 0
    try {
        $req = [System.Net.HttpWebRequest]::Create($blobUrl)
        $req.Method = 'GET'
        $req.Timeout = 30000
        $req.UserAgent = 'ollama-speed-probe'
        $req.AddRange(0, ($MinMB * $MB) - 1)
        $resp = $req.GetResponse()
        $rs = $resp.GetResponseStream()
        $buf = New-Object byte[] 65536
        while (($n = $rs.Read($buf, 0, $buf.Length)) -gt 0) { $bytes += $n }
        $rs.Close(); $resp.Close()
        $sec = [math]::Max($sw.ElapsedMilliseconds / 1000, 0.001)
        $mbps = [math]::Round(($bytes / $MB) / $sec, 2)
    } catch {
        Write-Warn ("{0,-30} manifest OK，但 blob 测速失败" -f $c.Label)
        continue
    }
    $scanned += [pscustomobject]@{ Label = $c.Label; PullName = $c.PullName; SizeMB = [math]::Round($layerSize / $MB, 1); MBps = $mbps }
    Write-Ok ("{0,-30} {1,8} MB   {2,7} MB/s" -f $c.Label, [math]::Round($layerSize / $MB, 1), $mbps)
}

if ($scanned.Count -eq 0) {
    Write-Bad "所有源都探测失败 —— 换个网络（热点）再跑一次"
    exit 1
}

# 排序：先按速度降序，同速按体积升序
$best = $scanned | Sort-Object @{Expression = 'MBps'; Descending = $true }, @{Expression = 'SizeMB'; Ascending = $true } | Select-Object -First 1
Write-Host ""
Write-Ok ("推荐源: " + $best.Label + "   " + $best.SizeMB + " MB   " + $best.MBps + " MB/s")
Write-Host ("     ollama pull " + $best.PullName) -ForegroundColor Yellow

# 预计耗时：让你看到"再慢也等得起"，别因为看着慢就中断
$etaSec = $best.SizeMB / [math]::Max($best.MBps, 0.01)
$etaMin = [math]::Round($etaSec / 60, 1)
Write-Host ""
Write-Info ("按当前速度，预计 " + $etaMin + " 分钟下完 " + $best.SizeMB + " MB")
Write-Info ("如果降到 0.1 MB/s，也只要 " + [math]::Round($best.SizeMB / 0.1 / 60, 1) + " 分钟 —— 这点文件不值得中断。")
Write-Info "真正该换网络的是 GB 级的大文件（模型本体），那种才值得切热点。"
Write-Host ""
Write-Info "想单独测速不下载：加 -SkipPull 参数重跑本脚本。"

# 各源的"最坏情况耗时"对照
Write-Host ""
Write-Info "各源对照（按当前实测速度）："
foreach ($sc in ($scanned | Sort-Object SizeMB)) {
    $t = [math]::Round($sc.SizeMB / [math]::Max($sc.MBps, 0.01) / 60, 1)
    Write-Host ("       {0,-30} {1,8} MB  {2,7} MB/s  ->  约 {3} 分钟" -f $sc.Label, $sc.SizeMB, $sc.MBps, $t) -ForegroundColor DarkGray
}

# --------------------------------------------------------------------------
Write-Step "6/6  拉取"

if ($SkipPull) {
    Write-Info "已按 -SkipPull 跳过"
} elseif ($modelPresent) {
    Write-Ok "模型已存在，跳过下载"
} elseif (-not $ollama) {
    Write-Bad "没有 ollama 命令，跳过"
} else {
    Write-Info ("执行： ollama pull " + $best.PullName)
    Write-Info "（中断了也别慌：partial 会留在 blobs 里，下次重跑会接着走）"
    $sw2 = [System.Diagnostics.Stopwatch]::StartNew()
    $p = Invoke-Native -Exe $ollama.Source -NativeArgs @('pull', $best.PullName)
    if ($p.Output) { Write-Host $p.Output -ForegroundColor DarkGray }
    $min = [math]::Round($sw2.Elapsed.TotalMinutes, 1)
    if ($p.ExitCode -eq 0) {
        Write-Ok ("拉取完成，用时 " + $min + " 分钟")
        # 起个本地短别名，让配置里统一用 nomic-embed-text
        if ($best.PullName -ne $EmbedModel) {
            $cp = Invoke-Native -Exe $ollama.Source -NativeArgs @('cp', $best.PullName, $EmbedModel)
            if ($cp.ExitCode -eq 0) {
                Write-Ok ("已建立别名：ollama cp " + $best.PullName + " " + $EmbedModel)
            } else {
                Write-Warn ("建立别名失败 —— 那就把配置里的 OLLAMA_EMBED_MODEL 改成 " + $best.PullName)
            }
        }
    } else {
        Write-Warn ("拉取没成功（退出码 " + $p.ExitCode + "，用时 " + $min + " 分钟）")
        Write-Info "记忆库【不会因此不能用】—— 它会自动降级成纯关键词检索。"
        Write-Info "换个网络重跑本脚本即可。"
    }
}

# --------------------------------------------------------------------------
Write-Host ""
Write-Host "  ---------------- 最后一步 ----------------" -ForegroundColor White
Write-Host ""
Write-Info "重启 dsh（MCP 是启动时加载的，必须重启才能看到记忆库工具）："
Write-Host "  powershell -ExecutionPolicy Bypass -File .\start-dsh-background.ps1 -Stop" -ForegroundColor Yellow
Write-Host "  powershell -ExecutionPolicy Bypass -File .\start-dsh-background.ps1" -ForegroundColor Yellow
Write-Host ""
Write-Info "然后在 Web UI 的工具列表里找："
Write-Host "  mcp__memory__memory_write / memory_search / memory_list" -ForegroundColor DarkGray
Write-Host "  mcp__memory__memory_update / memory_forget / memory_stats" -ForegroundColor DarkGray
Write-Host ""
Write-Info "验收：跟它说「记住：我的项目在 F 盘」，然后新开会话问「我的项目在哪个盘」。"
Write-Host ""
