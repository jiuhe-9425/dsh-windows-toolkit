<#
.SYNOPSIS
    修复 dsh 在 Windows 上启动即崩的问题：找不到原生插件 require_builtin.node。

.DESCRIPTION
    症状：
        Cannot find module '...\dsh\node_modules\node-addon-require-builtin\build\napi\napi-v9-win32-x64-msvc\require_builtin.node'
        code: 'MODULE_NOT_FOUND'
        （栈里有 node-addon-native-custom-loader / loadEntry / tryRequireLocal）

    原理：
        dsh 依赖 node-addon-require-builtin，它通过**平台可选包**提供原生二进制：
            node-addon-require-builtin-win32-x64-msvc@<ver>
              └── prebuilt/win32-x64-msvc-napi-v9.node
        加载器 node-addon-native-custom-loader 的解析顺序：
            1) require('node-addon-require-builtin-win32-x64-msvc')  ← 首选
            2) 退到 <主包>/build/<backend>/<abi>-<platform>/require_builtin.node ← 源码编译路径
        第 1 步失败（文件被 Defender 隔离 / 可选依赖没装上）→ 落到第 2 步 → 那条路要 CMake + VS
        → MODULE_NOT_FOUND → dsh 启动直接崩。

    本脚本：
        1) 定位主包与平台包，确认 .node 二进制在不在
        2) 读 Defender 的检测记录（它到底隔离了哪个文件）
        3) 给 Defender 加排除项（管理员自动加，非管理员给手动步骤）
        4) 直接从 registry 拉 tarball 把平台包补回 tree（不重装 dsh）
        5) 兜底：再把 .node 复制到 loader 的 local-build 路径
        6) 真 require 一次验证

.PARAMETER DryRun
    只诊断不修改。

.PARAMETER Version
    平台包版本；默认跟已安装的主包版本一致。

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\fix-native-addon.ps1
#>

