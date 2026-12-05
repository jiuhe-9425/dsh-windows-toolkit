<#
.SYNOPSIS
    连通性探测 —— 一次看清你的网络到底能访问哪些域名。

.DESCRIPTION
    校园网 / 公司网 / 内网环境下，用来判断：
      · DeepSeek API 能不能用（决定 dsh 能否走云端）
      · npm 能不能装包（国内源是否可达）
      · GitHub / 镜像网关能不能下载（决定 Ollama 装不装得上）
      · Ollama 模型仓库能不能拉（决定本地模型要不要走天禧 GGUF 路线）

    全部是只读探测，不修改任何系统配置。

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\test-network.ps1
#>

[CmdletBinding()]
param(
    [int] $TimeoutMs = 8000
)

# ---------------------------------------------------------------------------
# 编码修正：Windows PowerShell 5.1 按 ANSI(936) 解码原生命令输出。
# 本文件以 UTF-8 with BOM 保存，保证 5.1 能正确读出中文字面量。
# ---------------------------------------------------------------------------
try {
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
} catch {
}
$OutputEncoding = [System.Text.Encoding]::UTF8

$ErrorActionPreference = 'Continue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

function Write-Step {
    param([string]$m)
    Write-Host ""
    Write-Host ("=== $m ") -ForegroundColor Cyan
    Write-Host ("-" * 72) -ForegroundColor DarkGray
}

# ---------------------------------------------------------------------------
# 探测项：名称 / URL / 关键标记
# ---------------------------------------------------------------------------
$targets = @(
    @{ Group = 'DeepSeek 云 API（决定 dsh 能不能用）'; Name = 'api.deepseek.com';     Url = 'https://api.deepseek.com/models';                  Key = 'deepseek' }
    @{ Group = 'DeepSeek 开放平台（充值/建 Key）';     Name = 'platform.deepseek.com'; Url = 'https://platform.deepseek.com/';                   Key = 'deepseek' }
    @{ Group = 'npm 源（装包用）';                    Name = 'registry.npmmirror.com'; Url = 'https://registry.npmmirror.com/-/ping';          Key = 'npmmirror' }
    @{ Group = 'npm 官方源';                          Name = 'registry.npmjs.org';   Url = 'https://registry.npmjs.org/-/ping';              Key = 'npm' }
    @{ Group = 'GitHub（Ollama 安装包来源）';          Name = 'github.com';           Url = 'https://github.com/';                           Key = 'github' }
    @{ Group = 'GitHub 资源域（安装包真正落点）';      Name = 'release-assets.githubusercontent.com'; Url = 'https://release-assets.githubusercontent.com/'; Key = 'github' }
    @{ Group = 'GitHub 加速网关';                      Name = 'ghproxy.net';          Url = 'https://ghproxy.net/';                           Key = 'ghproxy' }
    @{ Group = 'GitHub 加速网关';                      Name = 'gh-proxy.com';         Url = 'https://gh-proxy.com/';                          Key = 'ghproxy' }
    @{ Group = 'GitHub 加速网关';                      Name = 'wget.la';              Url = 'https://wget.la/';                               Key = 'ghproxy' }
    @{ Group = 'Ollama 模型仓库（拉模型用）';         Name = 'registry.ollama.ai';   Url = 'https://registry.ollama.ai/v2/library/tags';    Key = 'ollama' }
    @{ Group = 'Ollama 模型仓库（S3 落点）';          Name = 'ollama-models.s3.amazonaws.com'; Url = 'https://ollama-models.s3.amazonaws.com/'; Key = 'ollama' }
    @{ Group = '魔搭 ModelScope（国内模型源）';        Name = 'modelscope.cn';        Url = 'https://modelscope.cn/';                         Key = 'modelscope' }
    @{ Group = 'HuggingFace';                         Name = 'huggingface.co';       Url = 'https://huggingface.co/';                        Key = 'hf' }
)

Write-Host ""
Write-Host "  网络连通性探测" -ForegroundColor White
Write-Host "  ------------------------------------------------" -ForegroundColor DarkGray

$results = @{}
$lastGroup = ''

