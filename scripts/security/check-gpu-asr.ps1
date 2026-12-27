#Requires -Version 5.1
<#
    check-gpu-asr.ps1  ——  ASR 规则对「显卡 / Ollama GPU 加速」的影响核验

    为什么单独一个脚本：
      ASR 里唯一可能碰到 Ollama 的不是 dsh，而是**显卡驱动**：
        56a863a9「阻止滥用易受攻击的已签名驱动」
      它依赖微软的"已被利用的易受攻击驱动"清单（按 hash / 签名者+版本匹配）。
      三个关键点：
        1) 它**只拦清单里的驱动**，不是"所有有漏洞的驱动"；
        2) 微软原话：**"已经加载的驱动只有在重启之后才会被拦"**
           —— 所以配上去当天没事，**下次重启才发作**（GPU 掉到 CPU、显示异常）；
        3) 这类攻击（BYOVD）前提是攻击者**已经有管理员权限**，对个人机收益极低。

      所以本脚本做四件事：
        A. 记录显卡基线（型号 / 驱动版本 / 状态）
        B. 看显示设备有没有异常（驱动没加载成功的表现）
        C. 看 Ollama 是不是还在 100% GPU
        D. 查 Defender 审计日志里有没有驱动类命中（= 转阻止会不会出事）

      只读，不改任何设置。

    跑法（普通权限即可，建议管理员）：
        powershell -ExecutionPolicy Bypass -File .\check-gpu-asr.ps1
#>

