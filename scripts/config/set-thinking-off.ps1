<#
.SYNOPSIS
    给本地模型（Ollama）关掉 "雷霆大思考" —— 把 reasoningEfforts.off 映射成 Ollama 认的 none。

.DESCRIPTION
    为什么需要这个：

      Qwen3 是混合思考模型，Ollama 对 thinking-capable 模型【不传 reasoning_effort 就自动开 thinking】。
      dsh 的推理等级开关【关着】时不会发任何 reasoning_effort 字段
      —— 源码里这条分支要求 `model.thinkingLevelMap.off` 是个字符串，
      而 UI 生成的默认映射把 off 写成 null，于是【什么都不发】 -> Ollama 自动开 thinking。

      结果就是：核显上 8B 模型每轮先思考一分钟，dsh 在 Web UI 里看着像卡死。

      修法：给 off 档位填一个 Ollama 认的值 —— none。
      dsh 源码（@earendil-works/pi-ai）里：
          const offValue = model.thinkingLevelMap?.off;
          if (typeof offValue === "string") params.reasoning_effort = offValue;
      off = "none" 时会真的发 reasoning_effort: "none"，Ollama 收到就关掉 thinking。

    为什么不能直接在 Web UI 里改：
      dsh 的 ModelReasoningEfforts 组件里，off 档位的 API 参数值输入框是
      `disabled: disabled || level === 'off' || levelsOnly` —— 锁死的，改不了。

    本脚本会：
      1. 备份 cordis.patch.yml
      2. 找到 provider -> models -> 你的本地模型那条，替换/插入 reasoningEfforts
      3. 用【真 dsh 的 --dump-config】验证结果（唯一权威判据）
      4. 提示是否需要重启 dsh

.PARAMETER Profile
    dsh profile，默认 web。

.PARAMETER ProviderId
    provider ID，默认 ollama-local。

.PARAMETER Model
    模型 ID。留空 = 自动从 provider 块里认第一个模型。

.PARAMETER Mode
    off    = 关掉 thinking（发 reasoning_effort: none）—— 默认
    low    = 只留 low/medium/high，off 置空（回到 UI 默认，Ollama 自动开 thinking）
    remove = 整块删掉 reasoningEfforts（恢复出厂）

.PARAMETER DshHome
    dsh 家目录，默认 %USERPROFILE%\.dsh。

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\set-thinking-off.ps1

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\set-thinking-off.ps1 -Mode remove

.NOTES
    退出码：0 = 成功，1 = 失败
#>

[CmdletBinding()]
param(
    [string] $Profile    = 'web',
    [string] $ProviderId = 'ollama-local',
    [string] $Model      = '',
    [ValidateSet('off', 'low', 'remove')]
    [string] $Mode       = 'off',
    [string] $DshHome    = ''
)

try {
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
} catch {
}
$OutputEncoding = [System.Text.Encoding]::UTF8

$ErrorActionPreference = 'Continue'
$script:Fail = 0

function Write-Ok {
    param([string]$m)
    Write-Host "  [OK]   $m" -ForegroundColor Green
}
function Write-Bad {
    param([string]$m)
    Write-Host "  [X]    $m" -ForegroundColor Red
    $script:Fail++
}
function Write-Warn {
    param([string]$m)
    Write-Host "  [!]    $m" -ForegroundColor Yellow
}
function Write-Info {
    param([string]$m)
    Write-Host "         $m" -ForegroundColor DarkGray
}

if (-not $DshHome) {
    if ($env:DSH_HOME) { $DshHome = $env:DSH_HOME }
    else { $DshHome = Join-Path $env:USERPROFILE '.dsh' }
}
$patchFile = Join-Path $DshHome ('profiles\' + $Profile + '\cordis.patch.yml')

Write-Host ""
Write-Host "  本地模型 thinking 开关" -ForegroundColor White
Write-Host "  profile=$Profile  provider=$ProviderId  mode=$Mode" -ForegroundColor DarkGray
Write-Host ""

if (-not (Test-Path -LiteralPath $patchFile)) {
    Write-Bad ("找不到 " + $patchFile)
    Write-Info "先在 Web UI 里建好 provider，或跑 setup-memory.ps1"
    exit 1
}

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

# 读原文（记住有没有 BOM，写回时保持）
$raw = Get-Content -LiteralPath $patchFile -Raw -Encoding UTF8
$hadBom = $false
$bytes = [System.IO.File]::ReadAllBytes($patchFile)
if ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF) {
    $hadBom = $true
    $raw = [System.Text.Encoding]::UTF8.GetString($bytes, 3, $bytes.Length - 3)
}

