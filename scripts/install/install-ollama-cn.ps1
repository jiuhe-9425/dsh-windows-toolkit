<#
.SYNOPSIS
    Ollama 安装器（针对 GitHub 不可达的网络环境）—— 自动走国内镜像、校验签名、静默安装。

.DESCRIPTION
    背景：winget 安装 Ollama 时报
        InternetOpenUrl() failed.  0x80072efd
    原因：winget 找到包了，但下载源是 github.com，当前网络连不上。

    本脚本的策略（按优先级自动降级）：
      1. 已安装          -> 直接跳到配置
      2. winget          -> 某些网络下可用（走微软 CDN）
      3. 国内镜像直下     -> ghproxy.net / gh-proxy.com / wget.la 等网关
      4. 便携 ZIP 兜底   -> ollama-windows-amd64.zip，解压即用，不写注册表

    安全措施（从第三方镜像下载时至关重要）：
      · Authenticode 签名校验，必须 Valid 且签名者是 O=Ollama Inc.
      · SHA256 校验，对照官方 release 的 sha256sum.txt
      · Unblock-File，去掉「来自互联网」锁
      · 静默安装参数 /VERYSILENT /NORESTART /SUPPRESSMSGBOXES（与官方 install.ps1 一致）

    下载实现（经实测校准，勿轻易改动）：
      · 必须用【闭合区间】bytes=S-E。镜像对开放式区间 bytes=N- 会返回 501 / TLS EOF。
      · 手动跟随 302 重定向，保证 Range 头落在最终的资源请求上。
      · 服务端若忽略 Range 返回 200，则清空重下（否则追加会损坏文件）。
      · 最终 SHA256 是兜底，文件不完整一定不会进入安装步骤。

.PARAMETER Version
    指定版本，如 0.40.20。留空则自动查 GitHub API 拿最新正式版；
    GitHub API 连不上时，回退到【本机当前已装、已验证可用】的版本；
    本机也没装 -> 明确报错让你手动指定，**绝不瞎猜一个旧版本**。

.PARAMETER Mirror
    强制指定镜像网关，如 ghproxy.net。留空则自动依次探测。

.PARAMETER Portable
    只用便携 ZIP，不装注册表/服务。

.PARAMETER SkipConfigure
    只安装，不接着跑 setup-ollama-local.ps1（核显环境变量等）。

.PARAMETER Parallel
    并行分段下载的线程数。默认 6；设为 1 则串行下载。
    1.7GB 单线程在慢速网络下可能要很久，分段能显著提速。

.PARAMETER BenchMB
    自动测速时每个源下载多少 MB 来比速度。默认 4MB。
    加 -Mirror 指定源时只测那一个。

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\install-ollama-cn.ps1

.NOTES
    OllamaSetup.exe 现在约 1.73 GB（含 CUDA/ROCm/CPU 全部 runner）。
    一次下载，长期使用。中途断线会自动续传。
#>

