#Requires -Version 5.1
<#
    check-after-upgrade.ps1  ——  Ollama 升级后体检（联想应用商店版 / 官方版 通用）

    为什么需要：
        升级 = 重装。重装过程会动到三样东西：
          1) 安装目录可能变了        -> 开机自启脚本找不到 ollama.exe
          2) 服务可能重注册了        -> 和 VBS 自启重复，两个实例抢 11434
          3) 模型目录可能变了        -> 模型"消失"
        另外旧版本配的魔搭镜像环境变量，升级后可能不再被新进程继承。

    跑法：
        powershell -ExecutionPolicy Bypass -File .\check-after-upgrade.ps1

    只想看结论 -> 看输出【最末尾的摘要表】，9 行，截图那一段就够。

    想知道「更新到底落地没有」，加 -ExpectVersion <你期望的版本>：
        powershell -ExecutionPolicy Bypass -File .\check-after-upgrade.ps1 -ExpectVersion 0.40.20
#>

param(
    # 你期望的版本。给了它，脚本才会对「版本对不对」做明确判定。
    # 例：-ExpectVersion 0.40.20  ->  实际更低就报「更新没落地」。
    [string] $ExpectVersion   = '',
    # 上次确认可用的版本。留空 = 自动读状态文件。
    [string] $BaselineVersion = '',
    # 状态文件路径。留空 = %LOCALAPPDATA%\dsh-toolkit\ollama-baseline.txt
    [string] $StateFile       = ''
)

[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$OutputEncoding = [System.Text.Encoding]::UTF8
$ErrorActionPreference = 'Continue'

$BaseUrl      = 'http://127.0.0.1:11434'
$Model        = 'qwen3:8b-q4_K_M'
$EmbedModel   = 'nomic-embed-text'
$MinEffortVer = '0.18.0'

# --- 版本基线：来源优先级 1) -BaselineVersion  2) 状态文件  3) 内置默认 ---
# 曾经的 bug：基线写死成 0.40.17，而本机实际已经是 0.40.18。
# 结果「更新被拦下、根本没升级」被报成「升级成功」—— 一个**假的安全信号**。
# 现在：基线可指定、可自动跟踪，**默认基线 = 本机最后一次确认可用的版本**。
$DefaultBaseline = '0.40.18'
$statePath = $StateFile
if (-not $statePath) {
    $stRoot = $env:LOCALAPPDATA
    if (-not $stRoot) { $stRoot = $env:USERPROFILE }
    if ($stRoot) { $statePath = Join-Path (Join-Path $stRoot 'dsh-toolkit') 'ollama-baseline.txt' }
}
$baseline = $BaselineVersion
$baselineSrc = '命令行指定'
if (-not $baseline -and $statePath -and (Test-Path -LiteralPath $statePath)) {
    try {
        $baseline = ([System.IO.File]::ReadAllText($statePath, [System.Text.Encoding]::UTF8)).Trim()
        $baselineSrc = '状态文件'
    } catch { }
}
if (-not $baseline) { $baseline = $DefaultBaseline; $baselineSrc = '内置默认（本机最后确认可用）' }

# dsh 侧要的窗口（下面优先从 patch 里读，读不到才用这个值）
$ExpectCtx    = 32768
$DshHome      = ''
$Profile      = 'web'

# 结果系统：先预声明全部 9 层，再按 key 更新。
# 之前用"追加"的方式，某一层的 Add-Result 一旦抛异常，那一层就整行消失
# （真机上第 5 层就是这样没的）。现在结构上不可能缺行。
$script:Rows = @(
    @{ Key = '1'; Name = '服务与版本'; Status = '?'; Msg = '' }
    @{ Key = '2'; Name = '模型';       Status = '?'; Msg = '' }
    @{ Key = '3'; Name = '模型目录';   Status = '?'; Msg = '' }
    @{ Key = '4'; Name = '魔搭镜像变量'; Status = '?'; Msg = '' }
    @{ Key = '5'; Name = '安装路径';   Status = '?'; Msg = '' }
    @{ Key = '6'; Name = '开机自启';   Status = '?'; Msg = '' }
    @{ Key = '7'; Name = 'thinking';   Status = '?'; Msg = '' }
    @{ Key = '8'; Name = '上下文窗口'; Status = '?'; Msg = '' }
    @{ Key = '9'; Name = '安装残留';   Status = '?'; Msg = '' }
)
$script:Fail = 0
$script:Warn = 0

function Get-Worse([string]$a, [string]$b) {
    # FAIL 最差 > WARN > OK > '?'（没测）
    $rank = @{ '?' = 0; 'OK' = 1; 'WARN' = 2; 'FAIL' = 3 }
    if (-not $rank.ContainsKey($a)) { $a = '?' }
    if (-not $rank.ContainsKey($b)) { $b = '?' }
    if ($rank[$b] -gt $rank[$a]) { return $b }
    return $a
}

# 按 key 更新某一层；同一层多次调用时取【最差】状态，消息用 '；' 串起来
function Set-Result {
    param([string]$key, [string]$status, [string]$msg)
    for ($i = 0; $i -lt $script:Rows.Count; $i++) {
        if ($script:Rows[$i].Key -eq $key) {
            $script:Rows[$i].Status = (Get-Worse $script:Rows[$i].Status $status)
            if ($msg) {
                if ($script:Rows[$i].Msg) { $script:Rows[$i].Msg = $script:Rows[$i].Msg + '；' + $msg }
                else { $script:Rows[$i].Msg = $msg }
            }
            return
        }
    }
}

function Write-Head([string]$t) {
    Write-Host ''
    Write-Host "=== $t " -ForegroundColor Cyan -NoNewline
    Write-Host ('-' * 60) -ForegroundColor DarkCyan
}
function Write-Ok([string]$t)   { Write-Host "  [OK]   $t" -ForegroundColor Green }
function Write-Bad([string]$t)  { Write-Host "  [X]    $t" -ForegroundColor Red }
function Write-Warn2([string]$t){ Write-Host "  [!]    $t" -ForegroundColor Yellow }
function Write-Info([string]$t) { Write-Host "         $t" -ForegroundColor Gray }

# 安全拼接路径：底座为空就返回 $null，不抛 Join-Path 的参数绑定错误
function Join-Safe {
    param([string]$Base, [string]$Leaf)
    if (-not $Base) { return $null }
    if (-not $Leaf) { return $null }
    return (Join-Path $Base $Leaf)
}

# Windows 专有 cmdlet 是否可用
function Has-Cmd([string]$Name) {
    return [bool](Get-Command $Name -ErrorAction SilentlyContinue)
}

# 路径分隔符归一化 —— 脚本里写的是 Windows 风格 \Program Files\...
# 换成当前平台的分隔符，Test-Path 才能正确判断（也让跨平台测试可行）
function Normalize-Path {
    param([string]$p)
    if (-not $p) { return $p }
    $sep = [System.IO.Path]::DirectorySeparatorChar
    $p = $p.Replace('\', $sep)
    if ($sep -ne '/') { $p = $p.Replace('/', $sep) }
    return $p
}

# 展开 %LOCALAPPDATA% 之类 —— 自启脚本一律用环境变量，不用绝对路径
function Expand-EnvString {
    param([string]$s)
    if (-not $s) { return '' }
    $map = @{}
    $map['%LOCALAPPDATA%'] = $env:LOCALAPPDATA
    $map['%ProgramFiles%'] = $env:ProgramFiles
    $map['%ProgramFiles(x86)%'] = ${env:ProgramFiles(x86)}
    $map['%ProgramData%'] = $env:ProgramData
    $map['%USERPROFILE%'] = $env:USERPROFILE
    $map['%APPDATA%'] = $env:APPDATA
    $map['%TEMP%'] = $env:TEMP
    foreach ($k in $map.Keys) {
        $v = $map[$k]
        if ($v) { $s = $s.Replace($k, $v) }
    }
    return (Normalize-Path $s)
}

# ---------------------------------------------------------------------------
# HTTP 助手：读原始字节，自己按 UTF-8 解码。
# PS 5.1 的 Invoke-RestMethod 收到没有 charset 的 application/json 时，
# 会用系统默认代码页解码 -> 中文乱码。这里结果确定。
# ---------------------------------------------------------------------------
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
    } finally {
        $resp.Close()
    }
    return ($text | ConvertFrom-Json)
}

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

