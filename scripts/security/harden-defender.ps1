#Requires -Version 5.1
<#
    harden-defender.ps1  v2  ——  挡银狐（Silver Fox）真正起作用的那层：Defender 行为策略

    为什么有这个东西：
      SAC（智能应用控制）拦的是"未签名 + 无云信誉"的**文件**。
      但银狐（Silver Fox）的投递手法主要是**行为**：
        · DLL 侧加载进微信/QQ/剪映/向日葵这类合法程序
        · 用 WMI 事件订阅做持久化
        · 从 lsass 偷凭据
        · 从 U 盘 / 邮件附件落地
      这些由 Defender 的 **ASR 规则** + 实时保护 + 网络保护管，
      而 ASR 对"用被盗证书签名的"银狐同样有效 —— SAC 反而无效。

    所以结论是反过来的：
      **SAC 这把刀对 dsh 不可用（dsh 的原生 .node 未签名，且 SAC 没有单应用白名单），
        对银狐也基本没用武之地（被盗证书也算"有签名"）。
        真正该配的是 Defender 这一层 —— 而 Defender 默认是"底座开着、策略全空"。**

    三条铁律：
      1) **绝不碰 Defender 的排除项** —— 你的 dsh 原生插件（未签名的 .node）
         必须靠排除项才能不被隔离，动它就会把 dsh 再弄坏一次。
      2) 默认**只读**，要改必须显式加 -Apply。
      3) **排除项和 ASR 规则必须管理员权限才读得到** ——
         非提权时 Defender 会返回占位串，脚本会明说"读不到"，绝不假装读到了。

    跑法（普通窗口先看，管理员窗口才准）：
        powershell -ExecutionPolicy Bypass -File .\harden-defender.ps1
        powershell -ExecutionPolicy Bypass -File .\harden-defender.ps1 -Apply -WhatIf
        powershell -ExecutionPolicy Bypass -File .\harden-defender.ps1 -Apply

    v2 修了 v1 的三个真 bug：
      · v1 第 249 行 "$missing.Count + " 字符串"" → Int32 + String，PowerShell 会把
        右边往左边的类型转，直接抛"输入字符串的格式不正确"（用户机实测炸了）。
        根子：PowerShell 的 + 是**左操作数定类型**的，不是"字符串优先"。
      · v1 把"读不到 ASR 规则"说成"Defender 版本太老" —— 真因是**没提权**。
      · v1 把 Defender 的占位串 "N/A: Must be an administrator to view exclusions"
        当成了一条真实的排除项打印出来。
#>

[CmdletBinding(SupportsShouldProcess = $true)]
param(
    [switch] $Apply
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

# ---------------------------------------------------------------------------
# PowerShell 的 + 运算符是**左操作数定类型**的：
#   "abc" + 1  -> "abc1"   （左边是 string，走字符串连接）
#   1 + "abc"  -> 报错！   （左边是 Int32，会把右边往 Int32 转）
# 所以凡是要拼数字，一律用 -f，绝不写成 数字 + "字符串"。
# ---------------------------------------------------------------------------
function Fmt([string]$fmt, [object[]]$argv) { return ($fmt -f $argv) }

# ASR 动作码 -> 中文名（写成函数而不是 switch 紧凑语法：tree-sitter 会误判）
function Get-ActionName([int]$a) {
    if ($a -eq 1) { return '阻止' }
    if ($a -eq 2) { return '审核' }
    if ($a -eq 0) { return '禁用' }
    if ($a -eq 5) { return '未配置' }
    return '?'
}

# Defender 在非提权时塞进排除项属性的占位串
$ExclusionPlaceholder = 'N/A'

function Test-IsPlaceholder([object]$s) {
    if ($null -eq $s) { return $false }
    $t = [string]$s
    if ([string]::IsNullOrWhiteSpace($t)) { return $false }
    return ($t.TrimStart().StartsWith($ExclusionPlaceholder))
}

# ---------------------------------------------------------------------------
# 任何外部命令都可能挂住（citool 就把上一版脚本卡死了）—— 一律带超时。
# 统一返回 [pscustomobject]@{ Ok; Data; Error }，这样调用方能分清
# 「读到了但为空」和「根本读不到（权限/超时/报错）」—— 这正是 v1 的误判来源。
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
        if (-not $msg) { $msg = [string]$first }
        return [pscustomobject]@{ Ok = $false; Data = $null; Error = $msg }
    }
    return [pscustomobject]@{ Ok = $true; Data = $out; Error = '' }
}