[CmdletBinding()]
param(
    [string] $Version       = '',
    [string] $Mirror        = '',
    [switch] $Portable,
    [switch] $SkipConfigure,
    [int]    $Parallel = 6,
    [int]    $BenchMB = 4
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
$ProgressPreference    = 'SilentlyContinue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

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
Write-Step "1/6  查找已安装的 Ollama"

function Find-Ollama {
    $c = Get-Command ollama -ErrorAction SilentlyContinue
    if ($c) { return $c.Source }
    foreach ($p in @(
            (Join-Path $env:LOCALAPPDATA 'Programs\Ollama\ollama.exe'),
            'C:\Program Files\Ollama\ollama.exe',
            (Join-Path $env:ProgramFiles 'Ollama\ollama.exe'))) {
        if (Test-Path -LiteralPath $p) { return $p }
    }
    return $null
}

$ollama = Find-Ollama
if ($ollama) {
    Write-Ok "已安装：$ollama"
    try { Write-Info ("版本：" + ((& ollama --version 2>$null) -join ' ')) } catch { }
    if (-not $SkipConfigure) {
        Write-Host ""
        Write-Info "跳过安装，直接进入配置阶段。"
        & (Join-Path $PSScriptRoot 'setup-ollama-local.ps1')
    }
    exit 0
}
Write-Info "未检测到 Ollama，开始安装"

# ===========================================================================
Write-Step "2/6  确定版本与下载源"

if (-not $Version) {
    Write-Info "查询 GitHub API 获取最新正式版…"
    try {
        $rel = Invoke-RestMethod -Uri 'https://api.github.com/repos/ollama/ollama/releases/latest' `
                -Headers @{ 'User-Agent' = 'ollama-cn-installer' } -TimeoutSec 20 -ErrorAction Stop
        $Version = $rel.tag_name -replace '^v', ''
        Write-Ok "最新版本：$Version"
    } catch {
        Write-Warn ("GitHub API 不可用（" + $_.Exception.Message + "）")
        # 不猜版本！这里曾经写死 0.40.16 —— 那是 2026-11 的旧版，
        # 而 Intel Arc 上已知的 GPU 崩溃 bug（0xe06d7363）恰好就在 0.40.x 这一系列。
        # 静默装一个旧版 = 可能给你装一个「已知会崩」的版本。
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
            Write-Err "查不到最新版本，本机也没装 Ollama —— 不猜版本！"
            Write-Info "请显式指定，例如： -Version 0.40.20"
            exit 1
        }
    }
} else {
    Write-Ok "指定版本：$Version"
}

$assetName = if ($Portable) { 'ollama-windows-amd64.zip' } else { 'OllamaSetup.exe' }
$ghPath    = "https://github.com/ollama/ollama/releases/download/v$Version/$assetName"

# 网关顺序 = 实测可用性排序；探测到不通的会自动跳过（每个只花 8 秒）
$gateways = @(
    'https://ghproxy.net/',       # 全球最稳
    'https://wget.la/',           # 实测国内响应快
    'https://gh-proxy.com/',      # 实测可用
    'https://ghfast.top/'
)
if ($Mirror) {
    $gateways = @()
    $gateways += $(if ($Mirror -match '^https?://') { $Mirror.TrimEnd('/') + '/' } else { "https://$($Mirror.TrimEnd('/'))/" })
}

# ===========================================================================
$workDir = Join-Path $env:TEMP 'ollama-cn-install'
if (-not (Test-Path -LiteralPath $workDir)) {
    New-Item -ItemType Directory -Path $workDir -Force | Out-Null
}
$target = Join-Path $workDir $assetName

# ===========================================================================
Write-Step "3/6  取官方 SHA256 校验值"

$expectedSha = $null
foreach ($u in @(
        "https://ghproxy.net/https://github.com/ollama/ollama/releases/download/v$Version/sha256sum.txt",
        "https://gh-proxy.com/https://github.com/ollama/ollama/releases/download/v$Version/sha256sum.txt",
        "https://wget.la/https://github.com/ollama/ollama/releases/download/v$Version/sha256sum.txt")) {
    $shaTmp = Join-Path $workDir 'sha256sum.txt'
    try {
        # 必须用 -OutFile 落地再读：PS 5.1 的 Invoke-WebRequest 遇到
        # application/octet-stream 时 .Content 是 byte[] 而不是 string，
        # 直接 -match 会变成匹配 "System.Byte[]"，永远失败。
        Invoke-WebRequest -Uri $u -UseBasicParsing -TimeoutSec 20 -ErrorAction Stop -OutFile $shaTmp
        $txt = Get-Content -LiteralPath $shaTmp -Raw -Encoding UTF8
        if ($txt -and ($txt -match "(?im)^([0-9a-f]{64})\s+\./?$([regex]::Escape($assetName))\s*$")) {
            $expectedSha = $Matches[1].ToLower()
            Write-Ok "SHA256 = $expectedSha"
            break
        } else {
            Write-Info ("取到了校验文件但没匹配上 {0}，换下一个源" -f $assetName)
        }
    } catch {
        Write-Info ("取 SHA256 失败：{0}" -f $_.Exception.Message)
    }
}
if (-not $expectedSha) {
    Write-Warn "没取到官方 SHA256（将只做签名校验）"
}

# ===========================================================================
# 统一的带区间请求：手动跟随 302，保证 Range 头落在最终资源请求上
# 返回 @{ Response; Url; Status }
# ===========================================================================
function Invoke-RangedRequest {
    param(
        [string] $Url,
        [long]   $From = -1,
        [long]   $To   = -1,
        [int]    $MaxHops = 6,
        [int]    $TimeoutSec = 30
    )
    $cur = $Url
    for ($hop = 0; $hop -lt $MaxHops; $hop++) {
        $req = [System.Net.HttpWebRequest]::Create($cur)
        $req.UserAgent         = 'ollama-cn-installer'
        $req.Timeout           = $TimeoutSec * 1000
        $req.ReadWriteTimeout  = $TimeoutSec * 1000
        $req.AllowAutoRedirect = $false
        if ($From -ge 0 -and $To -ge 0) {
            # 闭合区间 bytes=S-E（镜像只认这种形式）
            $req.AddRange($From, $To)
        }
        try {
            $resp = $req.GetResponse()
        } catch [System.Net.WebException] {
            if ($_.Exception.Response) {
                $resp = $_.Exception.Response
            } else {
                throw
            }
        }
        $code = [int]$resp.StatusCode
        if ($code -ge 300 -and $code -lt 400) {
            $loc = $resp.Headers['Location']
            $resp.Close()
            if ($loc) {
                if ($loc -notmatch '^https?://') {
                    $base = [Uri]$cur
                    $loc  = [Uri]::new($base, $loc).AbsoluteUri
                }
                $cur = $loc
                continue
            }
        }
        return @{ Response = $resp; Url = $cur; Status = $code }
    }
    return @{ Response = $null; Url = $cur; Status = 0 }
}

# ---------------------------------------------------------------------------
# 短路：目标文件已经存在且够大（手动用浏览器/IDM 下好的），跳过测速与下载
# ---------------------------------------------------------------------------
$skipBench = $false
if (Test-Path -LiteralPath $target) {
    $sz0 = (Get-Item -LiteralPath $target).Length
    if ($sz0 -ge 1073741824) {   # >= 1GB，OllamaSetup.exe 约 1.77GB
        Write-Ok ("检测到已下载的安装包（{0:N0} MB），跳过测速与下载，直接进入校验" -f ($sz0 / 1048576))
        $skipBench = $true
        $script:KnownTotal = [long]$sz0
    }
}

# ===========================================================================
Write-Step "4/6  测速并选择最快的下载源"

function Measure-Source {
    param([string]$Base, [string]$Label, [int]$MB)
    $full = "$Base$ghPath"
    $need = [long]($MB * 1048576)
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $got = 0
    $err = $null
    $total = 0
    try {
        $pr = Invoke-RangedRequest -Url $full -From 0 -To 1023 -TimeoutSec 12
        if (-not $pr.Response) { throw '无响应' }
        $cr = $pr.Response.Headers['Content-Range']
        $pr.Response.Close()
        if (-not $cr) { throw '不支持区间请求' }
        $total = [long](($cr -split '/')[-1])

        $r = Invoke-RangedRequest -Url $full -From 0 -To ($need - 1) -TimeoutSec 45
        if (-not $r.Response) { throw '无响应' }
        $stream = $r.Response.GetResponseStream()
        $buf = [byte[]]::new(1048576)
        while (($read = $stream.Read($buf, 0, $buf.Length)) -gt 0) { $got += $read }
        $stream.Close(); $r.Response.Close()
    } catch {
        $err = $_.Exception.Message
    }
    $sw.Stop()
    if ($got -gt 0) {
        $spd = ($got / 1048576) / $sw.Elapsed.TotalSeconds
        return [pscustomobject]@{ Base = $Base; Label = $Label; Speed = $spd; Total = $total; Ok = $true; Err = '' }
    }
    return [pscustomobject]@{ Base = $Base; Label = $Label; Speed = 0.0; Total = 0; Ok = $false; Err = $err }
}

$chosen = ''
if (-not $skipBench) {
$candidates = @(
    [pscustomobject]@{ Base = '';                    Label = 'GitHub 直连' }
    [pscustomobject]@{ Base = 'https://ghproxy.net/';  Label = 'ghproxy.net' }
    [pscustomobject]@{ Base = 'https://gh-proxy.com/'; Label = 'gh-proxy.com' }
    [pscustomobject]@{ Base = 'https://wget.la/';      Label = 'wget.la' }
)
if ($Mirror) {
    $mb = if ($Mirror -match '^https?://') { $Mirror.TrimEnd('/') + '/' } else { "https://$($Mirror.TrimEnd('/'))/" }
    $candidates = @([pscustomobject]@{ Base = $mb; Label = "指定：$Mirror" })
}

$scores = @()
foreach ($c in $candidates) {
    Write-Host ("  测试 {0} ... " -f $c.Label) -NoNewline
    $m = Measure-Source -Base $c.Base -Label $c.Label -MB ([math]::Max(1, $BenchMB))
    if ($m.Ok) {
        $eta = [math]::Round((($m.Total / 1048576) / $m.Speed) / 60, 1)
        Write-Host ("{0,7:N2} MB/s   全量约 {1} 分钟" -f $m.Speed, $eta) -ForegroundColor Green
    } else {
        Write-Host ("不可用（{0}）" -f $m.Err) -ForegroundColor DarkGray
    }
    $scores += $m
}

$best = $scores | Where-Object { $_.Ok } | Sort-Object Speed -Descending | Select-Object -First 1
if (-not $best) {
    Write-Err "所有下载源都不可达"
    Write-Info "可以试试："
    Write-Info "  · 换手机热点再跑"
    Write-Info "  · 浏览器/IDM 手动下载 $assetName 放到：$target"
    Write-Info "    再运行本脚本，会自动复用已下载的文件"
    Write-Info "  · 指定其它网关： -Mirror ghproxy.net"
    exit 1
}

$chosen = $best.Base
# 测速阶段已经拿到了总大小，直接复用，不再重复探测（重复探测会因限速/连接重置而失败）
$script:KnownTotal = [long]$best.Total
Write-Host ""
Write-Ok ("选定最快源：{0}   ({1:N2} MB/s)" -f $best.Label, $best.Speed)
if ($best.Label -ne 'GitHub 直连') {
    Write-Info "提示：GitHub 直连在热点上通常比网关快得多，可加 -Mirror '' 强制直连再试"
}
}

Write-Host ""
Write-Info "下载太慢的话，可以用浏览器/IDM 多线程下载后放进这个目录："
Write-Host "     $target" -ForegroundColor Yellow
Write-Info "下载地址（挑一个）："
foreach ($g in @('','https://ghproxy.net/','https://gh-proxy.com/','https://wget.la/')) {
    Write-Host ("     " + "$g$ghPath") -ForegroundColor DarkGray
}
Write-Info "下载完把文件放进去，重跑本脚本会自动跳过下载、直接校验 + 安装。"
Write-Host ""

Write-Step "5/6  下载"

# ---------------------------------------------------------------------------
# 分段下载核心（串行与并行共用同一段代码，保证行为一致）
# ---------------------------------------------------------------------------
$segCode = @'
param([string]$Url,[long]$From,[long]$To,[string]$Out,[string]$ProgFile,[int]$Tries=12)
$ErrorActionPreference='Stop'
[Net.ServicePointManager]::SecurityProtocol=[Net.SecurityProtocolType]::Tls12

# 已写入字节数（跨重试保留，用于段内续传）
$got = 0
$attempt = 0

while($attempt -lt $Tries){
  $attempt++
  $curFrom = $From + $got          # 断点：从已写到的位置继续
  try{
    # --- 手动跟随 302，保证 Range 头落在最终资源请求上 ---
    $cur=$Url
    $resp=$null
    for($h=0;$h -lt 6;$h++){
      $req=[System.Net.HttpWebRequest]::Create($cur)
      $req.UserAgent='ollama-cn-installer'
      $req.Timeout=30000
      $req.ReadWriteTimeout=120000
      $req.AllowAutoRedirect=$false
      # 结束位非法时绝不能加 Range 头，否则会下到错误的内容
      if($curFrom -ge 0 -and $To -ge $curFrom){ $req.AddRange($curFrom,$To) }
      try{ $resp=$req.GetResponse() }
      catch [System.Net.WebException]{
        if($_.Exception.Response){ $resp=$_.Exception.Response } else { throw }
      }
      $code=[int]$resp.StatusCode
      if($code -ge 300 -and $code -lt 400){
        $loc=$resp.Headers['Location']; $resp.Close()
        if($loc){
          if($loc -notmatch '^https?://'){ $loc=[Uri]::new([Uri]$cur,$loc).AbsoluteUri }
          $cur=$loc; continue
        }
      }
      break
    }
    if(-not $resp){ throw '重定向次数超限' }

    $mode = if($got -gt 0){ [System.IO.FileMode]::Append } else { [System.IO.FileMode]::Create }
    $fs=[System.IO.File]::Open($Out,$mode,[System.IO.FileAccess]::Write,[System.IO.FileShare]::None)
    $buf=[byte[]]::new(1048576); $read=0; $last=Get-Date
    $stream=$resp.GetResponseStream()
    try{
      while(($read=$stream.Read($buf,0,$buf.Length)) -gt 0){
        $fs.Write($buf,0,$read); $got+=$read
        if(((Get-Date)-$last).TotalMilliseconds -ge 1000){
          try{ [System.IO.File]::WriteAllText($ProgFile,[string]$got,(New-Object System.Text.UTF8Encoding($false))) }catch{}
          $last=Get-Date
        }
      }
    } finally {
      # 先把已写的字节刷盘（异常时 close 也会 flush），再收尾
      try{ $fs.Close() }catch{}
      try{ $stream.Close() }catch{}
      try{ $resp.Close() }catch{}
    }
    try{ [System.IO.File]::WriteAllText($ProgFile,[string]$got,(New-Object System.Text.UTF8Encoding($false))) }catch{}
    exit 0
  } catch {
    try{ [System.IO.File]::WriteAllText($ProgFile,[string]$got,(New-Object System.Text.UTF8Encoding($false))) }catch{}
    if($got -gt 0){
      Write-Verbose "段内续传：从第 $curFrom 字节继续（已下 $got 字节）"
    }
    if($attempt -lt $Tries){ Start-Sleep -Seconds 3 } else { exit 1 }
  }
}
exit 1
'@

# ---------------------------------------------------------------------------
# 进度显示：按时间刷新（不是按整数百分比），带速度 / 已用 / 剩余
# ---------------------------------------------------------------------------
function Write-ProgressBar {
    param([long]$Got, [long]$Total, [double]$Sec, [int]$Width = 34)
    $pct = if ($Total -gt 0) { [math]::Min(100.0, ($Got / $Total) * 100) } else { 0 }
    $filled = [math]::Floor($Width * $pct / 100)
    $bar = ('#' * $filled) + ('-' * ($Width - $filled))
    $speed = if ($Sec -gt 0.5) { ($Got / 1048576) / $Sec } else { 0 }
    $eta = if ($speed -gt 0.01 -and $Total -gt 0) { [int](($Total - $Got) / 1048576 / $speed) } else { -1 }
    $etaTxt = if ($eta -ge 0) {
        '{0:00}:{1:00}:{2:00}' -f [int]($eta/3600), [int](($eta%3600)/60), ($eta%60)
    } else { '--:--:--' }
    $elapsed = [int]$Sec
    $line = ('  [{0}] {1,6:N1}%  {2,7:N1} / {3:N1} MB   {4,5:N2} MB/s   已用 {5:00}:{6:00}:{7:00}   剩余 {8}' -f `
            $bar, $pct, ($Got/1048576), ($Total/1048576), $speed, `
            [int]($elapsed/3600), [int](($elapsed%3600)/60), ($elapsed%60), $etaTxt)
    Write-Host ("`r" + $line.PadRight(120)) -NoNewline
}

function Get-FileSizeSafe {
    param([string]$Path)
    if (Test-Path -LiteralPath $Path) { return (Get-Item -LiteralPath $Path).Length }
    return 0
}

# --- 总大小：优先复用测速阶段的结果，探测失败再重试一次 ---
$total = 0
if ($skipBench) {
    $total = [long]$script:KnownTotal
    Write-Info ("文件总大小：{0:N0} MB   （沿用本地文件大小）" -f ($total / 1048576))
} elseif ($script:KnownTotal -gt 0) {
    $total = [long]$script:KnownTotal
    Write-Info ("文件总大小：{0:N0} MB   （复用测速阶段结果）" -f ($total / 1048576))
} else {
    try {
        $pr = Invoke-RangedRequest -Url $downloadUrl -From 0 -To 1023 -TimeoutSec 20
        if ($pr.Response) {
            $cr = $pr.Response.Headers['Content-Range']
            $pr.Response.Close()
            if ($cr -and ($cr -match '/(\d+)\s*$')) { $total = [long]$Matches[1] }
        }
    } catch { }
    if ($total -gt 0) {
        Write-Info ("文件总大小：{0:N0} MB" -f ($total / 1048576))
    } else {
        Write-Err "拿不到文件总大小 —— 无法构造正确的分段区间，硬下会得到损坏文件。"
        Write-Info "请重跑一次（测速阶段通常能拿到），或用浏览器/IDM 手动下载："
        Write-Host ("     $target") -ForegroundColor Yellow
        exit 1
    }
}

# --- 已有文件：判断是「完整」还是「残file」---
$have0 = Get-FileSizeSafe -Path $target
$fileComplete = $false

if ($have0 -gt 0) {
    # 残file 可能是之前那版 bug 写坏的（追加了错位数据）。
    # PE 文件必须以 MZ 开头，不对就删掉重来，否则续传出来的文件必然校验失败。
    $headOk = $false
    try {
        $fs2 = [System.IO.File]::OpenRead($target)
        $b2 = [byte[]]::new(2)
        [void]$fs2.Read($b2, 0, 2)
        $fs2.Close()
        $headOk = ($b2[0] -eq 0x4D -and $b2[1] -eq 0x5A)
    } catch { }

    if (-not $headOk) {
        Write-Warn ("已有 {0:N1} MB 但文件头不是 MZ（残file 损坏），删除重来" -f ($have0 / 1048576))
        Remove-Item -LiteralPath $target -Force -ErrorAction SilentlyContinue
        $have0 = 0
    } elseif ($total -gt 0 -and $have0 -eq $total) {
        # === 文件已经完整：整个下载环节全部跳过 ===
        $fileComplete = $true
        Write-Ok ("文件已完整（{0:N1} MB），跳过下载，直接进入校验 + 安装" -f ($have0 / 1048576))
    } else {
        Write-Info ("已有 {0:N1} MB（不完整），将从断点续传" -f ($have0 / 1048576))
    }
}

if (-not $fileComplete) {

    if ($have0 -gt 0 -and $have0 -lt $total) {
        # 残file 太小（不到全量的 5%）就别续了 —— 串行太慢，直接丢掉重下更快
        if ($have0 -lt ($total * 0.05)) {
            Write-Info ("残file 只有 {0:N1} MB（全量 5% 以下），直接丢弃重下更快" -f ($have0 / 1048576))
            Remove-Item -LiteralPath $target -Force -ErrorAction SilentlyContinue
            $have0 = 0
        } else {
            Write-Info "检测到已下载较多（$([math]::Round($have0/1048576,1)) MB），改走串行续传"
            $Parallel = 1
        }
    }

    if ($Parallel -gt 1 -and $total -gt 0) {
        # ===================== 并行分段下载 =====================
        Write-Info "并行分段下载：$Parallel 段"
        $n = [int]$Parallel
        $segSize = [long][math]::Ceiling($total / $n)
        $parts = @()
        $jobs  = @()
        for ($i = 0; $i -lt $n; $i++) {
            $from = [long]($i * $segSize)
            $to   = [long][math]::Min($total - 1, $from + $segSize - 1)
            if ($from -gt $to) { continue }
            $pf = Join-Path $workDir ("part{0}.bin" -f $i)
            $pg = Join-Path $workDir ("part{0}.prog" -f $i)
            if (Test-Path -LiteralPath $pf) { Remove-Item -LiteralPath $pf -Force }
            if (Test-Path -LiteralPath $pg) { Remove-Item -LiteralPath $pg -Force }
            $parts += [pscustomobject]@{ Idx = $i; From = $from; To = $to; File = $pf; Prog = $pg }
            $jobs += Start-Job -ScriptBlock ([scriptblock]::Create($segCode)) `
                        -ArgumentList $downloadUrl, $from, $to, $pf, $pg, 12
        }
        Write-Info "已启动 $($jobs.Count) 个下载任务…"

        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        $done = $false
        while (-not $done) {
            Start-Sleep -Milliseconds 700
            $running = @($jobs | Where-Object { $_.State -eq 'Running' })
            # .prog 文件里存的是「已下载字节数」这段文本，
            # 必须读内容，不能取文件大小（否则永远是几个字节，进度条不动）
            $sum = 0
            foreach ($pt in $parts) {
                if (Test-Path -LiteralPath $pt.Prog) {
                    try { $sum += [long](Get-Content -LiteralPath $pt.Prog -Raw -Encoding UTF8) } catch { }
                }
            }
            Write-ProgressBar -Got $sum -Total $total -Sec $sw.Elapsed.TotalSeconds
            if ($running.Count -eq 0) { $done = $true }
        }
        Write-Host ""

        $jobs | Remove-Job -Force -ErrorAction SilentlyContinue

        # 校验各段大小
        $bad = $false
        foreach ($pt in $parts) {
            $sz = Get-FileSizeSafe -Path $pt.File
            $want = $pt.To - $pt.From + 1
            if ($sz -ne $want) {
                Write-Warn ("分段 {0} 大小不对：{1} / {2}" -f $pt.Idx, $sz, $want)
                $bad = $true
            }
        }
        if ($bad) {
            Write-Err "并行下载有分段不完整，改为串行重下"
            Remove-Item -LiteralPath $target -Force -ErrorAction SilentlyContinue
            foreach ($pt in $parts) {
                Remove-Item -LiteralPath $pt.File -Force -ErrorAction SilentlyContinue
                Remove-Item -LiteralPath $pt.Prog -Force -ErrorAction SilentlyContinue
            }
        } else {
            Write-Ok "所有分段完整，正在合并…"
            $outFs = [System.IO.File]::Open($target, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
            foreach ($pt in $parts) {
                $inFs = [System.IO.File]::OpenRead($pt.File)
                $inFs.CopyTo($outFs, 1048576)
                $inFs.Close()
            }
            $outFs.Close()
            foreach ($pt in $parts) {
                Remove-Item -LiteralPath $pt.File -Force -ErrorAction SilentlyContinue
                Remove-Item -LiteralPath $pt.Prog -Force -ErrorAction SilentlyContinue
            }
            Write-Ok ("合并完成：{0:N0} MB" -f ((Get-FileSizeSafe -Path $target) / 1048576))
        }
    }

    # --- 并行没跑或失败时，走串行 ---
    if ((Get-FileSizeSafe -Path $target) -ne $total -or $total -le 0) {
        if ($total -gt 0 -and (Get-FileSizeSafe -Path $target) -eq $total) {
            # 已完整
        } else {
            Write-Host ""
            Write-Info "串行下载…"
            $segFile = Join-Path $workDir 'serial.bin'
            $segProg = Join-Path $workDir 'serial.prog'
            if (Test-Path -LiteralPath $segProg) { Remove-Item -LiteralPath $segProg -Force }
            if (Test-Path -LiteralPath $segFile) { Remove-Item -LiteralPath $segFile -Force }
            # 从已有字节接着下（真续传）
            $resumeFrom = Get-FileSizeSafe -Path $target
            if ($resumeFrom -gt $total) { $resumeFrom = 0 }
            if ($resumeFrom -gt 0) {
                Write-Info ("从第 {0:N0} MB 继续" -f ($resumeFrom / 1048576))
            }
            $job = Start-Job -ScriptBlock ([scriptblock]::Create($segCode)) `
                    -ArgumentList $downloadUrl, $resumeFrom, ($total - 1), $segFile, $segProg, 12
            $sw = [System.Diagnostics.Stopwatch]::StartNew()
            while ($job.State -eq 'Running') {
                Start-Sleep -Milliseconds 700
                $got = 0
                if (Test-Path -LiteralPath $segProg) {
                    try { $got = [long](Get-Content -LiteralPath $segProg -Raw -Encoding UTF8) } catch { }
                }
                Write-ProgressBar -Got $got -Total $total -Sec $sw.Elapsed.TotalSeconds
            }
            Write-Host ""
            $job | Remove-Job -Force -ErrorAction SilentlyContinue
            if (Test-Path -LiteralPath $segFile) {
                if ($resumeFrom -gt 0) {
                    # 追加到已有文件后面（续传）
                    $outFs = [System.IO.File]::Open($target, [System.IO.FileMode]::Append, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
                    $inFs  = [System.IO.File]::OpenRead($segFile)
                    $inFs.CopyTo($outFs, 1048576)
                    $inFs.Close(); $outFs.Close()
                    Remove-Item -LiteralPath $segFile -Force -ErrorAction SilentlyContinue
                } else {
                    Move-Item -LiteralPath $segFile -Destination $target -Force
                }
            }
        }
    }
}

if (-not (Test-Path -LiteralPath $target)) {
    Write-Err "下载失败"
    exit 1
}
$finalSize = Get-FileSizeSafe -Path $target
if ($finalSize -ne $total) {
    Write-Err ("下载不完整：{0:N0} / {1:N0} 字节" -f $finalSize, $total)
    Write-Info "删除残file后重跑即可重新下载："
    Write-Host ("     " + $target) -ForegroundColor Yellow
    exit 1
}
if ($fileComplete) {
    Write-Ok ("安装包已就绪：{0:N0} MB（未重新下载）" -f ($finalSize / 1048576))
} else {
    Write-Ok ("下载完成：{0:N0} MB" -f ($finalSize / 1048576))
}

# ===========================================================================
Write-Step "6/6  校验签名 + 安装"

# --- 6a. SHA256 ---
if ($expectedSha) {
    Write-Info "计算 SHA256…"
    $actual = (Get-FileHash -LiteralPath $target -Algorithm SHA256).Hash.ToLower()
    if ($actual -eq $expectedSha) {
        Write-Ok "SHA256 匹配"
    } else {
        Write-Err "SHA256 不匹配！"
        Write-Info "期望：$expectedSha"
        Write-Info "实际：$actual"
        Write-Info "文件可能损坏或被篡改，已中止。请删除 $target 后重试。"
        exit 1
    }
} else {
    Write-Warn "跳过 SHA256（未取到官方值）"
}

# --- 6b. Authenticode（仅对 .exe）---
if ($assetName -like '*.exe') {
    Write-Info "校验 Authenticode 签名…"
    $sig = Get-AuthenticodeSignature -LiteralPath $target
    $signerOk = $false
    if ($sig.Status -eq 'Valid' -and $sig.SignerCertificate) {
        if ($sig.SignerCertificate.Subject -match '(^|, )O=Ollama Inc\.(,|$)') { $signerOk = $true }
    }
    if ($signerOk) {
        Write-Ok "签名有效：$($sig.SignerCertificate.Subject)"
    } else {
        Write-Err "签名校验失败（Status=$($sig.Status)）"
        Write-Info "从第三方镜像下载时，签名不对就说明文件被改过 —— 已中止。"
        exit 1
    }
    try {
        Unblock-File -LiteralPath $target
        Write-Info "已解除「来自互联网」锁定"
    } catch { }
}

if ($Portable) {
    # ---- 便携模式 ----
    $portDir = Join-Path $env:LOCALAPPDATA 'Programs\Ollama'
    if (-not (Test-Path -LiteralPath $portDir)) {
        New-Item -ItemType Directory -Path $portDir -Force | Out-Null
    }
    Write-Info "解压到 $portDir …"
    try {
        Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction Stop
        [System.IO.Compression.ZipFile]::ExtractToDirectory($target, $portDir, $true)
        Write-Ok "解压完成"
    } catch {
        Write-Err "解压失败：$($_.Exception.Message)"
        exit 1
    }
    $userPath = [Environment]::GetEnvironmentVariable('PATH', 'User')
    if ($userPath -and ($userPath -split ';' -notcontains $portDir)) {
        [Environment]::SetEnvironmentVariable('PATH', ($userPath.TrimEnd(';') + ';' + $portDir), 'User')
        Write-Ok "已加入用户 PATH"
    }
    $env:PATH = "$portDir;$env:PATH"
} else {
    # ---- 正常安装（Inno Setup 静默参数，与官方 install.ps1 一致）----
    Write-Info "静默安装中（可能需要 1-3 分钟）…"
    $instArgs = @('/VERYSILENT', '/NORESTART', '/SUPPRESSMSGBOXES')
    try {
        $p = Start-Process -FilePath $target -ArgumentList $instArgs -Wait -PassThru
        Write-Info "安装程序退出码：$($p.ExitCode)"
    } catch {
        Write-Err "启动安装程序失败：$($_.Exception.Message)"
    }
}

# --- 收尾：找 ollama.exe 并刷新 PATH ---
$ollama = Find-Ollama
if (-not $ollama) {
    $portDir = Join-Path $env:LOCALAPPDATA 'Programs\Ollama'
    if (Test-Path -LiteralPath (Join-Path $portDir 'ollama.exe')) {
        $ollama = Join-Path $portDir 'ollama.exe'
        $env:PATH = "$portDir;$env:PATH"
    }
}

if (-not $ollama) {
    Write-Err "安装后仍找不到 ollama.exe"
    Write-Info "请【关掉所有 PowerShell 窗口重开一个】再运行本脚本，或直接运行："
    Write-Info "  setup-ollama-local.ps1"
    exit 1
}
Write-Ok "安装成功：$ollama"
try { Write-Info ("版本：" + ((& ollama --version 2>$null) -join ' ')) } catch { }

# ---------------------------------------------------------------------------
if (-not $SkipConfigure) {
    Write-Step "接着跑配置（核显环境变量 / 启动器 / 拉模型）"
    & (Join-Path $PSScriptRoot 'setup-ollama-local.ps1')
}

Write-Host ""
Write-Host "  安装流程结束。" -ForegroundColor Green
Write-Host ""
Write-Host "  下一步：" -ForegroundColor White
Write-Host "    1) 挖天禧自带模型（模型零下载）：" -ForegroundColor Gray
Write-Host "       .\identify-local-models\identify-local-models.ps1 -Register" -ForegroundColor DarkGray
Write-Host "    2) 接本地记忆库（不需要外网）：" -ForegroundColor Gray
Write-Host "       .\memory-bank\setup-memory.ps1 -SkipEmbedPull" -ForegroundColor DarkGray
Write-Host "    3) dsh 后台常驻：" -ForegroundColor Gray
Write-Host "       .\start-dsh-background.ps1" -ForegroundColor DarkGray
Write-Host ""

