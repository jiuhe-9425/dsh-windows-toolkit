#Requires -Version 5.1
<#
    fix-ollama-dual-instance.ps1  ——  封死「Ollama 桌面托盘 App」的自启，消除 11434 端口争抢

    问题
    ----
        %LOCALAPPDATA%\Ollama\server.log 刷屏：
            Error: listen tcp 127.0.0.1:11434: bind: Only one usage of each socket address...
        因为有两个实例在抢端口：
          · 你的 ollama serve（start-ollama-gpu.cmd 起的）—— 正常服务
          · 桌面托盘 App 拉起来的 server —— 抢不到，每失败一次写一行

    为什么会自己冒出来
    ------------------
        官方安装器（app/ollama.iss）的 [Run] 段注册了一项开机自启：
            cmd /C set PATH={app};%PATH% & ""{app}\ollama app.exe""
        并且在 {userstartup}\Ollama.lnk 放了个快捷方式。

        之前的 fix-ollama-autostart.ps1 把 Startup 那个快捷方式删掉了（文件名匹配），
        但【Run 键那一项没删掉】—— 它的值含 "Ollama" 却不含 "start-ollama"，
        老脚本的清理条件匹配不上。于是每次开机它都把托盘 App 拉起来。

    本脚本做什么
    ------------
        默认**只报告**（DryRun）。加 -Apply 才动手。

        它把自启源分成两类，只动第一类：
            【官方托盘自启】  值/目标里含 "ollama app.exe"  -> 删（可 -Restore 恢复）
            【你自己的自启】   start-ollama-gpu.cmd / ollama.exe serve -> 保留，只报告

        另外：
          · -Apply 会把要删的东西先【备份】到 %LOCALAPPDATA%\dsh-toolkit\ollama-autostart-backup\
          · 默认结束当前在跑的托盘 App（-KeepTrayApp 可保留）
          · 【不删 ollama app.exe 文件本身】—— 官方升级安装器还要用它
          · -Restore <备份目录> 可以把删掉的自启项原样恢复

    跑法
    ----
        powershell -ExecutionPolicy Bypass -File .\fix-ollama-dual-instance.ps1
        powershell -ExecutionPolicy Bypass -File .\fix-ollama-dual-instance.ps1 -Apply
        powershell -ExecutionPolicy Bypass -File .\fix-ollama-dual-instance.ps1 -Restore "<备份目录>"
#>

param(
    # 真正执行清理（不加只报告）
    [switch] $Apply,
    # 保留当前在跑的桌面托盘 App（默认会结束它）
    [switch] $KeepTrayApp,
    # 从备份目录恢复被删掉的自启项
    [string] $Restore = '',
    # 备份目录（留空 = %LOCALAPPDATA%\dsh-toolkit\ollama-autostart-backup\<时间戳>）
    [string] $BackupDir = ''
)

