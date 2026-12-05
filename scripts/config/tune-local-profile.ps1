#Requires -Version 5.1
<#
    tune-local-profile.ps1  ——  把本地 8B 的 profile 调成"小模型能喘气"的形态

    它一次性解决三件事（都写在同一个 patch 文件里）：

      1) 上下文窗口   provider 的 contextWindow / maxTokens 调到装得下的值
      2) 工具集       把本地小模型用不上的工具从 agent preset 里摘掉
      3) 压缩策略     给 compaction-basic 一份适合小窗口的 headroom

    ── 为什么必须动 preset（这是本脚本最关键的地方）──────────────────────
    dsh 的 web profile 是分两层挂工具的（源码依据见路线图 A0.40）：

        第 1 层  dsh-base bundle        ->  宿主层（host plane）工具行
        第 2 层  dsh-web-app bundle      ->  把上面那些宿主行全部 disabled: true
        第 3 层  dsh-web-app/presets/
                 standard.patch.yml      ->  agent preset 重新挂一遍工具

    也就是说：真正给 agent 提供工具的，是 preset 里那份 plugins 清单。
    dsh 官方升级指南的原文意思是：顶层 patch 打到 tool-subagent-control 上，
    够不到 preset 里面的子行，只会改到那个已经被禁用的宿主行。

    所以只写一行 "- id: tool-workflow / disabled: true" 是【没有用的】。
    唯一有效的办法是：把 preset-standard 这一行整个 config 重述一遍，
    在它的 config.plugins 清单里删掉不要的工具行。

    同一个道理：compaction-basic 也是住在 preset 里（preset 的 compaction 组内），
    你在 patch 顶层写 compaction-basic 只会改到那个已经被禁用的宿主行 ——
    真正生效的那份 headroomTokens 仍然是默认的 65536，
    于是压缩插件抛 "leaving no pressure budget"。这正是本脚本要修的东西。

    ── 跑法 ──────────────────────────────────────────────────────────────
        powershell -ExecutionPolicy Bypass -File .\tune-local-profile.ps1
        powershell -ExecutionPolicy Bypass -File .\tune-local-profile.ps1 -WhatIf
        powershell -ExecutionPolicy Bypass -File .\tune-local-profile.ps1 -KeepAllTools
        powershell -ExecutionPolicy Bypass -File .\tune-local-profile.ps1 -ContextWindow 16384

    改完必须【完全重启 dsh】，并且【新开一个会话】才能看到效果。

    只改一个文件： %USERPROFILE%\.dsh\profiles\<profile>\cordis.patch.yml
#>

[CmdletBinding()]
param(
    [int]    $ContextWindow  = 32768,
    [int]    $MaxTokens      = 2048,
    [int]    $HeadroomTokens = 1024,
    [double] $ThresholdRatio = 0.8,
    [double] $RetainRatio    = 0.16,
    [string] $Profile        = 'web',
    [string] $ProviderId     = 'ollama-local',
    [string] $DshHome        = '',
    [string] $WebAppPresets  = '',
    [switch] $KeepAllTools,
    [switch] $DropPlanMode,
    [switch] $WhatIf
)

