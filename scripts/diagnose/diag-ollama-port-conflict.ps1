#Requires -Version 5.1
<#
    diag-ollama-port-conflict.ps1  ——  诊断「两个 Ollama 抢 11434 端口」

    现象
    ----
        %LOCALAPPDATA%\Ollama\server.log 里刷屏：
            Error: listen tcp 127.0.0.1:11434: bind: Only one usage of each socket address...
        整个文件上千行全是这一句，别的都没有，日志暴涨。

    这说明
    ------
        有【两个】 Ollama 实例在抢同一个端口：
          · 拿到端口的那个 —— 正常在服务
          · 没拿到的那个   —— 反复 bind 失败，每失败一次写一行日志，于是日志暴涨

    本脚本干什么
    ------------
        只读诊断，用【父进程链】把「谁把它拉起来的」查出来。
        为什么必须看父进程：两个程序进程名都叫 Ollama.exe，
        光看进程名 / 光看「命令行里有没有 serve」都分不出是谁拉起来的 ——
        桌面 App 拉起的 server，命令行里【也有】 serve。

        查完打印：
          1) 11434 现在归谁
          2) 所有 Ollama 进程（PID / 父 PID / 完整命令行 / 启动时间）
          3) 每个进程的父进程链（往上追 3 层）
          4) 启动源排查：计划任务 / Windows 服务 / Run 键 / 启动文件夹
             —— 注意：判断依据是【Action / PathName 的内容】，不是名字
          5) server.log 的增长情况 + 结论 + 该怎么修

    跑法
    ----
        powershell -ExecutionPolicy Bypass -File .\diag-ollama-port-conflict.ps1

        确认了要动手再关掉那个「没抢到端口」的进程（不会动持有端口的那个）：
        powershell -ExecutionPolicy Bypass -File .\diag-ollama-port-conflict.ps1 -Fix
#>

param(
    # 结束「没抢到端口」的那个多余进程（绝不动持有端口的那个）
    [switch] $Fix,
    # 只看日志，不用等采样
    [int] $SampleSeconds = 5,
    # 清空 server.log 里的历史垃圾行（冲突解决后清一次，日志不会自己消失）
    [switch] $ClearLog
)