function Get-VersionTuple([string]$v) {
    if (-not $v) { return @() }
    $parts = ($v -replace '^v', '') -split '\.'
    $out = @()
    foreach ($p in $parts) {
        $n = 0
        if ([int]::TryParse($p, [ref]$n)) { $out += $n } else { $out += 0 }
    }
    return $out
}

function Compare-Version([string]$a, [string]$b) {
    $ta = Get-VersionTuple $a
    $tb = Get-VersionTuple $b
    $n = [math]::Max($ta.Count, $tb.Count)
    for ($i = 0; $i -lt $n; $i++) {
        $x = 0; $y = 0
        if ($i -lt $ta.Count) { $x = [int]$ta[$i] }
        if ($i -lt $tb.Count) { $y = [int]$tb[$i] }
        if ($x -gt $y) { return 1 }
        if ($x -lt $y) { return -1 }
    }
    return 0
}

# ---------------------------------------------------------------------------
# 找 ollama.exe —— 【必须去重】
# 之前 Get-Command 的结果和"常见路径"列表里的是同一个文件，
# 不去重就会报成"找到 2 份"，那是假警报。
# ---------------------------------------------------------------------------
function Find-AllOllamaExe {
    $found = New-Object System.Collections.Generic.List[string]
    $g = Get-Command 'ollama.exe' -ErrorAction SilentlyContinue
    if ($g -and $g.Source) {
        if (-not $found.Contains($g.Source)) { $found.Add($g.Source) }
    }
    $x86 = ${env:ProgramFiles(x86)}
    if (-not $x86) { $x86 = $env:ProgramFiles }
    $direct = @(
        (Join-Safe $env:LOCALAPPDATA 'Programs\Ollama\ollama.exe'),
        (Join-Safe $env:LOCALAPPDATA 'Ollama\ollama.exe'),
        (Join-Safe $env:ProgramFiles 'Ollama\ollama.exe'),
        (Join-Safe $x86 'Ollama\ollama.exe'),
        (Join-Safe $env:ProgramFiles 'Lenovo\Ollama\ollama.exe'),
        (Join-Safe $env:LOCALAPPDATA 'Lenovo\Ollama\ollama.exe'),
        (Join-Safe $env:ProgramData 'Lenovo\Ollama\ollama.exe')
    )
    foreach ($d in $direct) {
        if ($d -and (Test-Path -LiteralPath $d)) {
            if (-not $found.Contains($d)) { $found.Add($d) }
        }
    }
    $roots = @($env:ProgramFiles, $env:LOCALAPPDATA, $env:ProgramData)
    foreach ($r in $roots) {
        if (-not $r) { continue }
        if (-not (Test-Path -LiteralPath $r)) { continue }
        try {
            $hits = Get-ChildItem -LiteralPath $r -Filter 'ollama.exe' -Recurse -File -Force -ErrorAction SilentlyContinue -Depth 4
            foreach ($h in $hits) {
                if (-not $found.Contains($h.FullName)) { $found.Add($h.FullName) }
            }
        } catch { }
    }
    return $found
}

