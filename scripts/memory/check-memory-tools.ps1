<#
.SYNOPSIS
    验证 dsh 是否真的接上了本地记忆库（不是看"注册成功"，而是看 dsh 认不认）。

.DESCRIPTION
    分四层检查，任何一层不过都会明确指出：

      1. 配置文件层 —— profiles\<profile>\cordis.patch.yml 是不是 dsh 认的形态
         （必须是 "- insert:" 开头；裸 "- id: xxx" 会被 dsh 当成"改已有插件"然后静默跳过）
      2. 有效配置层 —— 用真 dsh 的 --dump-config 看 mcp-memory 在不在有效配置树里
      3. 运行层 —— dsh 的日志里有没有记忆服务的启动行
      4. 数据层 —— 直接打开 memory.db 看条数与向量化状态（不经过模型，最硬的证据）

    第 2 层是关键：只有它能证明"dsh 真的认了"。
    第 4 层能一眼看出"写入 + 向量化"是否都正常。

.PARAMETER Profile
    dsh 的 profile 名，默认 web。

.PARAMETER DshHome
    dsh 家目录，默认 %USERPROFILE%\.dsh。

.PARAMETER SkipRuntime
    只查配置，不查运行日志。

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\check-memory-tools.ps1

.NOTES
    退出码：0 = 全通过，1 = 有问题
#>

[CmdletBinding()]
param(
    [string] $Profile   = 'web',
    [string] $DshHome   = '',
    [switch] $SkipRuntime
)

try {
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
} catch {
}
$OutputEncoding = [System.Text.Encoding]::UTF8

$ErrorActionPreference = 'Continue'
$script:Fail = 0

function Write-Step {
    param([string]$m)
    Write-Host ""
    Write-Host ("=== $m ") -ForegroundColor Cyan
    Write-Host ("-" * 68) -ForegroundColor DarkGray
}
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
Write-Host "  记忆库接入验证" -ForegroundColor White
Write-Host "  profile=$Profile  DSH_HOME=$DshHome" -ForegroundColor DarkGray
Write-Host ""

# ---------------------------------------------------------------------------
Write-Step "1/4  配置文件层"

if (-not (Test-Path -LiteralPath $patchFile)) {
    Write-Bad ("找不到 " + $patchFile)
    Write-Info "先跑： powershell -ExecutionPolicy Bypass -File .\setup-memory.ps1"
    exit 1
}
Write-Ok ("patch 文件存在：" + $patchFile)

$patchText = Get-Content -LiteralPath $patchFile -Raw -Encoding UTF8

$hasInsert = $patchText -match '(?m)^- insert:'
$hasBareId = $patchText -match '(?m)^- id:\s*mcp-memory\s*$'
$hasEmptyRoot = $patchText -match '(?m)^\s*\[\]\s*$'
$hasMcpId = $patchText -match '(?m)^\s*- id:\s*mcp-memory\s*$'

if ($hasInsert -and $hasMcpId) { Write-Ok "有 insert 块，里面 id 是 mcp-memory" }
else { Write-Bad "找不到 insert 块 / insert 块里没有 mcp-memory" }

if ($hasBareId) {
    Write-Bad "存在裸 '- id: mcp-memory' 条目 —— dsh 会当【改已有插件】处理并静默跳过"
} else { Write-Ok "没有裸 - id: mcp-memory 条目" }

if ($hasEmptyRoot) {
    Write-Bad "文件里有孤立的 [] 空数组根 —— 和后面的条目并存就是非法 YAML，dsh 会拒绝启动"
} else { Write-Ok "没有 [] 空数组根" }

# ---------------------------------------------------------------------------
Write-Step "2/4  有效配置层（真 dsh 判定）"

$dsh = Get-Command 'dsh.cmd' -ErrorAction SilentlyContinue
if (-not $dsh) { $dsh = Get-Command 'dsh' -ErrorAction SilentlyContinue }
if (-not $dsh) {
    Write-Bad "找不到 dsh 命令"
    Write-Info "装： npm.cmd install -g '@deepseek-ai/dsh'"
    exit 1
}
Write-Ok ("dsh -> " + $dsh.Source)

$prev = $ErrorActionPreference
$ErrorActionPreference = 'Continue'
try {
    $dump = & $dsh.Source --profile $Profile --dump-config 2>&1 | Out-String
    $code = $LASTEXITCODE
} catch {
    $dump = $_ | Out-String
    $code = -1
} finally {
    $ErrorActionPreference = $prev
}

if ($code -ne 0) {
    Write-Bad ("dsh --dump-config 失败（退出码 " + $code + "）")
    $first = ($dump -split "`r?`n" | Where-Object { $_.Trim() -ne '' } | Select-Object -First 4)
    foreach ($l in $first) { Write-Host ("        " + $l) -ForegroundColor DarkGray }
    Write-Info "多半是 patch 文件本身语法坏了（YAML 解析失败），把上面的报错发我。"
    exit 1
}

if ($dump -match 'id:\s*mcp-memory') {
    Write-Ok "mcp-memory 在 dsh 的有效配置树里 —— dsh 认了"
    $ln = ($dump -split "`r?`n" | Select-String -Pattern 'id:\s*mcp-memory' | Select-Object -First 1).LineNumber
    Write-Info ("有效配置第 " + $ln + " 行")
} else {
    Write-Bad "有效配置里【没有】mcp-memory —— 插件没被插进去"
    Write-Info "检查 patch 里是不是用了 '- insert:' 形态（裸 '- id:' 会被静默跳过）"
}

# ---------------------------------------------------------------------------
Write-Step "3/4  运行层"

