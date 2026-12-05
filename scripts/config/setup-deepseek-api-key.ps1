<#
.SYNOPSIS
    把 DeepSeek Harness 从「账号登录」切到「API Key」计费，并验证 Key 可用。

.DESCRIPTION
    dsh 0.2.2-rc.5 自带两个 DeepSeek 接入插件：
      · @deepseek-ai/dsh-llm-deepseek-account  → 用登录的 DeepSeek 账号，扣账号余额/会员额度
      · @deepseek-ai/dsh-llm-deepseek-api-key  → 用 DEEPSEEK_API_KEY，扣 platform.deepseek.com 余额
    不显式配置时，Web 的 Models 页默认走账号那条。

    ⚠️ 两条必须同时处理，否则会踩「存储优先」这条规则：
      从 v0.2.1-alpha.2 起，**$DSH_HOME/.credentials.yaml 里 refs 下的条目优先于导出的环境变量**。
      如果文件里已有 DEEPSEEK_API_KEY 的 refs 条目，你设的环境变量**不会生效**。
      官方迁移步骤：删掉 refs 下该名字所在的行（文件会被热重载）。

    本脚本做四件事：
      1) 取 Key 并实测（/models 与 /user/balance），顺便告诉你平台余额
      2) 写用户级环境变量 DEEPSEEK_API_KEY
      3) 备份并清理 .credentials.yaml 里 refs 下的同名条目（可选连账号凭据一起清）
      4) 重启 dsh，让新环境变量生效

.PARAMETER Key
    直接给出 API Key。不填则交互式输入（推荐，不留历史）。

.PARAMETER SignOutAccount
    同时清除文件里的 DeepSeek 账号登录凭据，让账号路线彻底断掉。

.PARAMETER SkipRestart
    不自动重启 dsh（你自己重启）。

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\setup-deepseek-api-key.ps1
#>

