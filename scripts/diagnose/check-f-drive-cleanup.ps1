<#
# check-f-drive-cleanup.ps1  --  清理盘符之前先体检: 哪些能删, 哪些绝对不能删
#
# 为什么需要这个
# --------------
#   dsh 的 patch.yml 里写死了 MCP 记忆服务的**绝对路径**(比如 F:/memory-server.js),
#   而且 MCP 进程的工作目录(cwd)往往就是那个盘符的根目录。
#   删错的后果不是立刻报错, 而是**记忆功能悄悄断链** —— 等你下次开会话才发现记不住东西了,
#   而且**看不出跟删文件有关系**。
#
#   所以别凭感觉删。这个脚本做五件事, **全程只读, 一个字节都不改**:
#
#     1. 从 dsh 自己的配置里抠出**所有被引用的盘符路径**  -> 绝对不能删
#     2. 扫开机自启(启动文件夹 + 注册表 Run)             -> 也不能删
#     3. 扫盘符根目录, 分成 可删 / 不能删 / 待确认 三堆
#     4. 往下再扫两层, 找藏得深的仓库副本
#     5. 看一眼 dsh / 记忆服务当前是不是在跑
#
# 用法
# ----
#   powershell -NoProfile -ExecutionPolicy Bypass -File .\check-f-drive-cleanup.ps1 -Drive F
#
#   -Drive   要体检的盘符, 默认 F
#   -Deep    额外扫盘符下**两层**子目录(找藏得深的仓库副本), 会慢一点
#
# 只读。绝不删除任何东西。
#>

param(
    [string]$Drive = 'F',
    [switch]$Deep,
    [string]$Root = '',
    [string]$Prefix = ''
)