try {
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
} catch { }
$OutputEncoding = [System.Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'

# 任何一条命令出错都立刻停 —— 绝不让脚本「报着错继续跑」然后写回一份半成品。
# （以前这里是 Continue，Replace-Block 静默失败，脚本还打印 [OK]，
#   结果 preset 块没写回、顶层死条目没清掉，用户完全看不出来。）
trap {
    Write-Host ''
    Write-Host '  [X]    脚本中断（patch 没有被改动 —— 写回那一步没跑到）' -ForegroundColor Red
    Write-Host ('       出错：' + $_.Exception.Message) -ForegroundColor Red
    if ($_.InvocationInfo) {
        Write-Host ('       位置：第 ' + $_.InvocationInfo.ScriptLineNumber + ' 行 -> ' + $_.InvocationInfo.Line.Trim()) -ForegroundColor DarkGray
    }
    Write-Host '       修好再重跑；已有的 .bak-* 备份也还在。' -ForegroundColor DarkGray
    exit 1
}

# ---------------------------------------------------------------------------
# 要从 preset 里摘掉的工具行（id = preset plugins 清单里的 - id:）
#   每一项对应一批模型可见的工具
# ---------------------------------------------------------------------------
$DropPresetRows = @(
    'tool-jobs',          # job_list / job_output / job_kill
    'tool-schedule',      # schedule_create / schedule_edit / schedule_list / schedule_view
    'tool-goal',          # create_goal / get_goal / update_goal
    'tool-ask-user',      # ask_user_question
    'present',            # present（交付卡片）
    'tool-plugin-manager' # plugin_manager
)
# 整个组一起摘（组里是 subagent 全家桶 + workflow）
$DropPresetGroups = @('delegation')
# 宿主层（顶层行）要禁用的
$DropHostRows = @('mcp-resources')   # list_mcp_resources / list_mcp_resource_templates / read_mcp_resource

if (-not $DshHome) {
    if ($env:DSH_HOME) { $DshHome = $env:DSH_HOME }
    else { $DshHome = Join-Path $env:USERPROFILE '.dsh' }
}
$patchFile = Join-Path $DshHome ('profiles\' + $Profile + '\cordis.patch.yml')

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

function Get-Indent([string]$line) {
    if ($null -eq $line) { return 0 }
    return (($line -replace '^(\s*).*$', '$1').Length)
}

# ---------------------------------------------------------------------------
# 行块工具：dsh 的 patch 是"按 id 定位行、整块替换"的 YAML，
# 所以这里全部用"行 + 缩进"来做结构化编辑，不引入 YAML 依赖。
# ---------------------------------------------------------------------------

# 从 $Start 起、属于 $Indent 层的 entry 块的结束下标（不含）
# 注意：与本块同缩进的注释属于【下一个】条目，必须让它结束本块，
#       否则「替换块」会把下一个条目的注释一起删掉。
function Get-BlockEnd {
    param([string[]]$Lines, [int]$Start, [int]$Indent)
    $n = $Lines.Count
    for ($i = $Start + 1; $i -lt $n; $i++) {
        $t = $Lines[$i].Trim()
        if ($t -eq '') { continue }
        $ind = Get-Indent $Lines[$i]
        if ($t.StartsWith('#')) {
            if ($ind -le $Indent) { return $i }
            continue
        }
        if ($ind -le $Indent) { return $i }
    }
    return $n
}

# 在 [Start,End) 里列出缩进为 $Indent 的 entry： hashtable: id -> @{Start;End}
function Get-Entries {
    param([string[]]$Lines, [int]$Start, [int]$End, [int]$Indent)
    $res = @{}
    $i = $Start
    while ($i -lt $End) {
        $m = [regex]::Match($Lines[$i], ('^(\s*)-\s+id:\s*(.+?)\s*$'))
        if ($m.Success -and $m.Groups[1].Value.Length -eq $Indent) {
            $id = $m.Groups[2].Value.Trim().Trim("'").Trim('"')
            $e = Get-BlockEnd -Lines $Lines -Start $i -Indent $Indent
            $res[$id] = @{ Start = $i; End = $e; Id = $id }
            $i = $e
        } else {
            $i++
        }
    }
    return $res
}

# 摘掉一个 entry 块；返回新的行数组（用 New-Object 避免集合展开的坑）
function Remove-Block {
    param([string[]]$Lines, [int]$Start, [int]$End)
    $new = New-Object System.Collections.ArrayList
    if ($Start -gt 0) { foreach ($x in $Lines[0..($Start - 1)]) { [void]$new.Add($x) } }
    if ($End -lt $Lines.Count) { foreach ($x in $Lines[$End..($Lines.Count - 1)]) { [void]$new.Add($x) } }
    # 必须显式是 string[]：object[] 没有实例方法 ToArray()，
    # 后面谁写 $x.ToArray() 就会炸（而且 PowerShell 会退化成成员枚举，报成 String 的错）。
    [string[]]$out = $new.ToArray()
    return ,$out
}

# 用新块替换 [Start,End)；NewBlock 是字符串数组
function Replace-Block {
    param([string[]]$Lines, [int]$Start, [int]$End, [string[]]$NewBlock)
    $new = New-Object System.Collections.ArrayList
    if ($Start -gt 0) { foreach ($x in $Lines[0..($Start - 1)]) { [void]$new.Add($x) } }
    foreach ($x in $NewBlock) { [void]$new.Add($x) }
    if ($End -lt $Lines.Count) { foreach ($x in $Lines[$End..($Lines.Count - 1)]) { [void]$new.Add($x) } }
    [string[]]$out = $new.ToArray()
    return ,$out
}

# 去掉前 $N 个空格的缩进
function Dedent-Lines {
    param([string[]]$Lines, [int]$N)
    $out = New-Object System.Collections.ArrayList
    foreach ($ln in $Lines) {
        if ($ln -eq '') { [void]$out.Add(''); continue }
        $s = $ln.TrimStart()
        $removed = $ln.Length - $s.Length
        $take = [Math]::Min($N, $removed)
        [void]$out.Add($ln.Substring($take))
    }
    [string[]]$res = $out.ToArray()
    return ,$res
}

# ---------------------------------------------------------------------------
# 守卫：patch 里的中文路径是不是已经被写坏了
# ---------------------------------------------------------------------------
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
    if (-not $Text) { return ,@($bad, $warn) }
    $rx = [regex]'(?:[A-Za-z]:[\\/]|/)[^\r\n''"]*'
    foreach ($m in $rx.Matches($Text)) {
        $p = $m.Value.Trim().TrimEnd(',').Trim().Trim('"').Trim("'")
        if (-not $p) { continue }
        if ($p -notmatch '[^\x00-\x7F]') { continue }
        if ($p -notmatch '[\\/]') { continue }
        $exists = $false
        try { $exists = (Test-Path -LiteralPath $p) } catch { }
        if ($exists) { continue }
        $fixed = Repair-MojibakePath $p
        if ($fixed) {
            $fExists = $false
            try { $fExists = (Test-Path -LiteralPath $fixed) } catch { }
            if ($fExists) { $bad += $p; continue }
        }
        $warn += $p
    }
    return ,@($bad, $warn)
}

# ---------------------------------------------------------------------------
# 找 dsh-web-app 的 presets 目录（standard.patch.yml 在那儿）
# ---------------------------------------------------------------------------
function Find-WebAppPresets {
    param([string]$Hint)
    if ($Hint) {
        if (Test-Path -LiteralPath $Hint) { return (Resolve-Path -LiteralPath $Hint).Path }
    }
    $roots = @()
    if ($env:APPDATA) { $roots += (Join-Path $env:APPDATA 'npm\node_modules\@deepseek-ai') }
    if ($env:LOCALAPPDATA) { $roots += (Join-Path $env:LOCALAPPDATA 'npm\node_modules\@deepseek-ai') }
    foreach ($r in $roots) {
        if (-not (Test-Path -LiteralPath $r)) { continue }
        $cand = Join-Path $r 'dsh-web-app\presets\standard.patch.yml'
        if (Test-Path -LiteralPath $cand) { return (Split-Path -Parent $cand) }
        $inner = Join-Path $r 'dsh\node_modules\@deepseek-ai\dsh-web-app\presets\standard.patch.yml'
        if (Test-Path -LiteralPath $inner) { return (Split-Path -Parent $inner) }
    }
    # 兜底：递归找一层（npm 的提升策略可能把包放在别处）
    foreach ($r in $roots) {
        if (-not (Test-Path -LiteralPath $r)) { continue }
        $hit = Get-ChildItem -LiteralPath $r -Filter 'standard.patch.yml' -File -Recurse -Depth 4 -ErrorAction SilentlyContinue |
               Where-Object { $_.FullName -like '*dsh-web-app*presets*standard.patch.yml' } |
               Select-Object -First 1
        if ($hit) { return (Split-Path -Parent $hit.FullName) }
    }
    return ''
}

Write-Host ''
Write-Host '  本地模型 profile 调优（窗口 + 工具集 + 压缩策略）' -ForegroundColor White
Write-Info ("profile=$Profile  provider=$ProviderId  window=$ContextWindow  maxTokens=$MaxTokens  headroom=$HeadroomTokens")

# ===========================================================================
Write-Step '1/7  读 patch'
# ===========================================================================
if (-not (Test-Path -LiteralPath $patchFile)) {
    Write-Bad ("找不到 " + $patchFile)
    exit 1
}
$raw = [System.IO.File]::ReadAllText($patchFile, [System.Text.Encoding]::UTF8)
if (-not $raw) { Write-Bad "patch 是空的"; exit 1 }
Write-Ok $patchFile

$chk = Get-BrokenPatchPath $raw
$broken = @($chk[0])
foreach ($w in @($chk[1])) { Write-Warn2 ("patch 里的路径在磁盘上不存在（多半是还没建出来）：" + $w) }
if ($broken.Count -gt 0) {
    Write-Bad "patch 里的中文路径已经被写坏了 —— 拒绝修改"
    foreach ($b in $broken) { Write-Info ("  " + $b) }
    Write-Info "修法：跑 fix-mcp-memory.ps1（它用 node 重新生成整段配置，中文不会坏）"
    exit 1
}

$lines = New-Object System.Collections.ArrayList
foreach ($ln in ($raw -split "`r?`n")) { [void]$lines.Add($ln) }
Write-Ok ("读入 " + $lines.Count + " 行")

# ===========================================================================
Write-Step '2/7  provider：contextWindow / maxTokens'
# ===========================================================================
$provIdx = -1
$provIndent = 0
for ($i = 0; $i -lt $lines.Count; $i++) {
    if ($lines[$i] -match ('^(\s*)' + [regex]::Escape($ProviderId) + ':\s*$')) {
        $provIdx = $i; $provIndent = $matches[1].Length; break
    }
}
if ($provIdx -lt 0) {
    Write-Bad ("patch 里找不到 provider '" + $ProviderId + "'")
    Write-Info ("provider 配置在 patch 的 llm-pi-ai -> providers -> " + $ProviderId)
    exit 1
}
$provEnd = Get-BlockEnd -Lines ([string[]]$lines) -Start $provIdx -Indent $provIndent

$modelsIdx = -1
for ($i = $provIdx + 1; $i -lt $provEnd; $i++) {
    if ($lines[$i] -match '^(\s*)models:\s*$') { $modelsIdx = $i; break }
}
if ($modelsIdx -lt 0) { Write-Bad "provider 块里没有 models: 段"; exit 1 }

$modelIdx = -1
$modelIndent = 0
$Model = ''
for ($i = $modelsIdx + 1; $i -lt $provEnd; $i++) {
    $m = [regex]::Match($lines[$i], '^(\s*)-\s+id:\s*(.+?)\s*$')
    if ($m.Success) { $modelIdx = $i; $modelIndent = $m.Groups[1].Value.Length; $Model = $m.Groups[2].Value.Trim().Trim("'").Trim('"'); break }
}
if ($modelIdx -lt 0) { Write-Bad "models: 段里没有模型条目"; exit 1 }
$modelEnd = Get-BlockEnd -Lines ([string[]]$lines) -Start $modelIdx -Indent $modelIndent
Write-Ok ("模型 = " + $Model + "（第 " + ($modelIdx + 1) + " 行）")

$childIndent = ' ' * ($modelIndent + 2)
$newCtx = $false; $newMax = $false
for ($i = $modelIdx + 1; $i -lt $modelEnd; $i++) {
    if ($lines[$i] -match '^(\s*)contextWindow:\s*(\d+)\s*$') {
        $lines[$i] = $matches[1] + 'contextWindow: ' + $ContextWindow; $newCtx = $true
    } elseif ($lines[$i] -match '^(\s*)maxTokens:\s*(\d+)\s*$') {
        $lines[$i] = $matches[1] + 'maxTokens: ' + $MaxTokens; $newMax = $true
    }
}
if (-not $newCtx) {
    $ins = New-Object System.Collections.ArrayList
    foreach ($x in $lines[0..$modelIdx]) { [void]$ins.Add($x) }
    [void]$ins.Add($childIndent + 'contextWindow: ' + $ContextWindow)
    foreach ($x in $lines[($modelIdx + 1)..($lines.Count - 1)]) { [void]$ins.Add($x) }
    $lines = $ins
    Write-Ok ("新增 contextWindow: " + $ContextWindow)
} else {
    Write-Ok ("contextWindow = " + $ContextWindow)
}
if (-not $newMax) {
    $mi = -1
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match '^(\s*)-\s+id:\s*' + [regex]::Escape($Model) + '\s*$') { $mi = $i; break }
    }
    if ($mi -lt 0) { Write-Bad "改完 contextWindow 后找不到模型行了"; exit 1 }
    $ins = New-Object System.Collections.ArrayList
    foreach ($x in $lines[0..$mi]) { [void]$ins.Add($x) }
    [void]$ins.Add($childIndent + 'maxTokens: ' + $MaxTokens)
    foreach ($x in $lines[($mi + 1)..($lines.Count - 1)]) { [void]$ins.Add($x) }
    $lines = $ins
    Write-Ok ("新增 maxTokens: " + $MaxTokens)
} else {
    Write-Ok ("maxTokens = " + $MaxTokens)
}