$lines = [System.Collections.Generic.List[string]]::new()
foreach ($l in ($raw -split "`r?`n")) { $lines.Add($l) }

# ---------------------------------------------------------------------------
Write-Host "  === 定位 provider 和模型 ===" -ForegroundColor Cyan
Write-Host ("  " + ('-' * 68)) -ForegroundColor DarkGray

$provIdx = -1
$provIndent = 0
for ($i = 0; $i -lt $lines.Count; $i++) {
    if ($lines[$i] -match ('^(\s*)' + [regex]::Escape($ProviderId) + ':\s*$')) {
        $provIdx = $i
        $provIndent = $matches[1].Length
        break
    }
}
if ($provIdx -lt 0) {
    Write-Bad ("patch 里找不到 provider '" + $ProviderId + "'")
    exit 1
}
Write-Ok ("provider '" + $ProviderId + "' 在第 " + ($provIdx + 1) + " 行")

# provider 块的结束
$provEnd = $lines.Count
for ($i = $provIdx + 1; $i -lt $lines.Count; $i++) {
    $t = $lines[$i].Trim()
    if ($t -eq '') { continue }
    $ind = ($lines[$i] -replace '^(\s*).*$', '$1').Length
    if ($t.StartsWith('#')) { if ($ind -le $provIndent) { $provEnd = $i; break }; continue }
    if ($ind -lt $provIndent) { $provEnd = $i; break }
}

# 找 models: 段和模型条目
$modelsIdx = -1
$modelsIndent = 0
for ($i = $provIdx + 1; $i -lt $provEnd; $i++) {
    if ($lines[$i] -match '^(\s*)models:\s*$') {
        $modelsIdx = $i
        $modelsIndent = $matches[1].Length
        break
    }
}
if ($modelsIdx -lt 0) {
    Write-Bad "provider 块里没有 models: 段"
    exit 1
}

$modelIdx = -1
$modelIndent = 0
$foundId = ''
for ($i = $modelsIdx + 1; $i -lt $provEnd; $i++) {
    if ($lines[$i] -match '^(\s*)-\s+id:\s*(\S+)\s*$') {
        $modelIdx = $i
        $modelIndent = $matches[1].Length
        $foundId = $matches[2]
        break
    }
}
if ($modelIdx -lt 0) {
    Write-Bad "models: 段里没有模型条目"
    exit 1
}
if ($Model -and $foundId -ne $Model) {
    Write-Warn ("模型 ID 是 '" + $foundId + "'，与你指定的 '" + $Model + "' 不同 —— 以 patch 里的为准")
}
$Model = $foundId
Write-Ok ("模型 = " + $Model + "（第 " + ($modelIdx + 1) + " 行）")

# 模型条目的结束（下一个同级或更浅的非空行）
$modelEnd = $lines.Count
for ($i = $modelIdx + 1; $i -lt $lines.Count; $i++) {
    $t = $lines[$i].Trim()
    if ($t -eq '') { continue }
    $ind = ($lines[$i] -replace '^(\s*).*$', '$1').Length
    if ($t.StartsWith('#')) { if ($ind -le $modelIndent) { $modelEnd = $i; break }; continue }
    if ($ind -le $modelIndent) { $modelEnd = $i; break }
}

# ---------------------------------------------------------------------------
Write-Host ""
Write-Host "  === 改写 reasoningEfforts ===" -ForegroundColor Cyan
Write-Host ("  " + ('-' * 68)) -ForegroundColor DarkGray

# 找已有的 reasoningEfforts 块
$reIdx = -1
for ($i = $modelIdx + 1; $i -lt $modelEnd; $i++) {
    if ($lines[$i] -match '^(\s*)reasoningEfforts:\s*$') { $reIdx = $i; break }
}
$reEnd = $modelEnd
if ($reIdx -ge 0) {
    $reIndent = ($lines[$reIdx] -replace '^(\s*).*$', '$1').Length
    for ($i = $reIdx + 1; $i -lt $modelEnd; $i++) {
        $t = $lines[$i].Trim()
        if ($t -eq '') { continue }
        $ind = ($lines[$i] -replace '^(\s*).*$', '$1').Length
        if ($ind -le $reIndent) { $reEnd = $i; break }
    }
}

