#Requires -Version 5.1
<#
    check-sac.ps1  ——  只读体检：SAC（智能应用控制）开了以后会不会拦 dsh

    它不修改任何东西，只回答一个问题：
        "SAC 再打开，dsh 还能不能跑？"

    ⚠️ 本机决策 D22（2026-12-09，用户拍板）：**SAC 永久关闭，永不重开**。
       实测开着 SAC 的那半小时里 dsh 被拦 12 次；SAC 的拦截不写保护历史记录，
       症状是「dsh 静默失效、零报错」。SAC 与 dsh 二选一，本机选 dsh。
       本脚本仍然有用 —— 用来【确认 SAC 还关着】，而不是用来评估要不要开。

    关键思路：
      SAC 拦截「没有可信数字签名 + 云信誉为负」的文件。
      微软的云信誉**会随时间变化** —— 上次装完就被拦的那些 .node，
      现在可能已经有正面信誉了。

      而且你的机器上留着**上次 SAC 强制模式（On）期间的拦截记录**：
        事件 ID 3077 = 强制模式拦截
        事件 ID 3076 = 评估模式"本该拦但没拦"
      日志里写着当时到底拦了哪些文件 —— 这就是权威答案，不用猜。

    跑法：
        powershell -ExecutionPolicy Bypass -File .\check-sac.ps1
        powershell -ExecutionPolicy Bypass -File .\check-sac.ps1 -Events 500
#>

[CmdletBinding()]
param(
    [int]    $Events = 200,
    [string] $DshRoot = '',
    [switch] $UseCitool
)

try {
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
} catch { }
$OutputEncoding = [System.Text.Encoding]::UTF8
$ErrorActionPreference = 'Continue'

function Write-Step {
    param([string]$t)
    Write-Host ''
    Write-Host ("=== " + $t + " ") -ForegroundColor Cyan -NoNewline
    Write-Host ('-' * 55) -ForegroundColor DarkCyan
}
function Write-Ok([string]$t)    { Write-Host "  [OK]   $t" -ForegroundColor Green }
function Write-Bad([string]$t)   { Write-Host "  [X]    $t" -ForegroundColor Red }
function Write-Warn2([string]$t) { Write-Host "  [!]    $t" -ForegroundColor Yellow }
function Write-Info([string]$t)  { Write-Host "         $t" -ForegroundColor Gray }

# ---------------------------------------------------------------------------
# 任何外部命令都可能挂住（citool 就是这么把上一版脚本卡死的）。
# 所以：凡是可能慢/可能等权限的操作，一律放进带超时的后台作业里。
# ---------------------------------------------------------------------------
function Invoke-WithTimeout {
    param(
        [scriptblock] $Action,
        [int]         $TimeoutSec = 30,
        [string]      $Label = '',
        [object[]]    $Arguments = @()
    )
    $job = $null
    try {
        $job = Start-Job -ScriptBlock $Action -ArgumentList $Arguments
    } catch {
        Write-Warn2 ($Label + ' 起不来后台作业：' + $_.Exception.Message)
        return $null
    }
    $done = Wait-Job -Job $job -Timeout $TimeoutSec
    if ($done) {
        $out = Receive-Job -Job $job -ErrorAction SilentlyContinue
        Remove-Job -Job $job -Force -ErrorAction SilentlyContinue
        return $out
    }
    Stop-Job -Job $job -ErrorAction SilentlyContinue
    Remove-Job -Job $job -Force -ErrorAction SilentlyContinue
    Write-Warn2 ($Label + ' 超过 ' + $TimeoutSec + ' 秒还没结束，已跳过')
    return $null
}

$RegPath = 'HKLM:\SYSTEM\CurrentControlSet\Control\CI\Policy'
$RegName = 'VerifiedAndReputablePolicyState'