# ===========================================================================
Write-Step '3/7  找 preset 行'
# ===========================================================================
$presetIdx = -1
$presetIndent = 0
for ($i = 0; $i -lt $lines.Count; $i++) {
    $m = [regex]::Match($lines[$i], '^(\s*)-\s+id:\s*preset-standard\s*$')
    if ($m.Success -and $m.Groups[1].Value.Length -le 4) {
        $presetIdx = $i; $presetIndent = $m.Groups[1].Value.Length; break
    }
}

$shippedPresets = Find-WebAppPresets $WebAppPresets
$shippedFile = ''
if ($shippedPresets) { $shippedFile = Join-Path $shippedPresets 'standard.patch.yml' }

if ($presetIdx -ge 0) {
    Write-Ok ("patch 里已有 preset-standard（第 " + ($presetIdx + 1) + " 行）—— 就地改，保留你的自定义")
} else {
    Write-Warn2 "patch 里没有 preset-standard —— 要从 dsh-web-app 的出厂 preset 生成一份"
    if (-not $shippedFile -or -not (Test-Path -LiteralPath $shippedFile)) {
        Write-Bad "找不到 dsh-web-app/presets/standard.patch.yml"
        Write-Info "用 -WebAppPresets <目录> 指定它（例如 %APPDATA%\npm\node_modules\@deepseek-ai\dsh-web-app\presets）"
        exit 1
    }
    Write-Ok $shippedFile
}

