<#
.SYNOPSIS
    Ollama 安装包下载源测速 —— 找出你这台机器上最快的那个。

.DESCRIPTION
    校园网/内网环境下，不同下载源的速度可能差几十倍。
    本脚本对每个候选源下载同一段区间，实测 MB/s 并给出排名。

    用法：
      1) 测速：      powershell -ExecutionPolicy Bypass -File .\bench-download.ps1
      2) 用最快的源装： powershell -ExecutionPolicy Bypass -File .\install-ollama-cn.ps1 -Mirror <域名>

.PARAMETER SizeMB
    每个源测速下载多少 MB。默认 8MB（够测出量级，又不至于太久）。

.PARAMETER Version
    指定版本。留空自动取最新。

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\bench-download.ps1
    powershell -ExecutionPolicy Bypass -File .\bench-download.ps1 -SizeMB 20
#>

[CmdletBinding()]
param(
    [int]    $SizeMB = 8,
    [string] $Version = ''
)

# ---------------------------------------------------------------------------
# 编码修正：Windows PowerShell 5.1 按 ANSI(936) 解码原生命令输出。
# 本文件以 UTF-8 with BOM 保存。
# ---------------------------------------------------------------------------
try {
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
} catch {
}
$OutputEncoding = [System.Text.Encoding]::UTF8

$ErrorActionPreference = 'Continue'
$ProgressPreference    = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

function Write-Step {
    param([string]$m)
    Write-Host ""
    Write-Host ("=== $m ") -ForegroundColor Cyan
    Write-Host ("-" * 72) -ForegroundColor DarkGray
}
function Write-Ok {
    param([string]$m)
    Write-Host "  [OK]   $m" -ForegroundColor Green
}
function Write-Warn {
    param([string]$m)
    Write-Host "  [!]    $m" -ForegroundColor Yellow
}
function Write-Info {
    param([string]$m)
    Write-Host "         $m" -ForegroundColor DarkGray
}

