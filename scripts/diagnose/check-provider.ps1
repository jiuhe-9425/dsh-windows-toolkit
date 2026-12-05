<#
.SYNOPSIS
    校验 dsh 里的第三方模型提供商（Ollama）配置是否真的生效、参数是否安全。

.DESCRIPTION
    四步：

      1. 找 dsh 可执行入口 —— 优先 dsh.cmd，避开 PowerShell 执行策略对 dsh.ps1 的拦截
      2. 拉真 dsh 的有效配置（--dump-config），把 provider 块抠出来
      3. 字段形态检查：baseURL 是否带 /v1、api 协议、模型 ID 是否含空格
      4. **与 ollama list 对账** —— dsh 声明的模型 ID 必须真实存在于本地模型列表
         （这是最常见的错：把「显示名称」填进了「模型 ID」框）

    第 4 步是重点。dsh 请求时会把 model.id 原样发给 Ollama，
    填错的话 Ollama 直接 404 model not found。

.PARAMETER ProviderId
    provider ID，默认 ollama-local。

.PARAMETER Profile
    dsh profile，默认 web。

.PARAMETER DshHome
    dsh 家目录，默认 %USERPROFILE%\.dsh。

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\check-provider.ps1

.NOTES
    退出码：0 = 全通过，1 = 有问题
#>

[CmdletBinding()]
param(
    [string] $ProviderId = 'ollama-local',
    [string] $Profile    = 'web',
    [string] $DshHome    = ''
)

try {
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
} catch {
}
$OutputEncoding = [System.Text.Encoding]::UTF8

$ErrorActionPreference = 'Continue'
$script:Fail = 0

# 从 Ollama 的等宽表格里按【表头字符偏移】取某列的值。
# 不用 -split ' ' ：因为 "100% GPU" 这类值自带空格，按位置切会错位。
function Get-ColValue {
    param([string]$HeaderLine, [string]$RowLine, [string]$ColName)
    if (-not $HeaderLine -or -not $RowLine) { return $null }
    $start = $HeaderLine.IndexOf($ColName)
    if ($start -lt 0) { return $null }
    $rest = $HeaderLine.Substring($start + $ColName.Length)
    $m = [regex]::Match($rest, '\S')
    if ($m.Success) {
        $end = $start + $ColName.Length + $m.Index
    } else {
        $end = $HeaderLine.Length
    }
    if ($RowLine.Length -le $start) { return $null }
    $take = [Math]::Min($end, $RowLine.Length) - $start
    if ($take -le 0) { return $null }
    return $RowLine.Substring($start, $take).Trim()
}

# 解析 ollama ps 的表格 -> @{ Ctx ; Proc ; Size }
function Get-OllamaPs {
    param([string]$Text)
    $res = @{ Ctx = $null; Proc = $null; Size = $null }
    $lines = @($Text -split "`r?`n" | Where-Object { $_.Trim() -ne '' })
    if ($lines.Count -lt 2) { return $res }
    $hdr = $lines[0]
    $row = $lines[1]
    $res.Ctx  = Get-ColValue -HeaderLine $hdr -RowLine $row -ColName 'CONTEXT'
    $res.Proc = Get-ColValue -HeaderLine $hdr -RowLine $row -ColName 'PROCESSOR'
    $res.Size = Get-ColValue -HeaderLine $hdr -RowLine $row -ColName 'SIZE'
    return $res
}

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

Write-Host ""
Write-Host "  dsh 提供商配置校验" -ForegroundColor White
Write-Host "  provider=$ProviderId  profile=$Profile" -ForegroundColor DarkGray
Write-Host ""

# ---------------------------------------------------------------------------
Write-Step "1/4  定位 dsh 可执行入口"

# 关键：PowerShell 里敲 "dsh" 会优先匹配 dsh.ps1（npm 生成的包装器），
# 而 Restricted 执行策略会把它拦掉。用 dsh.cmd 绕开 .ps1。
$dshCmd = $null
$cands = @()
if ($env:APPDATA) { $cands += (Join-Path $env:APPDATA 'npm\dsh.cmd') }
if ($env:ProgramFiles) { $cands += (Join-Path $env:ProgramFiles 'nodejs\dsh.cmd') }
if ($env:LOCALAPPDATA) { $cands += (Join-Path $env:LOCALAPPDATA 'npm\dsh.cmd') }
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
    # 兜底：任意名为 dsh 的可执行，但排除 .ps1 —— .ps1 会被执行策略拦
    $g = Get-Command 'dsh' -ErrorAction SilentlyContinue
    if ($g -and $g.Source -and ($g.Source -notmatch '\.ps1$')) { $dshCmd = $g.Source }
}
if (-not $dshCmd) {
    Write-Bad "找不到 dsh.cmd"
    Write-Info "装： npm.cmd install -g '@deepseek-ai/dsh'"
    exit 1
}
Write-Ok ("dsh.cmd -> " + $dshCmd)
Write-Info "（刻意用 .cmd 不用 .ps1 —— .ps1 会被 PowerShell 执行策略拦）"