[CmdletBinding()]
param(
    [string] $Key = '',
    [switch] $SignOutAccount,
    [switch] $SkipRestart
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
$EnvName = 'DEEPSEEK_API_KEY'
$ApiBase = 'https://api.deepseek.com'
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path

function Write-Step {
    param([string]$m)
    Write-Host ""
    Write-Host ("=== $m ") -ForegroundColor Cyan
    Write-Host ("-" * 66) -ForegroundColor DarkGray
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
function Mask-Text {
    param([string]$Text)
    if (-not $Text) { return '' }
    # 注意：不能用 [regex]::Replace($Text, $pat, '$1****($($2.Length)字符)$3') ——
    # .NET 把替换串里的 $ 当组引用/前后文引用，$($2.Length) 会被原样吐出来，
    # 结果是**整个密钥被打印出来**（真踩过）。必须用 MatchEvaluator。
    $out = [regex]::Replace($Text, '(?m)^(\s*[\w.\-:/@]+\s*:\s*)(\S{4,})(\s*)$', {
        param($m)
        $m.Groups[1].Value + '****(' + $m.Groups[2].Value.Length + '字符)' + $m.Groups[3].Value
    })
    return $out
}

Write-Host ""
Write-Host "  DeepSeek Harness —— 切换到 API Key 计费" -ForegroundColor White
Write-Host "  ------------------------------------------------" -ForegroundColor DarkGray
Write-Host ""

# ==========================================================================
Write-Step "1/5  定位凭据文件"

$dshHome = $env:DSH_HOME
if (-not $dshHome) { $dshHome = Join-Path $env:USERPROFILE '.dsh' }
$credFile = Join-Path $dshHome '.credentials.yaml'
Write-Info "DSH_HOME  : $dshHome"
Write-Info "凭据文件  : $credFile"

if (Test-Path -LiteralPath $credFile) {
    $raw = Get-Content -LiteralPath $credFile -Raw -Encoding UTF8 -ErrorAction SilentlyContinue
    Write-Ok "凭据文件存在（$([math]::Round((Get-Item $credFile).Length,0)) 字节）"
    Write-Host ""
    Write-Host "  内容（值已脱敏）：" -ForegroundColor White
    foreach ($l in ((Mask-Text $raw) -split "`r?`n")) {
        if ($l -ne '') { Write-Host ("    " + $l) -ForegroundColor DarkGray }
    }
    Write-Host ""
} else {
    Write-Info "凭据文件不存在（只有账号登录时才会生成）"
}

# ==========================================================================
Write-Step "2/5  取 API Key 并实测"

if (-not $Key) {
    Write-Info "请到 https://platform.deepseek.com/api_keys 创建 Key（形如 sk-...）"
    Write-Info "找不到充值入口？左侧栏找 **Billing / Top Up（充值）**。"
    Write-Info "首次访问 platform.deepseek.com 要先**接受开发者条款**，否则页面会 403。"
    Write-Info "Key 只显示一次，创建后立刻复制走。"
    Write-Info "输入内容不会回显，也不会写进命令历史："
    $sec = Read-Host '  API Key' -AsSecureString
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
    try { $Key = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) } finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
}

if (-not $Key) { Write-Err "没拿到 Key"; exit 1 }
$Key = $Key.Trim()

if ($Key -notmatch '^sk-') {
    Write-Warn "这个 Key 长得不像 DeepSeek 的（应以 sk- 开头）"
    Write-Info "DeepSeek 平台 Key 通常是 sk- 开头。如果是别的格式，继续实测看看。"
} else {
    Write-Ok "格式像 DeepSeek Key（sk-…，长度 $($Key.Length)）"
}

# 实测：/models 验证 Key 可用；/user/balance 顺便看平台余额
try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $hdr = @{ Authorization = "Bearer $Key" }
    $r1 = Invoke-RestMethod -Uri "$ApiBase/models" -Headers $hdr -Method Get -TimeoutSec 25 -ErrorAction Stop
    $names = @($r1.data | ForEach-Object { $_.id })
    Write-Ok "Key 可用！/models 返回 $($names.Count) 个模型"
    foreach ($n in $names) { Write-Info "  - $n" }
} catch {
    Write-Err "Key 调不通：$($_.Exception.Message)"
    Write-Info "常见原因：Key 输错 / 复制时带了空格 / 账号没开通 API 权限 / 网络到 api.deepseek.com 不通"
    Write-Info "不中断流程，仍会继续写入环境变量。"
}

try {
    $hdr2 = @{ Authorization = "Bearer $Key" }
    $b = Invoke-RestMethod -Uri "$ApiBase/user/balance" -Headers $hdr2 -Method Get -TimeoutSec 25 -ErrorAction Stop
    Write-Ok "平台余额（这三个数分别掉，才知道走的哪条计费路）："
    foreach ($bi in @($b.balance_infos)) {
        Write-Info ("  币种          : {0}" -f $bi.currency)
        Write-Info ("  总额          : {0}   (= 赠送 + 充值)" -f $bi.total_balance)
        Write-Info ("  赠送余额      : {0}   <- 有有效期，优先扣" -f $bi.granted_balance)
        Write-Info ("  充值余额      : {0}   <- 你自己充的钱" -f $bi.topped_up_balance)
    }
    if ($b.is_available -eq $false) {
        Write-Warn "is_available = false —— 账号没有可用余额，调用会返回 402"
    }
} catch {
    Write-Info "读不到余额（不影响主流程）"
}

# ==========================================================================
Write-Step "3/5  写入环境变量"

[Environment]::SetEnvironmentVariable($EnvName, $Key, 'User')
Set-Item -Path "Env:$EnvName" -Value $Key
Write-Ok "已写入用户级环境变量 $EnvName"
Write-Info "（进程级也同步设了，所以本脚本重启的 dsh 能立刻拿到）"
Write-Info "已存在的同名环境变量会被覆盖。"

# ==========================================================================
Write-Step "4/5  处理 .credentials.yaml（关键：存储优先于环境变量）"

