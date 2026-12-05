<#
.SYNOPSIS
    本地模型（Ollama + qwen3）端到端体检。

.DESCRIPTION
    六步，从最外层往里逐层剥，每层都能单独定位问题：

      1. Ollama 服务在不在（11434 端口 + /api/version）
      2. 本地模型清单（哪些是对话模型、哪些是嵌入模型）
      3. 直连对话 —— 绕开 dsh，验证模型本身能跑（测耗时、是否 thinking）
      4. **工具调用** —— dsh 的命脉。模型不吐 tool_calls，dsh 就只能当聊天机器人
      5. 嵌入模型 —— 记忆库的向量通路
      6. dsh 端到端 —— 真 dsh 跑一句话

    第 3/4 步最关键：很多"dsh 不работает"的问题其实是模型或服务端的问题，
    先用直连把责任分清楚，别在 dsh 里瞎调。

.PARAMETER BaseUrl
    Ollama 基地址，默认 http://127.0.0.1:11434

.PARAMETER Model
    要测的对话模型。留空 = 自动从 ollama list 里挑第一个非嵌入模型。

.PARAMETER EmbedModel
    要测的嵌入模型。留空 = 自动从 ollama list 里挑第一个嵌入模型。

.PARAMETER SkipDsh
    跳过第 6 步（dsh 端到端）。

.PARAMETER SkipSlow
    不显示 tok/s 估算。

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\test-local-model.ps1

.NOTES
    退出码：0 = 全通过，1 = 有问题
#>

[CmdletBinding()]
param(
    [string] $BaseUrl    = 'http://127.0.0.1:11434',
    [string] $Model      = '',
    [string] $EmbedModel = '',
    [string] $ProviderId = 'ollama-local',
    [string] $ApiKeyEnv  = 'OLLAMA_LOCAL_API_KEY',
    [string] $WebProfile = 'web',
    [int] $DshTimeoutSec = 240,
    [string] $ReasoningEffort = '',
    [switch] $SkipDsh,
    [switch] $SkipSlow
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
function Write-Head {
    param([string]$m)
    Write-Host ""
    Write-Host ("  " + $m) -ForegroundColor White
}

# cmd.exe 会在【重定向】子进程输出时按控制台代码页(936/GBK)转码一次，
# 于是 dsh 的 UTF-8 中文会被当成 GBK 解读 -> "你好" 变成 "浣犲ソ"/"浇才"。
# 这里的修法：把乱码按 GBK 编回字节，再按 UTF-8 解一次。
# 只有当"转回来"确实得到正常中文时才替换，否则原样返回（绝不动正常文本）。
function Repair-Mojibake {
    param([string]$s)
    if (-not $s) { return $s }
    try {
        # .NET Core（沙箱里跑夹具用）默认不注册 GBK 编码器，注册一下；
        # .NET Framework（Windows PowerShell 5.1）自带，这里会直接跳过。
        try { [System.Text.Encoding]::RegisterProvider([System.Text.CodePagesEncodingProvider]::Instance) } catch { }
        # 不能用默认编码器：像 ♪ 这种字符 GBK 里【没有码位】，
        # 默认会抛异常 -> 整个修复被跳过。改成"编不出来的就用 ? 顶替"，
        # 那个 ? 会在下一步 UTF-8 解码时变成替换字符，正好一起清掉。
        $rf = New-Object System.Text.EncoderReplacementFallback ('?')
        $df = New-Object System.Text.DecoderReplacementFallback ('?')
        $gbk = [System.Text.Encoding]::GetEncoding(936, $rf, $df)
        $fixed = [System.Text.Encoding]::UTF8.GetString($gbk.GetBytes($s))
        # GBK 往返是【有损】的：尾部的符号会被前面的汉字吃掉，无法还原。
        # 所以只接受"转回来更干净"的结果 —— 有汉字、且没有替换字符。
        $fixed = $fixed -replace '\uFFFD', ''
        if ($fixed -ne $s -and ($fixed -match '[\u4e00-\u9fff]') -and ($fixed -notmatch '\uFFFD')) {
            return $fixed
        }
    } catch { }
    return $s
}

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


# --------------------------------------------------------------- HTTP 助手
# 为什么不用 Invoke-RestMethod：
#   PS 5.1 收到没有 charset 的 application/json（Ollama 就是这样）会用系统默认
#   代码页解码，中文变成 "ç­äº" 这种乱码（UTF-8 字节被当成 Latin-1）。
#   这里直接读原始字节、自己按 UTF-8 解码，结果是确定的。
function Invoke-JsonGet {
    param([string]$Url, [int]$TimeoutSec = 30)
    $req = [System.Net.HttpWebRequest]::Create($Url)
    $req.Method = 'GET'
    $req.Timeout = $TimeoutSec * 1000
    $resp = $req.GetResponse()
    try {
        $stream = $resp.GetResponseStream()
        $ms = New-Object System.IO.MemoryStream
        $stream.CopyTo($ms)
        $text = [System.Text.Encoding]::UTF8.GetString($ms.ToArray())
    } finally {
        $resp.Close()
    }
    return ($text | ConvertFrom-Json)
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
        $raw = $ms.ToArray()
        $text = [System.Text.Encoding]::UTF8.GetString($raw)
    } finally {
        $resp.Close()
    }
    return ($text | ConvertFrom-Json)
}