# ===========================================================================
Write-Step '4/7  重述 preset 清单（删工具 + 修压缩策略）'
# ===========================================================================
$dropRows = @()
if (-not $KeepAllTools) {
    $dropRows = @($DropPresetRows) + @($DropPresetGroups)
    if ($DropPlanMode) { $dropRows += @('planning') }
}

# --- 4a. 确定要编辑的 preset 块（行数组 + 它在 $lines 里的位置） ---
if ($presetIdx -ge 0) {
    $presetEnd = Get-BlockEnd -Lines ([string[]]$lines) -Start $presetIdx -Indent $presetIndent
    $blk = New-Object System.Collections.ArrayList
    foreach ($x in $lines[$presetIdx..($presetEnd - 1)]) { [void]$blk.Add($x) }
    $block = [string[]]$blk.ToArray()
    $blockIsTop = ($presetIndent -eq 0)
} else {
    $sRaw = [System.IO.File]::ReadAllText($shippedFile, [System.Text.Encoding]::UTF8)
    $sLines = @($sRaw -split "`r?`n")
    $sIdx = -1; $sIndent = 0
    for ($i = 0; $i -lt $sLines.Count; $i++) {
        $m = [regex]::Match($sLines[$i], '^(\s*)-\s+id:\s*preset-standard\s*$')
        if ($m.Success) { $sIdx = $i; $sIndent = $m.Groups[1].Value.Length; break }
    }
    if ($sIdx -lt 0) { Write-Bad "出厂 standard.patch.yml 里找不到 preset-standard"; exit 1 }
    $sEnd = Get-BlockEnd -Lines $sLines -Start $sIdx -Indent $sIndent
    $blk = New-Object System.Collections.ArrayList
    foreach ($x in $sLines[$sIdx..($sEnd - 1)]) { [void]$blk.Add($x) }
    $block = Dedent-Lines -Lines ([string[]]$blk.ToArray()) -N $sIndent
    $blockIsTop = $true
    Write-Info ("从出厂 preset 生成了 " + $block.Count + " 行（已去掉 " + $sIndent + " 格缩进）")
}

# --- 4b. 在块里找 plugins: 清单 ---
$bArr = [string[]]$block
$pluginsIdx = -1
$pluginsIndent = 0
for ($i = 0; $i -lt $bArr.Count; $i++) {
    $m = [regex]::Match($bArr[$i], '^(\s*)plugins:\s*$')
    if ($m.Success) { $pluginsIdx = $i; $pluginsIndent = $m.Groups[1].Value.Length; break }
}
if ($pluginsIdx -lt 0) {
    Write-Bad "preset 块里找不到 plugins: 清单"
    exit 1
}
$entryIndent = $pluginsIndent + 2
Write-Ok ("plugins 清单在第 " + ($pluginsIdx + 1) + " 行，条目缩进 " + $entryIndent)

# --- 4c. 删掉不要的条目（含组） ---
$removed = @()
$plEnd = $bArr.Count
foreach ($target in $dropRows) {
    $ents = Get-Entries -Lines $bArr -Start $pluginsIdx -End $plEnd -Indent $entryIndent
    if (-not $ents.ContainsKey($target)) { continue }
    $e = $ents[$target]
    $bArr = Remove-Block -Lines $bArr -Start $e.Start -End $e.End
    $removed += $target
    $plEnd = $plEnd - ($e.End - $e.Start)
}
if ($removed.Count -gt 0) {
    foreach ($r in $removed) { Write-Ok ("已从 preset 清单摘掉 " + $r) }
} else {
    Write-Info "要摘的条目本来就不在清单里（已经精简过了）"
}