# ---------------------------------------------------------------------------
if (-not $Version) {
    try {
        $rel = Invoke-RestMethod -Uri 'https://api.github.com/repos/ollama/ollama/releases/latest' `
                -Headers @{ 'User-Agent' = 'ollama-cn-installer' } -TimeoutSec 20 -ErrorAction Stop
        $Version = $rel.tag_name -replace '^v', ''
        Write-Ok "最新版本：$Version"
    } catch {
        Write-Warn ("GitHub API 不可用（可能被限流）")
        # 不猜版本！这里曾经写死 0.40.16 —— 那是 2026-11 的旧版，
        # 而 Intel Arc 上已知的 GPU 崩溃 bug（0xe06d7363）恰好就在 0.40.x 这一系列。
        # 改成：优先用【本机当前已装、已验证可用】的版本；
        # 本机也没装 -> 明确报错让你手动指定，绝不瞎猜。
        $localVer = ''
        try {
            $cands = @()
            $gc = Get-Command 'ollama.exe' -ErrorAction SilentlyContinue
            if ($gc) { $cands += $gc.Source }
            if ($env:LOCALAPPDATA) {
                $cands += (Join-Path (Join-Path (Join-Path $env:LOCALAPPDATA 'Programs') 'Ollama') 'ollama.exe')
            }
            foreach ($c in @($cands)) {
                if (-not $c) { continue }
                if (-not (Test-Path -LiteralPath $c)) { continue }
                try {
                    $vo = (& $c --version 2>&1 | Out-String)
                    if ($vo -match '([0-9]+[.][0-9]+[.][0-9]+)') { $localVer = $Matches[1]; break }
                } catch { }
            }
        } catch { }
        if ($localVer) {
            Write-Info ("改用本机当前已装的版本（本机验证过可用）：" + $localVer)
            $Version = $localVer
        } else {
            Write-Host '  [X]    查不到最新版本，本机也没装 Ollama —— 不猜版本！' -ForegroundColor Red
            Write-Info '请显式指定，例如： -Version 0.40.20'
            exit 1
        }
    }
} else {
    Write-Ok "指定版本：$Version"
}

$asset = 'OllamaSetup.exe'
$ghPath = "https://github.com/ollama/ollama/releases/download/v$Version/$asset"

$sources = @(
    @{ Name = 'GitHub 直连';      Base = '';                   Host = 'github.com' }
    @{ Name = 'ghproxy.net';      Base = 'https://ghproxy.net/';  Host = 'ghproxy.net' }
    @{ Name = 'gh-proxy.com';     Base = 'https://gh-proxy.com/'; Host = 'gh-proxy.com' }
    @{ Name = 'wget.la';          Base = 'https://wget.la/';      Host = 'wget.la' }
)

# ---------------------------------------------------------------------------
# 带区间请求 + 手动跟随 302（与安装器同一套逻辑）
# ---------------------------------------------------------------------------
function Invoke-RangedRequest {
    param([string]$Url, [long]$From, [long]$To, [int]$TimeoutSec = 25)
    $cur = $Url
    for ($hop = 0; $hop -lt 6; $hop++) {
        $req = [System.Net.HttpWebRequest]::Create($cur)
        $req.UserAgent         = 'ollama-cn-installer'
        $req.Timeout           = $TimeoutSec * 1000
        $req.ReadWriteTimeout  = $TimeoutSec * 1000
        $req.AllowAutoRedirect = $false
        if ($From -ge 0 -and $To -ge 0) { $req.AddRange($From, $To) }
        try {
            $resp = $req.GetResponse()
        } catch [System.Net.WebException] {
            if ($_.Exception.Response) { $resp = $_.Exception.Response } else { throw }
        }
        $code = [int]$resp.StatusCode
        if ($code -ge 300 -and $code -lt 400) {
            $loc = $resp.Headers['Location']
            $resp.Close()
            if ($loc) {
                if ($loc -notmatch '^https?://') { $loc = [Uri]::new([Uri]$cur, $loc).AbsoluteUri }
                $cur = $loc
                continue
            }
        }
        return @{ Response = $resp; Status = $code }
    }
    return @{ Response = $null; Status = 0 }
}

# ---------------------------------------------------------------------------
Write-Step ("测速：每个源下 $SizeMB MB")

$results = @()
$need = [long]($SizeMB * 1048576)

foreach ($src in $sources) {
    $full = "$($src.Base)$ghPath"
    Write-Host ("  测试 {0} ..." -f $src.Name) -NoNewline
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $got = 0
    $fail = $null
    try {
        # 先探总量，顺便验证源可用
        $pr = Invoke-RangedRequest -Url $full -From 0 -To 1023 -TimeoutSec 12
        if (-not $pr.Response) { throw '无响应' }
        $cr = $pr.Response.Headers['Content-Range']
        $pr.Response.Close()
        if (-not $cr) { throw '不支持区间请求' }
        $total = [long]($cr -split '/')[-1]

        # 实测下载
        $r = Invoke-RangedRequest -Url $full -From 0 -To ($need - 1) -TimeoutSec 60
        if (-not $r.Response) { throw '无响应' }
        $stream = $r.Response.GetResponseStream()
        $buf = [byte[]]::new(1048576)
        while (($read = $stream.Read($buf, 0, $buf.Length)) -gt 0) { $got += $read }
        $stream.Close(); $r.Response.Close()
    } catch {
        $fail = $_.Exception.Message
    }
    $sw.Stop()
    if ($got -gt 0) {
        $spd = ($got / 1048576) / $sw.Elapsed.TotalSeconds
        $etaMin = [math]::Round((($total - $got) / 1048576) / [math]::Max($spd, 0.001) / 60, 1)
        Write-Host ("  {0,6:N2} MB/s   实测 {1:N0} MB / {2:N1}s   全量约需 {3} 分钟" -f $spd, ($got/1048576), $sw.Elapsed.TotalSeconds, $etaMin) -ForegroundColor Green
        $results += [pscustomobject]@{ Name = $src.Name; Host = $src.Host; Speed = $spd; Total = $total; Ok = $true }
    } else {
        Write-Host ("  失败：{0}" -f $fail) -ForegroundColor Red
        $results += [pscustomobject]@{ Name = $src.Name; Host = $src.Host; Speed = 0; Total = 0; Ok = $false }
    }
}

# ---------------------------------------------------------------------------
Write-Step "排名"

$ok = @($results | Where-Object { $_.Ok } | Sort-Object Speed -Descending)
$bad = @($results | Where-Object { -not $_.Ok })

$i = 0
foreach ($r in $ok) {
    $i++
    $bar = ('#' * [math]::Floor(30 * $r.Speed / [math]::Max($ok[0].Speed, 0.001)))
    Write-Host ("  {0}. {1,-14} {2,7:N2} MB/s  [{3}]" -f $i, $r.Name, $r.Speed, $bar.PadRight(30)) -ForegroundColor Green
}
foreach ($r in $bad) {
    Write-Host ("     {0,-14}   不可用" -f $r.Name) -ForegroundColor DarkGray
}

Write-Host ""
if ($ok.Count -gt 0) {
    $best = $ok[0]
    Write-Ok ("最快：{0}  ({1:N2} MB/s)" -f $best.Name, $best.Speed)
    Write-Host ""
    Write-Info "用它安装："
    Write-Host ("     powershell -ExecutionPolicy Bypass -File .\install-ollama-cn.ps1 -Mirror " + $best.Host) -ForegroundColor Yellow
    Write-Host ""
    if ($best.Speed -lt 0.5) {
        Write-Warn "最快的也只有不到 0.5 MB/s —— 全量 1.7GB 要 1 小时以上。"
        Write-Info "建议：换手机热点再测一次，或者用浏览器/IDM 多线程下载。"
        Write-Info "IDM / 浏览器下载完把文件放到："
        Write-Host ("     " + (Join-Path $env:TEMP 'ollama-cn-install\OllamaSetup.exe')) -ForegroundColor Yellow
        Write-Info "然后重跑 install-ollama-cn.ps1，会自动跳过下载直接校验安装。"
    }
} else {
    Write-Err "所有源都不可用"
    Write-Info "请换手机热点再试。"
}
Write-Host ""