# ------------------------------------------------------------ dsh 配置读取
# 直连测试必须【模拟 dsh 会发的参数】，否则测出来的是 Ollama 的默认行为，
# 不是 dsh 的真实行为。
#
# dsh 的规则（源码 @earendil-works/pi-ai）：
#   没指定 effort 时 -> 发 thinkingLevelMap.off（前提是它是个字符串）
#   off 映射为 null  -> 什么都不发 -> Ollama 自动开 thinking
#   off 映射为 none  -> 发 reasoning_effort:"none" -> Ollama 关 thinking
$script:DshProv = $null
function Get-DshProvider {
    if ($script:DshProv -ne $null) { return $script:DshProv }

    $prov = @{
        BaseUrl      = "$BaseUrl/v1"
        Api          = 'openai-completions'
        ApiKeyEnv    = $ApiKeyEnv
        DisplayName  = 'Local Test'
        OffValue     = $null
        HasEfforts   = $false
        FromProfile  = $false
        EffortLines  = @()
    }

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
        $g = Get-Command 'dsh' -ErrorAction SilentlyContinue
        if ($g -and $g.Source -and ($g.Source -notmatch '\.ps1$')) { $dshCmd = $g.Source }
    }
    if (-not $dshCmd) { $script:DshProv = $prov; return $prov }

    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $webCfg = & $dshCmd --profile $WebProfile --dump-config 2>$null | Out-String
    } catch {
        $webCfg = ''
    } finally {
        $ErrorActionPreference = $prev
    }
    if (-not $webCfg) { $script:DshProv = $prov; return $prov }

    $wl = $webCfg -split "`r?`n"
    $ph = $wl | Select-String -Pattern ('^\s*' + [regex]::Escape($ProviderId) + ':\s*$') | Select-Object -First 1
    if (-not $ph) { $script:DshProv = $prov; return $prov }

    $pi = ($ph.Line -replace '^(\s*).*$', '$1').Length
    $blk = @()
    for ($i = $ph.LineNumber - 1; $i -lt $wl.Count; $i++) {
        $l = $wl[$i]
        if ($l.Trim() -eq '') { $blk += $l; continue }
        $ind = ($l -replace '^(\s*).*$', '$1').Length
        if ($l.TrimStart().StartsWith('#')) { if ($ind -le $pi) { break } }
        elseif ($ind -lt $pi) { break }
        $blk += $l
        if ($blk.Count -gt 40) { break }
    }
    $bt = $blk -join "`n"
    function Get-PField([string]$Name) {
        $m = [regex]::Match($bt, '(?m)^\s*(?:-\s*)?' + [regex]::Escape($Name) + ':\s*(.+?)\s*$')
        if ($m.Success) { return $m.Groups[1].Value.Trim() }
        return $null
    }
    $bu = Get-PField 'baseURL';      if ($bu) { $prov.BaseUrl = $bu }
    $ap = Get-PField 'api';          if ($ap) { $prov.Api = $ap }
    $ke = Get-PField 'apiKeyEnv';    if ($ke) { $prov.ApiKeyEnv = $ke }
    $dn = Get-PField 'displayName';  if ($dn) { $prov.DisplayName = $dn }
    $prov.FromProfile = $true

    # reasoningEfforts 块：记下每一行的相对缩进
    for ($i = $ph.LineNumber; $i -lt $wl.Count; $i++) {
        if ($wl[$i] -match '^(\s*)reasoningEfforts:\s*$') {
            $reBase = ($wl[$i] -replace '^(\s*).*$', '$1').Length
            $prov.EffortLines += ,@(0, $wl[$i].Trim())
            for ($j = $i + 1; $j -lt $wl.Count; $j++) {
                $t = $wl[$j]
                if ($t.Trim() -eq '') { continue }
                $ind = ($t -replace '^(\s*).*$', '$1').Length
                if ($ind -le $reBase) { break }
                $prov.EffortLines += ,@(($ind - $reBase), $t.Trim())
            }
            $prov.HasEfforts = $true
            # off 档的值（第一个子条目，键是 off 或 'off'）
            foreach ($pair in $prov.EffortLines) {
                if ([int]$pair[0] -gt 0 -and [string]$pair[1] -match "^'?off'?:\s*(.*)$") {
                    $v = $matches[1].Trim()
                    if ($v.StartsWith("'") -and $v.EndsWith("'")) { $v = $v.Trim("'") }
                    if ($v.StartsWith('"') -and $v.EndsWith('"')) { $v = $v.Trim('"') }
                    $prov.OffValue = $v
                    break
                }
            }
            break
        }
    }

    $script:DshProv = $prov
    return $prov
}