# --- 4d. 给 preset 里真正生效的 compaction-basic 补压缩策略 ---
$bArr = $bArr
$plEnd = $bArr.Count
$groups = Get-Entries -Lines $bArr -Start $pluginsIdx -End $plEnd -Indent $entryIndent
$compDone = $false
if ($groups.ContainsKey('compaction')) {
    $g = $groups['compaction']
    $gEnd = Get-BlockEnd -Lines $bArr -Start $g.Start -Indent $entryIndent
    $gCfgIdx = -1; $gCfgIndent = 0
    for ($i = $g.Start; $i -lt $gEnd; $i++) {
        $m = [regex]::Match($bArr[$i], '^(\s*)config:\s*$')
        if ($m.Success) { $gCfgIdx = $i; $gCfgIndent = $m.Groups[1].Value.Length; break }
    }
    if ($gCfgIdx -ge 0) {
        $childIndent2 = $gCfgIndent + 2
        $children = Get-Entries -Lines $bArr -Start $gCfgIdx -End $gEnd -Indent $childIndent2
        if ($children.ContainsKey('compaction-basic')) {
            $cb = $children['compaction-basic']
            $cbIndent = ' ' * $childIndent2
            $cfgIndent = ' ' * ($childIndent2 + 2)
            $valIndent = ' ' * ($childIndent2 + 4)
            $newBlk = @(
                ($cbIndent + '- id: compaction-basic'),
                ($cfgIndent + "name: '@deepseek-ai/dsh-compaction-basic'"),
                ($cfgIndent + 'config:'),
                ($valIndent + 'headroomTokens: ' + $HeadroomTokens),
                ($valIndent + 'thresholdRatio: ' + $ThresholdRatio),
                ($valIndent + 'retainRatio: ' + $RetainRatio)
            )
            $bArr = Replace-Block -Lines $bArr -Start $cb.Start -End $cb.End -NewBlock $newBlk
            $compDone = $true
            Write-Ok ("preset 里的 compaction-basic 已配 headroomTokens=" + $HeadroomTokens)
        }
    }
}
if (-not $compDone) {
    Write-Warn2 "没在 preset 里找到 compaction-basic —— 压缩策略可能仍用默认值 65536"
    Write-Info "请检查 preset 的 compaction 组是否还在"
}

# ===========================================================================
Write-Step '5/7  宿主层：禁用 MCP 资源浏览工具'
# ===========================================================================
foreach ($hostId in $DropHostRows) {
    $hIdx = -1; $hIndent = 0
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $m = [regex]::Match($lines[$i], '^(\s*)-\s+id:\s*' + [regex]::Escape($hostId) + '\s*$')
        if ($m.Success -and $m.Groups[1].Value.Length -le 2) { $hIdx = $i; $hIndent = $m.Groups[1].Value.Length; break }
    }
    if ($hIdx -ge 0) {
        $hEnd = Get-BlockEnd -Lines ([string[]]$lines) -Start $hIdx -Indent $hIndent
        # Get-BlockEnd 会跳过空行继续往下找，所以块尾的空行被算进块里了。
        # 不把它们还回去，替换时就会把条目之间的分隔空行吃掉（diff 里凭空少一行）。
        $nb = New-Object System.Collections.ArrayList
        [void]$nb.Add((' ' * $hIndent + '- id: ' + $hostId))
        [void]$nb.Add((' ' * ($hIndent + 2) + 'disabled: true'))
        $tailBlanks = 0
        for ($k = $hEnd - 1; $k -gt $hIdx; $k--) {
            if (([string]([string[]]$lines)[$k]).Trim() -eq '') { $tailBlanks++ } else { break }
        }
        for ($k = 0; $k -lt $tailBlanks; $k++) { [void]$nb.Add('') }
        $newBlk = [string[]]$nb.ToArray()
        $lines = Replace-Block -Lines ([string[]]$lines) -Start $hIdx -End $hEnd -NewBlock $newBlk
        Write-Ok ("已把宿主层的 " + $hostId + " 设为 disabled")
    } else {
        $new = New-Object System.Collections.ArrayList
        foreach ($x in $lines) { [void]$new.Add($x) }
        [void]$new.Add('')
        [void]$new.Add('- id: ' + $hostId)
        [void]$new.Add('  disabled: true')
        $lines = $new
        Write-Ok ("已追加 " + $hostId + " 的禁用行")
    }
}

# ===========================================================================
Write-Step '6/7  把 preset 块写回 patch'
# ===========================================================================
if ($presetIdx -ge 0) {
    # F4：第 5 段（禁用宿主行）可能改过 $lines 的长度，preset 的下标会过期 —— 这里重新扫一遍
    $linesArr = [string[]]$lines
    $presetIdx = -1
    $presetIndent = 0
    for ($i = 0; $i -lt $linesArr.Count; $i++) {
        $m = [regex]::Match($linesArr[$i], '^(\s*)-\s+id:\s*preset-standard\s*$')
        if ($m.Success -and $m.Groups[1].Value.Length -le 4) {
            $presetIdx = $i; $presetIndent = $m.Groups[1].Value.Length; break
        }
    }
    if ($presetIdx -lt 0) { Write-Bad "重新定位 preset-standard 失败 —— 中止，不写文件"; exit 1 }
    $presetEnd = Get-BlockEnd -Lines $linesArr -Start $presetIdx -Indent $presetIndent
    $lines = Replace-Block -Lines $linesArr -Start $presetIdx -End $presetEnd -NewBlock $bArr
    Write-Ok "已就地更新 preset-standard"
} else {
    $new = New-Object System.Collections.ArrayList
    foreach ($x in $lines) { [void]$new.Add($x) }
    [void]$new.Add('')
    [void]$new.Add('# ---- tune-local-profile.ps1 生成的瘦工具集 preset（本地 8B 用）----')
    [void]$new.Add('# 升级 dsh 之后建议重跑本脚本：出厂 preset 变了，这里的覆盖就旧了。')
    foreach ($x in $bArr) { [void]$new.Add($x) }
    $lines = $new
    Write-Ok "已追加 preset-standard 覆盖行"
}