if (-not (Test-Path -LiteralPath $credFile)) {
    Write-Info "没有凭据文件，跳过"
} else {
    $backup = "$credFile.bak-$(Get-Date -Format 'yyyyMMdd-HHmmss')"
    Copy-Item -LiteralPath $credFile -Destination $backup -Force
    Write-Ok "已备份：$backup"

    $lines = @(Get-Content -LiteralPath $credFile -Encoding UTF8 -ErrorAction SilentlyContinue)
    $removeNames = New-Object System.Collections.Generic.List[string]
    $removeNames.Add($EnvName)

    if ($SignOutAccount) {
        foreach ($l in $lines) {
            if ($l -match '^\s*([\w.\-:/@]+)\s*:') {
                $n = $Matches[1]
                if ($n -match '(?i)account|signin|sign-in|login|session|cookie|oauth') {
                    if (-not $removeNames.Contains($n)) { $removeNames.Add($n) }
                }
            }
        }
        Write-Info "登出账号模式：额外清理 $(($removeNames.Count - 1)) 个账号类条目"
    }

    $kept = @()
    $removed = @()
    foreach ($l in $lines) {
        $drop = $false
        if ($l -match '^\s*([\w.\-:/@]+)\s*:') {
            $n = $Matches[1]
            if ($removeNames.Contains($n)) { $drop = $true; $removed += $n }
        }
        if (-not $drop) { $kept += $l }
    }

    if ($removed.Count -gt 0) {
        # 用 .NET 写、UTF-8 **不带 BOM**：
        #   PS 5.1 的 Set-Content -Encoding UTF8 会写 BOM，而 .credentials.yaml
        #   是给 JS 侧的 YAML 解析器读的，带 BOM 属于自找麻烦。
        $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
        [System.IO.File]::WriteAllLines($credFile, [string[]]$kept, $utf8NoBom)
        Write-Ok "已从 refs 里删除：$($removed -join ', ')"
        Write-Info "（harness 会热重载这个文件，下一次请求就会走导出的环境变量）"
    } else {
        Write-Ok "refs 里没有需要清理的条目"
    }
}

# ==========================================================================
Write-Step "5/5  重启 dsh"

if ($SkipRestart) {
    Write-Info "按要求跳过。手动重启："
    Write-Host "    powershell -ExecutionPolicy Bypass -File .\start-dsh-background.ps1" -ForegroundColor Yellow
} else {
    $bg = Join-Path $scriptDir 'start-dsh-background.ps1'
    if (Test-Path -LiteralPath $bg) {
        Write-Info "停旧实例…"
        & $bg -Stop
        Start-Sleep -Seconds 2
        Write-Info "用新环境变量重启…"
        & $bg
    } else {
        Write-Warn "没找到 start-dsh-background.ps1，请手动重启 dsh"
        Write-Host "    powershell -ExecutionPolicy Bypass -File .\start-dsh-background.ps1" -ForegroundColor Yellow
    }
}

Write-Host ""
Write-Host "  ==================== 还剩一步 ====================" -ForegroundColor White
Write-Host "  在 Web UI 里：Settings -> Models -> 选 **API Key** 路线（不是 Account）" -ForegroundColor Gray
Write-Host "  然后发一句话，确认走的账号变了。" -ForegroundColor Gray
Write-Host ""
Write-Host "  验证用（把 X 换成你的 API Key）：" -ForegroundColor DarkGray
Write-Host "    Invoke-RestMethod -Uri https://api.deepseek.com/user/balance -Headers @{ Authorization = 'Bearer sk-xxx' }" -ForegroundColor DarkGray
Write-Host ""
Write-Host "  ⚠️ 注意：删掉 refs 只解决「API Key 认不认」的问题。" -ForegroundColor Yellow
Write-Host "     如果 Models 页还显示有账号登录，那是账号路线还在，需要在设置里登出，" -ForegroundColor Yellow
Write-Host "     或者加 -SignOutAccount 重跑本脚本。" -ForegroundColor Yellow
Write-Host ""
