<#
.SYNOPSIS
    DeepSeek Harness 续装助手 —— 从「已装好 dsh」的状态继续，只做剩下的事。

.DESCRIPTION
    你已经完成的（不用再跑一遍）：
      · npm install -g '@deepseek-ai/dsh'  → 668 个包已装好
      · 换源 / 执行策略问题              → 已绕过

    本脚本做剩下的 5 件事：
      0  环境自检（node / npm / 编码）
      1  换源 + 放行被 npm 拦截的 install scripts
      2  重建 koffi / node-pty 的原生模块（带 3 分钟超时，卡住就跳过，不阻塞）
      3  验证 dsh 本体
      4  探测端口 + 启动 Web UI
      5  打印状态总表 + 你现在该点哪里

.PARAMETER Port
    Web UI 端口，默认 3080；被占就自动往后找。

.PARAMETER WithMemory
    顺带把同目录的本地记忆库装上并注册到 dsh。

.PARAMETER SkipRepair
    跳过第 2 步（原生模块重建）。

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\continue-setup.ps1
#>

[CmdletBinding()]
param(
    [int]    $Port       = 3080,
    [switch] $WithMemory,
    [switch] $SkipRepair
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
$AllowList = '@deepseek-ai/dsh-subprocess-local,koffi,node-pty,@google/genai,protobufjs'
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path

function Write-Step {
    param([string]$m)
    Write-Host ""
    Write-Host ("=== $m ") -ForegroundColor Cyan
    Write-Host ("-" * 64) -ForegroundColor DarkGray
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
function Write-Big {
    param([string]$m)
    Write-Host "  ->  $m" -ForegroundColor White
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

Write-Host ""
Write-Host "  DeepSeek Harness 续装助手" -ForegroundColor White
Write-Host "  只做剩下的事，不重装 dsh" -ForegroundColor DarkGray
Write-Host ""

# ==========================================================================
Write-Step "0/5  环境自检"

$nodeVer = (& node --version 2>$null | Select-Object -First 1)
$nodeVer = ($nodeVer | Out-String).Trim()
if ($nodeVer) { Write-Ok "Node.js $nodeVer" } else { Write-Err "找不到 node，请重装 Node.js 26"; exit 1 }

$npmCmd = Get-Command 'npm.cmd' -ErrorAction SilentlyContinue
if (-not $npmCmd) { $npmCmd = Get-Command 'npm' -ErrorAction SilentlyContinue }
if (-not $npmCmd) { Write-Err "找不到 npm"; exit 1 }
$npmExe = $npmCmd.Source
$npmVer = (& $npmExe --version 2>$null | Select-Object -First 1)
$npmVer = ($npmVer | Out-String).Trim()
Write-Ok "npm $npmVer  ($npmExe)"
Write-Info "PowerShell $($PSVersionTable.PSVersion)  控制台编码已切 UTF-8"

# 全局根目录：多候选 + 存在性校验（不单点依赖 native 输出）
$rootCandidates = New-Object System.Collections.Generic.List[string]
$r = Get-CleanPath (& $npmExe root -g 2>$null | Select-Object -First 1)
if ($r) { $rootCandidates.Add($r) }
$p = Get-CleanPath (& $npmExe prefix -g 2>$null | Select-Object -First 1)
if ($p) { $rootCandidates.Add((Join-Path $p 'node_modules')) }
if ($env:APPDATA) { $rootCandidates.Add((Join-Path $env:APPDATA 'npm\node_modules')) }

$globalRoot = $null
foreach ($c in $rootCandidates) {
    if ($c -and (Test-Path -LiteralPath $c)) { $globalRoot = $c; break }
}
if ($globalRoot) {
    Write-Ok "全局 node_modules：$globalRoot"
} else {
    Write-Warn "没找到全局 node_modules"
    foreach ($c in $rootCandidates) { Write-Info "  试过：$c" }
}

# ==========================================================================
Write-Step "1/5  换源 + 放行 install scripts"

$curReg = Get-CleanPath (& $npmExe config get registry 2>$null | Select-Object -First 1)
Write-Info "当前 registry：$curReg"
if ($curReg -ne 'https://registry.npmmirror.com') {
    & $npmExe config set registry 'https://registry.npmmirror.com' 2>&1 | Out-Null
    $newReg = Get-CleanPath (& $npmExe config get registry 2>$null | Select-Object -First 1)
    if ($newReg -eq 'https://registry.npmmirror.com') {
        Write-Ok "已切到 npmmirror（国内源，之后装包快 3~5 倍）"
    } else {
        Write-Warn "换源没成功，当前仍是 $newReg"
    }
} else {
    Write-Ok "已经是 npmmirror 源"
}

$curAllow = Get-CleanPath (& $npmExe config get allow-scripts 2>$null | Select-Object -First 1)
if ($curAllow -ne $AllowList) {
    $argLine = 'config set "allow-scripts=' + $AllowList + '" --location=user'
    $proc = Start-Process -FilePath $npmExe -ArgumentList $argLine -NoNewWindow -PassThru -Wait
    if ($proc.ExitCode -eq 0) {
        Write-Ok "已放行这 5 个包的 install scripts（koffi / node-pty / ...）"
    } else {
        Write-Warn "写 allow-scripts 失败，不影响继续"
    }
} else {
    Write-Ok "allow-scripts 已经配好了"
}

# ==========================================================================
Write-Step "2/5  重建 koffi / node-pty 的原生模块"

function Find-ModuleDirs {
    param([string]$Root, [string]$Name)
    $found = New-Object System.Collections.Generic.List[string]
    if (-not $Root) { return $found }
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
    $last = '未找到该包'
    foreach ($d in $Dirs) {
        if (-not $d) { continue }
        try { $out = (& node -e $probe $d 2>&1 | Out-String).Trim() } catch { $out = '' }
        if ($out -match 'LOAD_OK') { return @{ ok = $true; dir = $d; msg = '加载成功' } }
        if ($out -match 'LOAD_FAIL\|(.+)') { $last = $Matches[1] }
    }
    if ($Dirs.Count -gt 0) { return @{ ok = $false; dir = $Dirs[0]; msg = $last } }
    return @{ ok = $false; dir = ''; msg = $last }
}

$koffiState = Test-NativeModule -Dirs @(Find-ModuleDirs -Root $globalRoot -Name 'koffi')
$ptyState   = Test-NativeModule -Dirs @(Find-ModuleDirs -Root $globalRoot -Name 'node-pty')

if ($koffiState.ok -and $ptyState.ok) {
    Write-Ok "原生模块已经就绪，不用重建"
} elseif ($SkipRepair) {
    Write-Warn "按要求跳过重建"
} else {
    Write-Info "跑 npm rebuild -g koffi node-pty（最多等 3 分钟，超时就跳过）"
    $log = Join-Path $env:TEMP ('dsh-rebuild-' + [guid]::NewGuid().ToString('N') + '.log')
    $errLog = $log + '.err'
    $proc = $null
    try {
        $proc = Start-Process -FilePath $npmExe -ArgumentList 'rebuild -g koffi node-pty' `
                -NoNewWindow -PassThru -RedirectStandardOutput $log -RedirectStandardError $errLog
        if (-not $proc.WaitForExit(180000)) {
            try { $proc.Kill() } catch { }
            Write-Warn "rebuild 超过 3 分钟还没结束，已终止（不影响 dsh 启动）"
            Write-Info "常见原因：koffi 找不到预编译二进制，退化成要 CMake + VS Build Tools 编译"
        } else {
            $outTxt = ''
            if (Test-Path -LiteralPath $log) { $outTxt = (Get-Content -LiteralPath $log -Raw -Encoding UTF8 -EA SilentlyContinue) }
            $errTxt = ''
            if (Test-Path -LiteralPath $errLog) { $errTxt = (Get-Content -LiteralPath $errLog -Raw -Encoding UTF8 -EA SilentlyContinue) }
            if ($proc.ExitCode -eq 0) {
                Write-Ok "rebuild 完成"
                $tail = (($outTxt + "`n" + $errTxt) -split "`n" | Where-Object { $_ -match '\S' } | Select-Object -Last 8)
                foreach ($l in $tail) { Write-Info ("  | " + $l.Trim()) }
            } else {
                Write-Warn "rebuild 返回退出码 $($proc.ExitCode)"
                $tail = (($outTxt + "`n" + $errTxt) -split "`n" | Where-Object { $_ -match '\S' } | Select-Object -Last 12)
                foreach ($l in $tail) { Write-Info ("  | " + $l.Trim()) }
            }
        }
    } catch {
        Write-Warn "rebuild 启动失败：$($_.Exception.Message)"
    } finally {
        Remove-Item -LiteralPath $log, $errLog -Force -EA SilentlyContinue
    }

    $koffiState = Test-NativeModule -Dirs @(Find-ModuleDirs -Root $globalRoot -Name 'koffi')
    $ptyState   = Test-NativeModule -Dirs @(Find-ModuleDirs -Root $globalRoot -Name 'node-pty')
}

if ($koffiState.ok) {
    Write-Ok "koffi 可用（Windows 上跑命令要靠它）"
} else {
    Write-Warn "koffi 仍不可用：$($koffiState.msg)"
    Write-Info "dsh 界面照样能开，但 Agent 执行命令会报错。修法见指南第 9 节。"
}
if ($ptyState.ok) {
    Write-Ok "node-pty 可用"
} else {
    Write-Warn "node-pty 不可用：$($ptyState.msg)"
    Write-Info "只影响交互式终端，普通命令不依赖它。"
}

# ==========================================================================
Write-Step "3/5  验证 dsh 本体"

$dshVer = ''
$dshExe = $null
$dshCmdPath = Join-Path $env:APPDATA 'npm\dsh.cmd'
if (Test-Path -LiteralPath $dshCmdPath) { $dshExe = $dshCmdPath }
else {
    $g = Get-Command 'dsh.cmd' -ErrorAction SilentlyContinue
    if ($g) { $dshExe = $g.Source }
}

if ($dshExe) {
    $dshVer = ((& $dshExe --version 2>&1 | Select-Object -First 1) | Out-String).Trim()
    if ($dshVer) {
        Write-Ok "dsh $dshVer"
        Write-Info "位置：$dshExe"
    } else {
        Write-Warn "dsh 存在但 --version 没输出"
    }
} else {
    Write-Err "找不到 dsh.cmd —— dsh 可能没装成功"
    Write-Info "重装命令： npm.cmd install -g '@deepseek-ai/dsh'"
    exit 1
}

# 原生插件加载链自检（Windows 上最常见的启动崩溃点）
Write-Info ""
Write-Info "自检原生插件加载链（node-addon-require-builtin）…"
$addonDirs = @(Find-ModuleDirs -Root $globalRoot -Name 'node-addon-require-builtin')
$addonOk = $false
$addonProbe = "try{require(process.argv[1]);console.log('ADDON_OK')}catch(e){console.log('ADDON_FAIL|'+(e&&e.message?e.message.split('\n')[0]:String(e)))}"
foreach ($d in $addonDirs) {
    try {
        $r = (& node -e $addonProbe $d 2>&1 | Out-String).Trim()
        if ($r -match 'ADDON_OK') {
            Write-Ok "原生插件加载链正常"
            $addonOk = $true
            break
        } elseif ($r -match 'ADDON_FAIL\|(.+)') {
            $addonFailMsg = $Matches[1]
        }
    } catch { }
}
if (-not $addonOk) {
    Write-Warn "原生插件加载失败：$(if ($addonFailMsg) { $addonFailMsg } else { '原因不明' })"
    Write-Info "这是 Windows 上 dsh 启动即崩的头号原因（原生 .node 插件缺失，常被 Defender 隔离）"
    $fixer = Join-Path $scriptDir 'fix-native-addon.ps1'
    if (Test-Path -LiteralPath $fixer) {
        Write-Info "自动调用 fix-native-addon.ps1 修复…"
        & $fixer
    } else {
        Write-Warn "没找到 fix-native-addon.ps1，请手动运行同目录下的它"
    }
}

# ==========================================================================
Write-Step "4/5  端口探测 + 启动 Web UI"

function Get-Listener {
    param([int]$P)
    try {
        return @(Get-NetTCPConnection -LocalPort $P -State Listen -ErrorAction Stop)
    } catch {
        return @()
    }
}

$chosen = $Port
$busy = Get-Listener -P $chosen
$alreadyRunning = $false
if ($busy.Count -gt 0) {
    foreach ($b in $busy) {
        $procName = ''
        try { $procName = (Get-Process -Id $b.OwningProcess -ErrorAction Stop).ProcessName } catch { }
        if ($procName -match 'node|dsh') {
            Write-Ok "端口 $chosen 上已经有 dsh 在跑（PID $($b.OwningProcess)），不用重复启动"
            $alreadyRunning = $true
        } else {
            Write-Warn "端口 $chosen 被 $procName 占了（可能是 Hyper-V / WSL2 / Docker 保留端口）"
        }
    }
    if (-not $alreadyRunning) {
        for ($i = $Port + 1; $i -le $Port + 20; $i++) {
            if ((Get-Listener -P $i).Count -eq 0) { $chosen = $i; break }
        }
        if ($chosen -eq $Port) { Write-Err "3080~3090 都被占用了，手动换一个端口"; exit 1 }
        Write-Ok "改用端口 $chosen"
    }
}

if (-not $alreadyRunning) {
    Write-Info "启动： dsh web --port $chosen"
    try {
        Start-Process -FilePath 'cmd.exe' `
            -ArgumentList '/k', ('"' + $dshExe + '" web --port ' + $chosen) | Out-Null
        Write-Ok "已开新窗口启动 dsh web"
    } catch {
        Write-Err "启动失败：$($_.Exception.Message)"
        Write-Big "手动跑： `"$dshExe`" web --port $chosen"
    }
    Start-Sleep -Seconds 6
    $listening = (Get-Listener -P $chosen).Count -gt 0
    if ($listening) {
        Write-Ok "端口 $chosen 已经在监听"
    } else {
        Write-Warn "端口 $chosen 还没监听 —— 看新窗口里的报错（常见：模型没配 / 工作区没选）"
    }
}

# ==========================================================================
Write-Step "5/5  状态总表"

$memNote = '未安装'
$memScript = Join-Path $scriptDir 'memory-bank\setup-memory.ps1'
if (Test-Path -LiteralPath $memScript) { $memNote = '脚本已就位（可加 -WithMemory 一起装）' }

Write-Host ""
Write-Host "  ==================== 状态总表 ====================" -ForegroundColor White
Write-Host ("  Node.js        {0}" -f $nodeVer) -ForegroundColor Gray
Write-Host ("  npm            {0}" -f $npmVer) -ForegroundColor Gray
Write-Host ("  registry       {0}" -f (Get-CleanPath (& $npmExe config get registry 2>$null | Select-Object -First 1))) -ForegroundColor Gray
Write-Host ("  dsh            {0}" -f $dshVer) -ForegroundColor Gray
Write-Host ("  koffi          {0}" -f $(if ($koffiState.ok) { '可用' } else { '不可用（不影响开界面）' })) -ForegroundColor Gray
Write-Host ("  node-pty       {0}" -f $(if ($ptyState.ok) { '可用' } else { '不可用（不影响开界面）' })) -ForegroundColor Gray
Write-Host ("  Web UI         http://127.0.0.1:{0}" -f $chosen) -ForegroundColor Gray
Write-Host ("  本地记忆库     {0}" -f $memNote) -ForegroundColor Gray
Write-Host "  ===================================================" -ForegroundColor White
Write-Host ""

Write-Host "  现在只剩 3 步手动操作：" -ForegroundColor White
Write-Host "  ------------------------------------------------" -ForegroundColor DarkGray
Write-Host "  1) 浏览器打开  http://127.0.0.1:$chosen" -ForegroundColor DarkGray
Write-Host "  2) Settings -> Models -> 填 DeepSeek API Key" -ForegroundColor DarkGray
Write-Host "     申请：https://platform.deepseek.com" -ForegroundColor DarkGray
Write-Host "     模型：deepseek-flash（日常）/ deepseek-v4-pro（复杂任务）" -ForegroundColor DarkGray
Write-Host "  3) Select workspace -> 添加并【选中】你的工作目录" -ForegroundColor DarkGray
Write-Host "     不选中目录，输入框是灰的，任务发不出去" -ForegroundColor DarkGray
Write-Host ""
Write-Host "  之后可做（都不是必须的）：" -ForegroundColor White
Write-Host "  ------------------------------------------------" -ForegroundColor DarkGray
Write-Host "  · 本地记忆库： powershell -ExecutionPolicy Bypass -File .\continue-setup.ps1 -WithMemory" -ForegroundColor DarkGray
Write-Host "  · 本地模型：   powershell -ExecutionPolicy Bypass -File .\setup-ollama-local.ps1" -ForegroundColor DarkGray
Write-Host "  · 天禧本地模型识别： powershell -ExecutionPolicy Bypass -File .\identify-local-models\identify-local-models.ps1" -ForegroundColor DarkGray
Write-Host ""

# ==========================================================================
if ($WithMemory) {
    if (Test-Path -LiteralPath $memScript) {
        Write-Step "附加  安装并注册本地记忆库"
        & $memScript
        Write-Host ""
        Write-Host "  记忆库已注册到 dsh，重启 Web UI 后生效。" -ForegroundColor Green
    } else {
        Write-Warn "没找到 memory-bank\setup-memory.ps1，跳过"
    }
}

Write-Host "  完整说明见同目录《DeepSeek-Harness-续装路线图.md》" -ForegroundColor DarkGray
Write-Host ""