[CmdletBinding()]
param(
    [switch] $DryRun,
    [string] $Version = ''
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
$MainPkgName = 'node-addon-require-builtin'
$PlatPkgName = 'node-addon-require-builtin-win32-x64-msvc'
$BinRelPath = 'prebuilt\win32-x64-msvc-napi-v9.node'
$LocalRelPath = 'build\napi\napi-v9-win32-x64-msvc\require_builtin.node'

function Write-Step {
    param([string]$m)
    Write-Host ""
    Write-Host ("=== $m ") -ForegroundColor Cyan
    Write-Host ("-" * 66) -ForegroundColor DarkGray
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
function Find-PkgDir {
    param([string]$Root, [string]$Name)
    if (-not $Root) { return '' }
    $direct = Join-Path $Root $Name
    if (Test-Path -LiteralPath $direct) { return $direct }
    try {
        $hit = Get-ChildItem -LiteralPath $Root -Recurse -Directory -Filter $Name -ErrorAction SilentlyContinue |
               Select-Object -First 1
        if ($hit) { return $hit.FullName }
    } catch { }
    return ''
}

# ==========================================================================
Write-Step "1/5  定位 dsh 树与相关包"

$npmCmd = Get-Command 'npm.cmd' -ErrorAction SilentlyContinue
if (-not $npmCmd) { $npmCmd = Get-Command 'npm' -ErrorAction SilentlyContinue }
$npmExe = if ($npmCmd) { $npmCmd.Source } else { $null }

$rootCandidates = New-Object System.Collections.Generic.List[string]
if ($npmExe) {
    $r = Get-CleanPath (& $npmExe root -g 2>$null | Select-Object -First 1)
    if ($r) { $rootCandidates.Add($r) }
    $p = Get-CleanPath (& $npmExe prefix -g 2>$null | Select-Object -First 1)
    if ($p) { $rootCandidates.Add((Join-Path $p 'node_modules')) }
}
if ($env:APPDATA) { $rootCandidates.Add((Join-Path $env:APPDATA 'npm\node_modules')) }

$globalRoot = $null
foreach ($c in $rootCandidates) {
    if ($c -and (Test-Path -LiteralPath $c)) { $globalRoot = $c; break }
}
if (-not $globalRoot) {
    Write-Err "找不到全局 node_modules"
    foreach ($c in $rootCandidates) { Write-Info "  试过：$c" }
    exit 1
}
Write-Ok "全局 node_modules：$globalRoot"

$mainDir = Find-PkgDir -Root $globalRoot -Name $MainPkgName
if (-not $mainDir) {
    Write-Err "找不到 $MainPkgName —— dsh 装得不完整"
    Write-Info "重装： npm.cmd install -g '@deepseek-ai/dsh'"
    exit 1
}
Write-Ok "主包：$mainDir"

$mainVer = ''
try { $mainVer = (Get-Content -LiteralPath (Join-Path $mainDir 'package.json') -Raw -Encoding UTF8 | ConvertFrom-Json).version } catch { }
if (-not $Version -and $mainVer) { $Version = $mainVer }
Write-Info "主包版本：$mainVer  → 平台包版本：$Version"

$platDir = Find-PkgDir -Root $globalRoot -Name $PlatPkgName
$platBin = ''
$platBinOk = $false
if ($platDir) {
    Write-Ok "平台包：$platDir"
    $platBin = Join-Path $platDir $BinRelPath
    if (Test-Path -LiteralPath $platBin) {
        $sz = [math]::Round((Get-Item $platBin).Length / 1024, 1)
        if ($sz -ge 50) {
            Write-Ok "原生二进制在：$platBin（$sz KB）"
            $platBinOk = $true
        } else {
            Write-Warn "原生二进制存在但只有 $sz KB —— 官方是 335KB，说明**没解全**（下载截断）"
        }
    } else {
        Write-Warn "平台包目录在，但 .node 文件不见了"
    }
    # 与官方 tarball 的 SHA256 对比（官方 0.1.10 的值）
    $OfficialSha = '35E49E14DFA91C8DF20EC67B3547998D449060D0807FA300971FBF3565D75E96'
    if (Test-Path -LiteralPath $platBin) {
        try {
            $h = (Get-FileHash -LiteralPath $platBin -Algorithm SHA256).Hash
            Write-Info "本地 SHA256 : $h"
            Write-Info "官方 SHA256 : $OfficialSha"
            if ($h -eq $OfficialSha) {
                Write-Ok "哈希完全一致 → 文件没有被改写，问题在**加载环节**"
            } else {
                Write-Warn "哈希不一致 → 文件被改写/损坏（杀软改写或下载截断），重新下载即可修复"
            }
        } catch {
            Write-Warn "算 SHA256 失败：$($_.Exception.Message)"
        }
    }

    # 顺便列出包里到底有什么
    try {
        $files = @(Get-ChildItem -LiteralPath $platDir -Recurse -File -ErrorAction SilentlyContinue)
        Write-Info "包内文件："
        foreach ($f in $files) {
            $rel = $f.FullName.Replace($platDir, '')
            Write-Host ("        {0,-45} {1,8:N1} KB" -f $rel, ($f.Length/1024)) -ForegroundColor DarkGray
        }
        if ($files.Count -eq 0) { Write-Warn "包目录是空的！" }
    } catch { }
} else {
    Write-Warn "平台包根本没装上（npm 可选依赖安装失败）"
}

$localBin = Join-Path $mainDir $LocalRelPath
if (Test-Path -LiteralPath $localBin) {
    Write-Ok "loader 的 local-build 路径已有副本"
} else {
    Write-Info "loader 的 local-build 路径（兜底）不存在：$localBin"
}

$cacheRoot = Join-Path $env:LOCALAPPDATA 'node-addon-native-custom-loader\native-cache'
if (Test-Path -LiteralPath $cacheRoot) {
    Write-Info "native-cache 目录：$cacheRoot"
    $cached = @(Get-ChildItem -LiteralPath $cacheRoot -Recurse -Filter '*.node' -ErrorAction SilentlyContinue)
    if ($cached.Count -gt 0) {
        foreach ($c in $cached) { Write-Info ("  缓存副本：{0}（{1:N1} KB）" -f $c.FullName, ($c.Length/1024)) }
    } else {
        Write-Warn "native-cache 是空的 —— 说明加载器连复制都没成功"
    }
} else {
    Write-Info "native-cache 目录还不存在（还没成功加载过）"
}

# ---------------------------------------------------------------------------
# 1b  npm 到底为什么没把它装上？
# ---------------------------------------------------------------------------
Write-Step "1b/5  查 npm 为什么没装这个平台包"

if ($npmExe) {
    foreach ($k in @('omit', 'include', 'optional')) {
        $v = Get-CleanPath (& $npmExe config get $k 2>$null | Select-Object -First 1)
        if (-not $v -or $v -eq 'null' -or $v -eq 'undefined') { $v = '(未设置)' }
        Write-Host ("        npm config {0,-10} = {1}" -f $k, $v) -ForegroundColor Gray
    }
}

# npm 的调试日志会记录 optionalDependency 的每一次解析和失败
$npmCache = Join-Path $env:LOCALAPPDATA 'npm-cache'
$logDir = Join-Path $npmCache '_logs'
if (Test-Path -LiteralPath $logDir) {
    $logs = @(Get-ChildItem -LiteralPath $logDir -Filter '*.log' -ErrorAction SilentlyContinue |
              Sort-Object LastWriteTime -Descending | Select-Object -First 6)
    Write-Info "最近 $(( $logs | Select-Object -First 3 | ForEach-Object { $_.Name } ) -join ', ')"

    $hits = @()
    foreach ($lg in $logs) {
        try {
            $m = @(Select-String -LiteralPath $lg.FullName -Pattern $PlatPkgName -SimpleMatch -ErrorAction SilentlyContinue)
            if ($m.Count -gt 0) { $hits += ,@($lg, $m) }
        } catch { }
    }
    if ($hits.Count -gt 0) {
        foreach ($pair in $hits) {
            $lg = $pair[0]
            $m = $pair[1]
            Write-Host ""
            Write-Host ("  日志 {0}  ({1})  命中 {2} 处" -f $lg.Name, $lg.LastWriteTime.ToString('MM-dd HH:mm'), $m.Count) -ForegroundColor Yellow
            foreach ($one in ($m | Select-Object -First 12)) {
                Write-Host ("    {0}" -f $one.Line.Trim()) -ForegroundColor DarkGray
            }
            # 打印命中行前后的上下文，找失败原因
            $ctx = @(Select-String -LiteralPath $lg.FullName -Pattern $PlatPkgName -SimpleMatch -Context 2,3 -ErrorAction SilentlyContinue |
                     Select-Object -First 3)
            foreach ($c in $ctx) {
                foreach ($pre in $c.Context.PreContext) { Write-Host ("      | " + $pre.Trim()) -ForegroundColor DarkGray }
                Write-Host ("      > " + $c.Line.Trim()) -ForegroundColor DarkGray
                foreach ($post in $c.Context.PostContext) { Write-Host ("      | " + $post.Trim()) -ForegroundColor DarkGray }
                Write-Host ("      ---") -ForegroundColor DarkGray
            }
        }
    } else {
        Write-Info "最近的 npm 日志里没找到这个平台包的名字 → 说明当初解析时它就没被拉进来"
    }

    # npm 缓存里有没有它的 tarball（下载过就有记录）
    try {
        $idxRoot = Join-Path $npmCache '_cacache\index-v5'
        if (Test-Path -LiteralPath $idxRoot) {
            $cacheHit = @(Get-ChildItem -LiteralPath $idxRoot -Recurse -File -ErrorAction SilentlyContinue |
                          Select-String -Pattern $PlatPkgName -SimpleMatch -List -ErrorAction SilentlyContinue)
            if ($cacheHit.Count -gt 0) {
                Write-Ok "npm 缓存里有这个包的记录（当初下载过）"
                foreach ($h in ($cacheHit | Select-Object -First 3)) { Write-Info ("  " + $h.Path) }
            } else {
                Write-Warn "npm 缓存里没有它 —— 当初就没下载成功（可选依赖失败会被 npm 静默跳过）"
            }
        }
    } catch { }
} else {
    Write-Warn "找不到 npm 日志目录：$logDir"
}

# ==========================================================================
Write-Step "2/5  Defender / 智能应用控制 状态"

# --- 智能应用控制 (Smart App Control) 检测：它才是拦未签名 .node 的真凶 ---
$ciPath = 'HKLM:\SYSTEM\CurrentControlSet\Control\CI\Policy'
$sacState = -1
try {
    $sacState = [int](Get-ItemProperty -Path $ciPath -Name 'VerifiedAndReputablePolicyState' -ErrorAction Stop).VerifiedAndReputablePolicyState
} catch { }
$sacText = @{ 0 = '关闭'; 1 = '开启'; 2 = '评估' }
if ($sacState -ge 0) {
    Write-Host ("  智能应用控制(SAC)：{0} ({1})" -f $sacText[$sacState], $sacState) -ForegroundColor Gray
} else {
    Write-Host "  智能应用控制(SAC)：状态未知（默认按已开启处理）" -ForegroundColor Gray
}
if ($sacState -ne 0) {
    Write-Warn "SAC 处于「$($sacText[[math]::Max($sacState,1)])」状态 —— 未签名的原生 .node 会被它拦截"
    Write-Info "它的拦截**不写入保护历史记录**，所以在保护历史里查不到是正常的。"
    Write-Info "SAC 没有排除项机制，只能整体关闭："
    Write-Host ""
    Write-Host ("     reg add `"$ciPath`" /v VerifiedAndReputablePolicyState /t REG_DWORD /d 0 /f") -ForegroundColor Yellow
    Write-Host ""
    Write-Info "（需管理员 + 重启；或直接跑同目录的 fix-smart-app-control.ps1 -State 0）"
}

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)
Write-Info "当前是管理员：$isAdmin"

try {
    $mp = Get-MpComputerStatus -ErrorAction Stop
    Write-Info "实时保护：$($mp.RealTimeProtectionEnabled)   篡改防护：$($mp.IsTamperProtected)   引擎版本：$($mp.AMEngineVersion)"
} catch {
    Write-Info "读 Defender 状态失败：$($_.Exception.Message)"
}

try {
    $dets = @(Get-MpThreatDetection -ErrorAction Stop | Sort-Object InitialDetectionTime -Descending | Select-Object -First 8)
    if ($dets.Count -gt 0) {
        Write-Host ""
        foreach ($d in $dets) {
            $res = ''
            if ($d.Resources -and $d.Resources.Count -gt 0) { $res = ($d.Resources | Select-Object -First 2) -join ' ; ' }
            Write-Host ("  {0}  {1}" -f $d.InitialDetectionTime, $d.ThreatID) -ForegroundColor Yellow
            if ($res) { Write-Host ("      {0}" -f $res) -ForegroundColor DarkGray }
        }
        Write-Host ""
        Write-Info "完整记录：Windows 安全中心 -> 病毒和威胁防护 -> 保护历史记录"
    } else {
        Write-Ok "Defender 没有检测记录（说明不是它隔离的）"
    }
} catch {
    Write-Warn "读检测记录失败（可能需要管理员）：$($_.Exception.Message)"
}

# ==========================================================================
Write-Step "3/5  加 Defender 排除项（预防性：这些是未签名的原生 .node）"

$exclPaths = New-Object System.Collections.Generic.List[string]
$exclPaths.Add((Join-Path $globalRoot '@deepseek-ai\dsh\node_modules'))
$exclPaths.Add($cacheRoot)
if ($sacState -ne 0) {
    Write-Info "注意：SAC 开启时，下面这些排除项对它无效 —— 必须先关 SAC"
}

if ($DryRun) {
    Write-Info "DryRun：跳过排除项设置"
} elseif ($isAdmin) {
    foreach ($p in $exclPaths) {
        try {
            $existing = @(Get-MpPreference -ErrorAction Stop).ExclusionPath
            if ($existing -contains $p) {
                Write-Ok "排除项已存在：$p"
            } else {
                Add-MpPreference -ExclusionPath $p -ErrorAction Stop
                Write-Ok "已加排除：$p"
            }
        } catch {
            Write-Warn "加排除失败（$p）：$($_.Exception.Message)"
        }
    }
} else {
    Write-Warn "不是管理员，脚本没法改 Defender 排除项。请手动加："
    Write-Host ""
    Write-Host "     Windows 安全中心 -> 病毒和威胁防护 -> 管理设置 -> 排除项" -ForegroundColor White
    Write-Host "     -> 添加排除项 -> 文件夹，依次加这两个：" -ForegroundColor White
    Write-Host "       $exclPaths[0]" -ForegroundColor Yellow
    Write-Host "       $exclPaths[1]" -ForegroundColor Yellow
    Write-Host ""
    Write-Info "加完再重跑本脚本。"
}

# ==========================================================================
Write-Step "4/5  补回缺失的原生二进制（不重装 dsh）"

function Get-RegistryTarball {
    param([string]$Pkg, [string]$Ver, [string]$OutFile)
    $url = "https://registry.npmjs.org/$Pkg/-/$Pkg-$Ver.tgz"
    Write-Info "下载：$url"
    $curl = Get-Command 'curl.exe' -ErrorAction SilentlyContinue
    if ($curl) {
        & $curl.Source -L --fail --silent --show-error --max-time 120 -o $OutFile $url
        if ($LASTEXITCODE -eq 0 -and (Test-Path -LiteralPath $OutFile)) { return $true }
    }
    try {
        [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
        Invoke-WebRequest -Uri $url -OutFile $OutFile -UseBasicParsing -TimeoutSec 120
        return (Test-Path -LiteralPath $OutFile)
    } catch {
        Write-Warn "下载失败：$($_.Exception.Message)"
        return $false
    }
}

$needPlatform = (-not $platBinOk)
if (-not $needPlatform -and -not (Test-Path -LiteralPath $localBin)) {
    Write-Ok "二进制齐全，只做兜底复制"
} elseif ($DryRun) {
    Write-Info "DryRun：跳过下载"
} else {
    $ver = $Version
    if (-not $ver) { $ver = '0.1.10' }
    $tmpDir = Join-Path $env:TEMP ('rab-' + [guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Force -Path $tmpDir | Out-Null
    $tgz = Join-Path $tmpDir 'plat.tgz'
    try {
        if (Get-RegistryTarball -Pkg $PlatPkgName -Ver $ver -OutFile $tgz) {
            $tar = Get-Command 'tar.exe' -ErrorAction SilentlyContinue
            if (-not $tar) { $tar = Get-Command 'tar' -ErrorAction SilentlyContinue }
            if (-not $tar) {
                Write-Warn "找不到 tar.exe，无法解包"
            } else {
                & $tar.Source -xzf $tgz -C $tmpDir
                $extracted = Join-Path $tmpDir 'package'
                if (Test-Path -LiteralPath $extracted) {
                    # 放到 dsh 自己的 node_modules 下（加载器会从这里找到）
                    $target = Join-Path (Split-Path -Parent (Split-Path -Parent $mainDir)) $PlatPkgName
                    if (Test-Path -LiteralPath $target) {
                        Remove-Item -LiteralPath $target -Recurse -Force -ErrorAction SilentlyContinue
                    }
                    Move-Item -LiteralPath $extracted -Destination $target -Force
                    Write-Ok "平台包已补到：$target"
                    $platDir = $target
                    $platBin = Join-Path $target $BinRelPath
                    if (Test-Path -LiteralPath $platBin) {
                        $sz2 = [math]::Round((Get-Item $platBin).Length / 1024, 1)
                        if ($sz2 -ge 50) {
                            Write-Ok "原生二进制就位：$platBin（$sz2 KB）"
                            $platBinOk = $true
                        } else {
                            Write-Err "解包后 .node 只有 $sz2 KB —— 下载被截断，换源重试"
                        }
                    } else {
                        Write-Err "解包后仍找不到 .node —— tarball 可能不含预期文件"
                    }
                } else {
                    Write-Err "解包失败"
                }
            }
        }
    } finally {
        Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# 兜底：把 .node 复制到 loader 的 local-build 路径（平台包再出问题时它就是救命稻草）
if ($platBinOk -and (Test-Path -LiteralPath $platBin) -and -not (Test-Path -LiteralPath $localBin)) {
    try {
        $localDir = Split-Path -Parent $localBin
        New-Item -ItemType Directory -Force -Path $localDir | Out-Null
        Copy-Item -LiteralPath $platBin -Destination $localBin -Force
        Write-Ok "已复制一份到 loader 的 local-build 路径（双保险）"
    } catch {
        Write-Warn "复制到 local-build 失败：$($_.Exception.Message)"
    }
}

# ==========================================================================
Write-Step "5/5  验证（真 require 一次）"

$verified = $false
if ($platDir) {
    $probe = @"
try {
  const b = require(process.argv[1]);
  const info = b.getBindingInfo();
  console.log('LOAD_OK|' + JSON.stringify(info));
} catch (e) {
  console.log('LOAD_FAIL|' + (e && e.message ? e.message.split('\n')[0] : String(e)));
}
"@
    try {
        $out = (& node -e $probe $platDir 2>&1 | Out-String).Trim()
        if ($out -match 'LOAD_OK\|(.+)') {
            Write-Ok "原生插件加载成功！"
            Write-Info $Matches[1]
            $verified = $true
        } elseif ($out -match 'LOAD_FAIL\|(.+)') {
            Write-Err "仍然加载失败：$($Matches[1])"
        } else {
            Write-Warn "探测无明确结果：$out"
        }
    } catch {
        Write-Warn "探测异常：$($_.Exception.Message)"
    }
}

# 兜底：关掉 native-cache（跳过往 LOCALAPPDATA 复制），有些防护只拦那一步
if (-not $verified -and $platDir) {
    Write-Info ""
    Write-Info "再试一次：跳过 native-cache 复制（直接加载包内原件）…"
    $old = $env:NARB_DISABLE_NATIVE_CACHE
    $env:NARB_DISABLE_NATIVE_CACHE = '1'
    try {
        $out = (& node -e $probe $platDir 2>&1 | Out-String).Trim()
        if ($out -match 'LOAD_OK\|(.+)') {
            Write-Ok "关掉 native-cache 后加载成功！"
            Write-Info $Matches[1]
            Write-Info "以后启动 dsh 前加一行： `$env:NARB_DISABLE_NATIVE_CACHE='1'"
            $verified = $true
        } elseif ($out -match 'LOAD_FAIL\|(.+)') {
            Write-Warn "还是不行：$($Matches[1])"
        }
    } catch { }
    $env:NARB_DISABLE_NATIVE_CACHE = $old
}

# 直接测 dsh 真正会走的路径
$mainProbe = @"
try {
  require(process.argv[1]);
  console.log('MAIN_OK');
} catch (e) {
  console.log('MAIN_FAIL|' + (e && e.message ? e.message.split('\n')[0] : String(e)));
}
"@
try {
    $out2 = (& node -e $mainProbe $mainDir 2>&1 | Out-String).Trim()
    if ($out2 -match 'MAIN_OK') {
        Write-Ok "主包 require 成功 —— dsh 的插件加载链已打通"
        $verified = $true
    } elseif ($out2 -match 'MAIN_FAIL\|(.+)') {
        Write-Err "主包仍然失败：$($Matches[1])"
    }
} catch {
    Write-Warn "主包探测异常：$($_.Exception.Message)"
}

Write-Host ""
if ($verified) {
    Write-Host "  结论：原生插件已修好，可以启动 dsh 了。" -ForegroundColor Green
    Write-Host ""
    Write-Host "  下一步：" -ForegroundColor White
    Write-Host "    1) 关掉之前所有 dsh / cmd 窗口" -ForegroundColor DarkGray
    Write-Host "    2) 重新启动： dsh.cmd web" -ForegroundColor DarkGray
    Write-Host "    3) 浏览器打开 http://127.0.0.1:3080" -ForegroundColor DarkGray
} else {
    Write-Host "  结论：还没修好。" -ForegroundColor Yellow
    Write-Host "  把上面的输出整段贴回来，我据此给下一步。" -ForegroundColor DarkGray
    Write-Host ""
    Write-Host "  如果下载也失败（校园网抖动），先换个源再试：" -ForegroundColor Gray
    Write-Host "    npm.cmd config set registry https://registry.npmmirror.com" -ForegroundColor Gray
    Write-Host "  如果 npm 日志显示是「可选依赖被跳过」，那不是偶发，重装一次就好：" -ForegroundColor Gray
    Write-Host "    npm.cmd install -g '@deepseek-ai/dsh'" -ForegroundColor Gray
}
Write-Host ""