# --- 6b. 清理 patch 顶层的 compaction-basic 死条目 ---
# 它为什么是死的（用 dsh 真实的 applyPatches 模拟器 + 整树 deep-diff 实测过）：
#
#   【直接死因 —— 一行源码就够】
#   dsh-web-app 的 cordis.patch.yml 里有：
#       - id: compaction-basic
#         disabled: true
#   顶层那一行**被 dsh 自己禁用了**（web profile 走 preset 提供压缩插件，
#   所以顶层这行 disable 掉）。你的 patch 再怎么改它的 config，它也**永远不会被挂载**，
#   config 根本没人读 —— 连 dsh 的 warning 都不会报。
#
#   【为什么改了没反应】
#   buildMap 里 `if (entry.id) entryMap.set(entry.id, entry)` —— 顶层那条也进 map，
#   所以不是"匹配不到"；再往下一层，map 是**构建期快照**：
#   我们重述 preset-standard 整行时，preset 里的 compaction-basic 换成了**新对象**，
#   而 map['compaction-basic'] 仍指向**旧对象** → 顶层那条写进去的
#   是一个已经没人引用的对象。
#
#   【实测证据】
#   顶层写 9999 + preset 写 1024  -> 生效值 1024
#   删掉顶层那条                  -> 生效值仍 1024（完全一样）
#   顶层写 9999 + preset 不写      -> 生效值 undefined（顶层的值根本进不来）
#   交换顺序                      -> 仍 1024（与顺序无关）
#   整树 deep-diff（299 个条目）    -> 只有「顶层那行的 config」这一处不同，
#                                     而那行 disabled=true，preset 内那条一字不差。
#
# 所以：它纯误导，不致命（两处值一样），但以后改参数只改它就会「改了没反应」。
$deadRemoved = 0
$deadBlocked = $false
if ($compDone) {
    # 安全闸：只有当「顶层那条的三个参数」和「preset 里真正生效的那条」**完全一样**时才删。
    # 不一样就只警告、不删 —— 保证这一步在任何情况下都不可能改行为。
    $topVals = @{}
    $inDead = $false
    foreach ($l in [string[]]$lines) {
        if ($l -match '^- id:\s*compaction-basic\s*$') { $inDead = $true; continue }
        if ($inDead) {
            if ($l.Trim() -eq '') { continue }
            if ($l -match '^\s') {
                if ($l -match '^\s+(headroomTokens|thresholdRatio|retainRatio)\s*:\s*(\S+)\s*$') {
                    $topVals[$Matches[1]] = $Matches[2]
                }
                continue
            }
            $inDead = $false
        }
    }
    $presetVals = @{}
    $inPresetComp = $false
    $compBaseIndent = -1
    foreach ($l in [string[]]$bArr) {
        if (-not $inPresetComp) {
            if ($l -match '^(\s*)-\s+id:\s*compaction-basic\s*$') {
                $inPresetComp = $true
                $compBaseIndent = $Matches[1].Length
            }
            continue
        }
        # 同级或更浅的下一个条目 -> 本条结束
        if ($l -match '^(\s*)-\s+id:' -and $Matches[1].Length -le $compBaseIndent) { $inPresetComp = $false; continue }
        if ($l.Trim() -eq '') { continue }
        if ($l -match '^\s+(headroomTokens|thresholdRatio|retainRatio)\s*:\s*(\S+)\s*$') {
            $presetVals[$Matches[1]] = $Matches[2]
        }
    }
    # 三种情况必须分开，不能混：
    #   A. 顶层根本没有这条          -> 什么都不用做（幂等重跑时走这里）
    #   B. 有，且和 preset 里一样     -> 删掉（语义零变化）
    #   C. 有，但和 preset 里不一样   -> 保留 + 警告（删了可能改行为）
    $topExists = $false
    foreach ($l in [string[]]$lines) {
        if ($l -match '^- id:\s*compaction-basic\s*$') { $topExists = $true; break }
    }
    if (-not $topExists) {
        Write-Ok 'patch 顶层没有死条目 compaction-basic —— 无需清理（已经清过了，或者本来就没有）'
    } else {
        $same = ($topVals.Count -gt 0) -and ($topVals.Count -eq $presetVals.Count)
        if ($same) {
            foreach ($k in @('headroomTokens', 'thresholdRatio', 'retainRatio')) {
                if ($topVals[$k] -ne $presetVals[$k]) { $same = $false; break }
            }
        }
        if (-not $same) {
            $deadBlocked = $true
            if ($topVals.Count -eq 0) {
                # 顶层那条**根本没有 config 参数** -> 无从比较，不动它（最保守）
                Write-Warn2 'patch 顶层那条 compaction-basic 没有 config 参数 —— 无从比较，不删（它本来也不带值）'
            } else {
                Write-Warn2 '顶层那条和 preset 里真正生效的那条参数不一致 —— 不删（删了可能改行为），只提示你'
                Write-Info ('  顶层   : headroomTokens=' + $topVals['headroomTokens'] + ' thresholdRatio=' + $topVals['thresholdRatio'] + ' retainRatio=' + $topVals['retainRatio'])
                Write-Info ('  preset : headroomTokens=' + $presetVals['headroomTokens'] + ' thresholdRatio=' + $presetVals['thresholdRatio'] + ' retainRatio=' + $presetVals['retainRatio'])
                Write-Info '  真正生效的是 preset 里那条；顶层那条改了对 dsh 没有任何影响。'
            }
        } else {
            $newLines = New-Object System.Collections.Generic.List[string]
            $skipping = $false
            foreach ($l in [string[]]$lines) {
                if ((-not $skipping) -and ($l -match '^- id:\s*compaction-basic\s*$')) {
                    # 只认**顶格**（0 缩进）的条目；preset 里那条是缩进的，不动
                    $skipping = $true
                    $deadRemoved++
                    continue
                }
                if ($skipping) {
                    if ($l.Trim() -eq '') { continue }      # 块内空行
                    if ($l -match '^\s') { continue }        # 块内缩进行（config: / headroomTokens: 等）
                    $skipping = $false                        # 遇到下一个顶格条目 -> 结束
                }
                [void]$newLines.Add($l)
            }
            if ($deadRemoved -gt 0) {
                $lines = $newLines
                Write-Ok ("已清理 patch 顶层的 compaction-basic 死条目 x" + $deadRemoved + "（它永远不生效，只会误导）")
            }
        }
    }
} else {
    Write-Warn2 'preset 里没找到 compaction-basic —— 不清理顶层条目（以免把唯一的配置也删掉）'
}