[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$OutputEncoding = [System.Text.Encoding]::UTF8
$ErrorActionPreference = 'Continue'

function Write-Step([string]$t) {
    Write-Host ''
    Write-Host ("=== " + $t + " ") -ForegroundColor Cyan -NoNewline
    Write-Host ('-' * 62) -ForegroundColor DarkCyan
}
function Write-Ok([string]$t)    { Write-Host ("  [OK]   " + $t) -ForegroundColor Green }
function Write-Bad([string]$t)   { Write-Host ("  [X]    " + $t) -ForegroundColor Red }
function Write-Warn2([string]$t) { Write-Host ("  [!]    " + $t) -ForegroundColor Yellow }
function Write-Info([string]$t)  { Write-Host ("         " + $t) -ForegroundColor Gray }
function Write-Done([string]$t)  { Write-Host ("  [做]   " + $t) -ForegroundColor Magenta }

function Has-Cmd([string]$n) {
    $c = Get-Command $n -ErrorAction SilentlyContinue
    if ($c) { return $true }
    return $false
}

# 判断「官方托盘 App」的特征：命令行/目标里带 "ollama app.exe"
function Is-TrayApp([string]$s) {
    if (-not $s) { return $false }
    if ($s -match '(?i)ollama\s+app\.exe') { return $true }
    return $false
}

# ===========================================================================
# 恢复模式
# ===========================================================================
if ($Restore) {
    Write-Step '从备份恢复'
    $rFile = Join-Path $Restore 'run-items.txt'
    $lnkDir = Join-Path $Restore 'startup-lnk'
    $restoreCount = 0
    if (Test-Path -LiteralPath $rFile) {
        try {
            $lines = @(Get-Content -LiteralPath $rFile -Encoding UTF8 -ErrorAction Stop)
            foreach ($line in $lines) {
                if (-not $line) { continue }
                $parts = $line -split "`t", 3
                if ($parts.Count -lt 3) { continue }
                $rk = $parts[0]
                $nm = $parts[1]
                $val = $parts[2]
                try {
                    Set-ItemProperty -LiteralPath $rk -Name $nm -Value $val -ErrorAction Stop
                    Write-Ok ('已恢复注册表项：' + $rk + ' :: ' + $nm)
                    $restoreCount++
                } catch {
                    Write-Bad ('恢复失败：' + $nm + ' -> ' + $_.Exception.Message)
                }
            }
        } catch {
            Write-Bad ('读备份文件失败：' + $_.Exception.Message)
        }
    } else {
        Write-Warn2 ('备份目录里没有 run-items.txt：' + $rFile)
    }
    if (Test-Path -LiteralPath $lnkDir) {
        try {
            $startup = [Environment]::GetFolderPath('Startup')
            foreach ($f in @(Get-ChildItem -LiteralPath $lnkDir -File -ErrorAction SilentlyContinue)) {
                Copy-Item -LiteralPath $f.FullName -Destination $startup -Force -ErrorAction Stop
                Write-Ok ('已恢复快捷方式：' + $f.Name)
                $restoreCount++
            }
        } catch {
            Write-Bad ('恢复快捷方式失败：' + $_.Exception.Message)
        }
    }
    Write-Host ''
    if ($restoreCount -gt 0) {
        Write-Ok ('恢复完成，共 ' + $restoreCount + ' 项')
    } else {
        Write-Warn2 '没有恢复任何东西（备份目录是不是不对？）'
    }
    exit 0
}

# ===========================================================================
Write-Step '1/4  当前进程与端口'

$script:ProcMap = @{}
if (Has-Cmd 'Get-CimInstance') {
    try {
        foreach ($p in @(Get-CimInstance -ClassName Win32_Process -ErrorAction Stop)) {
            $script:ProcMap[[int]$p.ProcessId] = $p
        }
    } catch {
        Write-Warn2 ('读进程列表失败：' + $_.Exception.Message)
    }
}

$listenerPids = @()
if (Has-Cmd 'Get-NetTCPConnection') {
    try {
        foreach ($c in @(Get-NetTCPConnection -LocalPort 11434 -State Listen -ErrorAction Stop)) {
            $listenerPids += [int]$c.OwningProcess
        }
    } catch { }
}
$listenerPids = @($listenerPids | Select-Object -Unique)

$trayPids = @()
if ($script:ProcMap.Count -gt 0) {
    foreach ($k in $script:ProcMap.Keys) {
        $p = $script:ProcMap[$k]
        $nm = ''
        if ($p.Name) { $nm = [string]$p.Name }
        if ($nm -match '(?i)^ollama\s+app\.exe') { $trayPids += $k }
    }
}

if ($trayPids.Count -eq 0) {
    Write-Ok '当前没有桌面托盘 App 在跑'
} else {
    foreach ($tp in $trayPids) {
        $p = $script:ProcMap[$tp]
        Write-Bad ('桌面托盘 App 在跑：PID ' + $tp + '   父PID ' + [int]$p.ParentProcessId)
        $cur = [int]$p.ParentProcessId
        $depth = 0
        while ($cur -gt 0 -and $depth -lt 3) {
            if (-not $script:ProcMap.ContainsKey($cur)) { break }
            $pp = $script:ProcMap[$cur]
            $pn = ''
            if ($pp.Name) { $pn = [string]$pp.Name }
            $pc = ''
            if ($pp.CommandLine) { $pc = [string]$pp.CommandLine }
            Write-Info ('   ← 父进程 PID ' + $cur + '  ' + $pn)
            if ($pc) { Write-Info ('      ' + $pc) }
            $cur = [int]$pp.ParentProcessId
            $depth++
        }
    }
}
if ($listenerPids.Count -gt 0) {
    foreach ($lp in $listenerPids) {
        $pn = ''
        if ($script:ProcMap.ContainsKey($lp)) {
            $pp = $script:ProcMap[$lp]
            if ($pp.Name) { $pn = [string]$pp.Name }
        }
        Write-Ok ('端口 11434 由 PID ' + $lp + ' 持有（' + $pn + '）—— 你的服务，别动')
    }
} else {
    Write-Warn2 '端口 11434 现在没有人在监听'
}

# ===========================================================================
Write-Step '2/4  找所有自启源'

$script:TraySources = @()
$script:OwnSources = @()

foreach ($rk in @('HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run',
                   'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run')) {
    if (-not (Test-Path -LiteralPath $rk)) { continue }
    try {
        $rp = Get-ItemProperty -LiteralPath $rk -ErrorAction Stop
        foreach ($n in @($rp.PSObject.Properties.Name)) {
            if ($n -like 'PS*') { continue }
            $v = [string]$rp.$n
            if ($v -notmatch '(?i)ollama') { continue }
            $item = @{ Kind = 'RunKey'; Key = $rk; Name = $n; Value = $v; Detail = $v }
            if (Is-TrayApp $v) { $script:TraySources += $item } else { $script:OwnSources += $item }
        }
    } catch {
        Write-Warn2 ('读 ' + $rk + ' 失败：' + $_.Exception.Message)
    }
}

$startup = [Environment]::GetFolderPath('Startup')
if ($startup -and (Test-Path -LiteralPath $startup)) {
    try {
        $sh = $null
        foreach ($f in @(Get-ChildItem -LiteralPath $startup -File -ErrorAction SilentlyContinue)) {
            $target = ''
            if ($f.Extension -match '(?i)^[.]lnk$') {
                try {
                    if (-not $sh) { $sh = New-Object -ComObject WScript.Shell }
                    $sc = $sh.CreateShortcut($f.FullName)
                    $target = [string]$sc.TargetPath
                    if ($sc.Arguments) { $target = $target + ' ' + [string]$sc.Arguments }
                } catch { $target = '' }
            } else {
                try {
                    $txt = Get-Content -LiteralPath $f.FullName -Raw -Encoding UTF8 -ErrorAction SilentlyContinue
                    $target = [string]$txt
                } catch { }
            }
            if ($target -notmatch '(?i)ollama') { continue }
            $item = @{ Kind = 'StartupFile'; Key = $f.FullName; Name = $f.Name; Value = ''; Detail = $target }
            if (Is-TrayApp $target) { $script:TraySources += $item } else { $script:OwnSources += $item }
        }
    } catch {
        Write-Warn2 ('读启动目录失败：' + $_.Exception.Message)
    }
}

if (Has-Cmd 'Get-ScheduledTask') {
    try {
        foreach ($t in @(Get-ScheduledTask -ErrorAction Stop)) {
            $act = ''
            try {
                foreach ($a in @($t.Actions)) {
                    if ($a.Execute) { $act = $act + ' ' + [string]$a.Execute }
                    if ($a.Arguments) { $act = $act + ' ' + [string]$a.Arguments }
                }
            } catch { }
            if ($act -notmatch '(?i)ollama') { continue }
            $pth = ''
            try { $pth = [string]$t.TaskPath } catch { }
            $item = @{ Kind = 'Task'; Key = $pth + [string]$t.TaskName; Name = [string]$t.TaskName; Value = ''; Detail = $act.Trim(); TaskPath = $pth }
            if (Is-TrayApp $act) { $script:TraySources += $item } else { $script:OwnSources += $item }
        }
    } catch {
        Write-Warn2 ('读计划任务失败：' + $_.Exception.Message)
    }
}

if (Has-Cmd 'Get-CimInstance') {
    try {
        foreach ($s in @(Get-CimInstance -ClassName Win32_Service -ErrorAction SilentlyContinue |
                        Where-Object { ([string]$_.PathName -match '(?i)ollama') })) {
            Write-Info ('Windows 服务（只报告，不动）：' + [string]$s.Name + '  状态=' + [string]$s.State)
            Write-Info ('   路径：' + [string]$s.PathName)
        }
    } catch { }
}

Write-Host ''
if ($script:TraySources.Count -gt 0) {
    Write-Bad ('找到 ' + $script:TraySources.Count + ' 个【官方桌面托盘 App】的自启项 —— 它们每次开机都会把托盘 App 拉起来：')
    foreach ($s in $script:TraySources) {
        Write-Host ('         [' + $s.Kind + '] ' + $s.Key) -ForegroundColor Yellow
        Write-Info ('            ' + $s.Detail)
    }
} else {
    Write-Ok '没找到官方桌面托盘 App 的自启项'
}

if ($script:OwnSources.Count -gt 0) {
    Write-Host ''
    Write-Ok ('下面这 ' + $script:OwnSources.Count + ' 个是【你自己的】自启，本脚本【不会动】：')
    foreach ($s in $script:OwnSources) {
        Write-Host ('         [' + $s.Kind + '] ' + $s.Key) -ForegroundColor DarkGray
    }
}

# ===========================================================================
Write-Step '3/4  执行'

if (-not $Apply) {
    Write-Info '这是【只报告】模式，什么都没改。'
    Write-Info '确认无误后加 -Apply 执行：'
    Write-Info '    powershell -ExecutionPolicy Bypass -File .\fix-ollama-dual-instance.ps1 -Apply'
    exit 0
}

if ($script:TraySources.Count -eq 0 -and $trayPids.Count -eq 0) {
    Write-Ok '没有需要处理的东西'
    exit 0
}

if (-not $BackupDir) {
    $root = $env:LOCALAPPDATA
    if (-not $root) { $root = $env:USERPROFILE }
    $ts = (Get-Date).ToString('yyyyMMdd-HHmmss')
    $BackupDir = Join-Path (Join-Path (Join-Path $root 'dsh-toolkit') 'ollama-autostart-backup') $ts
}
if (-not (Test-Path -LiteralPath $BackupDir)) {
    New-Item -ItemType Directory -Path $BackupDir -Force | Out-Null
}
Write-Info ('备份目录：' + $BackupDir)

$runBackup = @()
foreach ($s in $script:TraySources) {
    if ($s.Kind -eq 'RunKey') {
        $runBackup += ($s.Key + "`t" + $s.Name + "`t" + $s.Value)
    }
}
if ($runBackup.Count -gt 0) {
    $bf = Join-Path $BackupDir 'run-items.txt'
    [System.IO.File]::WriteAllText($bf, (($runBackup -join "`r`n") + "`r`n"), (New-Object System.Text.UTF8Encoding($false)))
    Write-Ok ('已备份 ' + $runBackup.Count + ' 个注册表项 -> ' + $bf)
}
$lnkBackupDir = Join-Path $BackupDir 'startup-lnk'
foreach ($s in $script:TraySources) {
    if ($s.Kind -eq 'StartupFile' -and $s.Key -match '(?i)[.]lnk$') {
        try {
            if (-not (Test-Path -LiteralPath $lnkBackupDir)) {
                New-Item -ItemType Directory -Path $lnkBackupDir -Force | Out-Null
            }
            Copy-Item -LiteralPath $s.Key -Destination $lnkBackupDir -Force -ErrorAction Stop
            Write-Ok ('已备份快捷方式：' + $s.Name)
        } catch {
            Write-Warn2 ('备份快捷方式失败：' + $_.Exception.Message)
        }
    }
}

$removed = 0
foreach ($s in $script:TraySources) {
    if ($s.Kind -eq 'RunKey') {
        try {
            Remove-ItemProperty -LiteralPath $s.Key -Name $s.Name -ErrorAction Stop
            Write-Ok ('已删除注册表自启项：' + $s.Name)
            $removed++
        } catch {
            Write-Bad ('删除失败：' + $s.Name + ' -> ' + $_.Exception.Message)
        }
    } elseif ($s.Kind -eq 'StartupFile') {
        try {
            Remove-Item -LiteralPath $s.Key -Force -ErrorAction Stop
            Write-Ok ('已删除启动项：' + $s.Name)
            $removed++
        } catch {
            Write-Bad ('删除失败：' + $s.Name + ' -> ' + $_.Exception.Message)
        }
    } elseif ($s.Kind -eq 'Task') {
        try {
            Disable-ScheduledTask -TaskName $s.Name -TaskPath $s.TaskPath -ErrorAction Stop | Out-Null
            Write-Ok ('已禁用计划任务：' + $s.Name + '（禁用不是删除，随时可重新启用）')
            $removed++
        } catch {
            Write-Bad ('禁用计划任务失败：' + $s.Name + ' -> ' + $_.Exception.Message)
        }
    }
}
Write-Host ''
Write-Ok ('共处理 ' + $removed + ' 个官方托盘自启项')

if ($trayPids.Count -gt 0 -and -not $KeepTrayApp) {
    Write-Host ''
    foreach ($tp in $trayPids) {
        try {
            Stop-Process -Id $tp -Force -ErrorAction Stop
            Write-Ok ('已结束桌面托盘 App：PID ' + $tp)
        } catch {
            Write-Warn2 ('结束失败 PID ' + $tp + ' -> ' + $_.Exception.Message)
        }
    }
    Write-Info '持有 11434 的那个服务【没有被动过】'
}

# ===========================================================================
Write-Step '4/4  复核'

$stillTray = @()
foreach ($rk in @('HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run',
                   'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run')) {
    if (-not (Test-Path -LiteralPath $rk)) { continue }
    try {
        $rp = Get-ItemProperty -LiteralPath $rk -ErrorAction Stop
        foreach ($n in @($rp.PSObject.Properties.Name)) {
            if ($n -like 'PS*') { continue }
            $v = [string]$rp.$n
            if (Is-TrayApp $v) { $stillTray += ($rk + ' :: ' + $n) }
        }
    } catch { }
}
$startup2 = [Environment]::GetFolderPath('Startup')
if ($startup2 -and (Test-Path -LiteralPath $startup2)) {
    try {
        $sh = $null
        foreach ($f in @(Get-ChildItem -LiteralPath $startup2 -File -Filter '*.lnk' -ErrorAction SilentlyContinue)) {
            try {
                if (-not $sh) { $sh = New-Object -ComObject WScript.Shell }
                $sc = $sh.CreateShortcut($f.FullName)
                if (Is-TrayApp ([string]$sc.TargetPath)) { $stillTray += $f.FullName }
            } catch { }
        }
    } catch { }
}

if ($stillTray.Count -eq 0) {
    Write-Ok '复核通过：已经没有官方桌面托盘 App 的自启项了'
} else {
    Write-Warn2 ('还有 ' + $stillTray.Count + ' 个没清掉：')
    foreach ($s in $stillTray) { Write-Host ('         ' + $s) -ForegroundColor Yellow }
}

Write-Host ''
Write-Info '记住两点：'
Write-Info '  1) 桌面托盘 App 不要手动打开 —— 它一启动就会拉自己的 server 抢 11434'
Write-Info '     （你的 dsh 用的是 ollama serve，不需要那个 GUI）'
Write-Info '  2) ollama app.exe 文件本身【没有删】，官方升级安装器照常能用'
Write-Info ''
Write-Info '想恢复刚才删掉的：'
Write-Info ('    powershell -ExecutionPolicy Bypass -File .\fix-ollama-dual-instance.ps1 -Restore "' + $BackupDir + '"')
