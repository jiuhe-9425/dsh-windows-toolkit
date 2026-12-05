#Requires -Version 5.1
<#
    clear-store-pending.ps1  ——  清理「联想应用商店」里挂着的待更新安装包

    场景：
        联想应用商店自动更新 Ollama，下到 86% 被用户拦下。
        包还挂在商店后台的下载目录里 —— 看着烦，而且怕哪天误操作就给装上了。

    本脚本做四件事（默认**只读，不删任何东西**）：
        1) 扫磁盘，找出已经落地的 Ollama 安装包（半成品、全量包都算）
        2) 列出联想应用商店相关的进程 / 服务 / 计划任务（谁在推更新）
        3) 打印设置中心里该点的地方（脚本点不了 GUI，只能告诉你位置）
        4) 加 -Delete 才真的删找到的安装包（只删安装包，不碰已安装的程序）

    跑法：
        powershell -ExecutionPolicy Bypass -File .\clear-store-pending.ps1
        powershell -ExecutionPolicy Bypass -File .\clear-store-pending.ps1 -Delete
        powershell -ExecutionPolicy Bypass -File .\clear-store-pending.ps1 -IncludeStoreProcesses

    ⚠️ 注意：删安装包**不会**卸载已装的程序，也不会动模型目录（~/.ollama/models）。
       想彻底不再被推更新，见末尾「根治」那段。
#>

param(
    # 真的删掉找到的安装包（默认只报告，不动任何文件）
    [switch] $Delete,
    # 顺带列出联想应用商店的进程 / 服务 / 计划任务
    [switch] $IncludeStoreProcesses,
    # 只看这个关键词（默认 ollama）
    [string] $Keyword = 'ollama'
)