# 本次直连请求要带的 reasoning_effort（null = 不带）
function Get-EffortToSend {
    if ($ReasoningEffort) { return $ReasoningEffort }
    $prov = Get-DshProvider
    if ($prov.OffValue -and $prov.OffValue -ne 'null') { return [string]$prov.OffValue }
    return $null
}

$BaseUrl = $BaseUrl.TrimEnd('/')
$apiUrl  = "$BaseUrl/v1"

Write-Host ""
Write-Host "  本地模型体检" -ForegroundColor White
Write-Host "  baseUrl = $BaseUrl" -ForegroundColor DarkGray
Write-Host ""

# ---------------------------------------------------------------------------
Write-Step "1/6  Ollama 服务"

$ollama = Get-Command 'ollama' -ErrorAction SilentlyContinue
if (-not $ollama) { $ollama = Get-Command 'ollama.exe' -ErrorAction SilentlyContinue }

try {
    $ver = Invoke-RestMethod -Uri "$BaseUrl/api/version" -Method Get -TimeoutSec 5
    Write-Ok ("服务在跑，版本 " + $ver.version)
} catch {
    Write-Bad ("连不上 " + $BaseUrl + " —— " + $_.Exception.Message)
    Write-Info "查： ollama list        （空表或报错 = 服务没起）"
    Write-Info "起： 跑 start-ollama-gpu.cmd  或  重新跑 fix-ollama-autostart.ps1"
    exit 1
}

# ---------------------------------------------------------------------------
Write-Step "2/6  本地模型清单"

# 模型清单优先走 HTTP /v1/models —— 不依赖 ollama 命令在不在 PATH
$localNames = @()
try {
    $mres = Invoke-JsonGet -Url "$apiUrl/models" -TimeoutSec 10
    foreach ($m in @($mres.data)) {
        if ($m.id) { $localNames += $m.id }
    }
} catch {
    Write-Warn ("GET " + $apiUrl + "/models 失败：" + $_.Exception.Message)
}
if ($localNames.Count -eq 0 -and $ollama) {
    Write-Info "回退到 ollama list"
    $listOut = & $ollama.Source list 2>$null | Out-String
    $rows = @($listOut -split "`r?`n" | Where-Object { $_.Trim() -ne '' })
    for ($ri = 1; $ri -lt $rows.Count; $ri++) {
        $tok = @($rows[$ri] -split '\s+' | Where-Object { $_ -ne '' })
        if ($tok.Count -ge 2 -and $tok[0] -ne 'NAME') { $localNames += $tok[0] }
    }
}
if ($localNames.Count -gt 0) {
    Write-Ok ("本地模型 " + $localNames.Count + " 个：")
    foreach ($n in $localNames) {
        $kind = '对话'
        if ($n -match 'embed|nomic|bge|gte|e5') { $kind = '嵌入' }
        Write-Host ("         - " + $n + "   [" + $kind + "]") -ForegroundColor DarkGray
    }
} else {
    Write-Warn "ollama list 里没有模型（或 ollama 命令不在 PATH）"
}