# ---------------------------------------------------------------------------
# 解析开机自启链：VBS -> .cmd -> ollama.exe
#
# 关键：VBS 和 .cmd 里【一律用 %环境变量%】，不含绝对路径
#      （这是为了躲中文用户名）。所以必须展开环境变量再比对，
#      直接拿绝对路径去 -like 匹配必然不中 —— 那是上一版的假警报。
# ---------------------------------------------------------------------------
function Resolve-AutostartChain {
    param([string]$VbsPath)
    $res = @{ Ok = $false; Reason = ''; Cmd = ''; Exe = '' }
    $txt = ''
    try { $txt = Get-Content -LiteralPath $VbsPath -Raw -Encoding UTF8 -ErrorAction SilentlyContinue } catch { }
    if (-not $txt) { $res.Reason = 'VBS 读不出来'; return $res }

    # VBS -> .cmd
    $m = [regex]::Match($txt, 'ExpandEnvironmentStrings\("([^"]+)"\)')
    if (-not $m.Success) { $res.Reason = 'VBS 里没找到 ExpandEnvironmentStrings'; return $res }
    $cmdPath = Expand-EnvString $m.Groups[1].Value
    $res.Cmd = $cmdPath
    if (-not (Test-Path -LiteralPath $cmdPath)) {
        $res.Reason = 'VBS 指向的启动脚本不存在：' + $cmdPath
        return $res
    }

    $ctxt = ''
    try { $ctxt = Get-Content -LiteralPath $cmdPath -Raw -Encoding UTF8 -ErrorAction SilentlyContinue } catch { }
    if (-not $ctxt) { $res.Reason = '启动脚本读不出来：' + $cmdPath; return $res }

    # .cmd 里 set "OLLAMA_EXE=..." 的候选（cmd 语义：第一个存在就用）
    # cmd 的实际写法是：
    #   set "OLLAMA_EXE=%LOCALAPPDATA%\..."
    #   if not exist "%OLLAMA_EXE%" set "OLLAMA_EXE=%ProgramFiles%\..."
    # 第二条行首是 "if not exist"，正则必须把这段前缀也吃掉，
    # 否则回退候选永远抓不到（这正是夹具测试抓出来的 bug）。
    $cands = @()
    foreach ($line in ($ctxt -split "`r?`n")) {
        if ($line -match '^\s*(?:if\s+not\s+exist\s+"[^"]*"\s+)?set\s+"OLLAMA_EXE=(.+)"\s*$') {
            $cands += (Expand-EnvString $matches[1].Trim())
        }
    }
    foreach ($c in $cands) {
        if (Test-Path -LiteralPath $c) {
            $res.Ok = $true
            $res.Exe = $c
            $res.Reason = '走 OLLAMA_EXE 候选'
            return $res
        }
    }

    # .cmd 里直接写了 exe 路径
    foreach ($line in ($ctxt -split "`r?`n")) {
        if ($line -match '^\s*"?([A-Za-z]:\\[^\s"]+\.exe)"?\s+serve') {
            $c2 = Normalize-Path $matches[1]
            if (Test-Path -LiteralPath $c2) {
                $res.Ok = $true
                $res.Exe = $c2
                $res.Reason = '脚本里直接写的 exe 路径'
                return $res
            }
        }
    }

    # 回退到 PATH 里的 ollama serve
    if ($ctxt -match '(?m)^\s*ollama\s+serve') {
        $g = Get-Command 'ollama.exe' -ErrorAction SilentlyContinue
        if ($g -and $g.Source) {
            $res.Ok = $true
            $res.Exe = $g.Source
            $res.Reason = '走 PATH 回退'
            return $res
        }
    }

    $res.Reason = '启动脚本里所有候选路径都不存在'
    return $res
}

Write-Host ''
Write-Host '  Ollama 升级后体检' -ForegroundColor White
Write-Host "  baseUrl = $BaseUrl" -ForegroundColor DarkGray

# ===========================================================================
Write-Head '1/9  服务与版本'
# ===========================================================================
$ver = $null
try {
    $apiVer = Invoke-JsonGet -Url "$BaseUrl/api/version" -TimeoutSec 10
    if ($apiVer -and $apiVer.version) { $ver = [string]$apiVer.version }
} catch {
    Write-Bad "连不上 $BaseUrl —— 服务没起来"
    Write-Info "先跑： ollama serve   （或重启 Ollama 托盘图标）"
}
if ($ver) {
    Write-Ok "服务在跑，版本 $ver"
    $cmpBase = Compare-Version $ver $baseline

    # 版本比较的语义（重要）：
    #   有 -ExpectVersion  -> 对「版本对不对」做**明确判定**（OK / FAIL）
    #   没有                -> 版本比较**只作提示**，不参与 OK/FAIL
    # 因为脚本无从得知「你是不是期待这次升级」。
    # 硬把「版本和上次一样」判成 WARN 或 OK，都是在替用户瞎猜。
    if ($ExpectVersion) {
        $cmpExpect = Compare-Version $ver $ExpectVersion
        if ($cmpExpect -lt 0) {
            Write-Bad ("版本 " + $ver + "  <  你期望的 " + $ExpectVersion + "  ->  更新没落地 / 被降级了！")
            Write-Info '更新被拦下、装到一半失败、被跳过，都会长这样。'
            Write-Info '修：重装官方版，或接受当前版本（当前版本本身可能是好的）。'
            Set-Result '1' 'FAIL' ("版本 " + $ver + " < 期望 " + $ExpectVersion + "（更新没落地）")
        } elseif ($cmpExpect -eq 0) {
            Write-Ok ("版本 " + $ver + " = 你期望的版本")
            Set-Result '1' 'OK' ("版本 " + $ver + "（符合期望）")
        } else {
            Write-Ok ("版本 " + $ver + " > 你期望的 " + $ExpectVersion + "（比期望还新）")
            Set-Result '1' 'OK' ("版本 " + $ver + "（比期望新）")
        }
    } else {
        if ($cmpBase -lt 0) {
            Write-Bad ("版本 " + $ver + "  <  上次确认的（" + $baseline + "）  ->  降级了！")
            Set-Result '1' 'FAIL' ("降级了：" + $ver + " < " + $baseline)
        } else {
            if ($cmpBase -gt 0) {
                Write-Info ("比上次确认的（" + $baseline + "）新了")
            } else {
                Write-Info ("和上次确认的（" + $baseline + "）一样")
                Write-Info '如果你刚点过更新 —— 说明它【没落地】（装到一半被拦 / 被跳过）'
                Write-Info '想让它变成明确判定：加 -ExpectVersion <你期望的版本>'
            }
            Set-Result '1' 'OK' ("版本 " + $ver)
        }
    }

    # 基线自动跟踪：**只在版本真的变了的时候**才更新状态文件，
    # 否则「没变化」这个信息下一次就丢了。
    if ($statePath -and ($cmpBase -ne 0)) {
        try {
            $sdir = Split-Path -Parent $statePath
            if ($sdir -and -not (Test-Path -LiteralPath $sdir)) {
                New-Item -ItemType Directory -Path $sdir -Force | Out-Null
            }
            [System.IO.File]::WriteAllText($statePath, $ver, (New-Object System.Text.UTF8Encoding($false)))
            Write-Info ("基线已更新为 " + $ver + "（记在 " + (Split-Path -Leaf $statePath) + "）")
        } catch { }
    }
    Write-Info ("基线来源：" + $baselineSrc + " = " + $baseline)

    if ((Compare-Version $ver $MinEffortVer) -ge 0) {
        Write-Ok "版本 >= $MinEffortVer -> reasoning_effort（关 thinking）受支持"
    } else {
        Write-Bad "版本 < $MinEffortVer -> reasoning_effort 不受支持，thinking 关不掉！"
        Set-Result '1' 'FAIL' "低于 $MinEffortVer，关不掉 thinking"
    }
} else {
    Set-Result '1' 'FAIL' "连不上 $BaseUrl"
}


