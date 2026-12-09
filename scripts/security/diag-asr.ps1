#Requires -Version 5.1
<#
    diag-asr.ps1  ——  只读诊断：为什么这台机器读不到 / 设不了 ASR 规则

    背景（用户机实测，Windows 11 26H2）：
        Get-MpAttackSurfaceReductionRule  ->  "无法将...项识别为 cmdlet"
      也就是**这个 cmdlet 压根不存在**（它属于 Microsoft.Windows.Defender.Assessment 模块，
      新版本 Windows 不再随系统提供这个模块）。
      但这**不代表 ASR 设不了**：
        读 -> Get-MpPreference 的 AttackSurfaceReductionRules_Ids / _Actions（微软官方读法）
        写 -> Set-MpPreference -AttackSurfaceReductionRules_Ids <完整 GUID 数组> -AttackSurfaceReductionRules_Actions <完整动作数组>
             ⚠️ ASR 规则表是【整表替换】语义：传 1 个 GUID 就是"把其余全删"。
                一次必须传满 GUID 数组 + 动作数组（顺序一一对应）。

    本脚本要回答 4 件事：
      1) Windows 版本是不是 Home（Home 版 ASR 有功能限制）
      2) Defender 模块清单 + 关键 cmdlet 在不在
      3) **Add-MpPreference 有没有 ASR 参数**（= 能不能设）
      4) 现在已经配了哪些规则（官方读法）

    跑法（管理员）：
        powershell -ExecutionPolicy Bypass -File .\diag-asr.ps1

    只读，绝不修改任何 Defender 设置。
#>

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

$isAdmin = $false
try {
    $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
} catch {
    $isAdmin = $false
}

Write-Host ''
Write-Host '  ASR 规则为什么读不到 —— 只读诊断' -ForegroundColor White
Write-Info ('当前是管理员：' + $isAdmin)
if (-not $isAdmin) {
    Write-Warn2 '不是管理员 —— Defender 的 ASR 相关接口大概率失败/读不到。请用管理员身份重跑。'
}

# ===========================================================================
Write-Step '1/5  Windows 版本（Home 版 ASR 有功能限制）'
# ===========================================================================
$edition = ''
$display = ''
$build = ''
try {
    $os = Get-CimInstance -ClassName Win32_OperatingSystem -ErrorAction Stop
    $display = [string]$os.Caption
    $build = [string]$os.BuildNumber
    $edition = [string]$os.OperatingSystemSKU
} catch {
    Write-Warn2 ('读不到系统信息：' + $_.Exception.Message)
}
if ($edition) {
    $editionName = switch ([int]$edition) {
        1 { 'Core（家庭版）' }
        2 { 'Professional（专业版）' }
        3 { 'Workstation' }
        default { 'SKU ' + $edition }
    }
    Write-Info ($display + '   内部版本 ' + $build + '   SKU ' + $edition + ' = ' + $editionName)
    if ([int]$edition -eq 1) {
        Write-Host ''
        Write-Bad '这是 **Windows 家庭版（Home）**。'
        Write-Info 'ASR 的部分/多数规则在 Home 版上不可用 —— 这是"读不到规则"的常见原因。'
        Write-Info '家庭版能做的：实时保护 / 云保护 / 网络保护 / 受控文件夹访问（脚本已开满）。'
    } elseif ([int]$edition -eq 2) {
        Write-Ok 'Windows 专业版 —— ASR 规则应当完整支持。'
    }
} elseif ($display) {
    Write-Info ($display + '   内部版本 ' + $build)
}

# ===========================================================================
Write-Step '2/5  Defender 模块与关键 cmdlet'
# ===========================================================================
Write-Info '已安装的 Defender PowerShell 模块：'
$mods = @()
try {
    $mods = @(Get-Module -ListAvailable -Name 'Microsoft.Windows.Defender*' -ErrorAction Stop)
} catch {
    Write-Warn2 ('列模块失败：' + $_.Exception.Message)
}
if ($mods.Count -eq 0) {
    Write-Warn2 '一个 Microsoft.Windows.Defender* 模块都没列出来'
} else {
    foreach ($m in $mods) {
        Write-Dim ('      ' + $m.Name + '   版本 ' + $m.Version + '   ' + [string]$m.Path)
    }
    $hasAsm = @($mods | Where-Object { $_.Name -like '*Assessment*' })
    if ($hasAsm.Count -eq 0) {
        Write-Host ''
        Write-Warn2 '**没有 Microsoft.Windows.Defender.Assessment 模块**'
        Write-Info '这个模块才提供 Get-MpAttackSurfaceReductionRule（就是那个"无法识别"的命令）。'
        Write-Info '缺失**不影响设置** —— 读用 Get-MpPreference，写用 Set-MpPreference，都在 Management 模块里。'
        Write-Info '  注意：ASR 规则表是【整表替换】语义，写入时必须一次传满 GUID 数组 + 动作数组。'
    }
}