if ($SkipRuntime) {
    Write-Info "已按 -SkipRuntime 跳过"
} else {
    $logDir = Join-Path $DshHome 'logs'
    $logs = @()
    if (Test-Path -LiteralPath $logDir) {
        $logs = @(Get-ChildItem -LiteralPath $logDir -File -Filter '*.log' -ErrorAction SilentlyContinue |
                  Sort-Object LastWriteTime -Descending | Select-Object -First 5)
    }
    $found = $false
    foreach ($l in $logs) {
        try {
            $t = Get-Content -LiteralPath $l.FullName -Raw -Encoding UTF8 -ErrorAction Stop
            if ($t -match '本地记忆库已启动') {
                Write-Ok ("在 " + $l.Name + " 里看到记忆服务启动记录")
                $m = [regex]::Match($t, '本地记忆库已启动[^\r\n]*')
                Write-Info $m.Value
                $found = $true
                break
            }
            if ($t -match 'patch: entry .* not found') {
                $mm = [regex]::Match($t, 'patch: entry [^\r\n]*')
                Write-Bad ("在 " + $l.Name + " 里发现 dsh 跳过了 patch：" + $mm.Value)
            }
        } catch { }
    }
    if (-not $found) {
        if ($logs.Count -eq 0) {
            Write-Warn ("没找到日志目录：" + $logDir)
        } else {
            Write-Warn ("在最近 " + $logs.Count + " 个日志里没找到记忆服务启动记录")
        }
        Write-Info "如果 dsh 刚重启过，等几秒（工具发现是异步的）再跑一次本脚本。"
    }
}

# ---------------------------------------------------------------------------
Write-Step "4/4  记忆库数据层（直接查库，不经过模型）"

$memScript = $null
$ms = [regex]::Match($patchText, '(?m)^\s*-\s*(.+memory-server\.js)\s*$')
if ($ms.Success) {
    $memScript = $ms.Groups[1].Value.Trim().Trim('"').Trim("'") -replace '\\', '/'
    Write-Ok ("记忆服务脚本：" + $memScript)
} else {
    Write-Warn "从 patch 里没解析出 memory-server.js 的路径"
}

$nodeCmd = Get-Command 'node' -ErrorAction SilentlyContinue
if (-not $nodeCmd) {
    $nodeCmd = Get-Command 'node.exe' -ErrorAction SilentlyContinue
}

if (-not $memScript -or -not $nodeCmd) {
    Write-Warn "缺少脚本路径或 node，跳过数据层检查"
} elseif (-not (Test-Path -LiteralPath $memScript)) {
    Write-Bad ("脚本不存在：" + $memScript)
    Write-Info "重新跑一次 setup-memory.ps1（用新版 memory-server.js）"
} else {
    $dbPath = Join-Path $DshHome 'memory\memory.db'
    $oldEmb = $env:MEMORY_DB
    try {
        $env:MEMORY_DB = $dbPath
        $json = & $nodeCmd.Source $memScript --stats 2>$null | Out-String
        if (-not $json) {
            Write-Warn "查库没输出（数据库可能还没建立）"
        } else {
            try {
                $st = $json | ConvertFrom-Json
                $total = 0
                try { $total = [int]$st.total } catch { }
                $withVec = 0
                try { $withVec = [int]$st.withVector } catch { }
                $state = ''
                try { $state = [string]$st.embedState } catch { }

                Write-Info ("数据库：" + $dbPath)
                Write-Info ("条数=" + $total + "  已向量化=" + $withVec + "  嵌入模型=" + $st.embedModel + "  向量状态=" + $state)

                if ($total -eq 0) {
                    Write-Warn "库还是空的 —— 还没写入过记忆"
                    Write-Info "这是正常的：先在 dsh 里让它记一条东西，再跑本脚本"
                } else {
                    Write-Ok ("库里有 " + $total + " 条记忆")
                }

                if ($state -eq 'ok') {
                    Write-Ok "向量检索可用（已连上 Ollama 的 nomic-embed-text）"
                } elseif ($state -eq 'unavailable') {
                    Write-Warn "向量检索不可用 —— 当前是纯关键词模式（召回会弱一些）"
                    Write-Info "查 Ollama： ollama list   确认 nomic-embed-text 在，且 ollama 服务在跑"
                } else {
                    Write-Warn "向量状态=unknown（还没尝试过嵌入）"
                }
            } catch {
                Write-Warn ("解析统计输出失败：" + $_.Exception.Message)
            }
        }
    } finally {
        $env:MEMORY_DB = $oldEmb
    }
}

# ---------------------------------------------------------------------------
Write-Host ""
Write-Host "  ---------------- 结论 ----------------" -ForegroundColor White
Write-Host ""
if ($script:Fail -eq 0) {
    Write-Host "  ✅ 全部通过 —— 记忆库已经真正接进 dsh" -ForegroundColor Green
    Write-Host ""
    Write-Info "下一步：打开 Web UI 新建一个会话，在工具列表里应能看到"
    Write-Host "     mcp__memory__memory_write / memory_search / memory_list" -ForegroundColor DarkGray
    Write-Host "     mcp__memory__memory_update / memory_forget / memory_stats" -ForegroundColor DarkGray
    Write-Host ""
    Write-Info "真验收（必须跨会话）："
    Write-Host "     会话A：记住：我的项目在 F 盘" -ForegroundColor DarkGray
    Write-Host "     会话B（新开）：先调用 memory_search 工具，查一下我的项目在哪个盘" -ForegroundColor DarkGray
} else {
    Write-Host ("  ❌ " + $script:Fail + " 项没过") -ForegroundColor Red
    Write-Host ""
    Write-Info "把输出发我，我照着改。"
}
Write-Host ""
exit $script:Fail