if (-not $Model) {
    $cand = $localNames | Where-Object { $_ -notmatch 'embed|nomic|bge|gte|e5' } | Select-Object -First 1
    if ($cand) { $Model = $cand }
}
if (-not $EmbedModel) {
    $cand = $localNames | Where-Object { $_ -match 'embed|nomic|bge|gte|e5' } | Select-Object -First 1
    if ($cand) { $EmbedModel = $cand }
}
if (-not $Model) {
    Write-Bad "找不到可测的对话模型 —— 先 ollama pull 一个"
    exit 1
}
Write-Info ("对话模型 = " + $Model)
if ($EmbedModel) { Write-Info ("嵌入模型 = " + $EmbedModel) }

if ($ollama) {
    $psInfo = Get-OllamaPs -Text (& $ollama.Source ps 2>$null | Out-String)
    if ($psInfo.Ctx) {
        Write-Info ("当前已加载： CONTEXT=" + $psInfo.Ctx + "  PROCESSOR=" + $psInfo.Proc + "  SIZE=" + $psInfo.Size)
    } else {
        Write-Info "当前没有模型驻留显存（正常，第一次请求时才加载）"
    }
}

# ---------------------------------------------------------------------------
Write-Step "3/6  直连对话（绕开 dsh）"

# 用原始 JSON 字符串而不是 ConvertTo-Json：
# PS 5.1 的 ConvertTo-Json 会把单元素数组塌成对象，tools 数组会挂。
$eff = Get-EffortToSend
$effField = ''
if ($eff) { $effField = ',"reasoning_effort":"' + $eff + '"' }
Write-Info ("本次直连请求带的参数：" + $(if ($eff) { 'reasoning_effort=' + $eff } else { '（无 —— 与 dsh 当前行为一致：Ollama 会自动开 thinking）' }))
$json3 = '{"model":"' + $Model + '","messages":[{"role":"user","content":"用一句话回答：1+1等于几？"}]' + $effField + ',"stream":false}'
# 第一次是预热（含模型从内存加载进显存），不代表日常速度。
# 第二次才是【热态】耗时 —— 这才是你每天用本地模型的真实等待。
$swWarm = [System.Diagnostics.Stopwatch]::StartNew()
$null = Invoke-JsonPost -Url "$apiUrl/chat/completions" -Json $json3 -TimeoutSec 300
$swWarm.Stop()
$sw = [System.Diagnostics.Stopwatch]::StartNew()
try {
    $r3 = Invoke-JsonPost -Url "$apiUrl/chat/completions" -Json $json3 -TimeoutSec 300
    $sw.Stop()
    Write-Ok ("模型有响应，热态耗时 " + [math]::Round($sw.Elapsed.TotalSeconds, 1) + " 秒（预热那次 " + [math]::Round($swWarm.Elapsed.TotalSeconds, 1) + " 秒，含模型加载）")
    if (-not $r3.choices -or $r3.choices.Count -eq 0) { throw '返回体里没有 choices' }
    $txt = $r3.choices[0].message.content
    if ($txt) {
        Write-Head "模型输出："
        Write-Host ("    " + $txt) -ForegroundColor White
    } else {
        Write-Bad "content 是空的 —— 常见于思考模型把 token 全花在 thinking 上"
        Write-Info "看 reasoning 字段有没有内容；若有，调大 maxTokens 或关掉 thinking"
        $rc = $r3.choices[0].message.reasoning
        if ($rc) {
            $rcs = $rc.ToString()
            Write-Info ("reasoning 前 120 字：" + $rcs.Substring(0, [Math]::Min(120, $rcs.Length)))
        }
    }
    if ($r3.usage) {
        Write-Info ("usage: prompt=" + $r3.usage.prompt_tokens + " completion=" + $r3.usage.completion_tokens)
    }
    if (-not $SkipSlow) {
        $ct = 0
        try { $ct = [int]$r3.usage.completion_tokens } catch { }
        if ($ct -gt 0 -and $sw.Elapsed.TotalSeconds -gt 0) {
            Write-Info ("约 " + [math]::Round($ct / $sw.Elapsed.TotalSeconds, 1) + " tok/s")
        }
        # thinking 有没有开，只看 completion_tokens：
        # 开了的话，光"想"就能刷出几十上百个 token；
        # 现在只回两个字却只用了个位数 token -> thinking 确实是关的。
        if ($ct -gt 0 -and $ct -le 30) {
            Write-Ok ("completion_tokens = " + $ct + "（个位数）-> thinking 确实是关的")
        } elseif ($ct -gt 30) {
            Write-Warn ("completion_tokens = " + $ct + " 偏多 -> 可能 thinking 没关干净")
        }
    }
} catch {
    $sw.Stop()
    Write-Bad ("请求失败（" + [math]::Round($sw.Elapsed.TotalSeconds, 1) + " 秒）：" + $_.Exception.Message)
    try {
        if ($_.Exception.Response) {
            $resp = $_.Exception.Response
            $body = $null
            if ($resp.PSObject.Methods.Name -contains 'GetResponseStream') {
                $sr = New-Object System.IO.StreamReader($resp.GetResponseStream())
                $body = $sr.ReadToEnd()
            } elseif ($resp.Content) {
                $body = $resp.Content.ReadAsStringAsync().Result
            }
            if ($body) { Write-Info $body }
        }
    } catch { }
    Write-Info ("单独手测： ollama run " + $Model + " 你好")
    Write-Info "如果 ollama run 正常但这里失败，就是 HTTP 层的问题（端口/代理/防火墙）"
}

