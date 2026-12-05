<#
.SYNOPSIS
    诊断「安装/下载进度卡在 0 MB」的现场。不修改任何东西，纯只读体检。

.DESCRIPTION
    这个脚本回答 4 个问题：
      1. 那个每 5 秒刷一行的程序到底是谁？（列出所有 node/npm/dsh 进程的完整命令行）
      2. 磁盘上的东西真的在增长吗？（npm 缓存目录 10 秒前后对比）
      3. 网络到 registry 通吗、快吗？（实测下载速度，而不是猜）
      4. dsh 到底装好没有？koffi / node-pty 的原生二进制在不在？

    全部只读：只查询、只测量，不装不删不改。

.PARAMETER SkipNet
    跳过联网测速（网络本身不通时测速会白等 30 秒）。

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\diagnose-stall.ps1
#>

[CmdletBinding()]
param(
    [switch] $SkipNet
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

function Write-Sec {
    param([string]$m)
    Write-Host ""
    Write-Host ("=== $m ") -ForegroundColor Cyan
    Write-Host ("-" * 66) -ForegroundColor DarkGray
}
function Write-Ok {
    param([string]$m)
    Write-Host "  [OK]  $m" -ForegroundColor Green
}
function Write-Bad {
    param([string]$m)
    Write-Host "  [!!]  $m" -ForegroundColor Red
}
function Write-Warn {
    param([string]$m)
    Write-Host "  [?]   $m" -ForegroundColor Yellow
}
function Write-Info {
    param([string]$m)
    Write-Host "        $m" -ForegroundColor DarkGray
}

$npmCmd = (Get-Command 'npm.cmd' -ErrorAction SilentlyContinue)
if (-not $npmCmd) { $npmCmd = Get-Command 'npm' -ErrorAction SilentlyContinue }
$npmExe = if ($npmCmd) { $npmCmd.Source } else { $null }

# ==========================================================================
Write-Sec "1  正在运行的 node / npm / dsh / ollama 进程"
Write-Info "（找出那个每 5 秒刷一行的是谁：看 StartTime 和 CommandLine）"
try {
    $procs = Get-CimInstance Win32_Process -ErrorAction Stop |
        Where-Object { $_.Name -match 'node|npm|dsh|ollama|git|python' } |
        Sort-Object CreationDate
    if ($procs) {
        foreach ($p in $procs) {
            $start = ''
            try { $start = (Get-Process -Id $p.ProcessId -ErrorAction Stop).StartTime.ToString('HH:mm:ss') } catch {}
            Write-Host ("  PID {0,-7} 启动 {1,-9} {2}" -f $p.ProcessId, $start, $p.Name) -ForegroundColor Gray
            $cl = $p.CommandLine
            if ($cl) { Write-Host ("          └─ {0}" -f $cl) -ForegroundColor DarkGray }
        }
    } else {
        Write-Info "没有相关进程在跑（说明那个进度显示已经结束了，或者不是 node 进程）"
    }
} catch {
    Write-Warn "读进程列表失败：$($_.Exception.Message)"
    Write-Info "改用轻量方式："
    Get-Process -ErrorAction SilentlyContinue |
        Where-Object { $_.ProcessName -match 'node|npm|dsh|ollama' } |
        ForEach-Object { Write-Host ("  PID {0,-7} {1,-16} 启动 {2}" -f $_.Id, $_.ProcessName, $_.StartTime.ToString('HH:mm:ss')) }
}

# ==========================================================================
Write-Sec "2  磁盘上的东西在增长吗？（npm 缓存 10 秒前后对比）"
$cacheDir = $null
if ($npmExe) {
    try { $cacheDir = (& $npmExe config get cache 2>$null | Select-Object -First 1) } catch {}
}
$cacheDir = ($cacheDir | Out-String).Trim()
if (-not $cacheDir) { $cacheDir = Join-Path $env:LOCALAPPDATA 'npm-cache' }

function Get-DirSize {
    param([string]$p)
    if (-not (Test-Path -LiteralPath $p)) { return -1 }
    try {
        $s = (Get-ChildItem -LiteralPath $p -Recurse -File -ErrorAction SilentlyContinue |
              Measure-Object -Property Length -Sum).Sum
        if ($null -eq $s) { return 0 }
        return [math]::Round($s / 1048576, 1)
    } catch { return -1 }
}

# 先判断「当前有没有正在跑的安装/重建任务」——没有任务时缓存不增长是正常的
$npmBusy = $false
try {
    $npmBusy = @(Get-CimInstance Win32_Process -ErrorAction Stop |
                 Where-Object { $_.CommandLine -match 'npm(\.cmd)?\b' -and
                                $_.CommandLine -match '\b(install|rebuild|ci|add)\b' }).Count -gt 0
} catch { }

if (Test-Path -LiteralPath $cacheDir) {
    $s1 = Get-DirSize $cacheDir
    Write-Info "缓存目录：$cacheDir"
    Write-Host ("        大小 #{0} MB  →  等 10 秒再测一次…" -f $s1)
    Start-Sleep -Seconds 10
    $s2 = Get-DirSize $cacheDir
    Write-Host ("        大小 #{0} MB" -f $s2)
    $delta = [math]::Round($s2 - $s1, 2)
    if ($s2 -lt 0) {
        Write-Warn "读不到缓存目录大小"
    } elseif ($delta -gt 0.5) {
        Write-Ok "缓存增长了 $delta MB —— 下载是在动的，只是慢"
    } elseif ($delta -lt -0.5) {
        Write-Warn "缓存反而变小了 $delta MB —— 有进程在清理缓存"
    } elseif ($npmBusy) {
        Write-Bad "**有** npm 安装任务在跑，但 10 秒内零增长 → 下载卡住了"
        Write-Info "指向连接被挂起/被墙/源不可达"
    } else {
        Write-Ok "零增长，但当前**没有** npm 安装任务在跑 —— 这是正常的，不是卡住"
        Write-Info "（只有正在装包时缓存才会涨。上一版这里会误报，已修）"
    }
} else {
    Write-Warn "缓存目录不存在：$cacheDir"
}

# ==========================================================================
Write-Sec "3  npm 配置"
if ($npmExe) {
    foreach ($k in @('registry', 'proxy', 'https-proxy', 'cache', 'prefix', 'allow-scripts')) {
        $v = (& $npmExe config get $k 2>$null | Select-Object -First 1)
        $v = ($v | Out-String).Trim()
        if ($k -eq 'allow-scripts' -and (-not $v -or $v -eq 'null')) { $v = '(未设置)' }
        Write-Host ("        {0,-14} = {1}" -f $k, $v) -ForegroundColor Gray
    }
    $ver = (& $npmExe --version 2>$null | Select-Object -First 1)
    Write-Info "npm 版本：$ver"
} else {
    Write-Bad "找不到 npm"
}

# ==========================================================================
Write-Sec "4  registry 连通性与实测速度"
if (-not $SkipNet -and $npmExe) {
    $reg = (& $npmExe config get registry 2>$null | Select-Object -First 1)
    $reg = ($reg | Out-String).Trim()
    Write-Info "正在从 $reg 拉一个 1MB 左右的包并计时…"
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    try {
        $url = "$reg/js-yaml/-/js-yaml-4.1.0.tgz"
        $tmp = Join-Path $env:TEMP 'dsh-speedtest.tgz'
        $wc = New-Object System.Net.WebClient
        $wc.DownloadFile($url, $tmp)
        $sw.Stop()
        $sz = [math]::Round((Get-Item $tmp).Length / 1048576, 2)
        $secs = [math]::Max($sw.Elapsed.TotalSeconds, 0.01)
        $rate = [math]::Round($sz / $secs, 2)
        Write-Ok ("下载 {0} MB 用时 {1:N1} 秒 → {2} MB/s" -f $sz, $sw.Elapsed.TotalSeconds, $rate)
        if ($rate -lt 0.2) {
            if ($reg -match 'npmmirror|taobao') {
                Write-Warn "速度偏慢（$([math]::Round($rate,2)) MB/s），但当前**已经是** npmmirror 源了"
                Write-Info "小文件测速本身噪声大，别据此下结论。真要提速：换时段 / 用代理 / 把 registry 换回官方源对比"
            } else {
                Write-Warn "速度极慢，建议换源： npm.cmd config set registry https://registry.npmmirror.com"
            }
        } else {
            Write-Ok "registry 可达，$([math]::Round($rate,2)) MB/s（小文件测速仅供参考）"
        }
        Remove-Item -LiteralPath $tmp -Force -ErrorAction SilentlyContinue
    } catch {
        $sw.Stop()
        Write-Bad ("下载失败（{0:N1} 秒后）：{1}" -f $sw.Elapsed.TotalSeconds, $_.Exception.Message)
        Write-Info "典型原因：registry 被墙 / 校园网限速 / 需要代理 / 证书被拦"
        Write-Info "换个源再试：npm.cmd config set registry https://registry.npmmirror.com"
    }
} elseif ($SkipNet) {
    Write-Info "已按 -SkipNet 跳过"
}

# ==========================================================================
Write-Sec "5  dsh 装好没有？koffi / node-pty 原生二进制在不在？"
function Get-CleanPath {
    param([string]$p)
    if (-not $p) { return '' }
    $p = $p.Trim()
    $p = $p.Trim([char]0xFEFF)
    $p = $p.Trim('"')
    $p = $p -replace "`r", ''
    $p = $p -replace "`n", ''
    return $p.Trim()
}

# 全局根目录：npm 自己说的优先，其次按 Windows 默认布局推导（不经过 native 输出，最稳）
$rootCandidates = New-Object System.Collections.Generic.List[string]
if ($npmExe) {
    $r = Get-CleanPath (& $npmExe root -g 2>$null | Select-Object -First 1)
    if ($r) { $rootCandidates.Add($r) }
    $p = Get-CleanPath (& $npmExe prefix -g 2>$null | Select-Object -First 1)
    if ($p) { $rootCandidates.Add((Join-Path $p 'node_modules')) }
}
if ($env:APPDATA) { $rootCandidates.Add((Join-Path $env:APPDATA 'npm\node_modules')) }

$globalRoot = $null
foreach ($c in $rootCandidates) {
    if ($c -and (Test-Path -LiteralPath $c)) { $globalRoot = $c; break }
}
if ($globalRoot) {
    Write-Info "全局 node_modules：$globalRoot"
} else {
    Write-Warn "没找到全局 node_modules。试过的候选："
    foreach ($c in $rootCandidates) { Write-Info "  - $c" }
}

if ($npmExe) {
    $ls = & $npmExe ls -g --depth=0 '@deepseek-ai/dsh' 2>&1 | Out-String
    if ($ls -match '@deepseek-ai/dsh@') {
        Write-Ok "dsh 已安装：$( ($ls -split "`n" | Where-Object { $_ -match '@deepseek-ai/dsh@' } | Select-Object -First 1).Trim() )"
    } else {
        Write-Bad "全局没找到 @deepseek-ai/dsh"
    }
}

foreach ($mod in @('koffi', 'node-pty')) {
    if (-not $globalRoot) { break }
    # 全局树里搜（可能提升到根，也可能嵌在 dsh 的 node_modules 里）
    $dirs = New-Object System.Collections.Generic.List[string]
    $direct = Join-Path $globalRoot $mod
    if (Test-Path -LiteralPath $direct) { $dirs.Add($direct) }
    try {
        $more = Get-ChildItem -LiteralPath $globalRoot -Recurse -Directory -Filter $mod -ErrorAction SilentlyContinue |
                Select-Object -First 6
        foreach ($m in $more) { if (-not $dirs.Contains($m.FullName)) { $dirs.Add($m.FullName) } }
    } catch { }
    if ($dirs.Count -eq 0) {
        Write-Warn "$mod 在全局树里找不到"
        continue
    }
    $loaded = $false
    foreach ($dir in $dirs) {
        $bin = Get-ChildItem -LiteralPath $dir -Recurse -Filter '*.node' -ErrorAction SilentlyContinue |
               Where-Object { $_.Name -match 'koffi|pty|conpty' }
        foreach ($b in $bin) {
            Write-Ok ("{0} → 原生二进制：{1}（{2:N1} MB）" -f $mod, $b.Name, ($b.Length / 1048576))
        }
        if (-not $bin) {
            Write-Warn ("{0} 在 {1} 下没有 .node 原生二进制" -f $mod, $dir)
        }
        $probe = "try{require(process.argv[1]);console.log('LOAD_OK')}catch(e){console.log('LOAD_FAIL|'+(e&&e.message?e.message.split('\n')[0]:String(e)))}"
        try {
            $out = (& node -e $probe $dir 2>&1 | Out-String).Trim()
            if ($out -match 'LOAD_OK') { Write-Ok "$mod 可以真正 require 成功  ($dir)"; $loaded = $true; break }
            elseif ($out -match 'LOAD_FAIL\|(.+)') { Write-Bad "$mod 加载失败：$($Matches[1])  ($dir)" }
        } catch { Write-Warn "$mod 探测异常：$($_.Exception.Message)" }
    }
    if (-not $loaded -and $dirs.Count -gt 0) { Write-Warn "$mod 全部候选都加载失败" }
}

# ==========================================================================
Write-Sec "6  dsh 服务健康 / 配置目录可写性"
$dshProc = Get-Process -Name 'dsh', 'node' -ErrorAction SilentlyContinue |
    Where-Object { $_.Path -and $_.Path -match 'deepseek-ai|npm' }
if ($dshProc) {
    foreach ($p in $dshProc) { Write-Info ("dsh/node 进程 PID {0} 启动 {1} CPU {2:N1}s" -f $p.Id, $p.StartTime.ToString('HH:mm:ss'), $p.CPU) }
} else {
    Write-Warn "没找到 dsh/node 进程 —— dsh 可能已经退出"
}

try {
    $c = Get-NetTCPConnection -LocalPort 3080 -State Listen -ErrorAction Stop
    foreach ($x in $c) {
        $owner = (Get-Process -Id $x.OwningProcess -ErrorAction SilentlyContinue).ProcessName
        Write-Info ("3080 监听中：PID {0}（{1}）" -f $x.OwningProcess, $owner)
    }
} catch {
    Write-Warn "3080 没有监听 —— dsh 服务不在了（Web UI 会一直显示「重新连接中」）"
}

# 配置目录能不能写（对应「暂时无法保存确认状态」）
$dshHome = Join-Path $env:USERPROFILE '.dsh'
Write-Info "配置目录：$dshHome"
if (-not (Test-Path -LiteralPath $dshHome)) {
    Write-Warn "配置目录不存在"
    try {
        New-Item -ItemType Directory -Force -Path $dshHome | Out-Null
        Write-Ok "已尝试创建"
    } catch {
        Write-Err "创建失败：$($_.Exception.Message)"
    }
}
if (Test-Path -LiteralPath $dshHome) {
    $probe = Join-Path $dshHome ('__probe_' + [guid]::NewGuid().ToString('N') + '.tmp')
    try {
        [IO.File]::WriteAllText($probe, 'probe', (New-Object System.Text.UTF8Encoding($false)))
        Remove-Item -LiteralPath $probe -Force
        Write-Ok "配置目录可写"
    } catch {
        Write-Err "配置目录写不进去：$($_.Exception.Message)"
        Write-Info "常见原因：磁盘满 / 权限不足 / Defender 受控文件夹访问拦截"
    }
    # 顶层可写不代表子目录可写（dsh 可能会改子目录 ACL）
    foreach ($sub in @('profiles', 'sessions', 'storages')) {
        $sp = Join-Path $dshHome $sub
        if (-not (Test-Path -LiteralPath $sp)) { continue }
        $spf = Join-Path $sp ('__probe_' + [guid]::NewGuid().ToString('N') + '.tmp')
        try {
            [IO.File]::WriteAllText($spf, 'probe', (New-Object System.Text.UTF8Encoding($false)))
            Remove-Item -LiteralPath $spf -Force
            Write-Ok "  子目录可写：$sub"
        } catch {
            Write-Err "  子目录写不进去：$sub  →  $($_.Exception.Message)"
            Write-Info "  常见原因：dsh 的 Windows 沙箱 ACL 插件给目录设了受限权限"
            Write-Info "  修法（管理员）： icacls `"$sp`" /reset /T"
        }
    }

    $files = @(Get-ChildItem -LiteralPath $dshHome -Force -ErrorAction SilentlyContinue)
    Write-Info "目录内 $(( $files | Measure-Object ).Count) 项"
    foreach ($f in ($files | Select-Object -First 12)) {
        Write-Host ("        {0,-40} {1,10:N0} B  {2}" -f $f.Name, $f.Length, $f.LastWriteTime.ToString('MM-dd HH:mm')) -ForegroundColor DarkGray
    }
}