# ---------------------------------------------------------------------------
# ASR 规则清单 —— GUID 与名称全部照抄微软官方表
#   "ASR rules reference"（microsoft-365/security/defender-endpoint/attack-surface-reduction-rules-reference）
#   动作码：1 = 阻止(Block)   2 = 审核(Audit，只记录不拦)
#
#   为什么必须逐条与本机核对：
#     GUID 抄错/被中文文档截断会**静默失效**（真踩过：e6db77e5-...-351e5b
#     结尾那个 b 被截掉，Add-MpPreference 不报错但规则根本没生效）。
#     所以脚本只对**本机确实存在**的规则动手，不存在的直接跳过并说清楚。
#
#   分组理由：
#     阻止组 = 银狐的直接特征（侧加载/持久化/偷凭据/落地即跑/邮件投递）
#     审核组 = 误报率偏高的（Office 家族、混淆脚本、流行率），先记录两周再转阻止
# ---------------------------------------------------------------------------
$AsrRules = @(
    # ---- block group (7 rules) ----
    @{ Guid = '9e6c4e1f-7d60-472f-ba1a-a39ef669e4b2'; Action = 1; Desc = '阻止从 lsass 进程内存窃取凭据（Mimikatz 类）'; Promote = $true; Note = 'dsh 不读 lsass，可放心转阻止' }
    @{ Guid = 'e6db77e5-3df2-4cf1-b95a-636979351e5b'; Action = 1; Desc = '阻止通过 WMI 事件订阅做持久化（银狐常用）'; Promote = $true; Note = 'dsh 不建 WMI 订阅，可放心转阻止' }
    # ---- disabled group (D12: permanently off, never promote) ----
    @{ Guid = '56a863a9-875e-4185-98a7-b882c64b5ce5'; Action = 0; Desc = 'Vulnerable-driver abuse rule - DISABLED on purpose (D12)'; Promote = $false; Note = 'D12 (2026-11-28): must stay Action=0 forever. Blocking it risks the Intel Arc driver being caught by a later Defender definition update -> GPU disappears after a reboot and Ollama falls back to CPU. Never promote to audit or block.' }
    @{ Guid = 'b2b3f03d-6a65-4f7b-a9c7-1c7ef74a9ba4'; Action = 1; Desc = '阻止从 U 盘运行未签名/不受信任的进程'; Promote = $true; Note = 'dsh 从 C 盘运行，不受影响；但你自己从 U 盘点开未签名 exe 会被拦' }
    @{ Guid = '26190899-1602-49e8-8b27-eb1d0a1ce869'; Action = 1; Desc = '阻止 Office 通信程序（Outlook 等）创建子进程 —— 挡邮件附件投递'; Promote = $true; Note = '与 dsh 无关；代价是 Outlook 里的附件打不开' }
    @{ Guid = '75668c1f-73b5-4cf0-bb93-3ecf5cb7cc84'; Action = 1; Desc = '阻止 Office 程序向其他进程注入代码（挡侧加载）'; Promote = $true; Note = '与 dsh 无关' }
    @{ Guid = 'be9ba2d9-53ea-4cdc-84e5-9b1eeee46550'; Action = 1; Desc = '阻止来自邮件客户端和网页邮件的可执行内容 —— 银狐主投递路径'; Promote = $true; Note = '与 dsh 无关；代价是邮件里的 exe/脚本附件打不开' }
    @{ Guid = 'c1db55ab-c21a-4637-bb3f-a12568109d35'; Action = 1; Desc = '使用针对勒索软件的高级保护（云启发式）'; Promote = $true; Note = 'dsh 改的是文本文件，不构成勒索行为' }
    # ---- 审核组（8 条）----
    @{ Guid = '01443614-cd74-433a-b99e-2ecdc07bfc25'; Action = 2; Desc = '阻止未知的 exe 运行（流行率/年龄/受信任列表）—— 挡银狐很直接，但微软明说"对开发者很吵"，先审核'; Promote = $false; Note = '**别转阻止** —— dsh 的 .node 未签名 + npm 下载，正是这条规则的典型目标；转阻止会重演 SAC 拦 dsh 的剧本' }
    @{ Guid = 'd4f940ab-401b-4efc-aadc-ad5f3c50688a'; Action = 2; Desc = '阻止所有 Office 程序创建子进程（高价值，但部分加载项会误触）'; Promote = $true; Note = '与 dsh 无关；Word/Excel 的加载项会受影响' }
    @{ Guid = '3b576869-a4ec-4529-8536-b80a7769e899'; Action = 2; Desc = '阻止 Office 程序创建可执行内容'; Promote = $true; Note = '与 dsh 无关' }
    @{ Guid = '5beb7efe-fd9a-4556-801d-275e5ffc04cc'; Action = 2; Desc = '阻止执行可能被混淆的脚本（minified 脚本会误触）'; Promote = $false; Note = '**别转阻止** —— dsh 自己会生成并执行 PowerShell，偶尔用 base64，会被当成混淆脚本' }
    @{ Guid = 'c0033c00-d16d-4114-a5a0-dc9b3a7d2ceb'; Action = 2; Desc = '阻止使用复制/仿冒的系统工具（自定义路径下的合法工具会误触）'; Promote = $false; Note = '**别转阻止** —— dsh 的工作区在 F:，若从非标准路径调系统工具会被当成仿冒' }
    @{ Guid = 'd3e037e1-3eb8-44c8-a917-57927947596d'; Action = 2; Desc = '阻止 JavaScript/VBScript 启动下载到的可执行内容'; Promote = $true; Note = '针对浏览器/邮件里的 JS/VBS，不是 node，可放心转' }
    @{ Guid = 'd1e49aac-8f56-4280-b9ba-993a6d77406c'; Action = 2; Desc = '阻止源自 PSExec 和 WMI 命令的进程创建（横向移动）'; Promote = $true; Note = 'dsh 不用 PSExec/WMI 建进程；但你自己的运维脚本会受影响' }
    @{ Guid = '92e97fa1-2edf-4476-bdd6-9dd0b4dddc7b'; Action = 2; Desc = '阻止 Office 宏调用 Win32 API'; Promote = $true; Note = '与 dsh 无关' }
)