foreach ($t in $targets) {
    if ($t.Group -ne $lastGroup) {
        Write-Step $t.Group
        $lastGroup = $t.Group
    }
    $ok = $false
    $note = ''
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        $req = [System.Net.HttpWebRequest]::Create($t.Url)
        $req.Method      = 'GET'
        $req.Timeout     = $TimeoutMs
        $req.ReadWriteTimeout = $TimeoutMs
        $req.UserAgent   = 'net-probe'
        $req.AllowAutoRedirect = $false
        try {
            $resp = $req.GetResponse()
            $code = [int]$resp.StatusCode
            $resp.Close()
            $ok = $true
            $note = "HTTP $code"
        } catch [System.Net.WebException] {
            $we = $_.Exception
            if ($we.Response) {
                $code = [int]$we.Response.StatusCode
                $we.Response.Close()
                # 3xx / 4xx 也算「连得上」，只是没给对东西
                if ($code -lt 500) { $ok = $true; $note = "HTTP $code" } else { $note = "HTTP $code" }
            } else {
                $note = $we.Status.ToString()
            }
        }
    } catch {
        $note = $_.Exception.Message
    }
    $ms = $sw.ElapsedMilliseconds
    # 同一 Key 下可能有多个域名（例如 3 个 ghproxy 网关），
    # 必须是「任一通即通」，不能被后一个覆盖掉前面的结果。
    if ($results.ContainsKey($t.Key)) {
        if ($ok) { $results[$t.Key] = $true }
    } else {
        $results[$t.Key] = $ok
    }
    if ($ok) {
        Write-Host ("  [通]  {0,-42} {1,-18} {2} ms" -f $t.Name, $note, $ms) -ForegroundColor Green
    } else {
        Write-Host ("  [断]  {0,-42} {1,-18} {2} ms" -f $t.Name, $note, $ms) -ForegroundColor Red
    }
}

# ===========================================================================
Write-Step "结论"

$canApi    = $results['deepseek']
$canNpm    = $results['npmmirror'] -or $results['npm']
$canGitHub = $results['github']
$canProxy  = $results['ghproxy']
$canReg    = $results['ollama']

Write-Host "  DeepSeek 云 API      : " -NoNewline
if ($canApi) { Write-Host "可用  -> dsh 直接用云模型（赠送额度阶段零成本）" -ForegroundColor Green }
else { Write-Host "不通  -> dsh 必须走本地模型" -ForegroundColor Red }

Write-Host "  npm 源               : " -NoNewline
if ($canNpm) { Write-Host "可用  -> 能继续装包" -ForegroundColor Green }
else { Write-Host "不通  -> 装不了新包" -ForegroundColor Red }

Write-Host "  GitHub / 镜像网关    : " -NoNewline
if ($canGitHub -or $canProxy) { Write-Host "可用  -> install-ollama-cn.ps1 能下" -ForegroundColor Green }
else {
    Write-Host "不通  -> Ollama 装不上" -ForegroundColor Yellow
    Write-Host ""
    Write-Host "         两条出路：" -ForegroundColor Yellow
    Write-Host "           1) 用【手机热点】临时连网跑一次安装（1.7GB，一次性）" -ForegroundColor Yellow
    Write-Host "           2) 跳过 Ollama，dsh 继续用云 API（现已通）" -ForegroundColor Yellow
}

Write-Host "  Ollama 模型仓库      : " -NoNewline
if ($canReg) { Write-Host "可用  -> 可以直接 ollama pull" -ForegroundColor Green }
else {
    Write-Host "不通  -> 拉不了模型" -ForegroundColor Yellow
    Write-Host ""
    Write-Host "         改走天禧 GGUF 路线（零下载）：" -ForegroundColor Yellow
    Write-Host "           .\identify-local-models\identify-local-models.ps1" -ForegroundColor Yellow
    Write-Host "           然后写 Modelfile：FROM <那个 gguf 的绝对路径>" -ForegroundColor Yellow
    Write-Host "           ollama create qwen-local -f Modelfile" -ForegroundColor Yellow
}

# 列出被拦的域名
$blocked = @($targets | Where-Object {
    -not $results.ContainsKey($_.Key) -or -not $results[$_.Key]
} | ForEach-Object { $_.Name } | Sort-Object -Unique)
if ($blocked.Count -gt 0) {
    Write-Host "  被拦/不通的域名：" -ForegroundColor Yellow
    foreach ($b in $blocked) { Write-Host "    - $b" -ForegroundColor DarkYellow }
    Write-Host ""
}

Write-Host ""
Write-Host "  ---------------------------------------------" -ForegroundColor DarkGray
if ($canApi -and -not $canGitHub -and -not $canProxy) {
    Write-Host "  你的情况：白名单里只有 DeepSeek，GitHub 和镜像网关都不通。" -ForegroundColor White
    Write-Host "  建议：dsh 继续走云 API；本地模型用手机热点装一次 Ollama。" -ForegroundColor White
} elseif ($canApi -and ($canGitHub -or $canProxy)) {
    Write-Host "  你的情况：只封了部分域名，AI 工具链整体可用。" -ForegroundColor White
    Write-Host "  建议：直接跑 .\install-ollama-cn.ps1（脚本会自动选可用网关）" -ForegroundColor White
    if ($canReg) {
        Write-Host "         模型仓库也通 —— ollama pull 可用，也可以走天禧 GGUF 零下载路线" -ForegroundColor DarkGray
    }
}
Write-Host ""
