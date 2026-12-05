<#
.SYNOPSIS
    本地记忆库一键接入脚本 —— 零依赖单文件版。

.DESCRIPTION
    与 memory-bank\setup-memory.ps1 的区别：
      * 不需要 node_modules（服务端零依赖，node:sqlite 是 Node 内置的）
      * 不跑 npm install（校园网/断网环境不会卡住）
      * 只要 2 个文件：memory-server.js + 本脚本

    步骤：
      1. 检查 Node.js（需 >= 22.19，因为要用 node:sqlite）
      2. 注册进 dsh profile（生成 overlay + 合并 cordis.patch.yml）
      3. 本地自检：启动记忆服务 -> 查询 -> 确认空库
      4. 拉取嵌入模型 nomic-embed-text（走魔搭镜像），失败则自动降级为纯关键词检索

.PARAMETER Profile
    dsh 的 profile 名，默认 web。

.PARAMETER DshHome
    dsh 的家目录，默认 %USERPROFILE%\.dsh。

.PARAMETER EmbedModel
    Ollama 嵌入模型名，默认 nomic-embed-text。

.PARAMETER SkipEmbedPull
    跳过自动拉取嵌入模型。

.PARAMETER Unregister
    从 profile 里移除记忆库插件。

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\setup-memory.ps1

.NOTES
    记忆库零外部依赖：存储用 Node 内置 node:sqlite，
    不需要数据库服务、不需要 Docker、不需要 npm install。
#>