[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$OutputEncoding = [System.Text.Encoding]::UTF8
$ErrorActionPreference = 'Continue'


function Write-Step([string]$t) {
    Write-Host ''
    Write-Host ("=== " + $t + " ") -ForegroundColor Cyan -NoNewline
    Write-Host ('-' * 55) -ForegroundColor DarkCyan
}
function Write-Ok([string]$t) {
    Write-Host ("  [OK]   " + $t) -ForegroundColor Green
}
function Write-Bad([string]$t) {
    Write-Host ("  [X]    " + $t) -ForegroundColor Red
}
function Write-Warn2([string]$t) {
    Write-Host ("  [!]    " + $t) -ForegroundColor Yellow
}
function Write-Info([string]$t) {
    Write-Host ("         " + $t) -ForegroundColor Gray
}

# ---------------------------------------------------------------------------
# 1. 找安装包
# ---------------------------------------------------------------------------
Write-Step '1/3  找磁盘上落地的安装包'

# 联想应用商店的缓存目录（官方 FAQ 提到 LStoreSoftsCache）
# 下载路径可以在「设置中心 → 下载路径 → 打开」看到，这里扫常见位置。
$roots = @()
foreach ($base in @($env:ProgramData, $env:LOCALAPPDATA, $env:APPDATA, $env:TEMP, $env:USERPROFILE)) {
    if (-not $base) { continue }
    $roots += $base
    $roots += (Join-Path $base 'Lenovo')
    $roots += (Join-Path $base 'Downloads')
}
$roots = @($roots | Where-Object { $_ -and (Test-Path -LiteralPath $_) } | Select-Object -Unique)

Write-Info ("扫描 " + $roots.Count + " 个根目录（ProgramData / LocalAppData / AppData / TEMP / Downloads）")

$found = @()
foreach ($r in $roots) {
    try {
        $hits = @(Get-ChildItem -LiteralPath $r -Recurse -File -ErrorAction SilentlyContinue |
                  Where-Object {
                      ($_.Name -match [regex]::Escape($Keyword)) -and
                      ($_.Extension -match '(?i)^[.](exe|msi|zip|7z|cab|tmp|part)$')
                  })
        foreach ($h in $hits) { $found += $h }
    } catch { }
}

# 去重（同一个文件可能被多个根目录扫到）
$uniq = @{}
foreach ($f in $found) { $uniq[$f.FullName] = $f }
$found = @($uniq.Values) | Sort-Object Length -Descending

if ($found.Count -eq 0) {
    Write-Ok ("没找到 " + $Keyword + " 的安装包 —— 商店后台应该是干净的")
    Write-Info "如果商店界面里还显示「待更新」，那是商店的**记录**，不是磁盘上的文件"
    Write-Info "去「下载任务管理器」把它取消掉就行（见第 3 段指引）"
} else {
    Write-Warn2 ("找到 " + $found.Count + " 个相关文件：")
    $total = 0
    foreach ($f in $found) {
        $mb = [math]::Round($f.Length / 1048576, 1)
        $total += $f.Length
        Write-Host ("         " + $mb.ToString().PadLeft(8) + " MB   " + $f.LastWriteTime.ToString('yyyy-MM-dd HH:mm') + "   " + $f.FullName) -ForegroundColor White
    }
    Write-Host ''
    Write-Info ("合计 " + [math]::Round($total / 1048576, 1) + " MB")
    Write-Host ''
    if ($Delete) {
        $ok = 0; $fail = 0
        foreach ($f in $found) {
            try {
                Remove-Item -LiteralPath $f.FullName -Force -ErrorAction Stop
                Write-Ok ("已删：" + $f.FullName)
                $ok++
            } catch {
                Write-Bad ("删不掉：" + $f.FullName + "  ->  " + $_.Exception.Message)
                $fail++
            }
        }
        Write-Host ''
        Write-Ok ("删掉 " + $ok + " 个")
        if ($fail -gt 0) { Write-Warn2 ($fail.ToString() + " 个删不掉（可能正被商店占用，先关掉联想应用商店再跑一次）") }
    } else {
        Write-Info "以上只是**报告**，什么都没删。要真删加 -Delete："
        Write-Info "    powershell -ExecutionPolicy Bypass -File .\clear-store-pending.ps1 -Delete"
        Write-Info "（建议先把联想应用商店窗口关掉，否则文件可能被占用）"
    }
}

# ---------------------------------------------------------------------------
# 2. 商店的进程 / 服务 / 计划任务
# ---------------------------------------------------------------------------
if ($IncludeStoreProcesses) {
    Write-Step '2/3  联想应用商店的进程 / 服务 / 计划任务'

    Write-Info '--- 进程 ---'
    try {
        $procs = @(Get-Process -ErrorAction SilentlyContinue |
                   Where-Object { $_.ProcessName -match '(?i)(lenovo|lstore|appstore|devicecenter)' })
        if ($procs.Count -eq 0) {
            Write-Ok '没有联想商店相关进程在跑'
        } else {
            foreach ($p in $procs) {
                Write-Host ('         ' + $p.ProcessName + '  (PID ' + $p.Id + ')') -ForegroundColor White
            }
            Write-Info '想彻底断掉推送：任务管理器里结束这些进程，或禁用对应的计划任务'
        }
    } catch { Write-Warn2 '读不到进程' }

    Write-Info '--- 服务 ---'
    try {
        $svcs = @(Get-Service -ErrorAction SilentlyContinue |
                  Where-Object { $_.Name -match '(?i)(lenovo|lstore|legion|devicecenter)' })
        if ($svcs.Count -eq 0) {
            Write-Ok '没有联想商店相关的 Windows 服务'
        } else {
            foreach ($s in $svcs) {
                Write-Host ('         ' + $s.Name + '  状态=' + $s.Status + '  启动=' + $s.StartType) -ForegroundColor White
            }
        }
    } catch { Write-Warn2 '读不到服务' }

    Write-Info '--- 计划任务（更新推送很可能就挂在这）---'
    try {
        $tasks = @(Get-ScheduledTask -ErrorAction SilentlyContinue |
                   Where-Object { $_.TaskName -match '(?i)(lenovo|lstore|ollama|appstore|update)' })
        if ($tasks.Count -eq 0) {
            Write-Ok '没有匹配的计划任务'
        } else {
            foreach ($t in $tasks) {
                Write-Host ('         ' + $t.TaskName + '   状态=' + $t.State) -ForegroundColor White
            }
            Write-Info '禁用某一个： Disable-ScheduledTask -TaskName "<名字>"'
        }
    } catch { Write-Warn2 '读不到计划任务（需要管理员？）' }
} else {
    Write-Step '2/3  联想应用商店的进程 / 服务 / 计划任务'
    Write-Info '（跳过。加 -IncludeStoreProcesses 可以看）'
    Write-Info '    powershell -ExecutionPolicy Bypass -File .\clear-store-pending.ps1 -IncludeStoreProcesses'
}

# ---------------------------------------------------------------------------
# 3. GUI 该点哪里（脚本点不了，只能指路）
# ---------------------------------------------------------------------------
Write-Step '3/3  联想应用商店里该点的地方'

Write-Host '  按联想官方 FAQ，这几处能解决你的问题：' -ForegroundColor White
Write-Host ''
Write-Host '   [1] 取消那个半成品下载' -ForegroundColor Yellow
Write-Host '       应用商店右上角 -> 「下载任务管理器」-> 找到 Ollama -> 取消' -ForegroundColor Gray
Write-Host ''
Write-Host '   [2] 删掉磁盘上的安装包' -ForegroundColor Yellow
Write-Host '       应用商店右上角 -> 「菜单栏」-> 「设置中心」-> 「下载路径」-> 点「打开」' -ForegroundColor Gray
Write-Host '       进到文件夹后，直接删掉 Ollama 那个包' -ForegroundColor Gray
Write-Host ''
Write-Host '   [3] 以后不积压安装包' -ForegroundColor Yellow
Write-Host '       「设置中心」-> 开启「安装包清理」-> 下载完成后 7 天自动删' -ForegroundColor Gray
Write-Host '       ⚠️ 注意：它清的是「下载**完成**」的包，半成品可能不算' -ForegroundColor DarkGray
Write-Host ''
Write-Host '   [4] 少点弹窗烦扰' -ForegroundColor Yellow
Write-Host '       「设置中心」-> 关闭「开启升级弹窗」' -ForegroundColor Gray
Write-Host ''
Write-Host '   [5] 商店自己的缓存（页面空白时才需要动）' -ForegroundColor Yellow
Write-Host '       C:\ProgramData\Lenovo\devicecenter\LStoreSoftsCache' -ForegroundColor Gray
Write-Host ''
Write-Host '  ══ 根治：不让商店再推 Ollama ══' -ForegroundColor White
Write-Host ''
Write-Host '   上面 1~4 只能「清掉这一次」，商店还会再推。' -ForegroundColor Gray
Write-Host '   彻底的办法：把商店版的 Ollama 卸掉，换官方版（版本自己定）：' -ForegroundColor Gray
Write-Host ''
Write-Host '     1) 在联想应用商店里卸载 Ollama' -ForegroundColor Gray
Write-Host '     2) 确认模型还在（卸载器有时会连带删）：' -ForegroundColor Gray
Write-Host '        Get-ChildItem "$env:USERPROFILE\.ollama\models" -Recurse -File | Measure-Object Length -Sum' -ForegroundColor DarkGray
Write-Host '     3) 装官方版，版本锁在你验证过的那个：' -ForegroundColor Gray
Write-Host '        powershell -ExecutionPolicy Bypass -File .\install-ollama-cn.ps1 -Version 0.40.18' -ForegroundColor DarkGray
Write-Host ''
Write-Host '     装完联想商店里就没有 Ollama 了，永远不会再被推；' -ForegroundColor Gray
Write-Host '     以后想升级，就自己指定版本号重跑上面那条命令。' -ForegroundColor Gray
Write-Host ''

exit 0