# ===========================================================================
Write-Head '2/9  模型还在吗'
# ===========================================================================
$models = @()
try {
    $r = Invoke-JsonGet -Url "$BaseUrl/v1/models" -TimeoutSec 15
    if ($r -and $r.data) { $models = @($r.data | ForEach-Object { [string]$_.id }) }
} catch {
    Write-Warn2 "读 /v1/models 失败"
}
if ($models.Count -gt 0) {
    Write-Ok ("本地模型 " + $models.Count + " 个：")
    foreach ($m in $models) {
        $tag = ''
        if ($m -like '*embed*') { $tag = '  [嵌入]' }
        Write-Host ("         - " + $m + $tag) -ForegroundColor White
    }
    $hasChat = ($models | Where-Object { $_ -like '*qwen3*' }).Count -gt 0
    $hasEmb = ($models | Where-Object { $_ -like '*embed*' }).Count -gt 0
    if ($hasChat) { Write-Ok "对话模型在" } else { Write-Bad ("对话模型没了（" + $Model + "）") }
    if ($hasEmb)  { Write-Ok "嵌入模型在" } else { Write-Bad ("嵌入模型没了（" + $EmbedModel + "）") }
    if ($hasChat -and $hasEmb) {
        Set-Result '2' 'OK' ("对话+嵌入都在（" + $models.Count + " 个）")
    } else {
        Set-Result '2' 'FAIL' '模型不全'
    }
} else {
    Write-Bad "一个模型都没有 —— 模型目录很可能变了"
    Write-Info "看第 3 步的 OLLAMA_MODELS，确认目录后重下即可"
    Set-Result '2' 'FAIL' '一个模型都没有'
}

# ===========================================================================
Write-Head '3/9  模型目录'
# ===========================================================================
$modelsDir = [Environment]::GetEnvironmentVariable('OLLAMA_MODELS', 'User')
if (-not $modelsDir) { $modelsDir = $env:OLLAMA_MODELS }
if (-not $modelsDir) {
    $modelsDir = Join-Safe $env:USERPROFILE '.ollama\models'
    if (-not $modelsDir) { $modelsDir = Join-Safe $env:HOME '.ollama/models' }
    if (-not $modelsDir) { $modelsDir = '/tmp/.ollama/models' }
    Write-Info ("OLLAMA_MODELS 未设置 -> 用默认 " + $modelsDir)
} else {
    Write-Info ("OLLAMA_MODELS = " + $modelsDir)
}
if (Test-Path -LiteralPath $modelsDir) {
    $sz = 0
    try {
        $sum = (Get-ChildItem -LiteralPath $modelsDir -Recurse -File -Force -ErrorAction SilentlyContinue |
                Measure-Object -Property Length -Sum)
        $sz = [double]$sum.Sum
    } catch { }
    if ($sz -gt 0) {
        Write-Ok ("目录存在，占用 " + [math]::Round($sz / 1073741824, 2) + " GB")
        Set-Result '3' 'OK' ("占用 " + [math]::Round($sz / 1073741824, 2) + " GB")
    } else {
        Write-Warn2 "目录存在但是空的"
        Set-Result '3' 'WARN' '目录是空的'
    }
} else {
    Write-Bad ("目录不存在：" + $modelsDir)
    Set-Result '3' 'FAIL' '目录不存在'
}

# ===========================================================================
Write-Head '4/9  魔搭镜像环境变量（升级后最容易丢的）'
# ===========================================================================
$u1 = [Environment]::GetEnvironmentVariable('OLLAMA_REGISTRY_MIRROR', 'User')
$u2 = [Environment]::GetEnvironmentVariable('OLLAMA_HF_MIRROR', 'User')
$s1 = $env:OLLAMA_REGISTRY_MIRROR
$s2 = $env:OLLAMA_HF_MIRROR

if ($u1) { Write-Ok ("用户级 OLLAMA_REGISTRY_MIRROR = " + $u1) } else { Write-Bad "用户级 OLLAMA_REGISTRY_MIRROR 丢了" }
if ($u2) { Write-Ok ("用户级 OLLAMA_HF_MIRROR = " + $u2) } else { Write-Bad "用户级 OLLAMA_HF_MIRROR 丢了" }
if ($s1) { Write-Info ("当前会话 REGISTRY = " + $s1) } else { Write-Info "当前会话没有 REGISTRY（旧终端窗口正常，新开的才有）" }

# 注意：PowerShell 5.1 没有三元运算符（? : 是 7.0 才有的），必须写成 if
$mirrorOk = $false
if ($u1 -and $u2) { $mirrorOk = $true }
if (-not $mirrorOk) {
    Write-Info "补回来（写用户级，不用管理员）："
    Write-Host '       [Environment]::SetEnvironmentVariable("OLLAMA_REGISTRY_MIRROR","https://ollama.modelscope.cn","User")' -ForegroundColor Yellow
    Write-Host '       [Environment]::SetEnvironmentVariable("OLLAMA_HF_MIRROR","https://modelscope.cn","User")' -ForegroundColor Yellow
    Write-Info "然后【重启 Ollama】让服务进程继承新环境"
    Write-Info "注意：start-ollama-gpu.cmd 里也写死了这两个变量，自启路径不受影响"
}

Write-Info "测一下魔搭通不通（3 秒超时）："
$msOk = $false
try {
    $req = [System.Net.HttpWebRequest]::Create('https://ollama.modelscope.cn')
    $req.Method = 'HEAD'
    $req.Timeout = 3000
    $resp = $req.GetResponse()
    $resp.Close()
    $msOk = $true
} catch {
    try {
        $req2 = [System.Net.HttpWebRequest]::Create('https://modelscope.cn')
        $req2.Method = 'HEAD'
        $req2.Timeout = 3000
        $resp2 = $req2.GetResponse()
        $resp2.Close()
        $msOk = $true
    } catch { }
}
if ($msOk) {
    Write-Ok "魔搭连通"
    if ($mirrorOk) {
        Set-Result '4' 'OK' '变量在，魔搭通'
    } else {
        Set-Result '4' 'WARN' '变量丢了（自启路径不受影响）'
    }
} else {
    Write-Warn2 "魔搭连不上 —— 拉新模型会失败"
    Set-Result '4' 'FAIL' '魔搭连不上'
}

