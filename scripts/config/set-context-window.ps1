#Requires -Version 5.1
<#
    set-context-window.ps1  ——  【已作废，请改用 tune-local-profile.ps1】

    为什么作废：
      这个脚本原来只改 patch 【顶层】的 compaction-basic 行。
      但在 web profile 里，宿主层的 compaction-basic 已经被 dsh-web-app 禁用了
      （"Web surface disables them here and lets each session mount a preset instead"），
      真正给 agent 提供压缩能力的是 agent preset 里 compaction 组内的那一行。

      所以顶层那份配置从头到尾就没生效过 —— 真正生效的那份 headroomTokens
      仍然是出厂默认的 65536，配 16384/32768 的窗口会直接抛
      "leaving no pressure budget"，压缩形同虚设。

      同样的道理，工具也不是在顶层挂的。dsh 官方升级指南的原文意思是：
      顶层 patch 打到 tool-subagent-control 上，够不到 preset 里面的子行，
      只会改到那个已经被禁用的宿主行。

    现在统一由 tune-local-profile.ps1 处理（窗口 + 工具集 + 压缩策略一次搞定），
    本文件保留为转发器，老命令照旧能用。

    跑法：
        powershell -ExecutionPolicy Bypass -File .\tune-local-profile.ps1
        powershell -ExecutionPolicy Bypass -File .\set-context-window.ps1 -ContextWindow 16384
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

$target = Join-Path $PSScriptRoot 'tune-local-profile.ps1'
if (-not (Test-Path -LiteralPath $target)) {
    Write-Host '  找不到 tune-local-profile.ps1 —— 请把它和本脚本放在同一个目录。' -ForegroundColor Red
    exit 1
}

Write-Host ''
Write-Host '  set-context-window.ps1 已作废，转发到 tune-local-profile.ps1' -ForegroundColor Yellow
Write-Host '  （它会连工具集和压缩策略一起调 —— 只改窗口的话以前那版是无效的）' -ForegroundColor Gray
Write-Host ''

& $target -ContextWindow $ContextWindow -MaxTokens $MaxTokens -HeadroomTokens $HeadroomTokens `
    -ThresholdRatio $ThresholdRatio -RetainRatio $RetainRatio -Profile $Profile `
    -ProviderId $ProviderId -DshHome $DshHome -WebAppPresets $WebAppPresets `
    -KeepAllTools:$KeepAllTools -DropPlanMode:$DropPlanMode -WhatIf:$WhatIf
exit $LASTEXITCODE