Write-Host ''
Write-Info '关键 cmdlet 在不在：'
foreach ($c in @('Get-MpComputerStatus', 'Get-MpPreference', 'Set-MpPreference', 'Add-MpPreference', 'Get-MpAttackSurfaceReductionRule')) {
    $cmd = Get-Command -Name $c -ErrorAction SilentlyContinue
    if ($cmd) { Write-Ok ($c + '   -> ' + $cmd.ModuleName + ' ' + $cmd.Version) }
    else { Write-Dim ($c + '   -> 不存在') }
}

# ===========================================================================
Write-Step '3/5  能不能设 ASR（关键：Add-MpPreference 的参数在不在）'
# ===========================================================================
$amp = Get-Command -Name 'Add-MpPreference' -ErrorAction SilentlyContinue
$canSet = $false
if (-not $amp) {
    Write-Bad 'Add-MpPreference 不存在 —— 没法用命令行设 ASR'
} else {
    $hasIds = $amp.Parameters.ContainsKey('AttackSurfaceReductionRules_Ids')
    $hasActs = $amp.Parameters.ContainsKey('AttackSurfaceReductionRules_Actions')
    Write-Info ('AttackSurfaceReductionRules_Ids    参数：' + $hasIds)
    Write-Info ('AttackSurfaceReductionRules_Actions 参数：' + $hasActs)
    if ($hasIds -and $hasActs) {
        $canSet = $true
        Write-Host ''
        Write-Ok '**能设** —— Set-MpPreference 带 ASR 参数，用它下发就行（必须一次传满 GUID 数组 + 动作数组）'
    } else {
        Write-Host ''
        Write-Bad 'Add-MpPreference 不带 ASR 参数 —— 这个 Defender 模块版本太老，命令行设不了'
    }
}

# ===========================================================================
Write-Step '4/5  Defender 平台 / 引擎版本'
# ===========================================================================
try {
    $st = Get-MpComputerStatus -ErrorAction Stop
    Write-Info ('平台版本 AMProductVersion : ' + $st.AMProductVersion)
    Write-Info ('引擎版本 AMEngineVersion  : ' + $st.AMEngineVersion)
    Write-Info ('签名版本                   : ' + $st.AntivirusSignatureVersion)
    Write-Info ('签名更新于                 : ' + $st.AntivirusSignatureLastUpdated)
    Write-Info ('运行模式                   : ' + $st.AMRunningMode)
    if ($st.IsTamperProtected) { Write-Ok '篡改防护：开' } else { Write-Warn2 '篡改防护：关' }
} catch {
    Write-Warn2 ('读不到 Defender 状态：' + $_.Exception.Message)
}

# ===========================================================================
Write-Step '5/5  现在配了哪些 ASR 规则（微软官方读法）'
# ===========================================================================
$ids = @()
$acts = @()
try {
    $mp = Get-MpPreference -ErrorAction Stop
    $ids = @($mp.AttackSurfaceReductionRules_Ids)
    $acts = @($mp.AttackSurfaceReductionRules_Actions)
} catch {
    Write-Warn2 ('读不到 Defender 配置：' + $_.Exception.Message)
}
if ($ids.Count -eq 0) {
    Write-Warn2 '一条都没配 —— 默认全是「未配置」= 全都不生效（银狐最喜欢这种状态）'
} else {
    Write-Ok ('已配置 ' + $ids.Count + ' 条')
    for ($i = 0; $i -lt $ids.Count; $i++) {
        $a = 0
        if ($i -lt $acts.Count) { $a = [int]$acts[$i] }
        $t = '未配置'
        if ($a -eq 1) { $t = '阻止' }
        elseif ($a -eq 2) { $t = '审核' }
        Write-Dim ('      ' + [string]$ids[$i] + '  [' + $t + ']')
    }
}

Write-Host ''
Write-Host '  ---------------- 怎么读这个结果 ----------------' -ForegroundColor White
Write-Host ''
if ($canSet) {
    Write-Info '· 第 3 步"能设"  -> 直接跑 harden-defender.ps1 -Apply 就能把 16 条规则下发并回读验证'
} else {
    Write-Info '· 第 3 步"不能设" -> 第 1 步若是 Home，就是版本限制，升 Pro 才有完整 ASR'
    Write-Info '                     否则是 Defender 模块太老，先更新 Defender 平台签名'
}
Write-Info '· 第 5 步"一条都没配" -> 说明 ASR 现在完全没生效，防银狐只能靠实时保护+云保护+网络保护+CFA'
Write-Host ''
Write-Info '想手动改 ASR 规则（管理员）：'
Write-Info '  不要单条下发 —— ASR 规则表是【整表替换】语义，传 1 个 GUID 会把其余规则全删。'
Write-Info '  安全做法：D:\deliver\reference\restore-asr.ps1（一次写全表，写完逐 GUID 深比对动作值）。'
Write-Host ''
Write-Info '改全部设置的脚本：'
Write-Info '  powershell -ExecutionPolicy Bypass -File .\harden-defender.ps1 -Apply -WhatIf'
Write-Info '  powershell -ExecutionPolicy Bypass -File .\harden-defender.ps1 -Apply'
Write-Host ''
exit 0