$execPolicy = $null
try { $execPolicy = Get-ExecutionPolicy -Scope CurrentUser } catch { }
if ($execPolicy -and $execPolicy -ne 'Undefined') {
    Write-Info ("当前用户执行策略 = " + $execPolicy)
    if ($execPolicy -eq 'Restricted') {
        Write-Warn "Restricted：直接敲 dsh 会被拦（本脚本不受影响）"
        Write-Info "想永久放开： Set-ExecutionPolicy -Scope CurrentUser RemoteSigned"
    }
}

# ---------------------------------------------------------------------------
Write-Step "2/4  有效配置（真 dsh 判定）"

$prev = $ErrorActionPreference
$ErrorActionPreference = 'Continue'
try {
    $cfg = & $dshCmd --profile $Profile --dump-config 2>$null | Out-String
    $code = $LASTEXITCODE
} catch {
    $cfg = $_ | Out-String
    $code = -1
} finally {
    $ErrorActionPreference = $prev
}

if ($code -ne 0 -or -not $cfg) {
    Write-Bad ("dsh --dump-config 失败（退出码 " + $code + "）")
    Write-Info "dsh 是不是还在跑？先 start-dsh-background.ps1"
    exit 1
}

$lines = $cfg -split "`r?`n"
$hit = $lines | Select-String -Pattern ('^\s*' + [regex]::Escape($ProviderId) + ':\s*$') | Select-Object -First 1

if (-not $hit) {
    Write-Bad ("有效配置里没有 " + $ProviderId + " —— provider 没建好，或建了没保存")
    Write-Info "--- 配置里出现过的 provider id ---"
    $lines | Select-String -Pattern '^\s{2,}[A-Za-z0-9_-]+:\s*$' |
        Select-Object -First 25 | ForEach-Object { Write-Host ("         " + $_.Line.Trim()) -ForegroundColor DarkGray }
    exit 1
}

$start = $hit.LineNumber
Write-Ok ("找到 " + $ProviderId + "，有效配置第 " + $start + " 行起")
Write-Host ""

# 按缩进收敛出一个完整区块：遇到缩进更浅的行、或同级的分节注释就停
$provIndent = ($hit.Line -replace '^(\s*).*$', '$1').Length
$block = @()
for ($i = $start - 1; $i -lt $lines.Count; $i++) {
    $l = $lines[$i]
    if ($l.Trim() -eq '') { $block += $l; continue }
    $ind = ($l -replace '^(\s*).*$', '$1').Length
    if ($l.TrimStart().StartsWith('#')) { if ($ind -le $provIndent) { break } }
    elseif ($ind -lt $provIndent) { break }
    $block += $l
    if ($block.Count -gt 60) { break }
}
for ($i = 0; $i -lt $block.Count; $i++) {
    Write-Host ("    " + $block[$i].TrimEnd()) -ForegroundColor DarkGray
}
Write-Host ""

$blockText = $block -join "`n"

# 注意：值里可能带空格（例如显示名 "Qwen 3-8B-本地"），
# 所以必须捕获整行到行尾，不能用 (\S+)。
function Get-Field {
    param([string]$Name)
    $m = [regex]::Match($blockText, '(?m)^\s*(?:-\s*)?' + [regex]::Escape($Name) + ':\s*(.+?)\s*$')
    if ($m.Success) {
        $v = $m.Groups[1].Value.Trim()
        $v = $v -replace '^["''](.*)["'']$', '$1'
        return $v
    }
    return $null
}

$baseUrl  = Get-Field 'baseURL'
$api      = Get-Field 'api'
$modelId  = Get-Field 'id'
$dispName = Get-Field 'displayName'
$ctx      = Get-Field 'contextWindow'
$maxTok   = Get-Field 'maxTokens'
$keyEnv   = Get-Field 'apiKeyEnv'

# ---------------------------------------------------------------------------
Write-Step "3/4  字段形态"

if ($baseUrl) {
    if ($baseUrl -match '/v1/?$') { Write-Ok ("baseURL = " + $baseUrl + " （带 /v1，正确）") }
    else { Write-Bad ("baseURL = " + $baseUrl + " —— 末尾必须有 /v1，否则 dsh 会打错路径") }
} else {
    Write-Bad "没读到 baseURL"
}