# ===========================================================================
Write-Head '5/9  安装路径 / 有几份 ollama.exe'
# ===========================================================================
# 必须用 @() 包起来：
# Find-AllOllamaExe 只找到【一个】exe 时，函数返回的 List 会被 PowerShell
# 自动展开成【标量字符串】-> $exes[0] 取到的是第一个字符 "C" 而不是路径
# -> Get-Item "C" 报错、Split-Path 链最终参数绑定失败
# -> Add-Result 根本不执行 -> 摘要表第 5 层整行消失（真机上就是这样）
$exes = @(Find-AllOllamaExe)
if ($exes.Count -eq 0) {
    Write-Bad "一台机器上找不到任何 ollama.exe"
    Set-Result '5' 'FAIL' '找不到 ollama.exe'
} elseif ($exes.Count -eq 1) {
    Write-Ok ("只有一份：" + $exes[0])
    Write-Info ("文件时间：" + (Get-Item -LiteralPath $exes[0]).LastWriteTime)
    Set-Result '5' 'OK' ('1 份：' + (Split-Path -Leaf (Split-Path -Parent $exes[0])))
} else {
    Write-Warn2 ("找到 " + $exes.Count + " 份 ollama.exe：")
    foreach ($e in $exes) {
        $it = Get-Item -LiteralPath $e
        Write-Host ("         - " + $e + "   (" + $it.LastWriteTime + ")") -ForegroundColor White
    }
    Write-Info "多于一份 = 旧版没卸干净，可能有实例抢 11434"
    Set-Result '5' 'WARN' ($exes.Count.ToString() + ' 份 ollama.exe')
}

# ===========================================================================
Write-Head '6/9  开机自启 / 服务 / 重复实例'
# ===========================================================================
$svc = $null
if (Has-Cmd 'Get-Service') {
    $svc = Get-Service -Name 'ollama' -ErrorAction SilentlyContinue
}
if ($svc) {
    Write-Ok ("Windows 服务存在：" + $svc.Name + "  状态=" + $svc.Status)
} else {
    Write-Info "没有名为 ollama 的 Windows 服务（你用的是 VBS 自启，正常）"
}

$startupDirs = @()
try {
    $sd1 = [Environment]::GetFolderPath('Startup')
    if ($sd1) { $startupDirs += $sd1 }
    $sd2 = [Environment]::GetFolderPath('CommonStartup')
    if ($sd2) { $startupDirs += $sd2 }
} catch { }
$vbsFound = $null
foreach ($d in $startupDirs) {
    if (-not $d) { continue }
    if (-not (Test-Path -LiteralPath $d)) { continue }
    $v = Get-ChildItem -LiteralPath $d -Filter '*ollama*' -Force -ErrorAction SilentlyContinue
    foreach ($f in $v) {
        Write-Ok ("启动项：" + $f.FullName)
        if ($f.Extension -ieq '.vbs') { $vbsFound = $f.FullName }
    }
}
if (-not $vbsFound) {
    Write-Warn2 "启动文件夹里没有 Ollama 自启项"
    Write-Info "补： powershell -ExecutionPolicy Bypass -File .\fix-ollama-autostart.ps1"
    Set-Result '6' 'WARN' '没找到自启项'
} else {
    $chain = Resolve-AutostartChain $vbsFound
    if ($chain.Ok) {
        Write-Ok ("自启链完整：" + $chain.Cmd)
        Write-Info ("最终执行：" + $chain.Exe + "   (" + $chain.Reason + ")")
        Set-Result '6' 'OK' ('链完整 -> ' + (Split-Path -Leaf $chain.Exe))
    } else {
        Write-Bad ("自启链断了：" + $chain.Reason)
        Write-Info "修： powershell -ExecutionPolicy Bypass -File .\fix-ollama-autostart.ps1"
        Set-Result '6' 'FAIL' $chain.Reason
    }
}

# 进程：区分 serve 和 app —— Ollama 正常就是 2 个（托盘 + 服务）
$procRows = @()
if (Has-Cmd 'Get-CimInstance') {
    try {
        $procRows = @(Get-CimInstance Win32_Process -Filter "Name='ollama.exe' OR Name='ollama app.exe'" -ErrorAction SilentlyContinue)
    } catch { $procRows = @() }
    if ($procRows.Count -eq 0) {
        # WMI filter 可能不被接受 -> 退化成全量扫描后按名字过滤
        try {
            $all = @(Get-CimInstance Win32_Process -ErrorAction SilentlyContinue)
            $procRows = @($all | Where-Object { [string]$_.Name -like 'ollama*' })
        } catch { $procRows = @() }
    }
}
$serveCount = 0
$appCount = 0
$unreadable = 0
foreach ($pr in $procRows) {
    $cl = [string]$pr.CommandLine
    $kind = '其它'
    if ($cl -match '\bserve\b') { $kind = 'serve'; $serveCount++ }
    elseif ($cl -match '\bapp\b') { $kind = 'app'; $appCount++ }
    elseif (-not $cl) { $kind = '不可读'; $unreadable++ }
    $show = $cl
    if (-not $cl) { $show = '(命令行读不到 —— 进程可能以 SYSTEM / 服务身份运行)' }
    Write-Host ("         PID " + $pr.ProcessId + "  [" + $kind + "]  " + $show) -ForegroundColor White
}
if ($procRows.Count -eq 0) {
    Write-Warn2 "当前没有 ollama 进程在跑（服务没起？）"
    Set-Result '6' 'FAIL' '没有 ollama 进程'
} elseif ($serveCount -gt 1) {
    Write-Warn2 ("serve 进程 " + $serveCount + " 个 —— 真的会抢 11434")
    Set-Result '6' 'WARN' ('serve 进程 ' + $serveCount + ' 个')
} else {
    $procMsg = ($procRows.Count.ToString() + ' 个进程')
    if ($unreadable -gt 0) {
        $procMsg = $procMsg + '（' + $unreadable.ToString() + ' 个命令行读不到）'
        Write-Info "命令行读不到很正常（联想商店版可能以 SYSTEM 身份跑），"
        Write-Info "所以【真正的判据是下面 11434 的监听者数量】"
    } else {
        $procMsg = $procMsg + '（serve ' + $serveCount + ' + app ' + $appCount + '）'
    }
    Write-Ok ("进程数量正常：" + $procMsg)
    Write-Info "Ollama 在 Windows 上本来就跑 2 个进程，这不是重复实例"
}

# 计划任务：联想商店版可能用【计划任务】做开机自启，
# 那会和你的 VBS 抢 11434 -> 两个实例
$ollamaTasks = @()
if (Has-Cmd 'Get-ScheduledTask') {
    try {
        $ollamaTasks = @(Get-ScheduledTask -ErrorAction SilentlyContinue |
                         Where-Object { [string]$_.TaskName -match 'ollama' })
    } catch { }
}
if ($ollamaTasks.Count -gt 0) {
    Write-Warn2 ("发现 " + $ollamaTasks.Count + " 个 Ollama 计划任务（可能是联想商店版加的）：")
    foreach ($t in $ollamaTasks) {
        Write-Host ("         " + $t.TaskName + "   状态=" + $t.State) -ForegroundColor Yellow
    }
    Write-Info "如果它会开机自启，就和你的 VBS 重复了 —— 两个实例会抢 11434"
} else {
    Write-Ok "没有 Ollama 相关的计划任务（不存在第二个开机自启源）"
}