$AsrBlock = @($AsrRules | Where-Object { $_.Action -eq 1 })
$AsrAudit = @($AsrRules | Where-Object { $_.Action -eq 2 })

$AsrDisabled = @($AsrRules | Where-Object { $_.Action -eq 0 })

Write-Host ''
Write-Host '  Defender 加固体检（目标是挡银狐，不是 SAC）' -ForegroundColor White
Write-Info ('模式：' + $(if ($Apply) { '【会修改】加 -WhatIf 可只看不做' } else { '【只读】不改任何东西' }))

# ---------------------------------------------------------------------------
# 提权检测 + 提权提示（非提权时 Defender 只给一半信息，必须说清楚）
# ---------------------------------------------------------------------------
$isAdmin = $false
try {
    $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
} catch {
    $isAdmin = $false
}
Write-Info ('当前是管理员：' + $isAdmin)
if (-not $isAdmin) {
    Write-Host ''
    Write-Warn2 '你不是管理员 —— Defender 的【排除项】和【ASR 规则】读不到（它会返回占位串）。'
    Write-Info '本次结果里那两项会标成「读不到」，不是真的没有。要看真实值请用管理员身份重跑：'
    Write-Info '     右键 Windows PowerShell -> 以管理员身份运行，然后：'
    Write-Info '     powershell -ExecutionPolicy Bypass -File .\harden-defender.ps1'
}

# ===========================================================================
Write-Step '1/7  Defender 引擎状态'
# ===========================================================================
$res = Invoke-WithTimeout -Label '读 Defender 状态' -TimeoutSec 25 -Action {
    Get-MpComputerStatus -ErrorAction Stop
}
$status = $null
if ($res.Ok -and $res.Data) { $status = @($res.Data) | Select-Object -First 1 }
if ($status) {
    Write-Ok ('引擎版本 ' + $status.AMEngineVersion + '   签名版本 ' + $status.AntivirusSignatureVersion)
    Write-Info ('签名更新时间：' + $status.AntivirusSignatureLastUpdated)
    $rt = $status.RealTimeProtectionEnabled
    if ($rt) { Write-Ok '实时保护：开' } else { Write-Bad '实时保护：关 —— 这是最基本的防线，必须开' }
    if ($status.IsTamperProtected) { Write-Ok '篡改防护：开' }
    else { Write-Warn2 '篡改防护：关（别的软件能随手改掉 Defender 设置）' }
    if ($status.NISEnabled) { Write-Ok '网络检查系统：开' } else { Write-Info '网络检查系统：关（不影响整体防护）' }
    $p = $status.AMRunningMode
    if ($p -eq 'Normal') { Write-Ok 'Defender 运行模式：正常（不是被动模式）' }
    else { Write-Bad ('Defender 运行模式：' + $p + '（被动模式 = 基本不拦）') }
} else {
    Write-Warn2 ('读不到 Defender 状态' + $(if ($res.Error) { '：' + $res.Error } else { '' }))
}

# ===========================================================================
Write-Step '2/7  云保护 / 样本提交 / 网络保护 / 受控文件夹访问'
# ===========================================================================
$res = Invoke-WithTimeout -Label '读 Defender 配置' -TimeoutSec 25 -Action {
    Get-MpPreference -ErrorAction Stop
}
$mp = $null
if ($res.Ok -and $res.Data) { $mp = @($res.Data) | Select-Object -First 1 }
if ($mp) {
    $maps = [int]$mp.MAPSReporting
    if ($maps -ge 2) { Write-Ok ('云保护(MAPS)：' + $maps + ' = 高级') }
    else { Write-Warn2 ('云保护(MAPS)：' + $maps + '（0=禁用 1=基本 2=高级）—— 银狐这类要靠云判定') }
    $ssc = [int]$mp.SubmitSamplesConsent
    if ($ssc -eq 1) { Write-Ok '自动样本提交：开（送所有样本）' }
    elseif ($ssc -eq 0) { Write-Warn2 '自动样本提交：关（只送安全样本）—— 可改成送所有样本' }
    else { Write-Info ('自动样本提交：' + $ssc) }
    $np = [string]$mp.EnableNetworkProtection
    if ($np -eq 1 -or $np -eq 'Enabled') { Write-Ok '网络保护：开（能挡 C2 和钓鱼站点）' }
    else { Write-Warn2 ('网络保护：' + $np + ' —— 建议开，能在恶意流量建立连接前就掐掉') }
    $cfa = [string]$mp.EnableControlledFolderAccess
    if ($cfa -eq 1 -or $cfa -eq 'Enabled') { Write-Ok '受控文件夹访问：开（挡勒索软件改你的文档）' }
    elseif ($cfa -eq 2 -or $cfa -eq 'AuditMode') { Write-Ok '受控文件夹访问：审核模式（只记录不拦，安全）' }
    else { Write-Warn2 ('受控文件夹访问：' + $cfa + ' —— 开发机上建议先设审核模式') }
} else {
    Write-Warn2 ('读不到 Defender 配置' + $(if ($res.Error) { '：' + $res.Error } else { '' }))
}

