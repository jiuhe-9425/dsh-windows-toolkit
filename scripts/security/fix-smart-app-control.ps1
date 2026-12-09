<#
.SYNOPSIS
    处理 Windows 11「智能应用控制」(Smart App Control, SAC) 拦截未签名原生插件的问题。

.DESCRIPTION
    症状（dsh 启动即崩）：
        An Application Control policy has blocked this file.
        \\?\C:\Users\<你>\AppData\...\win32-x64-msvc-napi-v9.node

    为什么保护历史记录里什么都没有：
        SAC 属于 Windows 的「应用控制」层（App Control / WDAC），不是 Defender 反病毒。
        **SAC 的拦截事件不写入保护历史记录**，只在「智能应用控制」的事件和弹窗里出现。

    SAC 拦的是：没有数字签名、且没有云信誉的文件。
    dsh 的插件体系依赖好几个未签名的原生 .node（node-addon-require-builtin / koffi / node-pty），
    在 SAC 开启状态下会被全线拦截。

    注意：SAC 没有官方的"给单个应用开例外"机制（微软原话）。
    Windows Defender 的【文件夹排除项】能不能让 SAC 放行，**没有保证**：
    社区里有成功案例，也有加了同样排除项照样被拦的案例（见 pitfalls D7）。
    所以别把"加一条排除项"当成能保住 dsh 的办法。

    ⚠️ 本机决策 D22（2026-12-09，用户拍板）：**SAC 永久关闭，永不重开**。
       实测开着 SAC 的那半小时里 dsh 被拦了 12 次；而且 SAC 的拦截
       **不写入保护历史记录**，症状是「dsh 静默失效、零报错」，没有事件日志可查。
       → SAC 与 dsh 二选一，本机选 dsh。防银狐靠 Defender 的行为层，不靠 SAC。
       → 本脚本在这台机器上**只用于查看状态和关闭**；要开必须显式加 -Force。

    开关状态（注册表比 GUI 好，因为老版本 GUI 的开关是单向的；
    25H2/26H2 起 GUI 已可来回切，注册表则任何版本都能改）：
        HKLM\SYSTEM\CurrentControlSet\Control\CI\Policy
        VerifiedAndReputablePolicyState : REG_DWORD
            0 = 关闭
            1 = 开启
            2 = 评估（只记录不拦截）

.PARAMETER State
    要设置的状态：0=关闭 1=开启 2=评估。不填则只查看当前状态。

.PARAMETER ShowCmd
    只打印命令，不执行（需要你自己用管理员权限跑）。

.PARAMETER Force
    解除 D22 守卫，允许把 SAC 设为 1（强制）或 2（评估）。
    本机默认【禁止】开启 —— 没有这个开关，脚本会拒绝改注册表。

.EXAMPLE
    # 1) 先看状态
    powershell -ExecutionPolicy Bypass -File .\fix-smart-app-control.ps1

    # 2) 关掉（需要管理员）
    powershell -ExecutionPolicy Bypass -File .\fix-smart-app-control.ps1 -State 0

    # 3) 重启电脑，然后
    powershell -ExecutionPolicy Bypass -File .\continue-setup.ps1
#>

[CmdletBinding()]
param(
    [int] $State = -1,
    [switch] $ShowCmd,
    [switch] $Force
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

$RegPath = 'HKLM:\SYSTEM\CurrentControlSet\Control\CI\Policy'
$RegName = 'VerifiedAndReputablePolicyState'
$StateName = @{ 0 = '关闭 (Off)'; 1 = '开启 (On)'; 2 = '评估 (Evaluation)' }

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

Write-Host ""
Write-Host "  Windows 11 智能应用控制 (Smart App Control) 处理" -ForegroundColor White
Write-Host "  ------------------------------------------------" -ForegroundColor DarkGray
Write-Host ""

# --- 当前状态 ---
$cur = -1
try {
    $v = (Get-ItemProperty -Path $RegPath -Name $RegName -ErrorAction Stop).$RegName
    $cur = [int]$v
} catch {
    Write-Info "读不到 $RegName（可能是策略组下发的）"
}

if ($cur -ge 0) {
    Write-Host ("  当前状态：{0} ({1})" -f $StateName[$cur], $cur) -ForegroundColor Gray
} else {
    Write-Host "  当前状态：未知（默认按已开启处理）" -ForegroundColor Gray
}

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)
Write-Info "当前是管理员：$isAdmin"

# --- D22 守卫：本机永久否决「开启 SAC」 ---
# SAC 拦未签名的原生 .node（dsh 的依赖），没有排除项机制，Defender 排除项也救不了；
# 拦截不写保护历史记录 -> 症状是「dsh 静默失效、零报错」。SAC 与 dsh 二选一，本机选 dsh。
if ($State -ge 1 -and -not $Force -and -not $ShowCmd) {
    Write-Host ""
    Write-Host "  [X]  拒绝执行：$RegName = $State（$($StateName[$State])）" -ForegroundColor Red
    Write-Host "      本机决策 D22：SAC 永久关闭。SAC 与 dsh 二选一，本机选 dsh。" -ForegroundColor Yellow
    Write-Host "      实测开着 SAC 的半小时里 dsh 被拦 12 次；SAC 的拦截不写保护历史记录，" -ForegroundColor Yellow
    Write-Host "      症状是「dsh 静默失效、零报错」，无事件日志可查。" -ForegroundColor Yellow
    Write-Host "      确实要开（换机器 / 换任务）：加 -Force。" -ForegroundColor DarkGray
    Write-Host ""
    exit 1
}