[CmdletBinding()]
param(
    # -Warmup：先跑一次推理把模型拉进显存，再读 ollama ps
    # （ps 只列**已加载**的模型，模型没加载时 PROCESSOR 列是空的）
    # 这是本脚本唯一会改变状态的开关，默认不开。
    [switch] $Warmup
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
function Write-Dim([string]$t)   { Write-Host ("         " + $t) -ForegroundColor DarkGray }

# 任何外部命令都可能挂住 —— 一律带超时（citool 就把上一版脚本卡死过）
function Invoke-WithTimeout {
    param(
        [scriptblock] $Action,
        [int]         $TimeoutSec = 20,
        [string]      $Label = '',
        [object[]]    $Arguments = @()
    )
    $job = $null
    try {
        $job = Start-Job -ScriptBlock $Action -ArgumentList $Arguments
    } catch {
        return [pscustomobject]@{ Ok = $false; Data = $null; Error = ('起不来后台作业：' + $_.Exception.Message) }
    }
    $done = Wait-Job -Job $job -Timeout $TimeoutSec
    if (-not $done) {
        Stop-Job -Job $job -ErrorAction SilentlyContinue
        Remove-Job -Job $job -Force -ErrorAction SilentlyContinue
        return [pscustomobject]@{ Ok = $false; Data = $null; Error = ('超过 ' + $TimeoutSec + ' 秒还没结束') }
    }
    $jobErr = $null
    $out = Receive-Job -Job $job -ErrorAction SilentlyContinue -ErrorVariable jobErr
    Remove-Job -Job $job -Force -ErrorAction SilentlyContinue
    if ($jobErr) {
        $first = @($jobErr) | Select-Object -First 1
        $msg = ''
        if ($first) { $msg = [string]$first.Exception.Message }
        if (-not $msg) { $msg = '命令报错' }
        return [pscustomobject]@{ Ok = $false; Data = $null; Error = $msg }
    }
    return [pscustomobject]@{ Ok = $true; Data = $out; Error = '' }
}

$DriverRuleGuid = '56a863a9-875e-4185-98a7-b882c64b5ce5'

function Get-RuleName([string]$guid) {
    switch ($guid) {
        '9e6c4e1f-7d60-472f-ba1a-a39ef669e4b2' { return '阻止从 lsass 窃取凭据' }
        'e6db77e5-3df2-4cf1-b95a-636979351e5b' { return '阻止 WMI 事件订阅持久化' }
        '56a863a9-875e-4185-98a7-b882c64b5ce5' { return '阻止滥用易受攻击的已签名驱动' }
        'b2b3f03d-6a65-4f7b-a9c7-1c7ef74a9ba4' { return '阻止从 U 盘运行未签名进程' }
        '26190899-1602-49e8-8b27-eb1d0a1ce869' { return '阻止 Office 通信程序创建子进程' }
        '75668c1f-73b5-4cf0-bb93-3ecf5cb7cc84' { return '阻止 Office 程序注入代码' }
        'be9ba2d9-53ea-4cdc-84e5-9b1eeee46550' { return '阻止邮件/网页邮件的可执行内容' }
        'c1db55ab-c21a-4637-bb3f-a12568109d35' { return '勒索软件高级保护' }
        '01443614-cd74-433a-b99e-2ecdc07bfc25' { return '阻止未达普及率的可执行文件' }
        'd4f940ab-401b-4efc-aadc-ad5f3c50688a' { return '阻止所有 Office 创建子进程' }
        '3b576869-a4ec-4529-8536-b80a7769e899' { return '阻止 Office 创建可执行内容' }
        '5beb7efe-fd9a-4556-801d-275e5ffc04cc' { return '阻止混淆脚本' }
        'c0033c00-d16d-4114-a5a0-dc9b3a7d2ceb' { return '阻止复制/仿冒的系统工具' }
        'd3e037e1-3eb8-44c8-a917-57927947596d' { return '阻止 JS/VBS 启动下载内容' }
        'd1e49aac-8f56-4280-b9ba-993a6d77406c' { return '阻止 PSExec/WMI 创建进程' }
        '92e97fa1-2edf-4476-bdd6-9dd0b4dddc7b' { return '阻止 Office 宏调用 Win32 API' }
        default { return '未知规则' }
    }
}

Write-Host ''
Write-Host '  ASR 对显卡 / Ollama GPU 的影响核验（只读）' -ForegroundColor White
if ($Warmup) { Write-Info '模式：带 -Warmup（会加载一次模型进显存）' }

# ===========================================================================
Write-Step '1/4  显卡基线'
# ===========================================================================
$gpus = @()
try {
    $gpus = @(Get-CimInstance -ClassName Win32_VideoController -ErrorAction Stop)
} catch {
    Write-Warn2 ('读不到显卡信息：' + $_.Exception.Message)
}
if ($gpus.Count -gt 0) {
    foreach ($g in $gpus) {
        $n = [string]$g.Name
        $dv = [string]$g.DriverVersion
        $dd = [string]$g.DriverDate
        Write-Host ('      ' + $n) -ForegroundColor White
        Write-Dim ('         驱动版本 ' + $dv + '   驱动日期 ' + $dd + '   状态 ' + [string]$g.Status)
        if ($n -like '*Intel*') {
            Write-Info '        ↑ 这就是 Ollama 用的核显（Vulkan -> Intel 驱动）'
        }
    }
} else {
    Write-Warn2 '没读到任何显卡'
}

# ===========================================================================
Write-Step '2/4  显示设备健康（驱动没加载成功会在这里露出来）'
# ===========================================================================
$bad = 0
try {
    $devs = @(Get-PnpDevice -Class Display -ErrorAction Stop)
    foreach ($d in $devs) {
        $st = [string]$d.Status
        if ($st -eq 'OK') {
            Write-Ok ([string]$d.FriendlyName + '   状态 OK')
        } else {
            $bad++
            Write-Bad ([string]$d.FriendlyName + '   状态 ' + $st + '   ← 驱动可能没加载成功')
            Write-Info ('   实例 ID: ' + [string]$d.InstanceId)
        }
    }
} catch {
    Write-Warn2 ('读不到显示设备（需要管理员？）：' + $_.Exception.Message)
}
if ($bad -eq 0) {
    Write-Info '显示设备全部正常 —— GPU 驱动在工作。'
}

# ===========================================================================
Write-Step '3/4  Ollama 的 GPU 占用'
# ===========================================================================
$ollamaPath = Join-Path $env:LOCALAPPDATA 'Programs\Ollama\ollama.exe'
if (-not (Test-Path -LiteralPath $ollamaPath)) {
    $ollamaPath = 'ollama.exe'
}
# 注意：Start-Job 起的是**子进程**，外层变量（$ollamaPath 等）传不进去 ——
# 必须靠 -ArgumentList 显式传，或者在脚本块里自己解析（这里两个都做）。
$r = Invoke-WithTimeout -Label 'ollama ps' -TimeoutSec 20 -Action {
    $exe = $args[0]
    if (-not (Test-Path -LiteralPath $exe)) { $exe = 'ollama.exe' }
    & $exe ps 2>&1 | Out-String
} -Arguments @($ollamaPath)
if ($r.Ok -and $r.Data) {
    $txt = [string]$r.Data
    Write-Dim ($txt.TrimEnd())
    if ($txt -match '100% GPU') {
        Write-Ok 'Ollama 正在 100% 用 GPU —— 一切正常'
    } elseif ($txt -match '\d+%\s+CPU') {
        Write-Warn2 'Ollama 现在跑在 **CPU** 上 —— 如果之前是 GPU，多半是显卡驱动掉线了'
    } elseif ($txt -match 'NAME') {
        Write-Info 'Ollama 在跑，但当前没有已加载的模型（ps 只列已加载的）'
        if ($Warmup) {
            Write-Host ''
            Write-Info '正在 warmup：加载一个模型进显存（最多等 180 秒）...'
            $warm = Invoke-WithTimeout -Label 'ollama warmup' -TimeoutSec 180 -Action {
                $exe = $args[0]
                if (-not (Test-Path -LiteralPath $exe)) { $exe = 'ollama.exe' }
                # 先看有哪些模型，取第一个；取不到就用默认那个
                $m = ''
                try {
                    $lst = (& $exe list 2>$null | Out-String)
                    $ln = @($lst -split "`r?`n" | Where-Object { $_ -match '^\S' -and $_ -notmatch '^NAME\s' -and $_.Trim() } | Select-Object -First 1)
                    if ($ln.Count -gt 0) { $m = (($ln[0] -split '\s+')[0]) }
                } catch { }
                if (-not $m) { $m = 'qwen3:8b-q4_K_M' }
                & $exe run $m 'reply with one word: ok' 2>&1 | Out-String
            } -Arguments @($ollamaPath)
            if ($warm.Ok) {
                Write-Info 'warmup 完成，重新读 ollama ps：'
                $r2 = Invoke-WithTimeout -Label 'ollama ps' -TimeoutSec 20 -Action {
                    $exe = $args[0]
                    if (-not (Test-Path -LiteralPath $exe)) { $exe = 'ollama.exe' }
                    & $exe ps 2>&1 | Out-String
                } -Arguments @($ollamaPath)
                if ($r2.Ok -and $r2.Data) {
                    $txt = [string]$r2.Data
                    Write-Dim ($txt.TrimEnd())
                    if ($txt -match '100% GPU') {
                        Write-Ok 'Ollama 正在 100% 用 GPU —— 一切正常'
                    } elseif ($txt -match '\d+%\s+CPU') {
                        Write-Warn2 'Ollama 现在跑在 **CPU** 上 —— 如果之前是 GPU，多半是显卡驱动掉线了'
                    } else {
                        Write-Info '模型加载了，但 PROCESSOR 列没显示 —— 贴出来我看看'
                    }
                } else {
                    Write-Warn2 ('warmup 后还是读不到 ps：' + [string]$r2.Error)
                }
            } else {
                Write-Warn2 ('warmup 失败：' + [string]$warm.Error)
            }
        } else {
            Write-Info '想一次跑完就加 -Warmup（它会加载一次模型，显存占用约 5 GB，30 分钟后自动卸载）：'
            Write-Info '     powershell -ExecutionPolicy Bypass -File .\check-gpu-asr.ps1 -Warmup'
        }
    }
} else {
    Write-Warn2 ('读不到 ollama ps' + $(if ($r.Error) { '：' + $r.Error } else { '' }))
    $errText = [string]$r.Error
    if ($errText -match '(?i)connect|cannot connect|11434|refused|server') {
        Write-Info 'Ollama **服务没在跑**（连不上 127.0.0.1:11434）。'
        Write-Info '先做一次推理让模型加载，或确认自启链正常，再回来跑这个脚本。'
    } elseif ($errText -match '(?i)not recognized|找不到|cannot find') {
        Write-Info ('没找到 ollama.exe —— 检查它是否还在 ' + $ollamaPath)
    } elseif ($errText -match '(?i)无效的对象|invalid object') {
        Write-Bad '这是脚本自己的 bug（变量没传进后台作业），不是 Ollama 的问题 —— 请告诉 Mavis'
    } else {
        Write-Info '先跑一次推理让模型加载，再回来跑这个脚本。'
    }
    # 顺带查：是不是 Ollama 崩过？
    # （DPS 诊断策略服务只在检测到程序崩溃/卡死时才启动做诊断 ——
    #   如果同一时刻有 ASR 事件，很可能就是它崩了）
    Write-Host ''
    Write-Info '顺便查一下最近 24 小时 Ollama 有没有崩溃记录（应用程序日志）：'
    $crashes = @()
    try {
        $appEvts = @(Get-WinEvent -FilterHashtable @{ LogName = 'Application'; StartTime = (Get-Date).AddHours(-24) } -MaxEvents 300 -ErrorAction Stop)
        foreach ($e in $appEvts) {
            $m = ''
            try { $m = [string]$e.Message } catch { $m = '' }
            if ($m -match '(?i)ollama') { $crashes += $e }
        }
        if ($crashes.Count -eq 0) {
            Write-Ok '最近 24 小时应用程序日志里没有 ollama 相关记录'
        } else {
            Write-Bad ('发现 ' + $crashes.Count + ' 条 ollama 相关事件：')
            foreach ($c in @($crashes | Select-Object -First 10)) {
                Write-Dim ('   ' + $c.TimeCreated.ToString('MM-dd HH:mm:ss') + '  事件 ' + $c.Id + '  ' + [string]$c.ProviderName)
                Write-Dim ('      ' + ((([string]$c.Message) -split "`r?`n") | Select-Object -First 3) -join ' | ')
            }
            Write-Info '→ Ollama 崩过。跑 diag-llama-crash.ps1 定位（老坑：Intel Arc Vulkan 崩溃）'
        }
    } catch {
        Write-Warn2 ('读应用程序日志失败：' + $_.Exception.Message)
    }
}

# ===========================================================================
Write-Step '4/4  ASR 审计日志里有没有驱动类命中'
# ===========================================================================
Write-Info '查 Defender 操作日志的 ASR 事件：'
Write-Info '  **1121 = 阻止模式真的拦了操作**   **1122 = 审核模式只记录**（微软官方口径）'
$logName = 'Microsoft-Windows-Windows Defender/Operational'
$hits = @()
try {
    $evts = @(Get-WinEvent -FilterHashtable @{ LogName = $logName; Id = 1121, 1122 } -MaxEvents 400 -ErrorAction Stop)
    # **按规则 GUID 分类**，不要用关键词猜 —— 之前用 driver/intel 关键词把 lsass 规则
    # 的命中误报成"驱动命中"（用户机实测：9e6c4e1f 是 lsass，不是 56a863a9）
    $driverHits = @()
    $otherHits = @()
    foreach ($e in $evts) {
        $msg = ''
        try { $msg = [string]$e.Message } catch { $msg = '' }
        if ($msg -match 'ID:\s*([0-9A-Fa-f-]{36})') {
            $rid = $Matches[1].ToLower()
            if ($rid -eq $DriverRuleGuid.ToLower()) { $driverHits += $e } else { $otherHits += $e }
        }
    }
    if ($driverHits.Count -eq 0) {
        Write-Ok ('驱动规则（' + $DriverRuleGuid + '）**零命中**')
        Write-Info '说明你这台机器在用的驱动**不在微软那份清单里** ——'
        Write-Info '就算把它转成"阻止"，也拦不到你的 Intel Arc 显卡驱动。'
    } else {
        Write-Bad ('驱动规则命中 ' + $driverHits.Count + ' 次 —— **绝对不要转阻止**：')
        foreach ($h in @($driverHits | Select-Object -First 10)) {
            Write-Dim ('   ' + $h.TimeCreated.ToString('yyyy-MM-dd HH:mm:ss') + '  事件 ' + $h.Id)
            Write-Dim ('      ' + ((([string]$h.Message) -split "`r?`n") | Select-Object -First 4) -join ' | ')
        }
    }
    if ($otherHits.Count -gt 0) {
        Write-Host ''
        Write-Info ('另外还有 ' + $otherHits.Count + ' 条**其它规则**的审核命中（不等于显卡问题）：')
        foreach ($h in @($otherHits | Select-Object -First 8)) {
            $rid = ''
            $rname = '未知规则'
            try {
                $m = [string]$h.Message
                if ($m -match 'ID:\s*([0-9A-Fa-f-]{36})') {
                    $rid = $Matches[1].ToLower()
                    $rname = (Get-RuleName $rid)
                }
            } catch { }
            Write-Dim ('   ' + $h.TimeCreated.ToString('MM-dd HH:mm:ss') + '  事件 ' + $h.Id + '  ' + $rname)
            Write-Dim ('      ' + $rid)
            # 完整消息（含 Process:/Files:/Operation: 行）—— 才知道是谁触发的
            $lines = @(([string]$h.Message) -split "`r?`n")
            foreach ($ln in @($lines | Select-Object -Skip 2 | Select-Object -First 8)) {
                if ($ln.Trim()) {
                    if ($ln -match '^\s*(Process|Files|Operation)\s*:') {
                        Write-Host ('        >>> ' + $ln.Trim()) -ForegroundColor Yellow
                    } else {
                        Write-Dim ('      ' + $ln.Trim())
                    }
                }
            }
        }
        Write-Info '· lsass 那条（9e6c4e1f）出现命中多半是**Defender 实时扫描**打开进程句柄造成的噪声，'
        Write-Info '  不是有人偷凭据（微软文档原话：合法软件几乎不需要那种访问，但打开句柄会记审计）。'
    }
} catch {
    Write-Warn2 ('读 Defender 日志失败：' + $_.Exception.Message)
    Write-Info '（需要管理员；或该日志里暂时没有 1121/1122 事件 = 还没触发过任何 ASR 规则）'
}

Write-Host ''
Write-Host '  ---------------- 结论与预案 ----------------' -ForegroundColor White
Write-Host ''
Write-Info '· 事件 ID 语义：**1121 = 阻止模式真的拦了**，**1122 = 审核模式只记录**。'
Write-Info '  所以第 4 步里 1121 的那条 = 有操作**被真的拦下来了**，要看清楚 Process 是谁。'
Write-Info ('* Driver rule (' + $DriverRuleGuid + ') action: read it live from Get-MpPreference - never assume it is AuditMode.')
Write-Info '· 第 4 步说"零命中"= 你的 Intel 驱动不在微软清单里，转阻止也拦不到它。'
Write-Info '· 但**本机已裁决：保持禁用（Action=0）**（2026-12-26 D26，写回已执行）—— 既不转审核、也不得转阻止；'
Write-Info '  D12 当初的「会拦掉核显驱动 -> GPU 消失」已被实测证伪（那次 GPU 消失是核显 Vulkan 上游 bug）；'
Write-Info '  真正拦驱动的是 OS 级 Vulnerable Driver Blocklist + HVCI，ASR 这条防不住 —— 想盯驱动清单变化，看 OS 层 3099 的策略版本号。'
Write-Host ''
Write-Info '万一真出事了（重启后 GPU 没了 / 显示异常），一条命令撤销：'
Write-Info '     UNDO: do NOT use Remove-MpPreference or Set-MpPreference with a single GUID - on this machine that wipes the whole ASR table.'
Write-Info '     Safe path: D:\deliver\reference\restore-asr.ps1 (writes the full table, then deep-diffs every GUID).'
Write-Info '撤完再重启再观察（注意：2026-12-26 实测表明那次 GPU 消失并非本规则所致，撤销只是排除法）。'
Write-Host ''
Write-Info '另外两条与 dsh 相关的规则（备用）：'
Write-Info '     01443614-cd74-433a-b99e-2ecdc07bfc25  /  5beb7efe-fd9a-4556-801d-275e5ffc04cc'
Write-Info '     UNDO: do NOT use Remove-MpPreference with a single GUID either - on this machine that wipes the whole ASR table.'
Write-Info '     Safe path: D:\deliver\reference\restore-asr.ps1 (writes the full table, then deep-diffs every GUID).'
Write-Host ''
exit 0
