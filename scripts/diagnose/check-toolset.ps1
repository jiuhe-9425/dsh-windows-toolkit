#Requires -Version 5.1
<#
    check-toolset.ps1  ——  体检 dsh 的工具集和上下文预算

    它回答三个问题：
      1) 现在 agent 到底能拿到哪些工具？（读 patch 里的 preset 清单）
      2) 压缩策略对不对？（preset 里真正生效的那份 compaction-basic）
      3) dsh 实际往模型里塞了多少 token？（调 print-tools.mjs 读会话日志）

    只读，不改任何东西。

    跑法：
        powershell -ExecutionPolicy Bypass -File .\check-toolset.ps1
        powershell -ExecutionPolicy Bypass -File .\check-toolset.ps1 -SkipLog
#>

[CmdletBinding()]
param(
    [string] $Profile       = 'web',
    [string] $DshHome       = '',
    [string] $WebAppPresets = '',
    [switch] $SkipLog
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

function Get-Indent([string]$line) {
    if ($null -eq $line) { return 0 }
    return (($line -replace '^(\s*).*$', '$1').Length)
}

# preset 行 id -> 模型可见的工具名
$ToolMap = @{
    'tool-pwsh'            = @('pwsh')
    'tool-bash'            = @('bash')
    'tool-fs'              = @('read', 'write', 'edit', 'read_image')
    'tool-fs-search'       = @('glob', 'grep')
    'tool-jobs'            = @('job_list', 'job_output', 'job_kill')
    'tool-schedule'        = @('schedule_create', 'schedule_edit', 'schedule_list', 'schedule_view')
    'tool-skill'           = @('skill')
    'tool-goal'            = @('create_goal', 'get_goal', 'update_goal')
    'tool-subagent-control'= @('interrupt_agent', 'list_agents', 'send_message', 'wait_agent')
    'tool-subagent'        = @('subagent', 'list_subagent_models')
    'tool-subagent-fork'   = @('subagent_fork')
    'tool-workflow'        = @('workflow')
    'tool-ask-user'        = @('ask_user_question')
    'tool-todo'            = @('todo_write')
    'tool-web'             = @('web_search', 'web_fetch')
    'present'              = @('present')
    'tool-office'          = @('office_convert', 'office_recalculate', 'office_render')
    'tool-plugin-manager'  = @('plugin_manager')
    'tool-plugin-market'   = @('plugin_market')
    'plan-mode'            = @('exit_plan_mode')
}

if (-not $DshHome) {
    if ($env:DSH_HOME) { $DshHome = $env:DSH_HOME }
    else { $DshHome = Join-Path $env:USERPROFILE '.dsh' }
}
$patchFile = Join-Path $DshHome ('profiles\' + $Profile + '\cordis.patch.yml')

function Find-WebAppPresets {
    param([string]$Hint)
    if ($Hint -and (Test-Path -LiteralPath $Hint)) { return (Resolve-Path -LiteralPath $Hint).Path }
    $roots = @()
    if ($env:APPDATA) { $roots += (Join-Path $env:APPDATA 'npm\node_modules\@deepseek-ai') }
    if ($env:LOCALAPPDATA) { $roots += (Join-Path $env:LOCALAPPDATA 'npm\node_modules\@deepseek-ai') }
    foreach ($r in $roots) {
        if (-not (Test-Path -LiteralPath $r)) { continue }
        $c = Join-Path $r 'dsh-web-app\presets\standard.patch.yml'
        if (Test-Path -LiteralPath $c) { return (Split-Path -Parent $c) }
        $i = Join-Path $r 'dsh\node_modules\@deepseek-ai\dsh-web-app\presets\standard.patch.yml'
        if (Test-Path -LiteralPath $i) { return (Split-Path -Parent $i) }
    }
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
Write-Host '  dsh 工具集 / 上下文预算体检' -ForegroundColor White
Write-Info ("profile=" + $Profile + "  home=" + $DshHome)

# ===========================================================================
Write-Step '1/5  读 patch'
# ===========================================================================
if (-not (Test-Path -LiteralPath $patchFile)) {
    Write-Bad ("找不到 " + $patchFile)
    exit 1
}
$raw = [System.IO.File]::ReadAllText($patchFile, [System.Text.Encoding]::UTF8)
$lines = @($raw -split "`r?`n")
Write-Ok ("patch " + $lines.Count + " 行")

# ===========================================================================
Write-Step '2/5  provider 的窗口设置'
# ===========================================================================
$ctx = 0; $max = 0; $model = ''
$modelCand = @()
for ($i = 0; $i -lt $lines.Count; $i++) {
    if ($lines[$i] -match '^\s*-\s+id:\s*(\S+)\s*$') { $modelCand += $matches[1] }
    if ($lines[$i] -match '^\s*contextWindow:\s*(\d+)\s*$') { $ctx = [int]$matches[1] }
    if ($lines[$i] -match '^\s*maxTokens:\s*(\d+)\s*$') { $max = [int]$matches[1] }
}
# 模型 id 长这样：qwen3:8b-q4_K_M（含冒号）；行 id 是 llm-pi-ai 这种（不含冒号）
foreach ($c in $modelCand) { if ($c -match ':') { $model = $c; break } }
if (-not $model -and $modelCand.Count -gt 0) { $model = $modelCand[0] }
if ($ctx -gt 0) { Write-Ok ("模型 " + $model + "  contextWindow=" + $ctx + "  maxTokens=" + $max) }
else { Write-Warn2 "patch 里没找到 contextWindow —— 跑 tune-local-profile.ps1 设一下" }

# ===========================================================================
Write-Step '3/5  preset 清单（真正给 agent 挂工具的地方）'
# ===========================================================================
$presetIdx = -1; $presetIndent = 0
for ($i = 0; $i -lt $lines.Count; $i++) {
    $m = [regex]::Match($lines[$i], '^(\s*)-\s+id:\s*preset-standard\s*$')
    if ($m.Success -and $m.Groups[1].Value.Length -le 4) { $presetIdx = $i; $presetIndent = $m.Groups[1].Value.Length; break }
}
if ($presetIdx -lt 0) {
    Write-Warn2 "patch 里没有 preset-standard 覆盖 —— 用的是出厂 preset（41 个工具）"
    Write-Info "跑 tune-local-profile.ps1 生成瘦工具集版本"
    $active = @()
} else {
    # 找 plugins: 清单
    $pluginsIdx = -1; $pluginsIndent = 0
    for ($i = $presetIdx; $i -lt $lines.Count; $i++) {
        $m = [regex]::Match($lines[$i], '^(\s*)plugins:\s*$')
        if ($m.Success) { $pluginsIdx = $i; $pluginsIndent = $m.Groups[1].Value.Length; break }
        if ($lines[$i] -match '^(\s*)-\s+(id|insert):' -and $i -gt $presetIdx) { break }
    }
    if ($pluginsIdx -lt 0) {
        Write-Bad "找到了 preset-standard，但里面没有 plugins: 清单"
        $active = @()
    } else {
        # 收集 preset 行的全部内容（到下一个顶层行为止），再扫里面的所有 - id: 条目
        $stack = New-Object System.Collections.ArrayList
        for ($i = $presetIdx; $i -lt $lines.Count; $i++) {
            $t = $lines[$i].Trim()
            if ($t -eq '') { continue }
            $ind = Get-Indent $lines[$i]
            if ($i -gt $presetIdx -and $ind -le $presetIndent -and ($t -match '^-')) { break }
            [void]$stack.Add($lines[$i])
        }
        $arr = [string[]]$stack.ToArray()
        $scan = New-Object System.Collections.ArrayList
        $cur = $null
        for ($i = 0; $i -lt $arr.Count; $i++) {
            $m = [regex]::Match($arr[$i], '^(\s*)-\s+id:\s*(.+?)\s*$')
            if ($m.Success) {
                $cur = @{ Id = $m.Groups[2].Value.Trim().Trim("'").Trim('"'); Ind = $m.Groups[1].Value.Length; Disabled = $false; Js = '' }
                [void]$scan.Add($cur)
            } elseif ($cur) {
                if ($arr[$i] -match '^\s*disabled:\s*true\s*$') {
                    $cur.Disabled = $true
                } elseif ($arr[$i] -match '^\s*disabled:\s*!!js\s*(.+?)\s*$') {
                    $cur.Js = $matches[1].Trim()
                }
            }
        }
        $active = @()
        foreach ($e in $scan) {
            if ($e.Disabled) { continue }
            if (-not $ToolMap.ContainsKey($e.Id)) { continue }
            $note = ''
            $skip = $false
            if ($e.Js) {
                # 只处理 dsh 出厂 preset 里这两种平台判断
                if ($e.Js -match "process\.platform\s*===\s*'win32'") { $skip = $true }
                elseif ($e.Js -match "process\.platform\s*!==\s*'win32'") { $note = '（Windows 上启用）' }
                else { $note = '（JS 条件：' + $e.Js + '）' }
            }
            if ($e.Id -eq 'tool-office') { $note = '（按需：装完 Office 技能才声明）' }
            if ($skip) { continue }
            foreach ($tn in $ToolMap[$e.Id]) { $active += ($tn + $note) }
        }
    }
}
$active = @($active | Select-Object -Unique)
if ($active.Count -gt 0) {
    Write-Ok ("preset 里可用的工具行 -> " + ($active -join ', '))
} else {
    Write-Warn2 "没解析出 preset 的工具清单"
}

# ===========================================================================
Write-Step '4/5  压缩策略（preset 内真正生效的那份）'
# ===========================================================================
$headroom = 0
$inPreset = $false
for ($i = 0; $i -lt $lines.Count; $i++) {
    if ($lines[$i] -match '^\s*-\s+id:\s*preset-standard\s*$') { $inPreset = $true }
    if ($inPreset -and $lines[$i] -match '^\s*headroomTokens:\s*(\d+)\s*$') { $headroom = [int]$matches[1]; break }
}
if ($headroom -gt 0) {
    Write-Ok ("preset 里 compaction-basic 的 headroomTokens = " + $headroom)
    if ($ctx -gt 0) {
        $press = ($ctx - $max) - $headroom
        if ($press -le 0) {
            Write-Bad ("pressureBudget <= 0（" + ($ctx - $max) + " - " + $headroom + "）—— 压缩插件会抛 TargetPressureConfigError")
        } else {
            Write-Ok ("pressureBudget = " + $press + "（>0，压缩插件不会报错）")
        }
    }
} else {
    Write-Bad "preset 里没找到 headroomTokens —— 压缩插件会用到默认的 65536"
    Write-Info ("默认 65536 配 16384 的窗口会直接抛 'leaving no pressure budget'")
    Write-Info "修法：powershell -ExecutionPolicy Bypass -File .\tune-local-profile.ps1"
}

# ===========================================================================
Write-Step '5/5  dsh 实际发出的工具体积'
# ===========================================================================
if ($SkipLog) {
    Write-Warn2 "-SkipLog：跳过"
} else {
    $nodeCmd = $null
    $g = Get-Command 'node' -ErrorAction SilentlyContinue
    if ($g) { $nodeCmd = $g.Source }
    $script = Join-Path $PSScriptRoot 'print-tools.mjs'
    if (-not $nodeCmd) {
        Write-Warn2 "找不到 node，跳过实测"
    } elseif (-not (Test-Path -LiteralPath $script)) {
        Write-Warn2 ("找不到 " + $script + "，跳过实测")
    } else {
        try {
            $out = & $nodeCmd $script --home $DshHome 2>&1 | Out-String
            Write-Host ($out -replace "`r", '')
        } catch {
            Write-Warn2 ("跑 print-tools.mjs 失败：" + $_.Exception.Message)
        }
    }
}

# ===========================================================================
Write-Host ''
Write-Host '  ---------------- 结论 ----------------' -ForegroundColor White
Write-Host ''
if ($ctx -gt 0) {
    Write-Info ("contextWindow = " + $ctx + " / maxTokens = " + $max + " / headroom = " + $headroom)
}
Write-Info ("preset 工具行解析出 " + $active.Count + " 个工具")
Write-Host ''
Write-Info '要改配置：'
Write-Info '     powershell -ExecutionPolicy Bypass -File .\tune-local-profile.ps1'
Write-Info '要同步 Ollama 的 num_ctx：'
Write-Info '     powershell -ExecutionPolicy Bypass -File .\set-ollama-ctx.ps1'
Write-Host ''
exit 0