if ($api) {
    if ($api -eq 'openai-completions') { Write-Ok ("api = " + $api + " （Ollama 支持）") }
    else { Write-Warn ("api = " + $api + " —— Ollama 用 openai-completions") }
}

if ($modelId) {
    Write-Ok ("模型 ID = " + $modelId)
    if ($modelId -match '\s') {
        Write-Bad "模型 ID 里含空格 —— Ollama 的模型名不含空格，一定填错了"
        Write-Info "模型 ID 框填的是【模型 ID】，显示名称是右边那个框"
    }
    if ($modelId -match 'embed|^nomic-') {
        Write-Bad "这是【嵌入模型】，不能当对话模型用"
        Write-Info "模型目录里只该留对话模型"
    }
} else {
    Write-Bad "没读到模型 ID"
}

if ($dispName) {
    Write-Info ("displayName（显示名称）= " + $dispName + "  ← 这个只是标签，随便起")
}

if ($keyEnv) {
    # dsh 凭据解析优先级（源码 dsh-credentials-local）：
    #   $DSH_HOME/.credentials.yaml  >  进程环境  >  $cwd\.env  >  $DSH_HOME\.env
    # 凭据库是 version 1 的 YAML：refs 的【值】直接就是密钥本身。
    $val = $null
    $src = ''

    $credFile = Join-Path $DshHome '.credentials.yaml'
    if (Test-Path -LiteralPath $credFile) {
        try {
            $ctext = Get-Content -LiteralPath $credFile -Raw -Encoding UTF8
            # 只认 refs 段里的同名键：records 段是另一种东西（grant / 具名记录）
            $m = [regex]::Match($ctext, '(?ms)^refs:\s*\r?\n((?:[ \t]+.*(?:\r?\n|$))*)')
            if ($m.Success) {
                $refBody = $m.Groups[1].Value
                $k = [regex]::Match($refBody, '(?m)^[ \t]+' + [regex]::Escape($keyEnv) + '[ \t]*:(.*)$')
                if ($k.Success) {
                    $val = $k.Groups[1].Value.Trim()
                    if ($val.StartsWith('"') -and $val.EndsWith('"')) { $val = $val.Trim('"') }
                    if ($val) { $src = '凭据库 ' + $credFile }
                }
            }
        } catch {
            Write-Warn ("读 " + $credFile + " 失败：" + $_.Exception.Message)
        }
    }

    if (-not $val) {
        $val = [Environment]::GetEnvironmentVariable($keyEnv, 'Process')
        if ($val) { $src = '进程环境' }
    }
    if (-not $val) {
        $val = [Environment]::GetEnvironmentVariable($keyEnv, 'User')
        if ($val) { $src = '用户级环境变量' }
    }
    if (-not $val) {
        $dotEnv = Join-Path $DshHome '.env'
        if (Test-Path -LiteralPath $dotEnv) {
            $m = [regex]::Match((Get-Content -LiteralPath $dotEnv -Raw -Encoding UTF8), '(?m)^' + [regex]::Escape($keyEnv) + '=(.*)$')
            if ($m.Success) { $val = $m.Groups[1].Value.Trim(); $src = $dotEnv }
        }
    }

    if ($val) {
        Write-Ok ("凭据 " + $keyEnv + " 已就位（来自 " + $src + "）")
        if ($src -like '*credentials.yaml*') {
            Write-Info "（值已隐去，不打印密钥）"
        }
    } else {
        Write-Bad ("凭据 " + $keyEnv + " 四处都没有 —— 第一次请求会报 MISSING_CREDENTIAL")
        Write-Info 'dsh 的凭据解析优先级：凭据库 > 进程环境 > $cwd\.env > $DSH_HOME\.env'

        Write-Info "三种补法任选："
        Write-Info ("  1) Web UI -> 模型 -> 这张卡片 -> 填 API 密钥（填 ollama）-> 保存")
        Write-Info ("     dsh 会写进 " + $credFile)
        Write-Info ("  2) [Environment]::SetEnvironmentVariable('" + $keyEnv + "','ollama','User')  然后重启 dsh")
        Write-Info ("  3) 在 " + (Join-Path $DshHome '.env') + " 里写一行 " + $keyEnv + "=ollama")
    }
}

# ---------------------------------------------------------------------------
Write-Step "4/4  与 ollama list 对账"

$ollama = Get-Command 'ollama' -ErrorAction SilentlyContinue
if (-not $ollama) { $ollama = Get-Command 'ollama.exe' -ErrorAction SilentlyContinue }