[CmdletBinding()]
param(
    [string] $Profile       = 'web',
    [string] $DshHome       = '',
    [string] $EmbedModel    = 'nomic-embed-text',
    [string] $OllamaBase    = 'http://127.0.0.1:11434',
    [switch] $SkipEmbedPull,
    [switch] $Unregister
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

$ErrorActionPreference = 'Stop'

function Write-Step {
    param([string]$m)
    Write-Host ""
    Write-Host ("=== " + $m + " ") -ForegroundColor Cyan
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

# ---------------------------------------------------------------------------
# 原生命令包装器（关键）：
# Windows PowerShell 5.1 里 `& node xxx 2>&1` 会把 node 的 stderr 变成 ErrorRecord，
# 而本脚本设了 $ErrorActionPreference='Stop' —— node 只要往 stderr 打一行日志，
# 整个脚本就会被当成错误中断。所以凡是调原生命令，一律先用 Continue 包一层，
# 再自己看 $LASTEXITCODE。
function Invoke-Native {
    param(
        [Parameter(Mandatory = $true)][string] $Exe,
        [string[]] $NativeArgs = @()
    )
    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $out = & $Exe @NativeArgs 2>&1
        $code = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prev
    }
    $text = @()
    foreach ($o in @($out)) {
        if ($null -eq $o) { continue }
        if ($o -is [System.Management.Automation.ErrorRecord]) {
            $text += $o.ToString()
        } else {
            $text += [string]$o
        }
    }
    return [pscustomobject]@{
        Output   = ($text -join "`n")
        ExitCode = $code
    }
}

$Root = Split-Path -Parent $MyInvocation.MyCommand.Path
$ServerJs = Join-Path $Root 'memory-server.js'

if (-not $DshHome) {
    if ($env:DSH_HOME) {
        $DshHome = $env:DSH_HOME
    } else {
        $DshHome = Join-Path $env:USERPROFILE '.dsh'
    }
}
$DbPath = Join-Path $DshHome 'memory\memory.db'

Write-Host ""
Write-Host "  本地记忆库 -> DeepSeek Harness 接入助手（零依赖单文件版）" -ForegroundColor White
Write-Host "  profile=$Profile  DSH_HOME=$DshHome" -ForegroundColor DarkGray
Write-Host ""

# ---------------------------------------------------------------------------
Write-Step "1/4  检查文件与 Node.js"

if (-not (Test-Path -LiteralPath $ServerJs)) {
    Write-Err ("找不到服务端文件：" + $ServerJs)
    Write-Info "memory-server.js 必须和本脚本放在同一个目录里。"
    exit 1
}
Write-Ok ("服务端：" + $ServerJs)

$nodeVer = $null
try {
    $nv = Invoke-Native -Exe 'node' -NativeArgs @('-v')
    if ($nv.ExitCode -eq 0) { $nodeVer = $nv.Output.Trim() }
} catch { $nodeVer = $null }
if (-not $nodeVer) {
    Write-Err "未检测到 Node.js"
    Write-Info "安装： winget install OpenJS.NodeJS.LTS"
    exit 1
}
$parts = ($nodeVer -replace '^v', '').Split('.')
$major = [int]$parts[0]
$minor = 0
if ($parts.Count -ge 2) { $minor = [int]$parts[1] }
$nodeOk = ($major -gt 24) -or ($major -eq 24 -and $minor -ge 9) -or ($major -eq 22 -and $minor -ge 19)
if ($nodeOk) {
    Write-Ok ("Node.js " + $nodeVer + " 满足要求（node:sqlite 需要 >= 22.19）")
} else {
    Write-Err ("Node.js " + $nodeVer + " 过低，需要 >= 22.19 或 >= 24.9")
    Write-Info "升级： winget install OpenJS.NodeJS.LTS"
    exit 1
}

Write-Ok "零依赖：不需要 npm install，不需要 node_modules"

# ---------------------------------------------------------------------------
Write-Step "2/4  注册进 dsh profile"

$nodeExe = (Get-Command node).Source
$regArgs = @(
    '--disable-warning=ExperimentalWarning'
    $ServerJs
    if ($Unregister) { '--unregister' } else { '--register' }
    '--profile', $Profile
    '--dsh-home', $DshHome
    '--db', $DbPath
    '--embed-model', $EmbedModel
    '--ollama', $OllamaBase
)
$regOut = Invoke-Native -Exe $nodeExe -NativeArgs $regArgs
if ($regOut.Output) { Write-Host $regOut.Output }
if ($regOut.ExitCode -ne 0) {
    Write-Err ("注册失败（退出码 " + $regOut.ExitCode + "）")
    exit 1
}

# 注册后自检：确认 patch 真的用了 dsh 认的 insert 形态
# （裸 "- id: xxx" 是"替换已有条目"，目标不存在会被静默跳过 -> 插件永远不生效）
$patchFile = Join-Path $DshHome ('profiles\' + $Profile + '\cordis.patch.yml')
if (Test-Path -LiteralPath $patchFile) {
    $patchText = Get-Content -LiteralPath $patchFile -Raw -Encoding UTF8
    $hasInsert = $patchText -match '(?m)^- insert:'
    $hasBareId = $patchText -match '(?m)^- id:\s*mcp-memory\s*$'
    $hasEmptyRoot = $patchText -match '(?m)^\s*\[\]\s*$'
    if ($hasInsert -and (-not $hasBareId) -and (-not $hasEmptyRoot)) {
        Write-Ok "patch 形态正确（- insert:，无空数组根、无裸 id 条目）"
    } else {
        Write-Warn "patch 形态可能不对，请把下面这段发给我："
        Write-Info ("  有 - insert: = " + $hasInsert + " / 有裸 - id: mcp-memory = " + $hasBareId + " / 有 [] 根 = " + $hasEmptyRoot)
    }
    Write-Info ("patch 文件：" + $patchFile)
} else {
    Write-Warn ("找不到 patch 文件：" + $patchFile)
}

# ---------------------------------------------------------------------------
Write-Step "3/4  本地自检（起服务 -> 查询 -> 空库应命中 0）"

$testDb = Join-Path $env:TEMP ('dsh-memory-selftest-' + [guid]::NewGuid().ToString('N') + '.db')
$oldDb = $env:MEMORY_DB
$env:MEMORY_DB = $testDb
try {
    $probe = Invoke-Native -Exe $nodeExe -NativeArgs @('--disable-warning=ExperimentalWarning', $ServerJs, '--search', 'selftest-probe-9f2a')
    $out = $probe.Output
    if ($out -match '命中=0') {
        Write-Ok "记忆服务可正常启动并查询（空库，符合预期）"
    } else {
        Write-Warn ("自检输出异常：" + $out)
    }
} catch {
    Write-Err ("记忆服务自检失败：" + $_.Exception.Message)
} finally {
    if ($null -eq $oldDb) { Remove-Item Env:\MEMORY_DB -ErrorAction SilentlyContinue }
    else { $env:MEMORY_DB = $oldDb }
    Remove-Item -LiteralPath $testDb -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath ($testDb + '-wal') -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath ($testDb + '-shm') -ErrorAction SilentlyContinue
}

# ---------------------------------------------------------------------------
Write-Step "4/4  嵌入模型"

$ollama = Get-Command ollama -ErrorAction SilentlyContinue
if ($Unregister) {
    Write-Info "已按 --unregister 模式，跳过"
} elseif ($SkipEmbedPull) {
    Write-Info "已按参数跳过（记忆库将以纯关键词模式工作）"
} elseif (-not $ollama) {
    Write-Warn "未检测到 Ollama：记忆库会以纯关键词模式工作（仍然可用）"
    Write-Info ("想要语义检索：装好 Ollama 后执行  ollama pull " + $EmbedModel)
} else {
    try {
        $listOut = Invoke-Native -Exe $ollama.Source -NativeArgs @('list')
        $list = $listOut.Output
        if ($list -match [regex]::Escape($EmbedModel)) {
            Write-Ok ("嵌入模型 " + $EmbedModel + " 已就位")
        } else {
            # 直接用标准名可能失败：如果设了 OLLAMA_REGISTRY_MIRROR=魔搭，
            # 标准名会 404（魔搭用 org/model 命名，不认 library/）。
            # 所以：先试标准名，失败再试魔搭的带前缀名字，最后 cp 成标准别名。
            $mirror = [Environment]::GetEnvironmentVariable('OLLAMA_REGISTRY_MIRROR', 'User')
            if (-not $mirror) { $mirror = $env:OLLAMA_REGISTRY_MIRROR }

            $attempts = @()
            if ($mirror -match 'modelscope') {
                $attempts += @{
                    Name = $EmbedModel
                    Args = @('pull', $EmbedModel)
                }
                $attempts += @{
                    Name = 'modelscope.cn/nomic-ai/nomic-embed-text-v1.5-GGUF'
                    Args = @('pull', 'modelscope.cn/nomic-ai/nomic-embed-text-v1.5-GGUF')
                }
            } else {
                $attempts += @{ Name = $EmbedModel; Args = @('pull', $EmbedModel) }
            }

            $pulled = $false
            $pulledName = ''
            foreach ($a in $attempts) {
                Write-Info ("拉取嵌入模型： ollama pull " + $a.Name)
                $pullOut = Invoke-Native -Exe $ollama.Source -NativeArgs $a.Args
                if ($pullOut.Output) { Write-Host $pullOut.Output }
                if ($pullOut.ExitCode -eq 0) {
                    $pulled = $true
                    $pulledName = $a.Name
                    break
                }
                Write-Warn ("这个源没拉成（退出码 " + $pullOut.ExitCode + "），换下一个源")
            }

            if ($pulled) {
                # 如果拉的是带前缀的名字，再 cp 成标准别名，配置里就能统一用默认名
                if ($pulledName -ne $EmbedModel) {
                    Write-Info ("建立本地别名： ollama cp " + $pulledName + " " + $EmbedModel)
                    $cpOut = Invoke-Native -Exe $ollama.Source -NativeArgs @('cp', $pulledName, $EmbedModel)
                    if ($cpOut.ExitCode -eq 0) {
                        Write-Ok ("别名已建好：" + $EmbedModel)
                    } else {
                        Write-Warn ("别名没建成 —— 需要把配置里的 OLLAMA_EMBED_MODEL 改成 " + $pulledName)
                        Write-Host ("     " + $pulledName) -ForegroundColor Yellow
                    }
                }
                Write-Ok "嵌入模型就绪 —— 记忆库进入【语义+关键词】混合检索"
            } else {
                Write-Warn "所有源都没拉下来，记忆库会自动降级为纯关键词检索（功能不中断）"
                Write-Info "换个网络重跑本脚本即可，或者手动： ollama pull nomic-embed-text"
            }
        }
    } catch {
        Write-Warn ("检查嵌入模型出错：" + $_.Exception.Message)
    }
}

# ---------------------------------------------------------------------------
Write-Host ""
Write-Host "  ---------------- 接下来 ----------------" -ForegroundColor White
Write-Host ""
if ($Unregister) {
    Write-Ok "记忆库已从 profile 移除。"
    Write-Info "重启 dsh 生效： powershell -ExecutionPolicy Bypass -File .\start-dsh-background.ps1 -Stop"
} else {
    Write-Ok "安装完成。"
    Write-Host ""
    Write-Info "数据库文件（自动创建）：" -ForegroundColor DarkGray
    Write-Host "     $DbPath" -ForegroundColor Yellow
    Write-Host ""
    Write-Info "重启 dsh 让 MCP 生效（MCP 是启动时加载的）：" -ForegroundColor DarkGray
    Write-Host "     powershell -ExecutionPolicy Bypass -File .\start-dsh-background.ps1 -Stop" -ForegroundColor Yellow
    Write-Host "     powershell -ExecutionPolicy Bypass -File .\start-dsh-background.ps1" -ForegroundColor Yellow
    Write-Host ""
    Write-Info "重启后 Web UI 里应能看到这些工具：" -ForegroundColor DarkGray
    Write-Host "     mcp__memory__memory_write / memory_search / memory_list" -ForegroundColor DarkGray
    Write-Host "     mcp__memory__memory_update / memory_forget / memory_stats" -ForegroundColor DarkGray
    Write-Host ""
    Write-Info "想在本机直接查记忆库：" -ForegroundColor DarkGray
    Write-Host "     node `"$ServerJs`" --stats" -ForegroundColor DarkGray
    Write-Host "     node `"$ServerJs`" --search `"关键词`"" -ForegroundColor DarkGray
    Write-Host ""
}
Write-Host ""
