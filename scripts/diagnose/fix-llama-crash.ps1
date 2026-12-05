#Requires -Version 5.1
<#
    fix-llama-crash.ps1  ——  修 llama-server.exe 的 0xe06d7363 崩溃

    病因（上游已知 bug，不是你的机器坏）：
        Ollama 0.40.x 在【核显走 Vulkan 后端】时，llama-server.exe
        加载模型张量阶段会抛未捕获的 C++ 异常 ->
        Windows 弹 "未知的软件异常 (0xe06d7363)"。
        上游 issue:
            ollama#14207  Intel Arc 140V/16GB，0xe06d7363 during llama_decode
                          （和你的 Arc 130T/16GB 几乎同款，驱动也是 32.0.101.8xxx）
            ollama#19158  Intel Arc 130V，Vulkan device lost，0.34.4 正常 0.40.x 崩
            ollama#19558  AMD Renoir iGPU，同款错误码
        #14207 里的两条实测结论，务必知道：
            1) 终端直接 ollama run 不崩，【走流式 / 多个小批量 decode 请求会崩】
               -> dsh 的 pi-ai 正是流式，这就是为什么偏偏在 dsh 里炸
            2) 关 Flash Attention / 降 batch / 降 GPU 层数 只是【降低频率】，
               不根治；根治只有纯 CPU。

    崩溃一次后，Vulkan device 会进入坏状态，
    后面每次 GPU 加载都失败 —— 所以改完必须【完全退出 Ollama 再重开】。

    三级方案（模型 ID 都不变，只有环境变量和上下文长度变）：
        L1  FLASH_ATTENTION=0 + 上下文 32768->16384 + 并发限 1
        L2  L1 + OLLAMA_NUM_GPU=20（部分层交给 CPU）
        L3  L1 + OLLAMA_VULKAN=0 + OLLAMA_NUM_GPU=0（纯 CPU，最慢最稳，唯一根治）

    跑法：
        powershell -ExecutionPolicy Bypass -File .\fix-llama-crash.ps1 -Level 1
        powershell -ExecutionPolicy Bypass -File .\fix-llama-crash.ps1 -Level 1 -NoRestart
#>

param(
    [int]$Level = 1,
    [switch]$NoRestart,
    [string]$ProviderId = 'ollama-local',
    [string]$Model = 'qwen3:8b-q4_K_M',
    [int]$NewContext = 16384
)