# --- F5：写回前自检 —— preset 块真的换上去了吗 ---
$hrSeen = 0
foreach ($x in [string[]]$lines) {
    if ($x -match ('^\s*headroomTokens:\s*' + $HeadroomTokens + '\s*$')) { $hrSeen++ }
}
if ($hrSeen -lt 1) {
    Write-Bad ("内存里的 preset 里找不到 headroomTokens = " + $HeadroomTokens + " —— 中止，不写文件")
    Write-Info "（以前这里会静默失败：脚本照旧写回一份没更新的 patch，还打印 [OK]）"
    exit 1
}
Write-Ok ("内存里的 preset 已带 headroomTokens = " + $HeadroomTokens)

# --- 出厂 preset 对照：提醒升级后重跑 ---
if ($shippedFile -and (Test-Path -LiteralPath $shippedFile)) {
    $sRaw2 = [System.IO.File]::ReadAllText($shippedFile, [System.Text.Encoding]::UTF8)
    $sL = @($sRaw2 -split "`r?`n")
    $sIds = @()
    for ($i = 0; $i -lt $sL.Count; $i++) {
        $m = [regex]::Match($sL[$i], '^(\s*)-\s+id:\s*(.+?)\s*$')
        if ($m.Success) { $sIds += $m.Groups[2].Value.Trim().Trim("'").Trim('"') }
    }
    $curIds = @()
    for ($i = 0; $i -lt $bArr.Count; $i++) {
        $m = [regex]::Match($bArr[$i], '^(\s*)-\s+id:\s*(.+?)\s*$')
        if ($m.Success) { $curIds += $m.Groups[2].Value.Trim().Trim("'").Trim('"') }
    }
    $missing = @()
    foreach ($x in $sIds) { if ($curIds -notcontains $x) { $missing += $x } }
    if ($missing.Count -gt 0) {
        Write-Info ("相对出厂 preset 少了这些行（这是我们故意的）：" + ($missing -join ', '))
    }
}

# ===========================================================================
Write-Step '7/7  预算 + 写回 + 验证'
# ===========================================================================
$msgBudget = $ContextWindow - $MaxTokens
$pressBudget = $msgBudget - $HeadroomTokens
$threshold = [math]::Floor([math]::Min($ContextWindow * $ThresholdRatio, $pressBudget))
$retain = [math]::Floor($msgBudget * $RetainRatio)

Write-Host ''
Write-Host '  dsh 压缩插件的预算（照它的公式算的）：' -ForegroundColor White
Write-Host ("    messageBudget  = " + $ContextWindow + " - " + $MaxTokens + " = " + $msgBudget) -ForegroundColor Gray
Write-Host ("    pressureBudget = " + $msgBudget + " - " + $HeadroomTokens + " = " + $pressBudget) -ForegroundColor Gray
if ($pressBudget -le 0) {
    Write-Bad "pressureBudget <= 0 —— 压缩插件会抛配置错误！headroomTokens 必须远小于窗口"
    exit 1
}
Write-Host ("    threshold      = min(" + $ContextWindow + " * " + $ThresholdRatio + ", " + $pressBudget + ") = " + $threshold) -ForegroundColor Gray
Write-Host ("    retain         = " + $msgBudget + " * " + $RetainRatio + " = " + $retain) -ForegroundColor Gray
Write-Host ''

if ($WhatIf) {
    Write-Warn2 "-WhatIf：只算不改。去掉它就会真的写。"
    exit 0
}

$stamp = (Get-Date -Format 'yyyyMMdd-HHmmss')
$bak = $patchFile + '.bak-' + $stamp
Copy-Item -LiteralPath $patchFile -Destination $bak -Force
Write-Ok ("已备份 -> " + (Split-Path -Leaf $bak))

$outText = ($lines -join "`n")
$enc = New-Object System.Text.UTF8Encoding($false)
[System.IO.File]::WriteAllText($patchFile, $outText, $enc)
Write-Ok ("已写回 " + $patchFile)

# --- 自检：重新读一遍，确认结构还对 ---
$check = [System.IO.File]::ReadAllText($patchFile, [System.Text.Encoding]::UTF8)
$cl = @($check -split "`r?`n")
$hasPreset = $false
foreach ($l in $cl) { if ($l -match '^\s*-\s+id:\s*preset-standard\s*$') { $hasPreset = $true; break } }
if ($hasPreset) { Write-Ok "自检：patch 里能找到 preset-standard" } else { Write-Bad "自检：写回后找不到 preset-standard" }
$deadLeft = 0
foreach ($l in $cl) { if ($l -match '^- id:\s*compaction-basic\s*$') { $deadLeft++ } }
if ($deadLeft -eq 0) {
    Write-Ok "自检：patch 顶层没有死条目 compaction-basic"
} elseif ($deadBlocked) {
    Write-Warn2 ("自检：顶层还剩 " + $deadLeft + " 条死条目 —— 是刚才**故意保留**的（两边参数不一致，不动它最安全）")
} else {
    Write-Bad ("自检：顶层还剩 " + $deadLeft + " 条死条目")
}
$hrAfter = 0
foreach ($l in $cl) { if ($l -match ('^\s*headroomTokens:\s*' + $HeadroomTokens + '\s*$')) { $hrAfter++ } }
if ($hrAfter -lt 1) {
    Write-Bad ("自检：写回后的 patch 里没有 headroomTokens = " + $HeadroomTokens + " —— preset 没写成功！")
    Write-Info ("备份在这里，改回来： " + (Split-Path -Leaf $bak))
    exit 1
}
Write-Ok ("自检：写回后的 patch 带 headroomTokens = " + $HeadroomTokens)
$stillThere = @()
for ($i = 0; $i -lt $cl.Count; $i++) {
    $m = [regex]::Match($cl[$i], '^\s*-\s+id:\s*([\w-]+)\s*$')
    if ($m.Success -and ($dropRows -contains $m.Groups[1].Value)) { $stillThere += $m.Groups[1].Value }
}
if ($stillThere.Count -gt 0) {
    Write-Warn2 ("这些要摘的行还留在文件里（可能在别的分组里）：" + ($stillThere -join ', '))
} else {
    Write-Ok "自检：要摘的工具行都已经不在 preset 清单里"
}