[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$OutputEncoding = [System.Text.Encoding]::UTF8

$ErrorActionPreference = 'Continue'

function Write-Say {
    param([string]$Text)
    Write-Output ('  ' + $Text)
}

function Write-Section {
    param([string]$Text)
    Write-Output ''
    Write-Output ('=== ' + $Text + ' ===')
}

# 路径归一化: F:/x 和 F:\x 必须当成同一个路径。
# 用 .Replace 而不是 -replace —— 正则替换串里的反斜杠是转义符, 容易踩坑。
function Normalize-Path {
    param([string]$P)
    if (-not $P) { return '' }
    return $P.Replace('/', '\').ToLower()
}

# 把「盘符形式」和「绝对路径形式」的引用统一成**同一个相对路径**再比较。
#   F:/memory-server.js  ->  \memory-server.js
#   F:\memory-server.js  ->  \memory-server.js
# 不这么做的话, 斜杠方向不同就比不出来, **最该保护的文件反而落到「待确认」**。
function Get-RelPath {
    param([string]$P, [string]$RootNorm, [string]$PrefixNorm)
    $n = Normalize-Path $P
    if (-not $n) { return '' }
    $r = ''
    if ($RootNorm -and $n.StartsWith($RootNorm)) {
        $r = $n.Substring($RootNorm.Length)
    }
    elseif ($PrefixNorm -and $n.StartsWith($PrefixNorm)) {
        $r = $n.Substring($PrefixNorm.Length)
    }
    else {
        $r = $n
    }
    # 去掉前导分隔符 —— **两边必须一致**, 否则一个叫 \x\ 一个叫 x\,
    # StartsWith 又比不出来(看着有输出, 其实没匹配上)。
    return $r.TrimStart('\')
}

# -Root / -Prefix 是给测试用的口子(正常用不着):
#   -Root   要体检的根目录, 留空就是盘符根
#   -Prefix 引用路径的前缀, 留空就是盘符(如 F:)
$prefix = $Prefix
if ($prefix -eq '') { $prefix = $Drive.ToUpper() + ':' }
$root = $Root
if ($root -eq '') { $root = $Drive.ToUpper() + ':\' }
if (-not (Test-Path -LiteralPath $root)) {
    Write-Output ('要体检的根目录 ' + $root + ' 不存在或不可访问。')
    exit 1
}
$normRoot = Normalize-Path $root
$normPrefix = Normalize-Path $prefix

# ---------------------------------------------------------------------------
# 1. 从 dsh 配置里抠出被引用的盘符路径
# ---------------------------------------------------------------------------
$referenced = New-Object System.Collections.ArrayList
$refWhy = @{}

$dshHome = Join-Path $env:USERPROFILE '.dsh'
$patches = @()
if (Test-Path -LiteralPath $dshHome) {
    $patches = @(Get-ChildItem -LiteralPath (Join-Path $dshHome 'profiles') -Recurse -Filter 'cordis.patch.yml' -ErrorAction SilentlyContinue)
}

foreach ($p in $patches) {
    $txt = ''
    try { $txt = [System.IO.File]::ReadAllText($p.FullName, [System.Text.Encoding]::UTF8) } catch { continue }
    $ms = [regex]::Matches($txt, '[A-Za-z]:[\\/][^''"\s,)\]]*')
    foreach ($m in $ms) {
        $v = $m.Value
        if ((Normalize-Path $v).StartsWith($normPrefix)) {
            $key = $v.ToLower()
            if (-not $refWhy.ContainsKey($key)) {
                [void]$referenced.Add($v)
                $refWhy[$key] = $p.FullName
            }
        }
    }
}

Write-Section '第 1 步: dsh 配置里引用的盘符路径 (绝对不能删)'
if ($referenced.Count -eq 0) {
    Write-Say ('在 ' + $patches.Count + ' 个 profile patch 里**没有**找到引用该盘符的路径。')
}
else {
    Write-Say ('在 ' + $patches.Count + ' 个 profile patch 里找到 ' + $referenced.Count + ' 处引用:')
    foreach ($v in $referenced) {
        Write-Output ('    [不能删] ' + $v)
        Write-Output ('             来自: ' + $refWhy[$v.ToLower()])
    }
}

# ---------------------------------------------------------------------------
# 2. 开机自启里引用的路径
# ---------------------------------------------------------------------------
Write-Section '第 2 步: 开机自启里引用的盘符路径 (也不能删)'

$autorun = New-Object System.Collections.ArrayList

$startupDir = Join-Path $env:APPDATA 'Microsoft\Windows\Start Menu\Programs\Startup'
if (Test-Path -LiteralPath $startupDir) {
    foreach ($f in @(Get-ChildItem -LiteralPath $startupDir -File -ErrorAction SilentlyContinue)) {
        $t = ''
        try { $t = [System.IO.File]::ReadAllText($f.FullName, [System.Text.Encoding]::UTF8) } catch { continue }
        foreach ($m in [regex]::Matches($t, '[A-Za-z]:[\\/][^''"\s,)\]]*')) {
            if ((Normalize-Path $m.Value).StartsWith($normPrefix)) { [void]$autorun.Add($m.Value) }
        }
    }
}

$runKeys = @(
    'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run',
    'HKLM:\Software\Microsoft\Windows\CurrentVersion\Run',
    'HKLM:\Software\WOW6432Node\Microsoft\Windows\CurrentVersion\Run'
)
foreach ($k in $runKeys) {
    try {
        $props = Get-ItemProperty -Path $k -ErrorAction Stop
        foreach ($p in $props.PSObject.Properties) {
            if ($p.Value -is [string]) {
                foreach ($m in [regex]::Matches($p.Value, '[A-Za-z]:[\\/][^''"\s,)\]]*')) {
                    if ((Normalize-Path $m.Value).StartsWith($normPrefix)) { [void]$autorun.Add($m.Value) }
                }
            }
        }
    }
    catch { }
}

if ($autorun.Count -eq 0) {
    Write-Say '启动文件夹和注册表 Run 键里**没有**引用该盘符的路径。'
}
else {
    foreach ($v in $autorun) { Write-Output ('    [不能删] ' + $v + '   (开机自启在用)') }
}

# ---------------------------------------------------------------------------
# 3. 扫盘符根目录, 分类
# ---------------------------------------------------------------------------
Write-Section ('第 3 步: ' + $root + ' 根目录清单')

$items = @()
try {
    $items = @(Get-ChildItem -LiteralPath $root -Force -ErrorAction Stop)
}
catch {
    Write-Say ('读不了根目录: ' + $_.Exception.Message)
}

$canDelete = New-Object System.Collections.ArrayList
$mustKeep = New-Object System.Collections.ArrayList
$unknown = New-Object System.Collections.ArrayList

foreach ($it in $items) {
    if ($it.PSIsContainer) {
        if ($it.Name -like 'memory-bank*') {
            [void]$canDelete.Add([pscustomobject]@{ Path = $it.FullName; Kind = '旧残留(记忆库工作副本)'; Size = '' })
            continue
        }
        $hasReadme = Test-Path -LiteralPath (Join-Path $it.FullName 'README.md')
        $hasScripts = Test-Path -LiteralPath (Join-Path $it.FullName 'scripts')
        if ($hasReadme -and $hasScripts) {
            [void]$canDelete.Add([pscustomobject]@{ Path = $it.FullName; Kind = '仓库副本 (README.md + scripts/)'; Size = '' })
            continue
        }
        [void]$unknown.Add([pscustomobject]@{ Path = $it.FullName; Kind = '目录, 内容待确认'; Size = '' })
        continue
    }

    $size = [int64]$it.Length
    # 用显式数字而不是 1MB / 1KB 后缀:
    # 后缀在真 PowerShell 里合法, 但 tree-sitter 的 PowerShell grammar 不认
    # 「-ge 1MB」这种**直接跟在运算符后**的写法(会报 ERROR), 门禁过不了。
    # 仓库里 install-ollama-cn.ps1 早就是用显式数字的, 跟着它走。
    if ($size -ge 1048576) { $sizeText = ('{0:N1} MB' -f ($size / 1048576)) }
    elseif ($size -ge 1024) { $sizeText = ('{0:N0} KB' -f ($size / 1024)) }
    else { $sizeText = ([string]$size + ' B') }

    $isRef = $false
    $relItem = Get-RelPath -P $it.FullName -RootNorm $normRoot -PrefixNorm $normPrefix
    foreach ($v in $referenced) {
        $nv = Normalize-Path $v
        if ($nv -eq $normRoot) { continue }
        $relRef = Get-RelPath -P $v -RootNorm $normRoot -PrefixNorm $normPrefix
        if ($relRef -and $relItem.StartsWith($relRef)) { $isRef = $true; break }
    }
    foreach ($v in $autorun) {
        $nv = Normalize-Path $v
        if ($nv -eq $normRoot) { continue }
        $relRef = Get-RelPath -P $v -RootNorm $normRoot -PrefixNorm $normPrefix
        if ($relRef -and $relItem.StartsWith($relRef)) { $isRef = $true; break }
    }
    if ($isRef) {
        [void]$mustKeep.Add([pscustomobject]@{ Path = $it.FullName; Kind = '被 dsh 配置引用'; Size = $sizeText })
        continue
    }

    $isRepoish = $false
    foreach ($n in @('README.md', 'README.en.md', 'LICENSE', 'CONTRIBUTING.md')) {
        if ($it.Name -eq $n) { $isRepoish = $true }
    }
    if ($isRepoish) {
        [void]$canDelete.Add([pscustomobject]@{ Path = $it.FullName; Kind = '仓库根的文件(README/LICENSE 等)'; Size = $sizeText })
        continue
    }

    if ($it.Name -eq 'memory.cordis.yml' -or $it.Name -like 'memory-bank*' -or $it.Name -like '*.log' -or $it.Name -like '*.tmp' -or $it.Name -like '*.bak') {
        [void]$canDelete.Add([pscustomobject]@{ Path = $it.FullName; Kind = '旧残留'; Size = $sizeText })
        continue
    }

    [void]$unknown.Add([pscustomobject]@{ Path = $it.FullName; Kind = '单文件, 内容待确认'; Size = $sizeText })
}

Write-Output ''
Write-Output '  --- 大概率能删 ---'
if ($canDelete.Count -eq 0) { Write-Say '(没认出来)' }
else {
    foreach ($x in $canDelete) {
        Write-Output ('    [可删] ' + $x.Path + '    ' + $x.Kind + '  ' + $x.Size)
    }
}

Write-Output ''
Write-Output '  --- 绝对不能删 ---'
if ($mustKeep.Count -eq 0) { Write-Say '(这一层没有)' }
else {
    foreach ($x in $mustKeep) {
        Write-Output ('    [不能删] ' + $x.Path + '    ' + $x.Kind + '  ' + $x.Size)
    }
}

Write-Output ''
Write-Output '  --- 认不准, 自己看一眼再决定 ---'
if ($unknown.Count -eq 0) { Write-Say '(没有)' }
else {
    foreach ($x in $unknown) {
        Write-Output ('    [待确认] ' + $x.Path + '    ' + $x.Kind + '  ' + $x.Size)
    }
}

# ---------------------------------------------------------------------------
# 4. 深层扫描
# ---------------------------------------------------------------------------
if ($Deep) {
    Write-Section '第 4 步: 往下两层找仓库副本'
    $stack = @($root)
    for ($depth = 0; $depth -lt 2; $depth++) {
        $next = @()
        foreach ($d in $stack) {
            $kids = @()
            try { $kids = @(Get-ChildItem -LiteralPath $d -Directory -Force -ErrorAction SilentlyContinue) } catch { $kids = @() }
            foreach ($k in $kids) {
                if ((Test-Path -LiteralPath (Join-Path $k.FullName 'README.md')) -and (Test-Path -LiteralPath (Join-Path $k.FullName 'scripts'))) {
                    Write-Output ('    [可删] ' + $k.FullName + '    仓库副本')
                }
                else {
                    $next += $k.FullName
                }
            }
        }
        $stack = $next
        if ($stack.Count -eq 0) { break }
    }
}

# ---------------------------------------------------------------------------
# 5. 当前跑着什么
# ---------------------------------------------------------------------------
Write-Section '第 5 步: 当前在跑的相关进程'
$procs = @()
try {
    $procs = @(Get-CimInstance Win32_Process -ErrorAction Stop | Where-Object {
        $_.Name -match 'node|ollama|dsh' -or $_.CommandLine -match 'memory-server|dsh'
    })
}
catch {
    try { $procs = @(Get-Process -Name node, 'ollama app', ollama -ErrorAction SilentlyContinue) } catch { $procs = @() }
}

if ($procs.Count -eq 0) {
    Write-Say '没找到 node / ollama / dsh 相关进程。'
}
else {
    foreach ($p in $procs) {
        $cl = [string]$p.CommandLine
        if ($cl.Length -gt 110) { $cl = $cl.Substring(0, 110) + '...' }
        $nm = [string]$p.Name
        Write-Output ('    ' + $nm + '  PID=' + [string]$p.ProcessId + '  ' + $cl)
    }
    Write-Say ''
    Write-Say '如果上面有命令行里带该盘符路径的进程, 那个路径删了它就会崩。'
}

Write-Output ''
Write-Output '=== 怎么用这份结果 ==='
Write-Output ''
Write-Output '  1) 「绝对不能删」+「被 dsh 配置引用」 -> 一律别动'
Write-Output '  2) 「大概率能删」 -> 删之前确认一下不是你自己在用的东西'
Write-Output '  3) 「认不准」 -> 打开看看内容再决定, 别凭文件名猜'
Write-Output ''
Write-Output '  特别提醒: 删完 memory-server.js 这类文件后, **当场不会报错**,'
Write-Output '  要等你下次开会话才发现记忆断了, 而且看不出跟删文件有关系。'
Write-Output ''
Write-Output '(本脚本只做只读检测, 没有修改任何东西)'
Write-Output ''

exit 0