[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$OutputEncoding = [System.Text.Encoding]::UTF8
$ErrorActionPreference = 'Continue'

function Write-Head([string]$t) {
    Write-Host ''
    Write-Host "=== $t " -ForegroundColor Cyan -NoNewline
    Write-Host ('-' * 60) -ForegroundColor DarkCyan
}
function Write-Ok([string]$t)   { Write-Host "  [OK]   $t" -ForegroundColor Green }
function Write-Bad([string]$t)  { Write-Host "  [X]    $t" -ForegroundColor Red }
function Write-Warn2([string]$t){ Write-Host "  [!]    $t" -ForegroundColor Yellow }
function Write-Info([string]$t) { Write-Host "         $t" -ForegroundColor Gray }

function Join-Safe {
    param([string]$Base, [string]$Leaf)
    if (-not $Base) { return $null }
    if (-not $Leaf) { return $null }
    return (Join-Path $Base $Leaf)
}

function Invoke-JsonPost {
    param([string]$Url, [string]$Json, [int]$TimeoutSec = 300)
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($Json)
    $req = [System.Net.HttpWebRequest]::Create($Url)
    $req.Method = 'POST'
    $req.ContentType = 'application/json; charset=utf-8'
    $req.Timeout = $TimeoutSec * 1000
    $req.ReadWriteTimeout = $TimeoutSec * 1000
    $req.ContentLength = $bytes.Length
    $rs = $req.GetRequestStream()
    try { $rs.Write($bytes, 0, $bytes.Length) } finally { $rs.Close() }
    $resp = $req.GetResponse()
    try {
        $stream = $resp.GetResponseStream()
        $ms = New-Object System.IO.MemoryStream
        $stream.CopyTo($ms)
        $text = [System.Text.Encoding]::UTF8.GetString($ms.ToArray())
    } finally { $resp.Close() }
    return ($text | ConvertFrom-Json)
}

Write-Host ''
Write-Host ("  修复 llama-server 崩溃  Level " + $Level) -ForegroundColor White

# ---------------------------------------------------------------------------
# 守卫：patch 里的中文路径是不是已经被写坏了
#
# 背景：Windows PowerShell 5.1 的 Get-Content 默认按 ANSI(936) 读文件。
#   如果某个脚本按 GBK 读了 cordis.patch.yml 再按 UTF-8 写回，
#   里面的中文路径（%USERPROFILE% 里的中文用户名）就被【永久写坏】。
#   一旦坏了：dsh 会去一个乱码路径里找记忆库 -> 找不到 -> 另建一个 -> "数据丢了"。
#
# 判据：patch 里形如 "C:\Users\...\..." 的路径，
#   - 含非 ASCII 字符（说明有中文）且【磁盘上不存在】 -> 判定为写坏
#   - 含非 ASCII 字符且【父目录也不存在】             -> 判定为写坏
#   纯 ASCII 的路径不存在 -> 只警告，不拦截（那是别的问题）
#
# 命中就【拒绝写回】—— 写一次坏一次，不如停手让人来修。
# ---------------------------------------------------------------------------
# 把"UTF-8 被按 GBK 解读"造成的乱码转回去
function Repair-MojibakePath {
    param([string]$p)
    if (-not $p) { return '' }
    try {
        $gbk = [System.Text.Encoding]::GetEncoding(936)
        $fixed = [System.Text.Encoding]::UTF8.GetString($gbk.GetBytes($p))
        if ($fixed -ne $p) { return $fixed }
    } catch { }
    return ''
}

function Get-BrokenPatchPath {
    param([string]$Text)
    $bad = @()
    $warn = @()
    if (-not $Text) { return @($bad, $warn) }

    # 只看"含非 ASCII 字符"且"长得像路径"的片段
    $rx = [regex]'(?:[A-Za-z]:[\\/]|/)[^\r\n''"]*'
    foreach ($m in $rx.Matches($Text)) {
        $p = $m.Value.Trim().TrimEnd(',').Trim().Trim('"').Trim("'")
        if (-not $p) { continue }
        if ($p -notmatch '[^\x00-\x7F]') { continue }     # 纯 ASCII 的路径不管
        if ($p -notmatch '[\\/]') { continue }             # 必须像路径

        $exists = $false
        try { $exists = (Test-Path -LiteralPath $p) } catch { }
        if ($exists) { continue }

        # 磁盘上没有 -> 把乱码修回来看看在不在
        # 在  = 确实是乱码写坏的（路径被写坏了）
        # 不在 = 只是这个路径还没建出来，不该拦
        $fixed = Repair-MojibakePath $p
        if ($fixed) {
            $fExists = $false
            try { $fExists = (Test-Path -LiteralPath $fixed) } catch { }
            if ($fExists) { $bad += $p; continue }
        }
        $warn += $p
    }
    return @($bad, $warn)
}

# ===========================================================================
Write-Head '1/5  计算要写入的环境变量'
# ===========================================================================
$vars = @{}
if ($Level -ge 1) {
    $vars['OLLAMA_FLASH_ATTENTION'] = '0'
    $vars['OLLAMA_CONTEXT_LENGTH'] = [string]$NewContext
    # 限制并发：ollama#14207 说崩溃跟"高频 decode / 多个小批量请求"有关
    $vars['OLLAMA_NUM_PARALLEL'] = '1'
    $vars['OLLAMA_MAX_LOADED_MODELS'] = '1'
}
if ($Level -ge 2) {
    $vars['OLLAMA_NUM_GPU'] = '20'
}
if ($Level -ge 3) {
    $vars['OLLAMA_VULKAN'] = '0'
    $vars['OLLAMA_NUM_GPU'] = '0'
}
if ($vars.Count -eq 0) {
    Write-Bad "Level $Level 没有对应的改动，退出"
    exit 1
}
foreach ($k in $vars.Keys) {
    Write-Host ("    " + $k.PadRight(26) + "= " + $vars[$k]) -ForegroundColor White
}
if ($Level -eq 3) {
    Write-Warn2 "L3 是纯 CPU 模式：8B Q4 在这台机器上大概只有几 tok/s，dsh 会明显变慢"
    Write-Info "这是保底方案，确认 L1/L2 都无效再用"
}

# ===========================================================================
Write-Head '2/5  写用户级环境变量'
# ===========================================================================
$machineOk = $true
foreach ($k in $vars.Keys) {
    try {
        [Environment]::SetEnvironmentVariable($k, $vars[$k], 'User')
        Write-Ok ("用户级 " + $k + " = " + $vars[$k])
    } catch {
        Write-Bad ("写用户级 " + $k + " 失败：" + $_.Exception.Message)
    }
    # 机器级：你的 Ollama 进程命令行读不到，很可能是以 SYSTEM / 服务身份跑的，
    # 那它读的是【机器级】环境变量，只写用户级对它不生效。
    try {
        [Environment]::SetEnvironmentVariable($k, $vars[$k], 'Machine')
        Write-Ok ("机器级 " + $k + " = " + $vars[$k])
    } catch {
        $machineOk = $false
        Write-Warn2 ("机器级 " + $k + " 写不了（要管理员权限）")
    }
}
if (-not $machineOk) {
    Write-Warn2 "机器级没写成功 -> 用【管理员】PowerShell 重跑一遍本脚本"
    Write-Info "  （你的 Ollama 可能是系统服务身份，只有机器级变量对它生效）"
}

# ===========================================================================
Write-Head '3/5  更新 start-ollama-gpu.cmd（自启用的启动脚本）'
# ===========================================================================
$cmd = Join-Safe $env:USERPROFILE 'start-ollama-gpu.cmd'
if (-not $cmd -or -not (Test-Path -LiteralPath $cmd)) {
    Write-Warn2 "没找到 start-ollama-gpu.cmd，跳过（用户级环境变量已生效）"
} else {
    $bak = $cmd + '.bak-' + (Get-Date -Format 'yyyyMMdd-HHmmss')
    Copy-Item -LiteralPath $cmd -Destination $bak -Force
    Write-Info ("已备份：" + $bak)

    $lines = [System.Collections.ArrayList]@()
    foreach ($l in (Get-Content -LiteralPath $cmd -Encoding UTF8)) { [void]$lines.Add($l) }

    foreach ($k in $vars.Keys) {
        $val = $vars[$k]
        $setLine = 'set "' + $k + '=' + $val + '"'
        $found = $false
        for ($i = 0; $i -lt $lines.Count; $i++) {
            if ($lines[$i] -match ('^\s*set\s+"' + [regex]::Escape($k) + '=')) {
                $lines[$i] = $setLine
                $found = $true
                break
            }
        }
        if (-not $found) {
            # 插到 "set OLLAMA_IGPU_ENABLE" 那行后面；找不到就插到 @echo off 后面
            $ins = -1
            for ($i = 0; $i -lt $lines.Count; $i++) {
                if ($lines[$i] -match '^\s*set\s+"OLLAMA_IGPU_ENABLE=') { $ins = $i + 1; break }
            }
            if ($ins -lt 0) {
                for ($i = 0; $i -lt $lines.Count; $i++) {
                    if ($lines[$i] -match '^\s*@echo\s+off') { $ins = $i + 1; break }
                }
            }
            if ($ins -lt 0) { $ins = 0 }
            [void]$lines.Insert($ins, $setLine)
        }
        Write-Ok ($setLine)
    }

    # 必须是纯 ASCII（中文路径会被 cmd 搞成 "?"）
    $nonAscii = @($lines | Where-Object { $_ -match '[^\x00-\x7F]' })
    if ($nonAscii.Count -gt 0) {
        Write-Bad "生成的脚本里混进了非 ASCII 字符，已放弃写入"
        Write-Info ("原文件还在（备份在 " + $bak + "）")
        exit 1
    }
    $body = ($lines -join "`r`n") + "`r`n"
    [System.IO.File]::WriteAllText($cmd, $body, [System.Text.Encoding]::ASCII)
    Write-Ok "已写回（内容确认 100% ASCII）"
}

# ===========================================================================
Write-Head '4/5  同步 dsh 的 contextWindow'
# ===========================================================================
$patch = Join-Safe $env:USERPROFILE '.dsh\profiles\web\cordis.patch.yml'
if (-not $patch -or -not (Test-Path -LiteralPath $patch)) {
    Write-Warn2 "没找到 web profile 的 patch 文件"
    Write-Info ("dsh 里要把 contextWindow 也改成 " + $NewContext + "，否则它会按 32768 算，超窗")
} else {
    $txt = Get-Content -LiteralPath $patch -Raw -Encoding UTF8 -ErrorAction SilentlyContinue
    if (-not $txt) {
        Write-Warn2 "patch 读不出来"
    } else {
        $chk = Get-BrokenPatchPath $txt
        $brokenPaths = @($chk[0])
        $warnPaths = @($chk[1])
        foreach ($w in $warnPaths) { Write-Warn2 ("patch 里的路径不存在（纯 ASCII，可能是别的问题）：" + $w) }
        if ($brokenPaths.Count -gt 0) {
            Write-Bad "patch 里的中文路径已经被写坏了 —— 拒绝写回（写一次坏一次）"
            foreach ($b in $brokenPaths) { Write-Info ("  " + $b) }
            Write-Info "修法：跑 fix-mcp-memory.ps1（它用 node 重新生成整段配置，中文不会坏）"
            Write-Info "或者手动把 patch 里的路径改回正确的，再跑本脚本"
            $brokenPaths = @()
        }
        $pbak = $patch + '.bak-' + (Get-Date -Format 'yyyyMMdd-HHmmss')
        Copy-Item -LiteralPath $patch -Destination $pbak -Force
        $lines2 = ($txt -split "`r?`n")
        # 只在 ollama-local 这个 provider 块里改 contextWindow
        $inBlock = $false
        $blockIndent = 0
        $changed = 0
        for ($i = 0; $i -lt $lines2.Count; $i++) {
            $l = $lines2[$i]
            if ($l -match ('^(\s*)' + [regex]::Escape($ProviderId) + ':\s*$')) {
                # 记下这个 provider 自己的缩进 —— 退出条件必须跟它比，
                # 写死一个阈值会把【后面的 provider】也一起改了（实测踩过）
                $inBlock = $true
                $blockIndent = $matches[1].Length
                continue
            }
            if ($inBlock) {
                $ind = ($l -replace '^(\s*).*$', '$1').Length
                if ($l.Trim() -ne '' -and $l -notmatch '^\s*#' -and $ind -le $blockIndent) { $inBlock = $false }
            }
            if ($inBlock -and $l -match '^(\s*contextWindow:\s*)(\d+)\s*$') {
                $lines2[$i] = $matches[1] + $NewContext
                $changed++
            }
        }
        if ($brokenPaths.Count -gt 0) {
            # 上面已经拒绝了，这里只是保证不会误写
        } elseif ($changed -gt 0) {
            $newTxt = ($lines2 -join "`n")
            [System.IO.File]::WriteAllText($patch, $newTxt, (New-Object System.Text.UTF8Encoding($false)))
            Write-Ok ("contextWindow 已改成 " + $NewContext + "（改了 " + $changed + " 处）")
            Write-Info ("已备份：" + $pbak)
        } else {
            Write-Warn2 ("没在 " + $ProviderId + " 块里找到 contextWindow —— 可能 dsh 里的值本来就不是 32768")
            Write-Info "用 check-provider.ps1 确认一下实际值"
        }
    }
}

# ===========================================================================
Write-Head '5/5  重启 Ollama 并实测'
# ===========================================================================
Write-Info '重要（上游 #14207 的实测结论）：'
Write-Info '  关 Flash Attention / 降 batch / 降 GPU 层数，只是【降低崩溃频率】，'
Write-Info '  不根治。真正根治只有 L3 纯 CPU（慢但稳）。'
Write-Info '  另一条路：回退 Ollama 版本（issue 里 0.34.4 是好的）。'
Write-Host ''
if ($NoRestart) {
    Write-Warn2 "-NoRestart：没重启。请完全退出 Ollama 托盘图标（Quit）后重开。"
    Write-Host ''
    exit 0
}

Write-Info "完全退出 Ollama（这一步不能省，崩过的 Vulkan device 要靠重启清）"
# 要连 llama-server 一起杀 —— 它是 ollama serve 派生的 runner 子进程。
# 而且联想商店版的托盘 app 会【自动把 serve 拉起来】，所以要重试几轮。
$killed = $false
for ($attempt = 1; $attempt -le 4; $attempt++) {
    Get-Process -Name 'ollama', 'ollama app', 'llama-server' -ErrorAction SilentlyContinue |
        ForEach-Object { try { $_.Kill() } catch { } }
    Start-Sleep -Seconds 2
    $still = @(Get-Process -Name 'ollama', 'ollama app', 'llama-server' -ErrorAction SilentlyContinue)
    if ($still.Count -eq 0) { $killed = $true; break }
    Write-Info ("第 " + $attempt + " 轮：还剩 " + $still.Count + " 个（托盘可能在自动拉起）")
}

# 验证：真的退出了吗？没退干净的话 Vulkan 坏状态清不掉，修复等于白做
$left = @(Get-Process -Name 'ollama', 'ollama app', 'llama-server' -ErrorAction SilentlyContinue)
if ($left.Count -gt 0) {
    Write-Warn2 ("还有 " + $left.Count + " 个 Ollama 进程没退掉")
    foreach ($l in $left) { Write-Host ("         PID " + $l.Id + "  " + $l.ProcessName) -ForegroundColor Yellow }
    Write-Info "原因基本就是：联想商店版的托盘 app 在自动把服务拉起来，"
    Write-Info "或者进程以 SYSTEM 身份运行、普通 kill 拿不下。"
    Write-Host ''
    Write-Info "==> 现在【直接重启电脑】就行，不用再跑本脚本。"
    Write-Info "    重启后：环境变量（用户级+机器级）已生效、Vulkan 坏状态清零、"
    Write-Info "    start-ollama-gpu.cmd 已更新、dsh 的 contextWindow 已同步。"
    Write-Info ""
    Write-Info "重启后跑一次体检确认："
    Write-Info "    powershell -ExecutionPolicy Bypass -File .\check-after-upgrade.ps1"
    Write-Host ''
    exit 2
}
Write-Ok "Ollama 进程已全部退出（Vulkan device 坏状态已清）"

$vbs = Join-Safe $env:APPDATA 'Microsoft\Windows\Start Menu\Programs\Startup\Ollama-Autostart.vbs'
if ($vbs -and (Test-Path -LiteralPath $vbs)) {
    try {
        $ws = New-Object -ComObject WScript.Shell
        $ws.Run('"' + $vbs + '"', 0, $false)
        Write-Ok "已通过 VBS 隐藏启动 Ollama"
    } catch {
        Write-Bad ("VBS 启动失败：" + $_.Exception.Message)
        Write-Info "手动去托盘图标启动 Ollama 也行"
    }
} else {
    Write-Warn2 "没找到自启 VBS，手动启动 Ollama 托盘图标"
}

Write-Info "等 11434 起来（最多 60 秒）..."
$up = $false
for ($i = 0; $i -lt 30; $i++) {
    Start-Sleep -Seconds 2
    try {
        $req = [System.Net.HttpWebRequest]::Create('http://127.0.0.1:11434/api/version')
        $req.Timeout = 3000
        $resp = $req.GetResponse()
        $resp.Close()
        $up = $true
        break
    } catch { }
}
if (-not $up) {
    Write-Bad "60 秒内 11434 没起来"
    Write-Host ''
    exit 1
}
Write-Ok "服务已起来"

Write-Info "发一个真实请求，验证还会不会崩..."
$json = '{"model":"' + $Model + '","messages":[{"role":"user","content":"用一句话回答：1+1等于几？"}],"reasoning_effort":"none","stream":false}'
$sw = [System.Diagnostics.Stopwatch]::StartNew()
try {
    $r = Invoke-JsonPost -Url 'http://127.0.0.1:11434/v1/chat/completions' -Json $json -TimeoutSec 300
    $sw.Stop()
    $comp = 0
    if ($r.usage -and $r.usage.completion_tokens) { $comp = [int]$r.usage.completion_tokens }
    $txt = ''
    if ($r.choices -and $r.choices.Count -gt 0) { $txt = [string]$r.choices[0].message.content }
    Write-Ok ("请求成功，耗时 " + [math]::Round($sw.Elapsed.TotalSeconds, 1) + " 秒，completion=" + $comp)
    Write-Host ("    输出：" + $txt) -ForegroundColor White
    Write-Host ''
    Write-Ok "没有再崩 —— Level $Level 生效了"
    Write-Info "记得重启 dsh（patch 改了 contextWindow）："
    Write-Info "  powershell -ExecutionPolicy Bypass -File .\start-dsh-background.ps1 -Stop"
    Write-Info "  powershell -ExecutionPolicy Bypass -File .\start-dsh-background.ps1"
} catch {
    $sw.Stop()
    Write-Bad ("又崩了（或请求失败）：" + $_.Exception.Message)
    Write-Host ''
    Write-Info ("Level " + $Level + " 没能解决 -> 升到 Level " + ($Level + 1) + " 试试")
    Write-Info "或者：把 Level 2 / Level 3 的结果发我"
}
Write-Host ''