# ---------------------------------------------------------------------------
Write-Step "4/6  工具调用（dsh 的命脉）"

$json4 = '{"model":"' + $Model + '","messages":[{"role":"user","content":"请调用 memory_write 工具，把内容写成\"测试记忆\""}],"tools":[{"type":"function","function":{"name":"memory_write","description":"写入一条记忆","parameters":{"type":"object","properties":{"content":{"type":"string","description":"记忆内容"}},"required":["content"]}}}],"tool_choice":"auto"' + $effField + ',"stream":false}'
$sw2 = [System.Diagnostics.Stopwatch]::StartNew()
try {
    $r4 = Invoke-JsonPost -Url "$apiUrl/chat/completions" -Json $json4 -TimeoutSec 300
    $sw2.Stop()
    if (-not $r4.choices -or $r4.choices.Count -eq 0) { throw '返回体里没有 choices' }
    $tc = $r4.choices[0].message.tool_calls
    if ($tc -and $tc.Count -gt 0) {
        Write-Ok ("模型主动调用了工具，耗时 " + [math]::Round($sw2.Elapsed.TotalSeconds, 1) + " 秒")
        Write-Info ("tool_calls[0].function.name = " + $tc[0].function.name)
        Write-Info ("arguments = " + $tc[0].function.arguments)
        if ($tc[0].function.name -eq 'memory_write') {
            Write-Ok "函数名正确 —— dsh 侧会以 mcp__memory__memory_write 的形式暴露"
        }
    } else {
        Write-Bad ("模型没有返回 tool_calls（耗时 " + [math]::Round($sw2.Elapsed.TotalSeconds, 1) + " 秒）")
        $content = $r4.choices[0].message.content
        if ($content) {
            $cs = $content.ToString()
            Write-Info ("它改成直接回答了：" + $cs.Substring(0, [Math]::Min(160, $cs.Length)))
            Write-Info "这是 qwen3 的常见行为：不是每次都肯调工具"
            Write-Info "对策：提示词里明确点名工具名，或换支持工具调用更积极的模型"
        }
    }
} catch {
    $sw2.Stop()
    Write-Bad ("工具调用请求失败：" + $_.Exception.Message)
    try {
        if ($_.Exception.Response) {
            $resp = $_.Exception.Response
            $body = $null
            if ($resp.PSObject.Methods.Name -contains 'GetResponseStream') {
                $sr = New-Object System.IO.StreamReader($resp.GetResponseStream())
                $body = $sr.ReadToEnd()
            } elseif ($resp.Content) {
                $body = $resp.Content.ReadAsStringAsync().Result
            }
            if ($body) { Write-Info $body }
        }
    } catch { }
}