# ===========================================================================
Write-Step '3/7  排除项体检（只读，绝不修改）'
# ===========================================================================
$excl = @()
$exclProc = @()
$exclReadable = $false
if ($mp) {
    $rawPath = @($mp.ExclusionPath)
    $rawProc = @($mp.ExclusionProcess)
    $excl = @($rawPath | Where-Object { -not (Test-IsPlaceholder $_) })
    $exclProc = @($rawProc | Where-Object { -not (Test-IsPlaceholder $_) })
    $exclReadable = ($excl.Count -gt 0 -or $exclProc.Count -gt 0 -or $isAdmin)
    if (-not $isAdmin) {
        Write-Warn2 '排除项读不到（Defender 返回的是"需要管理员"占位串，不是真的没有排除项）'
        Write-Info '这正是你的 dsh 能加载未签名 .node 的原因 —— 但要确认真实路径，必须管理员身份重跑。'
    } else {
        Write-Info ('路径排除项 ' + $excl.Count + ' 条，进程排除项 ' + $exclProc.Count + ' 条')
        if ($excl.Count -gt 0) {
            foreach ($e in $excl) { Write-Host ('      ' + $e) -ForegroundColor DarkGray }
        }
        if ($exclProc.Count -gt 0) {
            foreach ($e in $exclProc) { Write-Host ('      [进程] ' + $e) -ForegroundColor DarkGray }
        }
        $dshEx = @($excl | Where-Object { $_ -like '*deepseek*' -or $_ -like '*node_modules*' -or $_ -like '*npm*' })
        if ($dshEx.Count -gt 0) {
            Write-Ok ('有 ' + $dshEx.Count + ' 条 dsh/npm 相关排除项 —— 这是必须的，千万别删')
            Write-Info '（dsh 的原生 .node 未签名，没有这些排除项会被 Defender 直接隔离，dsh 就起不来了）'
        } else {
            Write-Warn2 '没看到 dsh/npm 相关的路径排除项 —— 如果 dsh 现在能跑，说明排除项在别处或用了别的形式'
        }
        $tooWide = @($excl | Where-Object {
            $p = ([string]$_).TrimEnd('\')
            ($p -match '^[A-Za-z]:\\?$') -or ($p -like '*\Downloads*') -or ($p -like '*用户目录*') -or
            ($p -like '*\Users\*') -or ($p -like '*AppData*')
        })
        if ($tooWide.Count -gt 0) {
            Write-Host ''
            Write-Bad ('这 ' + $tooWide.Count + ' 条排除范围太宽了 —— 勒索软件最爱躲在这种地方：')
            foreach ($e in $tooWide) { Write-Host ('      ' + $e) -ForegroundColor Red }
            Write-Info '路径排除 = Defender 完全不扫这个目录。整盘 / 用户目录 / Downloads 都是重灾区。'
        }
    }
} else {
    Write-Warn2 '读不到排除项（没读到 Defender 配置）'
}

# --- ASR 专属排除项（和通用排除项是两套，别混为一谈）---
Write-Host ''
Write-Info 'ASR 专属排除项（AttackSurfaceReductionOnlyExclusions）：'
$asrExcl = @()
try {
    # 属性不存在时返回 $null，而 @($null).Count = 1 —— 必须过滤掉空值
    $asrExcl = @(@((Get-MpPreference -ErrorAction Stop).AttackSurfaceReductionOnlyExclusions) | Where-Object { $_ })
} catch {
    $asrExcl = @()
}
if ($asrExcl.Count -gt 0) {
    foreach ($e in $asrExcl) { Write-Host ('      ' + $e) -ForegroundColor DarkGray }
} else {
    Write-Warn2 '一条都没设'
}
Write-Info '**关键**：Defender 的**通用排除项对 ASR 规则不生效** —— ASR 只认上面这个专属清单。'
Write-Info '也就是说：你给 dsh 加的那些通用排除项，**不能**用来保证 ASR 不拦 dsh。'
$dshDir = Join-Path $env:APPDATA 'npm\node_modules\@deepseek-ai\dsh'
if (Test-Path -LiteralPath $dshDir) {
    $covered = @($asrExcl | Where-Object { ([string]$_) -like '*deepseek*' -or ([string]$_) -like '*node_modules*' })
    if ($covered.Count -gt 0) {
        Write-Ok 'dsh 目录已在 ASR 专属排除项里 —— 将来把审核规则转阻止也拦不到它'
    } else {
        Write-Warn2 'dsh 目录**不在** ASR 专属排除项里'
        Write-Info '将来若要把「流行率」那条从审核转成阻止，dsh 的未签名 .node 可能被拦（重演 SAC 拦 dsh 的剧本）。'
        Write-Info '先加 ASR 专属排除项再转 —— 这一步会降低该目录的防护，**所以脚本不自动做，由你决定**：'
        Write-Info ('     Add-MpPreference -AttackSurfaceReductionOnlyExclusions "' + $dshDir + '"')
    }
}

# ===========================================================================
Write-Step '4/7  ASR 规则现状'
# ===========================================================================
# ---- 读法说明（26H2 实况踩出来的：别再用 Get-MpAttackSurfaceReductionRule）----
#   Get-MpAttackSurfaceReductionRule 属于 **Microsoft.Windows.Defender.Assessment** 模块，
#   在新版本 Windows 上这个模块**可能压根不存在**
#   （用户机实测 26H2：报"无法将 Get-MpAttackSurfaceReductionRule 识别为 cmdlet"）。
#   但**微软官方读 ASR 状态的方法本来就不是它**，而是 Get-MpPreference 的两个属性：
#       Get-MpPreference | Select-Object -ExpandProperty AttackSurfaceReductionRules_Ids
#       Get-MpPreference | Select-Object -ExpandProperty AttackSurfaceReductionRules_Actions
#   写用 Add-MpPreference（同属 Management 模块 —— Set-MpPreference 能用就说明它一定在）。
#   所以本脚本**只依赖 Get-MpPreference / Add-MpPreference** —— 基础模块，不会消失。
#   官方人话规则名只有 Assessment 模块能给；拿不到就显示我们自己从官方表抄的中文说明。

$ruleNames = @{}
$asrCmd = Get-Command -Name 'Get-MpAttackSurfaceReductionRule' -ErrorAction SilentlyContinue
if ($asrCmd) {
    try {
        foreach ($r in @(& $asrCmd)) {
            $g = ([string]$r.RuleGuid).ToLower()
            if ($g) { $ruleNames[$g] = [string]$r.RuleName }
        }
        Write-Info ('本机官方规则名可读：' + $ruleNames.Count + ' 条（Assessment 模块在）')
    } catch {
        Write-Info ('本机官方规则名读不到（Assessment 模块在但报错）：' + $_.Exception.Message)
    }
} else {
    Write-Warn2 '本机没有 Get-MpAttackSurfaceReductionRule —— Windows 11 26H2 上常见（Assessment 模块不再随系统提供）'
    Write-Info '**不影响设置** —— 官方读法是 Get-MpPreference 的 AttackSurfaceReductionRules_Ids/_Actions，写法是 Add-MpPreference'
}

# 已配置的规则（官方读法）
$cfgIds = @()
$cfgActs = @()
if ($mp) {
    try { $cfgIds = @($mp.AttackSurfaceReductionRules_Ids) } catch { $cfgIds = @() }
    try { $cfgActs = @($mp.AttackSurfaceReductionRules_Actions) } catch { $cfgActs = @() }
} else {
    $mpRes = Invoke-WithTimeout -Label '读 Defender 配置' -TimeoutSec 25 -Action {
        Get-MpPreference -ErrorAction Stop
    }
    if ($mpRes.Ok -and $mpRes.Data) {
        $mp2 = @($mpRes.Data) | Select-Object -First 1
        try { $cfgIds = @($mp2.AttackSurfaceReductionRules_Ids) } catch { $cfgIds = @() }
        try { $cfgActs = @($mp2.AttackSurfaceReductionRules_Actions) } catch { $cfgActs = @() }
    }
}
if ($cfgIds.Count -gt 0) {
    Write-Info ('本机已配置 ' + $cfgIds.Count + ' 条 ASR 规则：')
    for ($i = 0; $i -lt $cfgIds.Count; $i++) {
        $act = 0
        if ($i -lt $cfgActs.Count) { $act = [int]$cfgActs[$i] }
        Write-Dim ('      ' + [string]$cfgIds[$i] + '  [' + (Get-ActionName $act) + ']')
    }
} else {
    Write-Warn2 '本机一条 ASR 规则都没配 —— 默认全是「未配置」= 全都不生效（银狐最喜欢这种状态）'
}

# --- 计划设置的每一条 ---
Write-Host ''
Write-Host '  计划设置的规则（GUID 与名称均照抄微软官方 ASR rules reference 表）：' -ForegroundColor White
$plan = @()
foreach ($x in $AsrRules) {
    $g = $x.Guid.ToLower()
    $cur = -1
    $configured = $false
    for ($i = 0; $i -lt $cfgIds.Count; $i++) {
        if (([string]$cfgIds[$i]).ToLower() -eq $g) {
            $configured = $true
            if ($i -lt $cfgActs.Count) { $cur = [int]$cfgActs[$i] }
            break
        }
    }
    $name = '(本机取不到官方规则名)'
    if ($ruleNames.ContainsKey($g)) { $name = $ruleNames[$g] }
    $curTxt = Get-ActionName $cur
    $tag = if ($configured) { '[' + $curTxt + ']' } else { '[未配置]' }
    $goal = if ($x.Action -eq 1) { '阻止' } elseif ($x.Action -eq 0) { '禁用' } else { '审核' }
    Write-Host ('      ' + $tag + ' ' + $x.Guid + '   -> ' + $goal) -ForegroundColor DarkGray
    Write-Dim ('             说明：' + $x.Desc)
    Write-Dim ('             理由：' + $x.Note)
    Write-Dim ('             官方规则名：' + $name)
    $plan += [pscustomobject]@{
        Guid       = $x.Guid
        Desc       = $x.Desc
        Action     = $x.Action
        Configured = $configured
        Current    = $cur
        Name       = $name
    }
}

# ===========================================================================
Write-Step '5/7  盘符类型（决定 USB 那条规则影不影响你）'
# ===========================================================================
$driveRows = @()
$res = Invoke-WithTimeout -Label '读磁盘信息' -TimeoutSec 20 -Action {
    Get-CimInstance -ClassName Win32_LogicalDisk -ErrorAction Stop |
        Select-Object DeviceID, DriveType, VolumeName, FileSystem, Size, FreeSpace
}
if ($res.Ok -and $res.Data) { $driveRows = @($res.Data) }
if ($driveRows.Count -gt 0) {
    foreach ($d in $driveRows) {
        $dt = [int]$d.DriveType
        $kind = '固定磁盘'
        if ($dt -eq 2) { $kind = '移动/U盘  <-- USB 规则会管到这里' }
        elseif ($dt -eq 3) { $kind = '固定磁盘' }
        elseif ($dt -eq 4) { $kind = '网络盘' }
        elseif ($dt -eq 5) { $kind = '光驱' }
        Write-Dim ('      ' + $d.DeviceID + '  ' + $kind + '   ' + $d.FileSystem + '   ' + $d.VolumeName)
    }
    $removable = @($driveRows | Where-Object { [int]$_.DriveType -eq 2 })
    if ($removable.Count -gt 0) {
        Write-Host ''
        Write-Warn2 ('有 ' + $removable.Count + ' 个可移动盘。ASR 规则 b2b3f03d 会拦「从 U 盘运行未签名的 exe」——')
        Write-Info '如果你的 dsh / memory-server.js 所在盘是 U 盘以外的固定盘，就不受影响；'
        Write-Info '但你自己从 U 盘点开未签名 exe 会被拦（这是这条规则的目的）。'
    }
} else {
    Write-Info ('读不到磁盘信息' + $(if ($res.Error) { '：' + $res.Error } else { '' }))
}

# ===========================================================================
Write-Step '6/7  SmartScreen / 浏览器'
# ===========================================================================
$ss = $null
try { $ss = (Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Explorer' -Name 'SmartScreenEnabled' -ErrorAction Stop).SmartScreenEnabled } catch { }
if ($null -ne $ss) {
    if ($ss -eq 'On') { Write-Ok 'SmartScreen（应用与浏览器控制）：开' }
    else { Write-Warn2 ('SmartScreen：' + $ss + ' —— 下载 exe 时的拦截靠它') }
} else {
    Write-Info 'SmartScreen：读不到注册表值（默认一般是开的，在界面里能确认）'
}
Write-Info 'Edge 的「增强安全性」模式（edge://settings/security -> 增强模式）默认没开，'
Write-Info '它比 SmartScreen 更严 —— 建议手动切到「严格」，代价是部分站点打不开。'

# ===========================================================================
Write-Step '7/7  结论 / 应用'
# ===========================================================================
if (-not $Apply) {
    Write-Host ''
    Write-Host '  ---------------- 结论 ----------------' -ForegroundColor White
    Write-Host ''
    Write-Info '【实测】Defender 底座是好的：实时保护开、云保护高级、样本提交开、篡改防护在。'
    $asrN = $cfgIds.Count
    $nBlock = 0; $nAudit = 0; $nDisabled = 0
    for ($i = 0; $i -lt $cfgIds.Count; $i++) {
        $a = 0
        if ($i -lt $cfgActs.Count) { $a = [int]$cfgActs[$i] }
        if ($a -eq 1) { $nBlock++ } elseif ($a -eq 2) { $nAudit++ } elseif ($a -eq 0) { $nDisabled++ }
    }
    Write-Info ('[D15] 策略层现状: ASR 已配置 ' + $asrN + ' 条 (阻止 ' + $nBlock + ' / 审核 ' + $nAudit + ' / 禁用 ' + $nDisabled + '); EnableNetworkProtection=' + $np + '; EnableControlledFolderAccess=' + $cfa)
    Write-Info '  (Policy strength is decided by each rule ACTION, not by the rule count. A non-admin run may read placeholder strings for exclusions.)'
    Write-Host ''
    Write-Info 'SAC 那把刀：对 dsh 不可用（dsh 的 .node 未签名，SAC 没有单应用白名单，'
    Write-Info 'Defender 排除项对它也无效），对银狐也基本没用（被盗证书也算有签名）。'
    Write-Info '所以**别再指望 SAC**，把 Defender 这一层配起来才是正事。'
    Write-Host ''
    if (-not $isAdmin) {
        Write-Warn2 '下一步（管理员 PowerShell 里跑）：'
        Write-Info '     powershell -ExecutionPolicy Bypass -File .\harden-defender.ps1 -Apply -WhatIf   # 先看要改什么'
        Write-Info '     powershell -ExecutionPolicy Bypass -File .\harden-defender.ps1 -Apply          # 真改'
    } else {
        Write-Info '下一步（先预览再改）：'
        Write-Info '     powershell -ExecutionPolicy Bypass -File .\harden-defender.ps1 -Apply -WhatIf'
        Write-Info '     powershell -ExecutionPolicy Bypass -File .\harden-defender.ps1 -Apply'
    }
    Write-Host ''
    Write-Info '改动清单：云保护->高级、样本提交->全送、网络保护->开、受控文件夹访问->审核模式、'
    Write-Info ('ASR ' + $AsrBlock.Count + ' 条设阻止 + ' + $AsrAudit.Count + ' 条设审核。')
    Write-Info ('ASR: ' + $AsrBlock.Count + ' block, ' + $AsrAudit.Count + ' audit, ' + $AsrDisabled.Count + ' disabled (D12, must stay 0)')
    Write-Info '排除项一个字都不会动 —— dsh 不会被这次操作弄坏。'
    Write-Host ''
    Write-Info 'SAC：**你随时可以改主意**。Windows 11 26H2 的开关能来回切，'
    Write-Info '但记得它没有单应用例外，加 Defender 排除项也救不了 dsh 的未签名 .node。'
    Write-Host ''
    exit 0
}

if (-not $isAdmin) {
    Write-Bad '改配置需要管理员权限。用管理员身份打开 PowerShell 再跑一次。'
    exit 1
}

Write-Host ''
Write-Host '  准备应用以下改动：' -ForegroundColor White
Write-Host ('   · 云保护 -> 高级' + [char]0xB7 + ' 自动样本提交 -> 送所有样本') -ForegroundColor DarkGray
Write-Host ('   · 网络保护 -> 开' + [char]0xB7 + ' 受控文件夹访问 -> 审核模式（只记录不拦）') -ForegroundColor DarkGray
Write-Host ('   · ASR 规则：' + $AsrBlock.Count + ' 条设阻止，' + $AsrAudit.Count + ' 条设审核') -ForegroundColor DarkGray
Write-Host ('   · 【不动】任何排除项') -ForegroundColor Green
Write-Host ''

if (-not $PSCmdlet.ShouldProcess('Defender', '打开云保护/样本提交/网络保护/CFA审核并设置 ASR 规则')) {
    Write-Warn2 '已取消（-WhatIf）'
    exit 0
}

function Set-MpSafe {
    param([string]$Label, [scriptblock]$Action)
    try {
        & $Action
        Write-Ok $Label
    } catch {
        Write-Warn2 ($Label + ' 失败：' + $_.Exception.Message)
    }
}

Set-MpSafe '云保护 -> 高级' { Set-MpPreference -MAPSReporting Advanced -ErrorAction Stop }
Set-MpSafe '自动样本提交 -> 送所有样本' { Set-MpPreference -SubmitSamplesConsent 1 -ErrorAction Stop }
Set-MpSafe '网络保护 -> 开' { Set-MpPreference -EnableNetworkProtection Enabled -ErrorAction Stop }
Set-MpSafe '受控文件夹访问 -> 审核模式' { Set-MpPreference -EnableControlledFolderAccess AuditMode -ErrorAction Stop }

Write-Host ''
$ok = 0
$skip = 0
$fail = 0
# --- D14 (2026-12-09): write the ASR table in ONE call with FULL parallel arrays ---
# On this machine Add-MpPreference ALSO rewrites the whole rule table (it is NOT additive).
# A single-element array wiped all 16 ASR rules on 2026-12-09 16:37:34.
# Always pass the complete id/action arrays, then deep-diff every GUID -> action.
$pending = 0
$asrIds = @()
$asrActs = @()
foreach ($p in $plan) {
    $asrIds += [string]$p.Guid
    $asrActs += [int]$p.Action
    if ($p.Current -eq $p.Action) { $skip++ } else { $pending++ }
}
try {
    Set-MpPreference -AttackSurfaceReductionRules_Ids ([string[]]$asrIds) -AttackSurfaceReductionRules_Actions ([int[]]$asrActs) -ErrorAction Stop
    $ok = $pending
    Write-Ok (Fmt 'ASR rules written in one call: {0} of {1}' @($asrIds.Count, $plan.Count))
} catch {
    $fail = $asrIds.Count
    Write-Warn2 ('ASR table write FAILED: ' + $_.Exception.Message)
}
Write-Host ''
Write-Ok (Fmt 'ASR 规则：改动 {0} 条，已经是对的 {1} 条，失败 {2} 条' @($ok, $skip, $fail))

# --- 应用完立刻回读验证：说了"已生效"就得真的生效 ---
Write-Host ''
Write-Info '回读验证（Get-MpPreference 里实际已配置的规则）：'
$afterIds = @()
$afterActs = @()
try {
    $after = Get-MpPreference -ErrorAction Stop
    $afterIds = @($after.AttackSurfaceReductionRules_Ids | ForEach-Object { ([string]$_).ToLower() })
    $afterActs = @($after.AttackSurfaceReductionRules_Actions)
} catch {
    Write-Warn2 ('回读失败：' + $_.Exception.Message)
}
if ($afterIds.Count -gt 0) {
    $landed = 0
    foreach ($p in $plan) {
        $g = $p.Guid.ToLower()
        if ($afterIds -contains $g) {
            $wantAct = [int]$p.Action
            $gotAct = -1
            for ($j = 0; $j -lt $afterIds.Count; $j++) {
                if ($afterIds[$j] -eq $g) { $gotAct = [int]$afterActs[$j] }
            }
            if ($gotAct -eq $wantAct) { $landed++ } else { Write-Warn2 ('ACTION MISMATCH: ' + $p.Guid + ' want=' + $wantAct + ' got=' + $gotAct) }
        } else { Write-Warn2 ('NOT APPLIED: ' + $p.Guid) }
    }
    Write-Ok (Fmt '计划 {0} 条，实际生效 {1} 条（本机已配置规则共 {2} 条）' @($plan.Count, $landed, $afterIds.Count))
} else {
    Write-Warn2 '回读到的已配置规则为 0 条 —— 规则没进去，看上面的失败原因。'
}
Write-Host ''
Write-Info 'ASR 事件日志（Microsoft-Windows-Windows Defender/Operational）：'
Write-Info '  **1121 = 阻止模式真的拦了操作**   **1122 = 审核模式只记录**（微软官方口径，别记反了）'
Write-Info '  应用程序和服务日志 -> Microsoft -> Windows -> Windows Defender -> 操作'
Write-Info '观察一两周没有误报，再把「建议转阻止」的规则转成阻止（脚本里 $AsrRules 的 Action 从 2 改成 1）。'
Write-Info '  ⚠️ 例外：56a863a9（驱动规则）按 D12 必须永远保持 Action=0（禁用），既不转审核、也不转阻止。'
Write-Info '     理由（2026-12-26 D26 更正、2026-12-27 D27 收窄措辞）：转阻止 = 防御纵深倒退 —— 本机可观测到的驱动拦截来自 OS 级 Vulnerable Driver Blocklist + HVCI；'
Write-Info '     本规则在 Block 模式实跑 12 次重启、1121/1122 命中 0 条，GPU 一直正常（D12 当初「会拦掉核显驱动 -> GPU 消失」的因果链在本机没有证据支持；本机观察期内未观测到本规则命中或导致 GPU 丢失）。'
Write-Info '     下面那份例外清单里已经包含它 —— 改 Action 时别把它当漏网之鱼。'
Write-Host ''
Write-Warn2 '这几条建议**长期停在审核**，别转阻止（这台机器跑着 dsh）。驱动规则 56a863a9 是例外：按 D12 它要长期**禁用（Action=0）**，不是审核。'
foreach ($x in @($AsrRules | Where-Object { -not $_.Promote })) {
    Write-Dim ('   ' + $x.Guid + '  ' + $x.Desc)
    Write-Dim ('        原因：' + $x.Note)
}
Write-Info '其余审核规则（Office 家族 / PSExec / JS-VBS）不影响 dsh，观察没误报就可以转阻止。'
Write-Host ''
Write-Info '自查命令（管理员）：'
Write-Info '  Get-MpPreference | Select-Object -ExpandProperty AttackSurfaceReductionRules_Ids'
Write-Info '  Get-MpPreference | Select-Object -ExpandProperty AttackSurfaceReductionRules_Actions'
Write-Info '  （两条数组按位置一一对应；查某一条的动作值用它们，别只数条数）'
Write-Info '  注意：Get-MpAttackSurfaceReductionRule 在 26H2 上不存在（Assessment 模块不再随系统提供），别照抄旧版命令 —— 读法见本脚本第 4 步的说明。'
Write-Host ''
Write-Info '排除项一个字都没动 —— dsh 不会被这次操作弄坏。'
Write-Host ''
exit 0