[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$OutputEncoding = [System.Text.Encoding]::UTF8
$ErrorActionPreference = 'Continue'

$Port = 11434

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

# 取所有进程快照（一次拿全，后面靠 PID 关联）
$script:ProcMap = @{}
function Get-ProcSnapshot {
    $script:ProcMap = @{}
    if (-not (Has-Cmd 'Get-CimInstance')) {
        Write-Warn2 '没有 Get-CimInstance，拿不到父进程链（这一项测不成）'
        return $null
    }
    try {
        $all = @(Get-CimInstance -ClassName Win32_Process -ErrorAction Stop)
    } catch {
        Write-Warn2 ('读进程列表失败：' + $_.Exception.Message)
        return $null
    }
    foreach ($p in $all) {
        $script:ProcMap[[int]$p.ProcessId] = $p
    }
    return $all
}

function Get-ProcBrief([int]$procId) {
    if (-not $script:ProcMap.ContainsKey($procId)) { return $null }
    $p = $script:ProcMap[$procId]
    $cl = ''
    if ($p.CommandLine) { $cl = [string]$p.CommandLine }
    $nm = ''
    if ($p.Name) { $nm = [string]$p.Name }
    $ct = ''
    if ($p.CreationDate) { $ct = [string]$p.CreationDate }
    return @{ Pid = $pid; Ppid = [int]$p.ParentProcessId; Name = $nm; Cmd = $cl; Started = $ct }
}

# ===========================================================================
Write-Step '1/5  11434 端口现在归谁'

$listenerPids = @()
if (Has-Cmd 'Get-NetTCPConnection') {
    try {
        $conns = @(Get-NetTCPConnection -LocalPort $Port -ErrorAction Stop |
                   Where-Object { $_.State -eq 'Listen' })
        foreach ($c in $conns) { $listenerPids += [int]$c.OwningProcess }
    } catch {
        Write-Warn2 ('Get-NetTCPConnection 失败：' + $_.Exception.Message)
    }
}
if ($listenerPids.Count -eq 0) {
    # 回退：netstat -ano
    try {
        $ns = & netstat.exe -ano 2>$null
        foreach ($line in @($ns)) {
            $t = [string]$line
            if ($t -match ('^\s*TCP\s+\S*:' + $Port + '\s+\S+\s+LISTENING\s+(\d+)')) {
                $listenerPids += [int]$Matches[1]
            }
        }
    } catch { }
}
$listenerPids = @($listenerPids | Select-Object -Unique)

$all = Get-ProcSnapshot

if ($listenerPids.Count -eq 0) {
    Write-Bad ('端口 ' + $Port + ' 现在【没有人在监听】')
    Write-Info '也就是说：你现在用的 Ollama 服务没起来（或者正在反复重启）'
} else {
    foreach ($lp in $listenerPids) {
        $b = Get-ProcBrief $lp
        if ($b) {
            Write-Ok ('端口 ' + $Port + ' 由 PID ' + $lp + ' 持有：' + $b.Name)
            Write-Info ('   命令行：' + $b.Cmd)
            Write-Info ('   启动于：' + $b.Started)
        } else {
            Write-Ok ('端口 ' + $Port + ' 由 PID ' + $lp + ' 持有（进程已退出，查不到）')
        }
    }
}

# ===========================================================================
Write-Step '2/5  所有 Ollama 相关进程'

$ollamaProcs = @()
if ($all) {
    # 三个不同的 exe，别混：
    #   ollama app.exe    -> 桌面托盘 App（唯一会自更新的那个，也是抢端口的常见来源）
    #   ollama.exe        -> CLI / ollama serve
    #   llama-server.exe  -> 真正的推理服务器
    $ollamaProcs = @($all | Where-Object {
        ([string]$_.Name -match '(?i)^ollama') -or ([string]$_.Name -match '(?i)^llama-server')
    })
}
if ($ollamaProcs.Count -eq 0) {
    Write-Ok '当前没有任何 Ollama 进程'
} else {
    Write-Info ('找到 ' + $ollamaProcs.Count + ' 个：')
    foreach ($p in $ollamaProcs) {
        $b = Get-ProcBrief ([int]$p.ProcessId)
        $cl = ''
        $nm = [string]$p.Name
        if ($b) { $cl = $b.Cmd }
        $role = 'CLI / 其它'
        if ($nm -match '(?i)^ollama\s*app\.exe') { $role = '★ 桌面托盘 App（会自更新，也是抢端口的主犯）' }
        elseif ($nm -match '(?i)^llama-server') { $role = '推理服务器' }
        elseif ($cl -match '(?i)(^|\s)serve(\s|$)') { $role = 'ollama serve' }
        $holder = $false
        if ($listenerPids -contains [int]$p.ProcessId) { $holder = $true }
        $tag = '  '
        if ($holder) { $tag = '● ' }
        Write-Host ($tag + ('PID ' + [int]$p.ProcessId).PadRight(10) +
                    ('父PID ' + [int]$p.ParentProcessId).PadRight(10) +
                    $nm.PadRight(18)) -ForegroundColor White
        Write-Info ('      ' + $cl)
        Write-Info ('      角色：' + $role)
        if ($holder) { Write-Info ('      ↑ 这个是【持有端口】的那个，是正常的那个' ) }
    }
}

# ===========================================================================
Write-Step '3/5  父进程链（谁把它们拉起来的）'

if ($ollamaProcs.Count -gt 0) {
    foreach ($p in $ollamaProcs) {
        $pid0 = [int]$p.ProcessId
        Write-Host ''
        Write-Info ('--- PID ' + $pid0 + ' 的来路 ---') -ForegroundColor Cyan
        $cur = $pid0
        $depth = 0
        while ($cur -gt 0 -and $depth -lt 4) {
            $b = Get-ProcBrief $cur
            if (-not $b) {
                Write-Info ('  PID ' + $cur + '（已退出，查不到）')
                break
            }
            $indent = '  ' + ('    ' * $depth)
            Write-Host ($indent + ('PID ' + $b.Pid + '  ' + $b.Name)) -ForegroundColor White
            if ($b.Cmd) { Write-Info ($indent + '   ' + $b.Cmd) }
            if ($b.Ppid -eq 0 -or $b.Ppid -eq $cur) { break }
            $cur = $b.Ppid
            $depth++
        }
        Write-Info ''
        Write-Info '  ↑ 往上第 2 层（父的父）就是「谁在拉它」的答案'
    }
} else {
    Write-Info '没有进程可追'
}

# ===========================================================================
Write-Step '4/5  启动源排查（按【内容】查，不按名字查）'

$sources = @()

# --- 计划任务：看 Action，不看 TaskName ---
if (Has-Cmd 'Get-ScheduledTask') {
    try {
        $tasks = @(Get-ScheduledTask -ErrorAction Stop)
        foreach ($t in $tasks) {
            $actTxt = ''
            $trig = ''
            try {
                foreach ($a in @($t.Actions)) {
                    if ($a.Execute) { $actTxt = $actTxt + ' ' + [string]$a.Execute }
                    if ($a.Arguments) { $actTxt = $actTxt + ' ' + [string]$a.Arguments }
                }
            } catch { }
            try { $trig = (($t.Triggers | ForEach-Object { [string]$_.CimClass.CimClassName }) -join ',') } catch { }
            $nm = [string]$t.TaskName
            $pth = ''
            try { $pth = [string]$t.TaskPath } catch { }
            $hit = $false
            if ($nm -match '(?i)ollama') { $hit = $true }
            if ($actTxt -match '(?i)ollama') { $hit = $true }
            if ($actTxt -match '(?i)llama-server') { $hit = $true }
            if ($hit) {
                $sources += '计划任务：' + $pth + $nm
                Write-Warn2 ('计划任务：' + $pth + $nm + '   状态=' + $t.State)
                Write-Info ('   Action：' + $actTxt.Trim())
                Write-Info ('   触发器类型：' + $trig)
                try {
                    $sti = Get-ScheduledTaskInfo -TaskName $t.TaskName -TaskPath $pth -ErrorAction Stop
                    Write-Info ('   上次运行：' + $sti.LastRunTime + '   结果：' + $sti.LastTaskResult)
                } catch { }
            }
        }
    } catch {
        Write-Warn2 ('读计划任务失败：' + $_.Exception.Message)
    }
}

# --- Windows 服务：看 PathName ---
if (Has-Cmd 'Get-CimInstance') {
    try {
        $svcs = @(Get-CimInstance -ClassName Win32_Service -ErrorAction SilentlyContinue |
                  Where-Object { ([string]$_.Name -match '(?i)ollama') -or ([string]$_.PathName -match '(?i)ollama') -or ([string]$_.PathName -match '(?i)llama-server') })
        foreach ($s in $svcs) {
            $sources += '服务：' + [string]$s.Name
            Write-Warn2 ('Windows 服务：' + [string]$s.Name + '   状态=' + [string]$s.State + '   启动=' + [string]$s.StartMode)
            Write-Info ('   路径：' + [string]$s.PathName)
        }
    } catch { }
}

# --- Run 键 ---
foreach ($rk in @('HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run',
                   'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run')) {
    if (-not (Test-Path -LiteralPath $rk)) { continue }
    try {
        $rp = Get-ItemProperty -LiteralPath $rk -ErrorAction Stop
        foreach ($n in @($rp.PSObject.Properties.Name)) {
            if ($n -like 'PS*') { continue }
            $v = [string]$rp.$n
            if ($v -match '(?i)ollama') {
                $sources += 'Run 键：' + $rk + ' :: ' + $n
                Write-Warn2 ('注册表自启：' + $rk + ' :: ' + $n)
                Write-Info ('   值：' + $v)
            }
        }
    } catch { }
}

# --- 启动文件夹：看文件内容 ---
$startup = [Environment]::GetFolderPath('Startup')
if ($startup -and (Test-Path -LiteralPath $startup)) {
    try {
        foreach ($f in @(Get-ChildItem -LiteralPath $startup -File -ErrorAction SilentlyContinue)) {
            $isO = $false
            if ($f.Name -match '(?i)ollama') { $isO = $true }
            $detail = ''
            if ($f.Extension -match '(?i)^[.](cmd|bat|vbs|lnk)$') {
                if ($f.Extension -match '(?i)^[.]lnk$') {
                    try {
                        $sh = New-Object -ComObject WScript.Shell
                        $sc = $sh.CreateShortcut($f.FullName)
                        $detail = [string]$sc.TargetPath + ' ' + [string]$sc.Arguments
                        if ($detail -match '(?i)ollama') { $isO = $true }
                    } catch { $detail = '(读不出目标)' }
                } else {
                    try {
                        $txt = Get-Content -LiteralPath $f.FullName -Raw -Encoding UTF8 -ErrorAction SilentlyContinue
                        if ($txt -match '(?i)ollama') { $isO = $true }
                        $detail = '内容提到 ollama'
                    } catch { }
                }
            }
            if ($isO) {
                $sources += '启动文件夹：' + $f.FullName
                Write-Warn2 ('启动文件夹：' + $f.Name)
                Write-Info ('   ' + $detail)
                Write-Info ('   路径：' + $f.FullName)
            }
        }
    } catch { }
}

if ($sources.Count -eq 0) {
    Write-Ok '没找到任何指向 Ollama 的计划任务 / 服务 / Run 键 / 启动项'
    Write-Info '那多半是【手动打开过】桌面 App，它会自己拉起一个 server'
}

# ===========================================================================
Write-Step '5/5  server.log 的增长情况'

$logPath = $null
$lad = $env:LOCALAPPDATA
if ($lad) { $logPath = Join-Path (Join-Path $lad 'Ollama') 'server.log' }

if (-not $logPath -or -not (Test-Path -LiteralPath $logPath)) {
    Write-Info '没找到 server.log（桌面 App 没写过日志？）'
} else {
    $fi1 = Get-Item -LiteralPath $logPath
    $sz1 = $fi1.Length
    $mt1 = $fi1.LastWriteTime

    $bindCount = 0
    $totalLines = 0
    try {
        $lines = @(Get-Content -LiteralPath $logPath -Encoding UTF8 -ErrorAction SilentlyContinue)
        $totalLines = $lines.Count
        foreach ($l in $lines) {
            if ([string]$l -match 'bind: Only one usage') { $bindCount++ }
        }
    } catch { }

    Write-Info ('日志路径：' + $logPath)
    Write-Info ('大小：' + [math]::Round($sz1 / 1024, 1) + ' KB    行数：' + $totalLines +
                '    其中端口冲突行：' + $bindCount)
    Write-Info ('最后修改：' + $mt1)

    if ($SampleSeconds -gt 0) {
        Start-Sleep -Seconds $SampleSeconds
        try {
            $fi2 = Get-Item -LiteralPath $logPath
            $delta = $fi2.Length - $sz1
            Write-Host ''
            if ($delta -gt 0) {
                Write-Bad ('还在涨：' + $SampleSeconds + ' 秒内又长了 ' +
                           [math]::Round($delta / 1024, 1) + ' KB')
                Write-Info '说明【此刻】仍有两个实例在抢端口'
            } else {
                Write-Ok ('这 ' + $SampleSeconds + ' 秒没再涨 —— 冲突已经停了')
                Write-Info '（但日志里已经有的那些行不会自己消失）'
            }
        } catch { }
    }

    if ($bindCount -gt 0 -and $bindCount -ge ($totalLines * 0.9)) {
        Write-Host ''
        Write-Bad ('这个日志里 ' + [math]::Round(($bindCount * 100.0) / $totalLines, 1) +
                   '% 的行都是端口冲突 —— 它【不是】别的故障，就是两个实例抢端口')
    }

    if ($ClearLog) {
        Write-Host ''
        try {
            # 用 FileShare.ReadWrite 打开 —— Ollama 用 Go 的 os.OpenFile 写的，
            # 默认就允许共享写，所以不用停服务也能截断。
            $fs = [System.IO.File]::Open($logPath,
                    [System.IO.FileMode]::Open,
                    [System.IO.FileAccess]::Write,
                    [System.IO.FileShare]::ReadWrite)
            try { $fs.SetLength(0) } finally { $fs.Dispose() }
            Write-Ok ('已清空 ' + $logPath + '（原来 ' + [math]::Round($sz1 / 1024, 1) + ' KB）')
        } catch {
            Write-Bad ('清空失败（可能文件被独占占用，先停掉 Ollama 再试）：' + $_.Exception.Message)
        }
    }
}

# ===========================================================================
# 结论 + 修复
# ===========================================================================
Write-Step '结论与处理'

$losers = @()
foreach ($p in $ollamaProcs) {
    $pp = [int]$p.ProcessId
    if ($listenerPids -contains $pp) { continue }
    # 拿不到端口的那个：命令行里带 serve 或者是托盘 App
    $losers += $pp
}

if ($ollamaProcs.Count -le 1) {
    Write-Ok '当前没有多实例冲突'
} elseif ($losers.Count -gt 0) {
    Write-Warn2 ('有 ' + $losers.Count + ' 个进程【没抢到端口】（它们在反复重试、刷日志）：')
    foreach ($lp in $losers) {
        $b = Get-ProcBrief $lp
        if ($b) { Write-Host ('         PID ' + $lp + '  父PID ' + $b.Ppid + '  ' + $b.Name) -ForegroundColor White }
    }
    Write-Host ''
    Write-Done '立刻缓解（只结束没抢到端口的，不会动在服务那个）：'
    foreach ($lp in $losers) {
        Write-Info ('    Stop-Process -Id ' + $lp + ' -Force')
    }
    Write-Info '（或者直接右键退出那个 Ollama 桌面 App 的托盘图标 —— 窗口关掉不算退出，要从托盘图标右键「Quit」）'
    Write-Host ''
    Write-Done '根治：找到「谁把它拉起来的」（第 3 段父进程链 / 第 4 段启动源），把那个源头关掉'
    Write-Info '常见三种：'
    Write-Info '  a) 桌面 App 被人手动打开过 -> 它会自己拉 server；从托盘右键「Quit」即可'
    Write-Info '  b) 联想商店/管家装的计划任务 -> Disable-ScheduledTask 禁用它'
    Write-Info '  c) 官方安装器留的 Startup 快捷方式 -> 删掉它（你的 VBS 自启已经够用了）'
} else {
    Write-Warn2 '进程数大于监听数，但没能算出多余的 PID —— 把上面第 2、3 段截图给我'
}

Write-Host ''
Write-Info '你的 start-ollama-gpu.cmd 开头本来就有 taskkill /F /IM ollama.exe，'
Write-Info '所以开机时它会清掉所有 ollama.exe 再起自己的 —— 开机自启本身【不会】打架。'
Write-Info '出问题的是：【开机之后】又有别的东西把 Ollama 拉起来了。'

if ($Fix) {
    Write-Host ''
    Write-Step 'FIX  结束没抢到端口的进程'
    if ($losers.Count -eq 0) {
        Write-Info '没有需要结束的进程'
    } else {
        foreach ($lp in $losers) {
            try {
                Stop-Process -Id $lp -Force -ErrorAction Stop
                Write-Ok ('已结束 PID ' + $lp)
            } catch {
                Write-Bad ('结束失败 PID ' + $lp + ' -> ' + $_.Exception.Message)
            }
        }
        Write-Info '已持有的 11434 服务【没有被动过】'
        Write-Info '下一步：跑 check-after-upgrade.ps1 确认上下文窗口等没被动'
    }
}