# ---------------------------------------------------------------------------
Write-Step "5/6  嵌入模型（记忆库的向量通路）"

if (-not $EmbedModel) {
    Write-Warn "没找到嵌入模型，跳过"
} else {
    $json5 = '{"model":"' + $EmbedModel + '","input":"测试文本"}'
    try {
        $r5 = Invoke-JsonPost -Url "$apiUrl/embeddings" -Json $json5 -TimeoutSec 120
        if (-not $r5.data -or $r5.data.Count -eq 0) { throw '返回体里没有 data' }
        $vec = $r5.data[0].embedding
        if ($vec -and $vec.Count -gt 0) {
            Write-Ok ("嵌入成功，向量维度 = " + $vec.Count)
        } else {
            Write-Bad "返回体里没有 embedding"
        }
    } catch {
        Write-Bad ("嵌入请求失败：" + $_.Exception.Message)
        try {
            if ($_.Exception.Response) {
                $resp = $_.Exception.Response
                $body = $null
                if ($resp.PSObject.Methods.Name -contains 'GetResponseStream') {
                    $sr = New-Object System.IO.StreamReader($resp.GetResponseStream())
                    $body = $sr.ReadToEnd()
                } elseif ($resp.Content) {
                    $body = $resp.Content.ReadAsStringAsync().Result
                }
                if ($body) { Write-Info $body }
            }
        } catch { }
    }
}

# ---------------------------------------------------------------------------
Write-Step "6/6  dsh 端到端"