$localNames = @()
if ($ollama) {
    $listOut = & $ollama.Source list 2>$null | Out-String
    $lrows = @($listOut -split "`r?`n" | Where-Object { $_.Trim() -ne '' })
    for ($li = 1; $li -lt $lrows.Count; $li++) {
        $tok = @($lrows[$li] -split '\s+' | Where-Object { $_ -ne '' })
        if ($tok.Count -ge 2 -and $tok[0] -ne 'NAME') { $localNames += $tok[0] }
    }
    if ($localNames.Count -gt 0) {
        Write-Ok ("本机 Ollama 里有 " + $localNames.Count + " 个模型：")
        foreach ($n in $localNames) { Write-Host ("         - " + $n) -ForegroundColor DarkGray }
    } else {
        Write-Warn "ollama list 没解析出模型（服务可能没起）"
    }

    # ollama ps —— 实际 CONTEXT
    $psOut = & $ollama.Source ps 2>$null | Out-String
    $ps = Get-OllamaPs -Text $psOut
    $realCtx = $null
    if ($ps.Ctx) {
        $ok = [int64]::TryParse($ps.Ctx, [ref]$realCtx)
        if ($ok) {
            Write-Ok ("Ollama 实际 CONTEXT = " + $realCtx + "  (" + $ps.Proc + ")")
        } else {
            Write-Info ("Ollama CONTEXT = " + $ps.Ctx + "  (" + $ps.Proc + ")")
        }
    } else {
        Write-Warn "ollama ps 里没解析出 CONTEXT（模型当前没加载，正常）"
    }
} else {
    $realCtx = $null
    Write-Warn "找不到 ollama 命令，跳过对账"
}

if ($modelId -and $localNames.Count -gt 0) {
    if ($localNames -contains $modelId) {
        Write-Ok ("模型 ID '" + $modelId + "' 在 ollama list 里真实存在 —— 这条能跑通")
    } else {
        Write-Bad ("模型 ID '" + $modelId + "' 在 ollama list 里【不存在】")
        Write-Info "Ollama 会返回 404 model not found"
        Write-Info "把上面的模型 ID 框改成上面列出的真实名字（注意区分大小写和 tag）"
    }
}

if ($ctx) {
    $ctxNum = 0
    if (-not [int64]::TryParse($ctx, [ref]$ctxNum)) { $ctxNum = 0 }
    if ($ctxNum -gt 0) {
        if ($realCtx -and $realCtx -gt 0) {
            if ($ctxNum -eq $realCtx) {
                Write-Ok ("dsh contextWindow = " + $ctxNum + " 与 Ollama 实际一致")
            } elseif ($ctxNum -gt $realCtx) {
                Write-Bad ("dsh contextWindow = " + $ctxNum + " > Ollama 实际 " + $realCtx)
                Write-Info "dssh 会以为能塞更多 token，于是迟迟不压缩对话 -> 最终请求超窗被 Ollama 拒"
                Write-Info ("改成 " + $realCtx)
            } else {
                Write-Warn ("dsh contextWindow = " + $ctxNum + " < Ollama 实际 " + $realCtx + "（保守，可用）")
            }
        } else {
            Write-Info ("dsh contextWindow = " + $ctxNum)
        }
    }
} else {
    Write-Bad "没显式设置 contextWindow —— dsh 会用默认 1000000"
    if ($realCtx) { Write-Info ("应该填 " + $realCtx) }
}

if ($maxTok) {
    $mtNum = 0
    if (-not [int64]::TryParse($maxTok, [ref]$mtNum)) { $mtNum = 0 }
    if ($mtNum -gt 0) {
        if ($realCtx -and $realCtx -gt 0 -and $mtNum -ge $realCtx) {
            Write-Bad ("dsh maxTokens = " + $mtNum + " >= 实际 CONTEXT " + $realCtx)
            Write-Info "建议改成 8192"
        } else {
            Write-Ok ("dsh maxTokens = " + $mtNum)
        }
    }
} else {
    Write-Bad "没显式设置 maxTokens —— dsh 会用默认 128000"
    Write-Info "建议填 8192"
}

# ---------------------------------------------------------------------------
Write-Host ""
Write-Host "  ---------------- 结论 ----------------" -ForegroundColor White
Write-Host ""
if ($script:Fail -eq 0) {
    Write-Host "  ✅ 全部通过 —— provider 已生效且参数安全" -ForegroundColor Green
    Write-Host ""
    Write-Info "下一步：dsh Web UI 新开会话，右下角模型选择器里选本地模型。"
    Write-Info "再跑一次 test-local-model.ps1 做端到端体检。"
} else {
    Write-Host ("  ❌ " + $script:Fail + " 项没过") -ForegroundColor Red
    Write-Host ""
    Write-Info "把上面这段输出发我（或截图），我照着改。"
}
Write-Host ""
exit $script:Fail