# --- 用真 dsh 验证 ---
$dshCmd = $null
if ($env:APPDATA) {
    $c = Join-Path $env:APPDATA 'npm\dsh.cmd'
    if (Test-Path -LiteralPath $c) { $dshCmd = $c }
}
if (-not $dshCmd) {
    $g = Get-Command 'dsh.cmd' -ErrorAction SilentlyContinue
    if ($g) { $dshCmd = $g.Source }
}
if ($dshCmd) {
    Write-Info "用真 dsh --dump-config 验证 ..."
    try {
        # EAP=Stop 时，原生命令往 stderr 写一行就会被当成终止错误（NativeCommandError）。
        # 这里临时降回 Continue：dsh 的 warning 是正常输出，不该把整个脚本打断。
        $prevEap = $ErrorActionPreference
        $ErrorActionPreference = 'Continue'
        $dump = & $dshCmd --profile $Profile --dump-config 2>&1 | Out-String
        $ErrorActionPreference = $prevEap
        $dump = $dump -replace "`r", ''
        $okCtx = $false; $okMax = $false; $okComp = $false; $okPreset = $false
        foreach ($l in ($dump -split "`n")) {
            if ($l -match ('^\s*contextWindow:\s*' + $ContextWindow + '\s*$')) { $okCtx = $true }
            if ($l -match ('^\s*maxTokens:\s*' + $MaxTokens + '\s*$')) { $okMax = $true }
            if ($l -match ('^\s*headroomTokens:\s*' + $HeadroomTokens + '\s*$')) { $okComp = $true }
            if ($l -match 'preset-standard') { $okPreset = $true }
        }
        if ($okCtx) { Write-Ok "dump 里 contextWindow = $ContextWindow" } else { Write-Warn2 "dump 里没找到 contextWindow = $ContextWindow" }
        if ($okMax) { Write-Ok "dump 里 maxTokens = $MaxTokens" } else { Write-Warn2 "dump 里没找到 maxTokens = $MaxTokens" }
        if ($okComp) { Write-Ok "dump 里 headroomTokens = $HeadroomTokens（压缩策略已生效）" } else { Write-Warn2 "dump 里没找到 headroomTokens —— preset 里的 compaction-basic 可能没匹配上" }
        if ($okPreset) { Write-Ok "dump 里能找到 preset-standard" } else { Write-Warn2 "dump 里找不到 preset-standard" }
    } catch {
        Write-Warn2 ("跑 dump-config 失败：" + $_.Exception.Message)
    }
} else {
    Write-Warn2 "找不到 dsh.cmd，跳过验证"
}

Write-Host ''
Write-Host '  ---------------- 接下来 ----------------' -ForegroundColor White
Write-Host ''

# --- 安全网：问 Ollama 实际生效的 num_ctx，对不上就大声说 ---
$ollamaCtx = 0
try {
    $ps = Invoke-RestMethod -Uri 'http://127.0.0.1:11434/api/ps' -Method Get -TimeoutSec 6
    foreach ($m in @($ps.models)) {
        if ($m.PSObject.Properties.Name -contains 'context_length') {
            $c = [int]$m.context_length
            if ($c -gt 0) { $ollamaCtx = $c }
        }
    }
} catch { }
if ($ollamaCtx -gt 0) {
    if ($ollamaCtx -lt $ContextWindow) {
        Write-Bad ("Ollama 现在的 num_ctx = " + $ollamaCtx + " < dsh 要的 " + $ContextWindow + " —— 会报 context limit！")
        Write-Info '先跑 set-ollama-ctx.ps1 同步，然后【完全退出 Ollama】再启动'
    } else {
        Write-Ok ("Ollama 的 num_ctx = " + $ollamaCtx + "，够用")
    }
} else {
    Write-Warn2 '读不到 Ollama 当前的 num_ctx（模型没加载 / Ollama 没跑 / 版本不报这个字段）'
    Write-Info ('Ollama 侧必须 >= ' + $ContextWindow + '，否则模型会答到一半断掉：')
    Write-Info ('     powershell -ExecutionPolicy Bypass -File .\set-ollama-ctx.ps1 -ContextWindow ' + $ContextWindow)
}

Write-Host ''
Write-Info '1) 完全退出并重启 dsh（配置是启动时加载的）：'
Write-Info '     powershell -ExecutionPolicy Bypass -File .\start-dsh-background.ps1 --Stop'
Write-Info '     powershell -ExecutionPolicy Bypass -File .\start-dsh-background.ps1'
Write-Host ''
Write-Info '2) 【新开一个会话】—— 老会话保留旧的 preset 版本，改动不生效'
Write-Host ''
Write-Info '3) Ollama 侧的 num_ctx 必须 >= 上面的 contextWindow，否则模型会答到一半断掉：'
Write-Info ('     powershell -ExecutionPolicy Bypass -File .\set-ollama-ctx.ps1 -ContextWindow ' + $ContextWindow)
Write-Host ''
Write-Info '4) 量一下实际发了多少工具给模型：'
Write-Info '     node .\print-tools.mjs'
Write-Host ''
Write-Info '5) 如果对话正常但 llm 崩了（llama-server 退出），把窗口调小一档：'
Write-Info ('     .\tune-local-profile.ps1 -ContextWindow ' + [math]::Max(16384, $ContextWindow - 8192))
Write-Host ''
exit 0