$listenerPids = @()
if (Has-Cmd 'Get-NetTCPConnection') {
    try {
        $listen = @(Get-NetTCPConnection -LocalPort 11434 -State Listen -ErrorAction SilentlyContinue)
        foreach ($lc in $listen) { $listenerPids += $lc.OwningProcess }
    } catch { }
}
if ($listenerPids.Count -eq 0) {
    $ns = Get-Command 'netstat' -ErrorAction SilentlyContinue
    if ($ns) {
        try {
            $nsOut = & netstat -ano -p TCP 2>$null | Out-String
            foreach ($line in ($nsOut -split "`r?`n")) {
                if ($line -match ':11434\s+.*LISTENING\s+(\d+)\s*$') {
                    $listenerPids += [int]$matches[1]
                }
            }
        } catch { }
    }
}
if ($listenerPids.Count -eq 0) {
    $ssCmd = Get-Command 'ss' -ErrorAction SilentlyContinue
    if ($ssCmd) {
        try {
            $ssOut = & ss -ltnp 2>$null | Out-String
            foreach ($line in ($ssOut -split "`r?`n")) {
                if ($line -match ':11434\s') {
                    $m2 = [regex]::Match($line, 'pid=(\d+)')
                    if ($m2.Success) { $listenerPids += [int]$m2.Groups[1].Value }
                }
            }
        } catch { }
    }
}
$uniqListeners = @($listenerPids | Select-Object -Unique)
if ($uniqListeners.Count -gt 0) {
    foreach ($pid2 in $uniqListeners) {
        $owner = ''
        try { $owner = (Get-Process -Id $pid2 -ErrorAction SilentlyContinue).Path } catch { }
        Write-Ok ("11434 在监听，PID " + $pid2 + "  " + $owner)
    }
    if ($uniqListeners.Count -eq 1) {
        Write-Ok "只有 1 个进程在监听 11434 -> 确认没有重复实例（这是最权威的判据）"
    } else {
        Write-Warn2 ("有 " + $uniqListeners.Count + " 个进程在监听 11434 -> 真有冲突")
    }
} else {
    Write-Bad "11434 没人监听"
    Set-Result '6' 'FAIL' '11434 没人监听'
}

# ===========================================================================
Write-Head '7/9  thinking 还能不能关（reasoning_effort 实测）'
# ===========================================================================
$effJson = '{"model":"' + $Model + '","messages":[{"role":"user","content":"用一句话回答：1+1等于几？"}],"reasoning_effort":"none","stream":false}'
try {
    $sw = [System.Diagnostics.Stopwatch]::StartNew()
    $rr = Invoke-JsonPost -Url "$BaseUrl/v1/chat/completions" -Json $effJson -TimeoutSec 300
    $sw.Stop()
    $comp = 0
    if ($rr.usage -and $rr.usage.completion_tokens) { $comp = [int]$rr.usage.completion_tokens }
    $txt = ''
    if ($rr.choices -and $rr.choices.Count -gt 0) { $txt = [string]$rr.choices[0].message.content }
    Write-Ok ("请求成功，耗时 " + [math]::Round($sw.Elapsed.TotalSeconds, 1) + " 秒")
    Write-Host ("    输出：" + $txt) -ForegroundColor White
    Write-Info ("completion_tokens = " + $comp)
    if ($comp -gt 0 -and $comp -lt 40) {
        Write-Ok "token 数很小 -> reasoning_effort=none 生效，thinking 关着"
        Set-Result '7' 'OK' ("reasoning_effort 生效（" + $comp + " tok）")
    } elseif ($comp -ge 40) {
        Write-Bad "token 数偏大 -> thinking 还在开！"
        Write-Info "修： powershell -ExecutionPolicy Bypass -File .\set-thinking-off.ps1"
        Write-Info "改完【重启 dsh】，再重跑 check-provider.ps1 确认"
        Set-Result '7' 'FAIL' ("thinking 还开着（" + $comp + " tok）")
    } else {
        Write-Warn2 "没拿到 completion_tokens，判断不了"
        Set-Result '7' 'WARN' '拿不到 token 数'
    }
} catch {
    Write-Bad ("请求失败：" + $_.Exception.Message)
    Write-Info "如果报 unknown parameter / invalid value -> 这版不支持 reasoning_effort"
    Set-Result '7' 'FAIL' '请求失败'
}

# ===========================================================================
Write-Head '8/9  上下文窗口（num_ctx）—— 升级后最常见的隐形坑'
# ===========================================================================
# 为什么单列一层：Ollama 升级 = 重装，会把 OLLAMA_CONTEXT_LENGTH 打回默认值。
# dsh 那边 contextWindow 还是 32768，Ollama 这边只剩默认的 4096/8192 ->
# 模型答到一半被悄悄截断，症状是「偶尔断句」「回答莫名其妙不完整」，
# 但**不报错**（连接是好的、状态码是 200）。
#
# 判据（按可信度从高到低）：
#   1) /api/ps 的 context_length —— 模型真正加载时的窗口，**最权威**
#   2) 用户级 / 机器级环境变量 OLLAMA_CONTEXT_LENGTH
#   3) %USERPROFILE% 下的 start-ollama-gpu.cmd 里的 set OLLAMA_CONTEXT_LENGTH=
# dsh 侧期望值：从 patch 里读 contextWindow，读不到就用 $ExpectCtx。