# --- 只查看 ---
if ($State -lt 0) {
    Write-Host ""
    Write-Host "  当前 SAC 状态如上。" -ForegroundColor White
    Write-Host ""
    Write-Host "  为什么要关它：" -ForegroundColor White
    Write-Host "  ------------------------------------------------" -ForegroundColor DarkGray
    Write-Host "  · dsh 的插件体系依赖未签名的原生 .node（require-builtin / koffi / node-pty）" -ForegroundColor DarkGray
    Write-Host "  · SAC 拦的就是「无数字签名 + 无云信誉」的文件" -ForegroundColor DarkGray
    Write-Host "  · SAC 没有 Add-MpPreference 那种排除项机制，只能整体关" -ForegroundColor DarkGray
    Write-Host "  · SAC 的拦截**不写入保护历史记录**，所以你之前查那里是空的" -ForegroundColor DarkGray
    Write-Host ""
    Write-Host "  关闭命令（管理员 PowerShell 一行）：" -ForegroundColor White
    Write-Host ("    reg add `"$RegPath`" /v $RegName /t REG_DWORD /d 0 /f") -ForegroundColor Yellow
    Write-Host ""
    Write-Host "  或者直接跑本脚本：" -ForegroundColor White
    Write-Host "    powershell -ExecutionPolicy Bypass -File .\fix-smart-app-control.ps1 -State 0" -ForegroundColor Yellow
    Write-Host ""
    Write-Host "  改完**必须重启**，然后： powershell -ExecutionPolicy Bypass -File .\continue-setup.ps1" -ForegroundColor DarkGray
    Write-Host ""
    exit 0
}

# --- 执行 ---
Write-Host ""
if ($ShowCmd) {
    Write-Host "  只打印命令，不执行：" -ForegroundColor White
    Write-Host ("    reg add `"$RegPath`" /v $RegName /t REG_DWORD /d {0} /f" -f $State) -ForegroundColor Yellow
    if ($State -ge 1) {
        Write-Host ""
        Write-Host "  ⚠️ 本机 D22：上面这条是【本机不要执行】的命令。" -ForegroundColor Yellow
        Write-Host "     SAC 永久关闭；dsh 依赖未签名的 .node，开了就会被拦死。" -ForegroundColor DarkGray
    }
    Write-Host ""
    exit 0
}

if (-not $isAdmin) {
    Write-Err "需要管理员权限。两种做法："
    Write-Host ""
    Write-Host "  A) 用管理员身份打开 PowerShell，再跑：" -ForegroundColor White
    Write-Host ("     reg add `"$RegPath`" /v $RegName /t REG_DWORD /d {0} /f" -f $State) -ForegroundColor Yellow
    Write-Host ""
    Write-Host "  B) 或走图形界面（Windows 11 25H2/26H2 起 SAC 的开关已经可以来回切，" -ForegroundColor White
    Write-Host "     不用重装 Windows；老版本才是单向的）：" -ForegroundColor White
    Write-Host "     Windows 安全中心 -> 病毒和威胁防护 -> 管理设置 -> 智能应用控制 -> 关闭" -ForegroundColor DarkGray
    Write-Host ""
    exit 1
}

try {
    if (-not (Test-Path -LiteralPath $RegPath)) {
        New-Item -Path $RegPath -Force | Out-Null
    }
    New-ItemProperty -Path $RegPath -Name $RegName -Value $State -PropertyType DWord -Force | Out-Null
    Write-Ok "已设置 $RegName = $State（$($StateName[$State])）"
} catch {
    Write-Err "写入失败：$($_.Exception.Message)"
    exit 1
}

Write-Host ""
Write-Host "  ⚠️  必须重启电脑才会生效。" -ForegroundColor Yellow
Write-Host ""
Write-Host "  重启后按这个顺序走：" -ForegroundColor White
Write-Host "  ------------------------------------------------" -ForegroundColor DarkGray
Write-Host "  1) powershell -ExecutionPolicy Bypass -File .\continue-setup.ps1" -ForegroundColor DarkGray
Write-Host "  2) 浏览器打开 http://127.0.0.1:3080" -ForegroundColor DarkGray
Write-Host "  3) Settings -> Models 填 API Key；Select workspace -> 添加并【选中】目录" -ForegroundColor DarkGray
Write-Host ""
Write-Host "  想恢复 SAC：把上面命令的 0 改成 1 再重启即可" -ForegroundColor DarkGray
Write-Host "  ⚠️ 但本机 D22 已永久否决 SAC —— 别改，要保持 0" -ForegroundColor Yellow
Write-Host ""
