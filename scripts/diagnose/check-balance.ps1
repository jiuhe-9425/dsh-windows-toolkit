<#
.SYNOPSIS
    查看 DeepSeek API 余额与花费速查 —— 全程不打印 Key。

.DESCRIPTION
    安全要点：
      · Key 只从环境变量读，脚本任何时候都不会输出它
      · /user/balance 的返回体只有余额数字，没有凭据
      · 所以这个脚本的输出**可以放心贴给别人/贴进对话**

    它回答三个问题：
      1) 现在还剩多少钱（总额 / 赠送 / 充值 分别多少）
      2) 哪个池子在扣（赠送先扣，充值后扣）
      3) 我这种用法大概一天/月要花多少

.PARAMETER Estimate
    额外做一次极小的真实调用，量出这一轮实际消耗的 token（花几分钱）。

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\check-balance.ps1
#>

[CmdletBinding()]
param(
    [switch] $Estimate
)

# ---------------------------------------------------------------------------
# 编码修正：Windows PowerShell 5.1 按 ANSI(936) 解码原命令输出，会把中文路径
# 解成乱码。这里把控制台输出编码切到 UTF-8。本文件为 UTF-8 with BOM。
# ---------------------------------------------------------------------------
try {
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
} catch {
}
$OutputEncoding = [System.Text.Encoding]::UTF8

$ErrorActionPreference = 'Continue'
$ApiBase = 'https://api.deepseek.com'
$EnvName = 'DEEPSEEK_API_KEY'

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
function Write-Sec {
    param([string]$m)
    Write-Host ""
    Write-Host ("=== $m ") -ForegroundColor Cyan
    Write-Host ("-" * 66) -ForegroundColor DarkGray
}

Write-Host ""
Write-Host "  DeepSeek 余额速查（不打印 Key）" -ForegroundColor White
Write-Host "  ------------------------------------------------" -ForegroundColor DarkGray

# ==========================================================================
Write-Sec "1  取 Key（只判断存在，绝不输出）"

$key = $null
# 进程级
if (Test-Path "Env:$EnvName") { $key = (Get-Item "Env:$EnvName").Value }
# 用户级（当前会话可能还没拿到）
if (-not $key) {
    try { $key = [Environment]::GetEnvironmentVariable($EnvName, 'User') } catch { }
}
# 凭据文件里的 refs（dsh 存储优先于环境变量）
$credFile = Join-Path $(if ($env:DSH_HOME) { $env:DSH_HOME } else { Join-Path $env:USERPROFILE '.dsh' }) '.credentials.yaml'
if ((-not $key) -and (Test-Path -LiteralPath $credFile)) {
    try {
        $raw = Get-Content -LiteralPath $credFile -Raw -Encoding UTF8 -ErrorAction SilentlyContinue
        if ($raw -and $raw -match '(?m)^\s*' + [regex]::Escape($EnvName) + '\s*:\s*["'']?([^"''\r\n]+)') {
            $key = $Matches[1].Trim()
            Write-Info "Key 来自 .credentials.yaml 的 refs（存储优先于环境变量）"
        }
    } catch { }
}

if (-not $key) {
    Write-Err "没找到 $EnvName"
    Write-Info "设一下："
    Write-Host "     [Environment]::SetEnvironmentVariable('$EnvName','sk-你的key','User')" -ForegroundColor Yellow
    exit 1
}
Write-Ok "Key 已找到（长度 $($key.Length)，内容不显示）"

# ==========================================================================
Write-Sec "2  余额"

$hdr = @{ Authorization = "Bearer $key" }
$bal = $null
try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
    $bal = Invoke-RestMethod -Uri "$ApiBase/user/balance" -Headers $hdr -Method Get -TimeoutSec 25 -ErrorAction Stop
} catch {
    Write-Err "查余额失败：$($_.Exception.Message)"
    Write-Info "401 = Key 不对或已被吊销；402 = 余额不足"
    exit 1
}

if ($bal.is_available -eq $false) {
    Write-Warn "is_available = false —— 余额不可用，调用会返回 402"
}
foreach ($bi in @($bal.balance_infos)) {
    Write-Host ""
    Write-Host ("    总余额      : {0} {1}" -f $bi.total_balance, $bi.currency) -ForegroundColor White
    Write-Host ("    赠送余额    : {0}      <- 有有效期，系统优先扣这个" -f $bi.granted_balance) -ForegroundColor DarkGray
    Write-Host ("    充值余额    : {0}      <- 你自己充的钱" -f $bi.topped_up_balance) -ForegroundColor Gray
    Write-Host ""
    $tb = [double]$bi.total_balance
    if ($tb -lt 1) {
        Write-Warn "余额不足 1 元。按 flash 空闲价算，大概只够几千 token —— 建议充值或换本地模型"
    } elseif ($tb -lt 20) {
        Write-Info "余额偏少，但够日常问答。周末/夜间用 flash 的话基本够撑"
    } else {
        Write-Ok "余额还行"
    }
}

# ==========================================================================
Write-Sec "3  花费速查（2026-08-17 起的峰谷定价，单位：元 / 百万 token）"
Write-Host "    模型               时段     缓存命中输入   未命中输入    输出" -ForegroundColor Gray
Write-Host "    deepseek-flash    高峰          0.04          2       8" -ForegroundColor Gray
Write-Host "    deepseek-flash    空闲          0.02          1       4" -ForegroundColor Green
Write-Host "    deepseek-v4-pro   高峰           0.3          9      27" -ForegroundColor Gray
Write-Host "    deepseek-v4-pro   空闲          0.15        4.5     13.5" -ForegroundColor Green
Write-Host ""
Write-Info "高峰 = 周一至周五 9:00-12:00、14:00-18:00；其余（晚上+周末+节假日）全是空闲价，砍半"
Write-Info "模型触发的服务端搜索/抓取，2026-11-18 12:00 起不再单独收费"
Write-Info "直连 Search/Fetch API 仍按成功次数收费：每 1000 次 5 元"

if ($Estimate) {
    Write-Sec "4  试跑一次，量出真实 token 消耗"
    Write-Info "（会发一次真实请求，消耗极少量 token）"
    $body = @{
        model      = 'deepseek-flash'
        messages   = @(@{ role = 'user'; content = '回复两个字：收到' })
        max_tokens = 16
        stream     = $false
    } | ConvertTo-Json -Depth 6
    try {
        $r = Invoke-RestMethod -Uri "$ApiBase/chat/completions" -Headers $hdr `
                -ContentType 'application/json' -Body $body -Method Post -TimeoutSec 60 -ErrorAction Stop
        $u = $r.usage
        Write-Ok "调用成功"
        Write-Host ("    prompt_tokens     : {0}" -f $u.prompt_tokens) -ForegroundColor Gray
        Write-Host ("    completion_tokens : {0}" -f $u.completion_tokens) -ForegroundColor Gray
        Write-Host ("    total_tokens      : {0}" -f $u.total_tokens) -ForegroundColor Gray
        $cost = ($u.prompt_tokens / 1000000.0) * 2 + ($u.completion_tokens / 1000000.0) * 8
        Write-Host ("    粗估成本（按 flash 高峰价）：{0:N6} 元" -f $cost) -ForegroundColor Gray
        Write-Info "实际以平台账单为准"
    } catch {
        Write-Err "试跑失败：$($_.Exception.Message)"
    }
}

Write-Host ""
Write-Host "  以上输出不含任何凭据，可放心分享。" -ForegroundColor Green
Write-Host ""