$childIndent = ' ' * ($modelIndent + 2)
$newBlock = @()

if ($Mode -eq 'off') {
    $newBlock = @(
        ($childIndent + 'reasoningEfforts:'),
        ($childIndent + '  off: none'),
        ($childIndent + '  low: low'),
        ($childIndent + '  medium: medium'),
        ($childIndent + '  high: high')
    )
    Write-Ok "将写入： off: none  low: low  medium: medium  high: high"
    Write-Info 'off=none -> dsh 会发 reasoning_effort: "none" -> Ollama 关掉 thinking'

} elseif ($Mode -eq 'low') {
    $newBlock = @(
        ($childIndent + 'reasoningEfforts:'),
        ($childIndent + '  low: low'),
        ($childIndent + '  medium: medium'),
        ($childIndent + '  high: high')
    )
    Write-Ok "将写入： low: low  medium: medium  high: high（不含 off 档）"
    Write-Info "这样 Ollama 仍会自动开 thinking，只是可以在会话里选 Low"
} else {
    Write-Ok "将删除 reasoningEfforts 块（恢复出厂）"
}

if ($reIdx -ge 0) {
    $lines.RemoveRange($reIdx, $reEnd - $reIdx)
    $lines.InsertRange($reIdx, [string[]]$newBlock)
    Write-Info ("替换了原有的 reasoningEfforts 块（第 " + ($reIdx + 1) + " 行起）")
} elseif ($newBlock.Count -gt 0) {
    # 插到模型条目的最后一个非空行之后
    $ins = $modelEnd
    for ($i = $modelEnd - 1; $i -gt $modelIdx; $i--) {
        if ($lines[$i].Trim() -ne '') { $ins = $i + 1; break }
    }
    $lines.InsertRange($ins, [string[]]$newBlock)
    Write-Info ("在第 " + $ins + " 行后插入了 reasoningEfforts")
}

# ---------------------------------------------------------------------------
Write-Host ""
Write-Host "  === 备份 + 写回 ===" -ForegroundColor Cyan
Write-Host ("  " + ('-' * 68)) -ForegroundColor DarkGray

$chk = Get-BrokenPatchPath $raw
$brokenPaths = @($chk[0])
foreach ($w in @($chk[1])) { Write-Warn2 ("patch 里的路径不存在（纯 ASCII，可能是别的问题）：" + $w) }
if ($brokenPaths.Count -gt 0) {
    Write-Bad "patch 里的中文路径已经被写坏了 —— 拒绝写回（写一次坏一次）"
    foreach ($b in $brokenPaths) { Write-Info ("  " + $b) }
    Write-Info "修法：跑 fix-mcp-memory.ps1（它用 node 重新生成整段配置，中文不会坏）"
    Write-Info "或者手动把 patch 里的路径改回正确的，再跑本脚本"
    Write-Host ""
    Write-Info "本次改动【没有写回】，patch 保持原样。"
    exit 1
}

$stamp = (Get-Date -Format 'yyyyMMdd-HHmmss')
$bak = $patchFile + '.bak-' + $stamp
Copy-Item -LiteralPath $patchFile -Destination $bak -Force
Write-Ok ("已备份 -> " + (Split-Path -Leaf $bak))

$outText = ($lines -join "`r`n")
$enc = New-Object System.Text.UTF8Encoding($hadBom)
[System.IO.File]::WriteAllText($patchFile, $outText, $enc)
Write-Ok ("已写回 " + $patchFile)

# ---------------------------------------------------------------------------
Write-Host ""
Write-Host "  === 真 dsh 验证（唯一权威） ===" -ForegroundColor Cyan
Write-Host ("  " + ('-' * 68)) -ForegroundColor DarkGray