# --- 4a. dsh 侧期望值 ---
# 注意：USERPROFILE / DSH_HOME 都可能【读不到】（服务账户、精简环境、别的会话）。
# 读不到就明说读不到，**不要**当成"值是 0"——这正是本手册反复强调的那条。
$userHome = $env:USERPROFILE
if (-not $userHome) { $userHome = $env:HOME }
$dshCtx = 0
$ctxSrc = ''
if (-not $DshHome) {
    if ($env:DSH_HOME) { $DshHome = $env:DSH_HOME }
    elseif ($userHome) { $DshHome = Join-Path $userHome '.dsh' }
}
$patchPath = ''
if ($DshHome) { $patchPath = Join-Path (Join-Path (Join-Path $DshHome 'profiles') $Profile) 'cordis.patch.yml' }
if ($patchPath -and (Test-Path -LiteralPath $patchPath)) {
    try {
        $ptxt = [System.IO.File]::ReadAllText($patchPath, [System.Text.Encoding]::UTF8)
        $ctxMatch = [regex]::Match($ptxt, '(?m)^[ ]*contextWindow:[ ]*([0-9]+)[ ]*$')
        if ($ctxMatch.Success) {
            $dshCtx = [int]$ctxMatch.Groups[1].Value
            $ctxSrc = '从 patch 读到'
        }
    } catch { }
}
if ($dshCtx -le 0) {
    $dshCtx = $ExpectCtx
    $ctxSrc = '读不到 patch，用默认值'
}
Write-Ok ("dsh 侧要的窗口 = " + $dshCtx + "（" + $ctxSrc + "）")

# --- 4b. Ollama 实际生效值（/api/ps，只有模型已加载时才有） ---
$actualCtx = 0
try {
    $psInfo = Invoke-JsonGet -Url "$BaseUrl/api/ps" -TimeoutSec 10
    foreach ($psModel in @($psInfo.models)) {
        if ($psModel.PSObject.Properties.Name -contains 'context_length') {
            $c = [int]$psModel.context_length
            if ($c -gt 0 -and $c -gt $actualCtx) { $actualCtx = $c }
        }
    }
} catch { }

# --- 4c. 配置侧的三处 ---
$uCtx = [Environment]::GetEnvironmentVariable('OLLAMA_CONTEXT_LENGTH', 'User')
$mCtx = ''
try { $mCtx = [Environment]::GetEnvironmentVariable('OLLAMA_CONTEXT_LENGTH', 'Machine') } catch { }
$cmdPath = ''
if ($userHome) { $cmdPath = Join-Path $userHome 'start-ollama-gpu.cmd' }
$cmdCtx = ''
if ($cmdPath -and (Test-Path -LiteralPath $cmdPath)) {
    try {
        $ctxt = [System.IO.File]::ReadAllText($cmdPath, [System.Text.Encoding]::UTF8)
        $cmdMatch = [regex]::Match($ctxt, '(?im)^[ ]*set[ ]+OLLAMA_CONTEXT_LENGTH=([0-9]+)')
        if ($cmdMatch.Success) { $cmdCtx = $cmdMatch.Groups[1].Value }
    } catch { }
}

if ($actualCtx -gt 0) {
    # 有实测值 —— 这是最权威的判据
    if ($actualCtx -ge $dshCtx) {
        Write-Ok ("Ollama 实际窗口 = " + $actualCtx + " >= dsh 的 " + $dshCtx + " -> 对得上")
        Set-Result '8' 'OK' ("实际 " + $actualCtx + " >= 需要 " + $dshCtx)
    } else {
        Write-Bad ("Ollama 实际窗口 = " + $actualCtx + " < dsh 的 " + $dshCtx + " -> 模型会被悄悄截断！")
        Write-Info ("修： powershell -ExecutionPolicy Bypass -File .\set-ollama-ctx.ps1 -ContextWindow " + $dshCtx)
        Write-Info '然后【完全退出并重启 Ollama】（环境变量要新进程才继承）'
        Set-Result '8' 'FAIL' ("实际 " + $actualCtx + " < 需要 " + $dshCtx + "（会被截断）")
    }
} else {
    # 没加载模型 -> 只能看配置侧
    Write-Warn2 '当前没有模型在加载，拿不到实测窗口 —— 下面只查配置侧'
    Write-Info '想实测：先让 dsh 跑一轮（或 ollama run 一次），再重跑本脚本'
    $cfgs = @()
    if ($uCtx) { $cfgs += ('用户级=' + $uCtx) } else { $cfgs += '用户级=<空>' }
    if ($mCtx) { $cfgs += ('机器级=' + $mCtx) } else { $cfgs += '机器级=<空或没权限读>' }
    if ($cmdCtx) { $cfgs += ('启动脚本=' + $cmdCtx) } else { $cfgs += '启动脚本=<没设>' }
    Write-Info ('OLLAMA_CONTEXT_LENGTH： ' + ($cfgs -join '  |  '))
    $allOk = $true
    foreach ($v in @($uCtx, $cmdCtx)) {
        if (-not $v) { $allOk = $false; continue }
        if ([int]$v -lt $dshCtx) { $allOk = $false }
    }
    if (-not $uCtx) {
        Write-Bad '用户级 OLLAMA_CONTEXT_LENGTH 丢了（升级最容易丢的一环）'
        Write-Info ("修： powershell -ExecutionPolicy Bypass -File .\set-ollama-ctx.ps1 -ContextWindow " + $dshCtx)
        Set-Result '8' 'FAIL' '用户级 OLLAMA_CONTEXT_LENGTH 丢失'
    } elseif (-not $allOk) {
        Write-Bad '配置的窗口小于 dsh 需要的 -> 会被截断'
        Write-Info ("修： powershell -ExecutionPolicy Bypass -File .\set-ollama-ctx.ps1 -ContextWindow " + $dshCtx)
        Set-Result '8' 'FAIL' '配置小于需要'
    } else {
        Write-Ok '配置侧的窗口都对得上（要实测请先加载一次模型）'
        Set-Result '8' 'WARN' '配置对得上，但未实测'
    }
}

# ===========================================================================
Write-Head '9/9  安装残留（更新装到一半被拦 / 中断的安装）'
# ===========================================================================
# 场景：应用商店的自动更新下到一半被用户拦下。
#
# 风险**不在**于「多了一个没用的安装包」—— 那个商店自己会管，
# 手动去删反而可能让它的状态机不一致，而且它下次还会重下。
# 真风险只有一个：**安装器进程可能还在后台跑**，某天它自己把更新装完了。
#
# 所以这一层只查三件事：
#   1) 有没有残留的安装器进程          <- 真风险
#   2) 安装目录里有没有半成品临时文件  <- 说明写到一半
#   3) 有没有多出来的旧目录            <- 升级没卸干净