if (-not $DshRoot) {
    $cands = @()
    if ($env:APPDATA) { $cands += (Join-Path $env:APPDATA 'npm\node_modules\@deepseek-ai') }
    foreach ($c in $cands) { if (Test-Path -LiteralPath $c) { $DshRoot = $c; break } }
}

Write-Host ''
Write-Host '  SAC（智能应用控制）与 dsh 的兼容性体检' -ForegroundColor White
Write-Info ('dsh 根目录 = ' + $(if ($DshRoot) { $DshRoot } else { '(没找到)' }))

# ===========================================================================
Write-Step '1/5  SAC 当前状态'
# ===========================================================================
$state = -1
try {
    $v = (Get-ItemProperty -Path $RegPath -Name $RegName -ErrorAction Stop).$RegName
    $state = [int]$v
} catch { }
$stateName = @{ 0 = '关闭 (Off)'; 1 = '开启 (On / 强制)'; 2 = '评估 (Evaluation / 只记不拦)' }
if ($state -ge 0) {
    Write-Info ("注册表 $RegName = $state  ->  " + $stateName[$state])
} else {
    Write-Warn2 "读不到 $RegName（可能由学校/组织的策略组下发）"
}
$citool = ''
if ($env:SystemRoot) { $citool = Join-Path $env:SystemRoot 'System32\citool.exe' }
if ($UseCitool -and $citool -and (Test-Path -LiteralPath $citool)) {
    # 实机踩过：citool.exe -lp 会挂住（要提权 / 等 App Control 服务 / 弹 UAC 在后台）
    # 所以默认【不跑】它，注册表值已经足够判断状态；要用就带 -UseCitool，并且带 5 秒超时
    Write-Info 'citool.exe -lp（5 秒超时，超了就杀掉）：'
    $tmpOut = Join-Path ([System.IO.Path]::GetTempPath()) ('citool-' + [guid]::NewGuid().ToString('N') + '.txt')
    $tmpErr = $tmpOut + '.err'
    $proc = $null
    try {
        $proc = Start-Process -FilePath $citool -ArgumentList '-lp' -NoNewWindow -PassThru `
            -RedirectStandardOutput $tmpOut -RedirectStandardError $tmpErr -ErrorAction Stop
        if (-not $proc.WaitForExit(5000)) {
            Write-Warn2 'citool 5 秒没返回（可能弹了 UAC 提权框），已跳过'
            try { $proc.Kill() } catch { }
        } else {
            $txt = ''
            try {
                if (Test-Path -LiteralPath $tmpOut) {
                    $txt = [System.IO.File]::ReadAllText($tmpOut, [System.Text.Encoding]::UTF8)
                }
            } catch { }
            foreach ($l in ($txt -split "`r?`n")) {
                if ($l.Trim()) { Write-Host ('         ' + $l.Trim()) -ForegroundColor DarkGray }
            }
        }
    } catch {
        Write-Warn2 ('citool 跑不了：' + $_.Exception.Message)
    } finally {
        foreach ($f in @($tmpOut, $tmpErr)) {
            try { if ($f -and (Test-Path -LiteralPath $f)) { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue } } catch { }
        }
    }
} else {
    Write-Info '（citool.exe -lp 默认不跑 —— 它会挂住；要跑请加 -UseCitool）'
}

# ===========================================================================
Write-Step '2/5  上次 SAC 拦截记录（权威答案就在这里）'
Write-Host ''
Write-Info '只想看最关键的答案，直接粘这一条（不需要管理员）：' -ForegroundColor DarkGray
Write-Host '     Get-WinEvent -FilterHashtable @{LogName=''Microsoft-Windows-CodeIntegrity/Operational''; Id=3076,3077} -MaxEvents 200 |' -ForegroundColor DarkYellow
Write-Host '       Where-Object { $_.Message -like ''*deepseek*'' -or $_.Message -like ''*.node*'' } |' -ForegroundColor DarkYellow
Write-Host '       Select-Object TimeCreated, Id, Message | Format-List' -ForegroundColor DarkYellow
Write-Host ''
# ===========================================================================
$logName = 'Microsoft-Windows-CodeIntegrity/Operational'
$evs = @()
try {
    $evs = @(Get-WinEvent -FilterHashtable @{ LogName = $logName; Id = 3076, 3077 } -MaxEvents $Events -ErrorAction Stop)
} catch {
    Write-Warn2 ("读不了 " + $logName + "：" + $_.Exception.Message)
    Write-Info 'CodeIntegrity/Operational 通常需要管理员权限读'
}
if ($evs.Count -gt 0) {
    Write-Ok ("抓到 " + $evs.Count + " 条 SAC 事件")
    $rows = @()
    foreach ($e in $evs) {
        $msg = $e.Message
        $path = ''
        foreach ($l in ($msg -split "`r?`n")) {
            $t = $l.Trim()
            # 路径里可能有空格，所以用非贪婪 + 扩展名收尾
            $pm = [regex]::Match($t, '([A-Za-z]:\\[^\r\n"]+?\.(node|dll|exe|sys))')
            if ($pm.Success) { $path = $pm.Groups[1].Value; break }
        }
        $rows += [pscustomobject]@{
            Time = $e.TimeCreated
            Id   = $e.Id
            Path = $path
            Raw  = ($msg -replace '\s+', ' ')
        }
    }
    $nodeRows = @($rows | Where-Object { $_.Path -like '*.node' })
    $dshRows  = @($rows | Where-Object { $_.Path -like '*@deepseek-ai*' -or $_.Path -like '*node_modules*' })

    Write-Host ''
    Write-Host ('    被拦的 .node 共 ' + $nodeRows.Count + ' 个：') -ForegroundColor White
    $shown = @{}
    foreach ($r in $nodeRows) {
        if (-not $r.Path) { continue }
        $leaf = Split-Path -Leaf $r.Path
        if ($shown.ContainsKey($leaf)) { continue }
        $shown[$leaf] = $true
        Write-Host ('      [' + $r.Id + '] ' + $r.Time.ToString('MM-dd HH:mm:ss') + '  ' + $leaf) -ForegroundColor DarkYellow
    }
    if ($nodeRows.Count -eq 0) {
        Write-Host '      （没有 .node 被拦的记录）' -ForegroundColor DarkGray
    }

    Write-Host ''
    if ($dshRows.Count -gt 0) {
        Write-Bad ("SAC 确实拦过 dsh 相关文件（" + $dshRows.Count + " 条）—— 再开就会重演")
        Write-Host '    受影响的文件：' -ForegroundColor Red
        foreach ($r in ($dshRows | Select-Object -First 12)) { Write-Host ('      ' + $r.Path) -ForegroundColor Red }
    } else {
        Write-Ok "日志里没有 dsh 相关文件被拦的记录"
        Write-Info '（不代表现在开了也不会拦 —— 信誉会变，看第 3/4 步的文件状态）'
    }

    Write-Host ''
    Write-Info '最近 5 条原始事件（想看完整路径可以 Format-List）：'
    foreach ($r in ($rows | Select-Object -First 5)) {
        Write-Host ('      [' + $r.Id + '] ' + $r.Time.ToString('MM-dd HH:mm:ss') + '  ' + $(if ($r.Path) { $r.Path } else { '(路径没解析出来)' })) -ForegroundColor DarkGray
    }
} else {
    Write-Warn2 "没有 SAC 事件记录"
    Write-Info '说明这台机器上 SAC 从没在强制模式下拦过东西（或者日志被清过）'
}

# ===========================================================================
Write-Step '3/5  dsh 的原生插件现状（签名 / MOTW / 是否还在）'
# ===========================================================================
$nodeFiles = @()
$scanRows = @()
if ($DshRoot -and (Test-Path -LiteralPath $DshRoot)) {
    Write-Info '正在扫描 .node 原生插件（限深 10 层，带 90 秒超时）...'
    $scanRows = Invoke-WithTimeout -Label '.node 扫描' -TimeoutSec 90 -Arguments @($DshRoot) -Action {
        param($root)
        $res = @()
        foreach ($f in (Get-ChildItem -LiteralPath $root -Recurse -Depth 10 -Filter '*.node' -File -ErrorAction SilentlyContinue)) {
            $signed = $false
            try {
                $sig = Get-AuthenticodeSignature -LiteralPath $f.FullName
                $signed = ($sig -and $sig.Status -eq 'Valid')
            } catch { }
            $motw = $false
            try {
                $null = Get-Item -LiteralPath $f.FullName -Stream Zone.Identifier -ErrorAction Stop
                $motw = $true
            } catch { }
            $res += [pscustomobject]@{ Path = $f.FullName; Signed = $signed; Motw = $motw }
        }
        return $res
    }
    if ($scanRows) { $nodeFiles = @($scanRows) }
} else {
    Write-Warn2 "找不到 dsh 的安装目录，跳过"
}
if ($nodeFiles.Count -gt 0) {
    Write-Info ("找到 " + $nodeFiles.Count + " 个 .node 原生插件")
    $unsigned = @($nodeFiles | Where-Object { -not $_.Signed })
    $marked   = @($nodeFiles | Where-Object { $_.Motw })
    Write-Host ''
    Write-Info ("有数字签名且有效：" + ($nodeFiles.Count - $unsigned.Count) + " / " + $nodeFiles.Count)
    Write-Info ("带「来自互联网」标记(MOTW)：" + $marked.Count + " / " + $nodeFiles.Count)
    if ($unsigned.Count -gt 0) {
        Write-Host ''
        Write-Warn2 ("未签名/签名无效的 " + $unsigned.Count + " 个（SAC 拦的就是这类）：")
        foreach ($f in ($unsigned | Select-Object -First 15)) {
            Write-Host ('      ' + $f.Path) -ForegroundColor DarkYellow
        }
    }
    if ($marked.Count -gt 0) {
        Write-Host ''
        Write-Warn2 ("带 MOTW 的 " + $marked.Count + " 个 —— Unblock-File 能去掉这个标记：")
        foreach ($f in ($marked | Select-Object -First 10)) {
            Write-Host ('      ' + $f.Path) -ForegroundColor DarkYellow
        }
        Write-Info '去掉 MOTW 本身不足以让 SAC 放行（未签名还是未签名），但它能消掉 SmartScreen 弹窗，'
        Write-Info '也能让 PS 5.1 的 RemoteSigned 不再要求签名 —— 建议顺手清掉。'
    }
} else {
    Write-Warn2 "没找到 .node 文件（或者扫描超时了）"
}

# ===========================================================================
Write-Step '4/5  Defender 排除项'
# ===========================================================================
$excl = @()
$mpRes = Invoke-WithTimeout -Label '读 Defender 排除项' -TimeoutSec 25 -Action {
    $mp = Get-MpPreference -ErrorAction Stop
    return @($mp.ExclusionPath)
}
if ($mpRes) { $excl = @($mpRes) }
elseif ($null -eq $mpRes) {
    Write-Warn2 "读不到 Defender 排除项（或超时了）"
}
if ($excl.Count -gt 0) {
    Write-Info ("当前有 " + $excl.Count + " 条路径排除项：")
    foreach ($e in ($excl | Select-Object -First 20)) { Write-Host ('      ' + $e) -ForegroundColor DarkGray }
    $hit = @($excl | Where-Object { $_ -like '*deepseek*' -or $_ -like '*node_modules*' })
    if ($hit.Count -gt 0) { Write-Ok "里面已经有 dsh / node_modules 相关的排除项" }
    else { Write-Warn2 "里面没有 dsh 相关的排除项" }
} else {
    Write-Info "当前没有路径排除项"
}
Write-Info '（Defender 的排除项**不一定**能让 SAC 放行，社区案例有成功也有失败 —— 别拿它当保证）'
Write-Info '排除范围要窄：只加 dsh 的 node_modules 目录，别加整个盘或整个用户目录。'

# ===========================================================================
Write-Step '5/5  结论与建议'
# ===========================================================================
Write-Host ''
if ($state -eq 1) {
    Write-Ok "SAC 已经是强制模式了 —— 这次体检只是确认 dsh 还能跑"
} else {
    Write-Host '  ⚠️ 本机结论（D22，永久否决）：**SAC 不开，保持 0**。' -ForegroundColor Red
    Write-Host '     SAC 与 dsh 二选一，本机选 dsh —— 实测开着 SAC 的半小时里 dsh 被拦 12 次，' -ForegroundColor Yellow
    Write-Host '     且 SAC 的拦截不写保护历史记录（症状＝dsh 静默失效、零报错）。' -ForegroundColor Yellow
    Write-Host '     防银狐靠 Defender 行为层：实时保护 + 云保护高级 + 样本提交 + 网络保护 +' -ForegroundColor DarkGray
    Write-Host '     受控文件夹访问 + ASR。' -ForegroundColor DarkGray
    Write-Host ''
    Write-Host '  你的判断是对的：SAC 对付"下载器投递的木马"很有价值。' -ForegroundColor White
    Write-Host '  银狐（Silver Fox）这类木马靠未签名的 DLL/EXE 落地，' -ForegroundColor DarkGray
    Write-Host '  SAC 正好是拦"未签名 + 无云信誉"的那一层，关掉它是一次实打实的安全降级。' -ForegroundColor DarkGray
    Write-Host ''
    Write-Host '  【以下只给别的机器参考，本机不要照做】' -ForegroundColor White
    Write-Host '  建议按这个顺序走（每一步都零风险、可回退）：' -ForegroundColor White
    Write-Host '  ------------------------------------------------' -ForegroundColor DarkGray
    Write-Host '   1) 先看上面第 2 步的日志 —— 那就是"开了会拦谁"的权威记录' -ForegroundColor DarkGray
    Write-Host '   2) 若日志里没有 dsh 的记录：直接把 SAC 开成强制模式（1），重启，跑体检' -ForegroundColor DarkGray
    Write-Host '   3) 若日志里拦过 dsh：**别开**。Defender 排除项能不能救 SAC 没有保证' -ForegroundColor DarkGray
    Write-Host '      （社区里有成功也有失败的案例，pitfalls D7）；Unblock-File 也只是去掉 MOTW，' -ForegroundColor DarkGray
    Write-Host '      未签名还是未签名 —— 别拿 dsh 的可用性去赌' -ForegroundColor DarkGray
    Write-Host '   4) 还不行：再讨论要不要留 SAC 常开 + dsh 单独处理' -ForegroundColor DarkGray
    Write-Host ''
    Write-Host '  开 SAC 的命令（管理员 PowerShell）：' -ForegroundColor White
    Write-Host ('     reg add "' + $RegPath + '" /v ' + $RegName + ' /t REG_DWORD /d 1 /f') -ForegroundColor Yellow
    Write-Host '  然后【重启电脑】。' -ForegroundColor DarkGray
    Write-Host ''
    Write-Host '  你的系统是 Windows 11 26H2 —— SAC 的图形开关现在是可以来回切的，' -ForegroundColor DarkGray
    Write-Host '  不像老版本那样"关了就不能再开"（走注册表则一直可以）。' -ForegroundColor DarkGray
}
Write-Host ''
Write-Info '开了之后 dsh 起不来怎么办：'
Write-Info '  · 看事件查看器 -> 应用程序和服务日志 -> Microsoft -> Windows -> CodeIntegrity -> 操作'
Write-Info '  · 里面有 ID 3077 的记录会写明拦的是哪个文件'
Write-Info '  · 临时应急：把 SAC 关回 0（改注册表 + 重启），dsh 就能用'
Write-Host ''
exit 0