$dshCmd = $null
$cands = @()
if ($env:APPDATA) { $cands += (Join-Path $env:APPDATA 'npm\dsh.cmd') }
if ($env:ProgramFiles) { $cands += (Join-Path $env:ProgramFiles 'nodejs\dsh.cmd') }
foreach ($c in $cands) {
    if ($c -and (Test-Path -LiteralPath $c)) { $dshCmd = $c; break }
}
if (-not $dshCmd) {
    $g = Get-Command 'dsh.cmd' -ErrorAction SilentlyContinue
    if ($g) { $dshCmd = $g.Source }
}
if (-not $dshCmd) {
    $g = Get-Command 'dsh.exe' -ErrorAction SilentlyContinue
    if ($g) { $dshCmd = $g.Source }
}
if (-not $dshCmd) {
    # 兜底：任意名为 dsh 的可执行，但排除 .ps1（会被执行策略拦）
    $g = Get-Command 'dsh' -ErrorAction SilentlyContinue
    if ($g -and $g.Source -and ($g.Source -notmatch '\.ps1$')) { $dshCmd = $g.Source }
}
if (-not $dshCmd) {
    Write-Warn "找不到 dsh.cmd，跳过验证（改动已写入）"
    exit $script:Fail
}

$prev = $ErrorActionPreference
$ErrorActionPreference = 'Continue'
try {
    $dump = & $dshCmd --profile $Profile --dump-config 2>$null | Out-String
    $code = $LASTEXITCODE
} catch {
    $dump = $_ | Out-String
    $code = -1
} finally {
    $ErrorActionPreference = $prev
}

if ($code -ne 0 -or -not $dump) {
    Write-Bad ("dsh --dump-config 失败（退出码 " + $code + "）—— YAML 可能被改坏了")
    Write-Info ("用备份还原： Copy-Item '" + (Split-Path -Leaf $bak) + "' '" + (Split-Path -Leaf $patchFile) + "' -Force")
    exit 1
}

$dlines = $dump -split "`r?`n"
$found = $false
for ($i = 0; $i -lt $dlines.Count; $i++) {
    if ($dlines[$i] -match '^\s*reasoningEfforts:\s*$') {
        Write-Ok ("有效配置第 " + ($i + 1) + " 行有 reasoningEfforts：")
        for ($j = $i; $j -lt [Math]::Min($i + 5, $dlines.Count); $j++) {
            Write-Host ("    " + $dlines[$j].TrimEnd()) -ForegroundColor DarkGray
        }
        $found = $true
        break
    }
}

if ($Mode -eq 'remove') {
    if ($found) { Write-Bad "块还在，删除没生效" }
    else { Write-Ok "确认已移除" }
} else {
    if (-not $found) {
        Write-Bad "有效配置里没有 reasoningEfforts —— 改动没生效"
        Write-Info ("用备份还原： Copy-Item '" + (Split-Path -Leaf $bak) + "' '" + (Split-Path -Leaf $patchFile) + "' -Force")
        exit 1
    }
    if ($Mode -eq 'off') {
        $hasNone = $false
        for ($i = 0; $i -lt $dlines.Count; $i++) {
            # YAML 1.1 里 off 是布尔值，序列化器会写成 'off': none —— 两种都要认
            if ($dlines[$i] -match "^\s*'?off'?:\s*none\s*$") { $hasNone = $true; break }
        }
        if ($hasNone) { Write-Ok "off: none 已在有效配置里 —— dsh 会发 reasoning_effort: none，thinking 已关" }
        else { Write-Bad "off 档不是 none" }
    }
}

# ---------------------------------------------------------------------------
Write-Host ""
Write-Host "  ---------------- 结论 ----------------" -ForegroundColor White
Write-Host ""
if ($script:Fail -eq 0) {
    Write-Host "  ✅ 改完并验证通过" -ForegroundColor Green
    Write-Host ""
    Write-Info "接下来【重启 dsh】，否则跑的还是旧配置："
    Write-Info "  powershell -ExecutionPolicy Bypass -File .\start-dsh-background.ps1 -Stop"
    Write-Info "  powershell -ExecutionPolicy Bypass -File .\start-dsh-background.ps1"
    Write-Host ""
    Write-Info "然后新开会话选本地模型，问一句简单的话看是不是秒回。"
    Write-Info "如果还是慢，说明 Ollama 那边还有别的原因，跑 test-local-model.ps1 看第 3 步耗时。"
} else {
    Write-Host ("  ❌ " + $script:Fail + " 项没过") -ForegroundColor Red
    Write-Host ""
    Write-Info ("备份在 " + (Split-Path -Leaf $bak) + "，可以还原。")
}
Write-Host ""
exit $script:Fail
