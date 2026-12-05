<#
.SYNOPSIS
    修复 DeepSeek Harness 在 Windows 上被 npm 11+ 拦截的原生依赖安装脚本。

.DESCRIPTION
    背景：npm 11.16+ 默认拦截依赖的 install/postinstall 脚本（供应链防护），npm 12 更是直接改为
    硬性拦截。dsh 的依赖树里有 5 个包带安装脚本，其中 **koffi 是关键**：

      · koffi —— 不自带原生二进制，靠 install 脚本下载/构建 koffi.node。
        被拦 = require('koffi') 在运行时抛错。而 dsh-subprocess-local 用它做 Win32
        结构体解析（Job Object / 进程管控），这正是 Windows 上 Agent 执行命令的必经路径。
      · node-pty —— 自带 win32-x64 预编译二进制（pty.node / conpty.node / OpenConsole.exe），
        它的 install 脚本只是"检查预编译目录在不在"，在 Windows 上被拦等于没影响。
      · @deepseek-ai/dsh-subprocess-local 的 postinstall —— 只给 Linux/macOS 的
        spawn-helper 补可执行位，Windows 上是空操作。
      · @google/genai 的 preinstall 是 echo，protobufjs 的 postinstall 无害。

    所以只需要让 koffi 的安装脚本跑起来。

    本脚本做四件事：
      1. 写用户级 allow-scripts 配置（这是 npm 官方给「全局安装」场景的唯一持久化方式；
         注意 `npm install-scripts approve` 在 -g 场景会报 EGLOBAL，用不了）
      2. 重新执行 koffi / node-pty 的安装脚本
      3. 实测两个原生模块能否真正 require 成功
      4. 给出结论

    兼容性：本脚本针对 Windows PowerShell 5.1 编写（文件存为 UTF-8 with BOM，
    并在运行前把控制台编码切到 UTF-8），中文用户名路径不会再被解码坏。

.PARAMETER DryRun
    只检查不修改。

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\fix-native-deps.ps1

.NOTES
    需要普通用户权限即可（不需要管理员）。
#>

[CmdletBinding()]
param(
    [switch] $DryRun
)

$ErrorActionPreference = 'Continue'

# ---------------------------------------------------------------------------
# 编码修正：Windows PowerShell 5.1 默认按 ANSI(936) 解码原生命令输出，
# 会把 UTF-8 的中文路径解成乱码。这里把控制台输出编码切到 UTF-8。
# ---------------------------------------------------------------------------
try {
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
} catch {
    # 某些重定向场景下设置会抛错，忽略即可（只影响显示，不影响逻辑）
}
$OutputEncoding = [System.Text.Encoding]::UTF8

$AllowList = '@deepseek-ai/dsh-subprocess-local,koffi,node-pty,@google/genai,protobufjs'