if ($SkipDsh) {
    Write-Info "已按 -SkipDsh 跳过"
} else {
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
        $g = Get-Command 'dsh' -ErrorAction SilentlyContinue
        if ($g -and $g.Source -and ($g.Source -notmatch '\.ps1$')) { $dshCmd = $g.Source }
    }
    if (-not $dshCmd) {
        Write-Warn "找不到 dsh，跳过端到端"
    } else {
        Write-Info ("dsh = " + $dshCmd)

        # 从用户自己的 profile 里读出真实的 provider 配置（baseURL / api / apiKeyEnv），
        # 再用 --patch 覆盖层喂给 headless profile 做端到端。
        # 这样测的是【用户真实配置】，而不是我另写一套。
        $prov = Get-DshProvider
        $provBaseUrl = $prov.BaseUrl
        $provApi = $prov.Api
        $provKeyEnv = $prov.ApiKeyEnv
        $provName = $prov.DisplayName
        $reBlock = $prov.EffortLines

        if ($prov.FromProfile) {
            Write-Info ("从 " + $WebProfile + " profile 读到：" + $ProviderId + "  baseURL=" + $provBaseUrl + "  apiKeyEnv=" + $provKeyEnv)
        } else {
            Write-Warn ("在 " + $WebProfile + " profile 的有效配置里没找到 " + $ProviderId + " —— 用默认参数试")
        }
        if ($reBlock.Count -gt 0) {
            $parts0 = @()
            foreach ($pair in $reBlock) { $parts0 += [string]$pair[1] }
            Write-Info ("连 reasoningEfforts 一起搬过来：" + ($parts0 -join ' / '))
        } else {
            Write-Warn "web profile 里【没有】reasoningEfforts —— thinking 会被 Ollama 自动打开！"
            Write-Info "Ollama 对 thinking-capable 模型不传 reasoning_effort 就自动开 thinking，"
            Write-Info "核显上 8B 每轮先思考几百上千 token -> 第 6 步大概率超时。"
            Write-Info "先跑： powershell -ExecutionPolicy Bypass -File .\set-thinking-off.ps1"
            Write-Info "      然后重启 dsh，再回来跑本脚本。"
        }

        # 写一份临时 patch 覆盖层
        # 把搬来的 reasoningEfforts 块缩进到模型条目下（字段缩进 12，子项 14）
        $reYaml = ''
        if ($reBlock.Count -gt 0) {
            # 基准缩进 12（模型条目的字段层级），子项按相对缩进再加
            $parts = @()
            foreach ($pair in $reBlock) {
                $parts += (' ' * (12 + [int]$pair[0]) + [string]$pair[1])
            }
            $reYaml = ($parts -join "`n")
        }

        $patchPath = [System.IO.Path]::Combine([System.IO.Path]::GetTempPath(), ('dsh-local-test-' + [guid]::NewGuid().ToString('N') + '.yml'))
        $patchYaml = @"
- id: credentials
  disabled: false
- id: llm-pi-ai
  name: '@deepseek-ai/dsh-llm-pi-ai'
  config:
    providers:
      ${ProviderId}:
        displayName: $provName
        apiKeyEnv: $provKeyEnv
        api: $provApi
        baseURL: $provBaseUrl
        models:
          - id: $Model
            contextWindow: 32768
            maxTokens: 8192
$reYaml
- id: agent-default-model
  name: '@deepseek-ai/dsh-agent-default-model'
  config:
    provider: $ProviderId
    model: $Model
"@
        try {
            [System.IO.File]::WriteAllText($patchPath, $patchYaml, (New-Object System.Text.UTF8Encoding($false)))
            Write-Info ("临时 patch 覆盖层：" + $patchPath)
            Write-Info "（headless profile 默认关掉了 credentials 插件，这里显式打开，"
            Write-Info "  否则凭据库读不到，会误报 MISSING_CREDENTIAL）"

            # ---------------------------------------------------------------
            # 跑 dsh：用 System.Diagnostics.Process，输出流【显式按 UTF-8 解码】。
            #
            # 为什么不用 Start-Job：
            #   Start-Job 起的是【独立的 powershell 进程】，主脚本里的
            #   [Console]::OutputEncoding = UTF8 传不进去 -> 子进程按系统默认
            #   代码页(GBK)解码 dsh 的 UTF-8 输出 -> "你好" 变成 "浣犲ソ"。
            #
            # 为什么不用 Start-Process -RedirectStandardOutput：
            #   .cmd 不是 Win32 应用，直接 Process.Start 会抛
            #   "%1 不是有效的 Win32 应用程序"。所以用 cmd.exe /c 包一层。
            #
            # 任务文本走 stdin：直接写【UTF-8 字节】，
            # 既不经过 cmd 命令行的编码转换，也不受控制台代码页影响。
            $psi = New-Object System.Diagnostics.ProcessStartInfo
            $psi.UseShellExecute = $false
            $psi.RedirectStandardOutput = $true
            $psi.RedirectStandardError = $true
            $psi.RedirectStandardInput = $true
            $psi.StandardOutputEncoding = [System.Text.Encoding]::UTF8
            $psi.StandardErrorEncoding = [System.Text.Encoding]::UTF8
            $psi.CreateNoWindow = $true
            $psi.WorkingDirectory = $env:TEMP
            if ($dshCmd -match '\.cmd$') {
                $exe = $env:ComSpec
                if (-not $exe) { $exe = 'cmd.exe' }
                $psi.FileName = $exe
                # cmd 的规范引号：/c 后跟一个被双引号包住的整串
                $psi.Arguments = '/c ""' + $dshCmd + '" --profile headless --patch "' + $patchPath + '" -"'
            } else {
                $psi.FileName = $dshCmd
                $psi.Arguments = '--profile headless --patch "' + $patchPath + '" -'
            }

            $sw3 = [System.Diagnostics.Stopwatch]::StartNew()
            $proc = $null
            try {
                $proc = New-Object System.Diagnostics.Process
                $proc.StartInfo = $psi
                [void]$proc.Start()
                # 任务文本：UTF-8 原始字节
                $taskBytes = [System.Text.Encoding]::UTF8.GetBytes('只回答两个字：你好')
                $proc.StandardInput.BaseStream.Write($taskBytes, 0, $taskBytes.Length)
                $proc.StandardInput.BaseStream.Flush()
                $proc.StandardInput.Close()
                # 两个流都异步读，避免管道写满造成死锁
                $tOut = $proc.StandardOutput.ReadToEndAsync()
                $tErr = $proc.StandardError.ReadToEndAsync()

                if (-not $proc.WaitForExit($DshTimeoutSec * 1000)) {
                    try { $proc.Kill() } catch { }
                    try { [void]$proc.WaitForExit(5000) } catch { }
                    $sw3.Stop()
                    Write-Bad ("dsh 端到端跑满 " + $DshTimeoutSec + " 秒没结束，已中止")
                    Write-Info "本地模型太慢？先用第 3 步的【热态】耗时对一下"
                    Write-Info ("也可以加大超时重跑： -DshTimeoutSec " + ($DshTimeoutSec * 2))
                } else {
                    try { $proc.WaitForExit() } catch { }
                    $sw3.Stop()
                    $o = ''
                    $e = ''
                    try { $o = $tOut.Result } catch { $o = '' }
                    try { $e = $tErr.Result } catch { $e = '' }
                    $el = [math]::Round($sw3.Elapsed.TotalSeconds, 1)

                    # dsh 把诊断写到 stderr：
                    #   dsh: TRANSPORT: ...
                    #   dsh: MISSING_CREDENTIAL: ...
                    # 只要有这类行就是失败 —— 不能因为"有输出"就算通过。
                    $errLines = @(($o + "`n" + $e) -split "`r?`n" | Where-Object {
                        $_ -match '^\s*dsh:\s' -or
                        $_ -match 'MISSING_CREDENTIAL|TRANSPORT:|UnauthorizedAccess' -or
                        $_ -match 'YAMLException|failed to parse|INVALID_CONFIG|^Error:' -or
                        $_ -match 'ParserError|InvalidOperation|is not a valid'
                    } | Where-Object { $_.Trim() -ne '' })

                    if ($errLines.Count -gt 0) {
                        Write-Bad ("dsh 端到端失败（耗时 " + $el + " 秒）")
                        Write-Head "dsh 的错误行："
                        foreach ($x in ($errLines | Select-Object -First 5)) {
                            Write-Host ("    " + $x.Trim()) -ForegroundColor Yellow
                        }
                        Write-Info "对照前面几层判断责任：连不上 = 模型/服务端；凭据 = 凭据；404 = 模型名不对"
                    } elseif ($o -and $o.Trim()) {
                        Write-Ok ("dsh 端到端成功，耗时 " + $el + " 秒（走的是本地模型 " + $Model + "）")
                        Write-Head "dsh 输出："
                        # 过一遍 cmd.exe 的 GBK 转码修复，否则中文会显示成乱码
                        $oShow = (Repair-Mojibake $o).Trim()
                        Write-Host ("    " + $oShow) -ForegroundColor White
                    } else {
                        Write-Bad ("dsh 没有输出（耗时 " + $el + " 秒）")
                        if ($e -and $e.Trim()) {
                            Write-Head "stderr："
                            Write-Host ("    " + $e.Trim()) -ForegroundColor DarkYellow
                        }
                    }
                }
            } catch {
                Write-Bad ("启动 dsh 失败：" + $_.Exception.Message)
            } finally {
                if ($proc) { try { $proc.Dispose() } catch { } }
            }
        } finally {
            Remove-Item -LiteralPath $patchPath -Force -ErrorAction SilentlyContinue
        }
    }
}

# ---------------------------------------------------------------------------
Write-Host ""
Write-Host "  ---------------- 结论 ----------------" -ForegroundColor White
Write-Host ""
if ($script:Fail -eq 0) {
    Write-Host "  ✅ 全通过 —— 本地模型可用" -ForegroundColor Green
    Write-Host ""
    Write-Info "dsh Web UI 新开会话，右下角模型选择器里选本地模型即可用。"
    Write-Info "想验证跨会话记忆：会话A 说「记住：我的项目在 F 盘」，"
    Write-Info "新开会话B 问「先调用 memory_search 工具，我的项目在哪个盘」。"
} else {
    Write-Host ("  ❌ " + $script:Fail + " 项没过") -ForegroundColor Red
    Write-Host ""
    Write-Info "按上面标注的层定位，别在 dsh 里瞎调 —— 直连都不通就是模型/服务端的问题。"
    Write-Info "把这段输出发我。"
}
Write-Host ""
exit $script:Fail