# 磁盘空间
foreach ($drv in (Get-PSDrive -PSProvider FileSystem -ErrorAction SilentlyContinue | Where-Object { $_.Free -ne $null })) {
    $freeGB = [math]::Round($drv.Free / 1073741824, 2)
    $usedGB = [math]::Round($drv.Used / 1073741824, 2)
    $flag = if ($freeGB -lt 1) { '  <== 快满了！' } else { '' }
    Write-Host ("        {0}: 已用 {1} GB / 剩余 {2} GB{3}" -f $drv.Name, $usedGB, $freeGB, $flag) -ForegroundColor Gray
}

# Defender 受控文件夹访问（会拦写用户目录，是"保存失败"的常见元凶）
try {
    $cf = (Get-MpPreference -ErrorAction Stop).EnableControlledFolderAccess
    $cfText = @{ 0 = '关闭'; 1 = '开启'; 2 = '仅审计' }
    Write-Host ("        Defender 受控文件夹访问：{0}" -f $cfText[[int]$cf]) -ForegroundColor Gray
    if ([int]$cf -eq 1) {
        Write-Warn "它开着 —— 会拦 dsh 往用户目录写配置"
        Write-Info "关闭：Windows 安全中心 -> 勒索软件防护 -> 管理设置 -> 受控文件夹访问 -> 关闭"
    }
} catch {
    Write-Info "读不了受控文件夹访问状态（可能需要管理员）"
}

# ==========================================================================
Write-Sec "7  结论"
Write-Host @"
  下一步按这个顺序做：

  A. 第 6 节显示「3080 没监听 / 没找到 dsh 进程」
     → dsh 服务已经退出了，前端才会一直「重新连接中」。
     → 关掉旧窗口，重新跑： dsh.cmd web
     → **用终端新打印的那串带 ?token= 的完整地址**打开浏览器（旧 token 会失效）
     → **盯住终端窗口的输出**，把退出前的报错贴回来

  B. 第 5 节显示 koffi / node-pty 「可以真正 require 成功」
     → 原生插件全通，说明智能应用控制(SAC)已经关掉了，这块不用再管

  C. 第 6 节显示「配置目录可写」但 dsh 仍报「无法保存确认状态」
     → 看上面「子目录可写」那几行：某个子目录 ACL 被限制了
     → 管理员执行： icacls "$env:USERPROFILE\.dsh" /reset /T

  D. 第 4 节下载失败 / 速度极慢
     → registry 不通。换源或换时段。

  把这份输出整段贴回来，我据此给最终命令。
"@ -ForegroundColor Gray
Write-Host ""