function Write-Step {
    param([string]$m)
    Write-Host ""
    Write-Host ("=== $m ") -ForegroundColor Cyan
    Write-Host ("-" * 62) -ForegroundColor DarkGray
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

# --------------------------------------------------------------------------
Write-Step "0/4  定位 npm 与全局 node_modules"
$npmCmd = Get-Command 'npm.cmd' -ErrorAction SilentlyContinue
if (-not $npmCmd) { $npmCmd = Get-Command 'npm' -ErrorAction SilentlyContinue }
if (-not $npmCmd) {
    Write-Err "找不到 npm，请先安装 Node.js"
    exit 1
}
$npmExe = $npmCmd.Source
Write-Info "npm: $npmExe"

# 全局根目录候选：npm 自己说的优先，其次按 Windows 默认布局推导（不经过 native 输出，最稳）
$candidates = New-Object System.Collections.Generic.List[string]

$rawRoot = & $npmExe root -g 2>$null | Select-Object -First 1
$rawRoot = Get-CleanPath $rawRoot
if ($rawRoot) { $candidates.Add($rawRoot) }

$rawPrefix = & $npmExe prefix -g 2>$null | Select-Object -First 1
$rawPrefix = Get-CleanPath $rawPrefix
if ($rawPrefix) { $candidates.Add((Join-Path $rawPrefix 'node_modules')) }

if ($env:APPDATA) { $candidates.Add((Join-Path $env:APPDATA 'npm\node_modules')) }

$globalRoot = $null
foreach ($c in $candidates) {
    if ($c -and (Test-Path -LiteralPath $c)) { $globalRoot = $c; break }
}

if ($globalRoot) {
    Write-Info "全局 node_modules: $globalRoot"
} else {
    Write-Err "没找到全局 node_modules。试过的候选："
    foreach ($c in $candidates) { Write-Info "  - $c" }
    Write-Info ""
    Write-Info "如果 dsh 确实装过，手工指定即可（把下面这行的路径改成你的）："
    Write-Info "  npm.cmd ls -g --depth=0 @deepseek-ai/dsh"
    Write-Info "  npm.cmd config get prefix"
    exit 1
}

# --------------------------------------------------------------------------
Write-Step "1/4  当前原生模块状态（安装脚本是否已生效）"

# 在整棵全局树里找 koffi / node-pty（它们可能提升到根，也可能嵌在 dsh 的 node_modules 里）
function Find-ModuleDirs {
    param([string]$Root, [string]$Name)
    $found = New-Object System.Collections.Generic.List[string]
    $direct = Join-Path $Root $Name
    if (Test-Path -LiteralPath $direct) { $found.Add($direct) }
    try {
        $more = Get-ChildItem -LiteralPath $Root -Recurse -Directory -Filter $Name -ErrorAction SilentlyContinue |
                Select-Object -First 6
        foreach ($m in $more) { if (-not $found.Contains($m.FullName)) { $found.Add($m.FullName) } }
    } catch { }
    return $found
}

function Test-NativeModule {
    param([string[]]$Dirs)
    $probe = "try{require(process.argv[1]);console.log('LOAD_OK')}catch(e){console.log('LOAD_FAIL|'+(e&&e.message?e.message.split('\n')[0]:String(e)))}"
    foreach ($d in $Dirs) {
        if (-not $d) { continue }
        try {
            $out = & node -e $probe $d 2>&1 | Out-String
        } catch {
            $out = ''
        }
        $out = $out.Trim()
        if ($out -match 'LOAD_OK') { return @{ ok = $true; dir = $d; msg = '加载成功' } }
        if ($out -match 'LOAD_FAIL\|(.+)') { $last = $Matches[1] }
        else { $last = $out }
    }
    if ($Dirs.Count -eq 0) { return @{ ok = $false; dir = ''; msg = '全局树里找不到这个包' } }
    return @{ ok = $false; dir = $Dirs[0]; msg = $last }
}

$koffiDirs = @(Find-ModuleDirs -Root $globalRoot -Name 'koffi')
$ptyDirs   = @(Find-ModuleDirs -Root $globalRoot -Name 'node-pty')

$koffiState = Test-NativeModule -Dirs $koffiDirs
$ptyState   = Test-NativeModule -Dirs $ptyDirs

if ($koffiState.ok) {
    Write-Ok "koffi 已可用（$($koffiState.msg)）"
    Write-Info "位置：$($koffiState.dir)"
} else {
    Write-Warn "koffi 不可用：$($koffiState.msg)"
    if ($koffiDirs.Count -gt 0) { Write-Info "位置：$($koffiState.dir)" }
}
if ($ptyState.ok) {
    Write-Ok "node-pty 已可用（$($ptyState.msg)）"
    Write-Info "位置：$($ptyState.dir)"
} else {
    Write-Warn "node-pty 不可用：$($ptyState.msg)"
}

# 顺带确认 dsh 本体装没装（避免上回那种"误报没装"）
$dshOk = $false
try {
    $ls = & $npmExe ls -g --depth=0 '@deepseek-ai/dsh' 2>&1 | Out-String
    if ($ls -match '@deepseek-ai/dsh@([0-9][^\s]*)') {
        Write-Ok "dsh 本体已安装：@deepseek-ai/dsh@$($Matches[1])"
        $dshOk = $true
    }
} catch { }
if (-not $dshOk) {
    Write-Warn "没在全局列表里查到 dsh（不影响本次修复，但记一笔）"
}

if ($koffiState.ok -and $ptyState.ok) {
    Write-Host ""
    Write-Host "  原生依赖都已就绪，不需要做任何修改。" -ForegroundColor Green
    Write-Host "  直接 dsh.cmd web 即可。" -ForegroundColor DarkGray
    exit 0
}

if ($DryRun) {
    Write-Host ""
    Write-Info "DryRun：未做任何修改。去掉 -DryRun 即可执行修复。"
    exit 0
}

# --------------------------------------------------------------------------
Write-Step "2/4  写入用户级 allow-scripts 配置"
Write-Info "npm config set allow-scripts=$AllowList --location=user"
& $npmExe config set "allow-scripts=$AllowList" --location=user 2>&1 | Out-Host
if ($LASTEXITCODE -eq 0) {
    Write-Ok "已写入（以后所有全局安装都会放行这 5 个包的安装脚本）"
} else {
    Write-Warn "配置写入失败，继续尝试单次放行"
}

# --------------------------------------------------------------------------
Write-Step "3/4  重新执行被拦下的安装脚本"
Write-Info "npm rebuild -g koffi node-pty"
& $npmExe rebuild -g koffi node-pty 2>&1 | Out-Host

Write-Info ""
Write-Info "如果上面没动静，改用带 --allow-scripts 的单次安装："
Write-Info "  npm.cmd install -g --allow-scripts=koffi '@deepseek-ai/dsh'"
Write-Info ""
Write-Info "注意：koffi 的 install 脚本找不到预编译二进制时会退化成从源码编译"
Write-Info "      （需要 CMake + VS Build Tools）。没有编译链就会失败。"
Write-Info ""

# --------------------------------------------------------------------------
Write-Step "4/4  复检"
$koffiState2 = Test-NativeModule -Dirs @(Find-ModuleDirs -Root $globalRoot -Name 'koffi')
$ptyState2   = Test-NativeModule -Dirs @(Find-ModuleDirs -Root $globalRoot -Name 'node-pty')

if ($koffiState2.ok) {
    Write-Ok "koffi 现在可用了"
    Write-Info "位置：$($koffiState2.dir)"
} else {
    Write-Err "koffi 仍然不可用：$($koffiState2.msg)"
    Write-Info "这会影响 dsh 在 Windows 上执行命令（Win32 Job Object 管控）。"
    Write-Info "若反复失败，请把上面的报错发我。"
}

if ($ptyState2.ok) {
    Write-Ok "node-pty 现在可用了"
} else {
    Write-Warn "node-pty 仍不可用：$($ptyState2.msg)"
    Write-Info "node-pty 只影响交互式终端，普通命令执行不依赖它。"
}

Write-Host ""
if ($koffiState2.ok) {
    Write-Host "  结论：原生依赖已就绪，可以 dsh.cmd web 了。" -ForegroundColor Green
} else {
    Write-Host "  结论：koffi 还没好，先跑 dsh.cmd web 看实际是否报 koffi 相关错误。" -ForegroundColor Yellow
    Write-Host "  dsh 对 koffi/node-pty 都是懒加载，界面能起来不代表跑命令能成。" -ForegroundColor DarkGray
}
Write-Host ""