# --- 9a. 残留安装进程 ---
# 用**命令行**判断而不是进程名：ollama.exe serve 是正常服务，不能误报。
# 只有命令行里同时出现 ollama 和 setup/install/msi/upgrade/update 才算。
$residual = @()
$procScanOk = $true
$scanNote = ''
try {
    $procs = @(Get-CimInstance -ClassName Win32_Process -ErrorAction Stop)
    foreach ($proc in $procs) {
        $pname = [string]$proc.Name
        $pcmd  = [string]$proc.CommandLine
        if (-not $pcmd) { continue }
        $mentionsOllama = ($pcmd -match '(?i)ollama')
        if (-not $mentionsOllama) { continue }
        $looksLikeSetup  = ($pcmd -match '(?i)(setup|install|msi|upgrade|update|repair)')
        $isMsiWithOllama = ($pname -match '(?i)^msiexec') -and ($mentionsOllama)
        if ($looksLikeSetup -or $isMsiWithOllama) {
            $residual += ($pname + '  (PID ' + $proc.ProcessId + ')')
        }
    }
} catch {
    # CIM 读不到（没装 WMI / 权限不够）—— 退回按【进程名】判断。
    # 精度差一点，但至少能认出 OllamaSetup / ollama-installer / msiexec。
    $procScanOk = $true
    $scanNote = '（按进程名判断，精度低于命令行）'
    try {
        foreach ($gp in @(Get-Process -ErrorAction Stop)) {
            $gname = [string]$gp.ProcessName
            if ($gname -match '(?i)(ollama.*(setup|install|update|upgrade)|ollama-setup|ollama-installer)') {
                $residual += ($gname + '  (PID ' + $gp.Id + ')')
            }
            elseif ($gname -match '(?i)^msiexec') {
                $residual += ($gname + '  (PID ' + $gp.Id + ')  <- 可能正在装东西，需确认')
            }
        }
    } catch {
        $procScanOk = $false
        $scanNote = ''
    }
}

if (-not $procScanOk) {
    Write-Warn2 '连进程都读不到 —— 这一项**没测**，不代表没有残留'
    Write-Info '用管理员 PowerShell 重跑本脚本，可以拿到完整结果'
    Set-Result '9' 'WARN' '进程扫描没测成（读不到）'
} elseif ($residual.Count -gt 0) {
    Write-Bad ('发现 ' + $residual.Count + ' 个还在跑的安装进程：')
    foreach ($x in $residual) { Write-Host ('         ' + $x) -ForegroundColor White }
    Write-Info '它们随时可能把更新装完 —— 先结束掉，再决定要不要升级'
    Write-Info '结束： Stop-Process -Id <上面那个 PID> -Force'
    Set-Result '9' 'FAIL' ($residual.Count.ToString() + ' 个安装进程还在跑')
} else {
    Write-Ok ('没有残留的安装进程（更新真的停住了）' + $scanNote)
    Set-Result '9' 'OK' '无残留安装进程'
}

# --- 9b. 安装目录里的半成品临时文件 ---
$junk = @()
foreach ($e in @($exes)) {
    $dir = Split-Path -Parent $e
    if (-not $dir) { continue }
    try {
        $items = @(Get-ChildItem -LiteralPath $dir -File -ErrorAction SilentlyContinue |
                   Where-Object { $_.Name -match '(?i)([.]tmp|[.]partial|[.]new|[.]old|[.]bak)$' })
        foreach ($it in $items) { $junk += ($dir + '  ->  ' + $it.Name) }
    } catch { }
}
if ($junk.Count -gt 0) {
    Write-Warn2 ('安装目录里有 ' + $junk.Count + ' 个半成品临时文件：')
    foreach ($x in $junk) { Write-Host ('         ' + $x) -ForegroundColor White }
    Write-Info '说明上次确实写到一半。确认服务还正常的话，这些可以删'
    Set-Result '9' 'WARN' ($junk.Count.ToString() + ' 个半成品临时文件')
} else {
    Write-Ok '安装目录里没有半成品临时文件'
}

# --- 9c. 有没有多出来的旧目录 ---
$progRoot = ''
if ($env:LOCALAPPDATA) { $progRoot = Join-Path $env:LOCALAPPDATA 'Programs' }
$ollamaDirs = @()
if ($progRoot -and (Test-Path -LiteralPath $progRoot)) {
    try {
        $ollamaDirs = @(Get-ChildItem -LiteralPath $progRoot -Directory -ErrorAction SilentlyContinue |
                        Where-Object { $_.Name -match '(?i)ollama' } | ForEach-Object { $_.Name })
    } catch { }
}
if ($ollamaDirs.Count -gt 1) {
    Write-Warn2 ('发现 ' + $ollamaDirs.Count + ' 个 Ollama 相关目录： ' + ($ollamaDirs -join ', '))
    Write-Info '多于一个 = 旧版没卸干净，可能有实例抢 11434'
    Set-Result '9' 'WARN' ($ollamaDirs.Count.ToString() + ' 个 Ollama 目录')
} else {
    Write-Ok '目录干净（只有一份 Ollama）'
}

# ===========================================================================
# 摘要表 —— 放最后，截图这一段就够了
# ===========================================================================
Write-Host ''
Write-Host '  ---------------- 摘要（截图这段就够） ----------------' -ForegroundColor White
Write-Host ''
$script:Fail = 0
$script:Warn = 0
foreach ($row in $script:Rows) {
    $mark = '??'
    $col = 'Gray'
    if ($row.Status -eq 'OK') { $mark = 'OK'; $col = 'Green' }
    elseif ($row.Status -eq 'WARN') { $mark = '!!'; $col = 'Yellow'; $script:Warn++ }
    elseif ($row.Status -eq 'FAIL') { $mark = 'XX'; $col = 'Red'; $script:Fail++ }
    $label = ($row.Key + ' ' + $row.Name)
    Write-Host ("    [" + $mark + "] " + $label.PadRight(16) + " " + $row.Msg) -ForegroundColor $col
}
Write-Host ''
if ($script:Fail -eq 0 -and $script:Warn -eq 0) {
    Write-Host '  全部正常 —— 不用做任何事' -ForegroundColor Green
} else {
    Write-Host ("  " + $script:Fail + " 项失败，" + $script:Warn + " 项警告") -ForegroundColor Yellow
    Write-Host ''
    Write-Info "常见修复顺序："
    Write-Info "  1) 镜像变量丢了   -> 第 4 步给的 setx 命令，然后重启 Ollama"
    Write-Info "  2) 自启链断了     -> fix-ollama-autostart.ps1"
    Write-Info "  3) thinking 没关   -> set-thinking-off.ps1，然后重启 dsh"
    Write-Info "  4) 模型没了       -> 确认模型目录后重新 pull"
    Write-Info "  5) 窗口被重置     -> set-ollama-ctx.ps1，然后【完全退出并重启 Ollama】"
    Write-Info "  6) 安装进程还在跑 -> Stop-Process -Id <PID> -Force（见第 9 层）"
}
Write-Host ''
exit $script:Fail
