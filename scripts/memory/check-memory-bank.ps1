<#
.SYNOPSIS
    检查 memory-bank 文件夹是否完整（重点：node_modules 有没有一起拷过来）。

.DESCRIPTION
    记忆库目录有 5 个必需项，其中第 5 项 node_modules\ 是【文件夹】，
    最容易在"只拷文件"时被漏掉 —— 少了它 MCP 服务起不来。

    本脚本逐项核对，并给出缺什么、怎么补。

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\check-memory-bank.ps1
    powershell -ExecutionPolicy Bypass -File .\check-memory-bank.ps1 -Path F:\memory-bank
#>

[CmdletBinding()]
param(
    [string] $Path = '.\memory-bank'
)

try {
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
} catch {
}
$OutputEncoding = [System.Text.Encoding]::UTF8

function Write-Step {
    param([string]$m)
    Write-Host ""
    Write-Host ("=== $m ") -ForegroundColor Cyan
    Write-Host ("-" * 66) -ForegroundColor DarkGray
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

$root = $Path
if (-not [System.IO.Path]::IsPathRooted($root)) {
    $root = Join-Path (Get-Location).Path $root
}
$root = [System.IO.Path]::GetFullPath($root)

Write-Host ""
Write-Host "  memory-bank 完整性检查" -ForegroundColor White
Write-Host "  目录：$root" -ForegroundColor DarkGray
Write-Host ""

if (-not (Test-Path -LiteralPath $root -PathType Container)) {
    Write-Err "目录不存在：$root"
    Write-Info "把 memory-bank 文件夹整个拷到 F:\ 下，再重跑本脚本。"
    Write-Info "（或者解压我给你的 memory-bank.zip）"
    exit 1
}

# --------------------------------------------------------------------------
Write-Step "1/3  必需文件"

$required = @(
    @{ Name = 'setup-memory.ps1'; Desc = '一键安装脚本' },
    @{ Name = 'memory-server.js'; Desc = 'MCP 记忆服务本体' },
    @{ Name = 'register-memory.js'; Desc = '注册进 dsh profile' },
    @{ Name = 'package.json'; Desc = '依赖清单' }
)
$missing = @()
foreach ($r in $required) {
    $f = Join-Path $root $r.Name
    if (Test-Path -LiteralPath $f) {
        $sz = (Get-Item -LiteralPath $f).Length
        Write-Ok ("{0,-24} {1,8} bytes   {2}" -f $r.Name, $sz, $r.Desc)
    } else {
        Write-Err ("{0,-24} 缺失   {1}" -f $r.Name, $r.Desc)
        $missing += $r.Name
    }
}

# --------------------------------------------------------------------------
Write-Step "2/3  第 5 项：node_modules（最容易漏）"

$nm = Join-Path $root 'node_modules'
if (-not (Test-Path -LiteralPath $nm -PathType Container)) {
    Write-Err "node_modules\ 文件夹【不存在】 —— 这就是你说的'第五个文件'"
    Write-Info "少了它记忆服务起不来（MCP SDK / zod / js-yaml 都在里面）。"
    Write-Info ""
    Write-Info "两种补法，任选其一："
    Write-Host ""
    Write-Host "    A) 解压我给的 memory-bank.zip（推荐，一劳永逸）" -ForegroundColor Yellow
    Write-Host "    B) 用国内镜像重新装依赖（npmmirror 在你的校园网是通的）：" -ForegroundColor Yellow
    Write-Host "       cd `"$root`"" -ForegroundColor Yellow
    Write-Host "       npm.cmd install --registry=https://registry.npmmirror.com" -ForegroundColor Yellow
    Write-Host ""
    $missing += 'node_modules'
} else {
    $pkgDirs = @(Get-ChildItem -LiteralPath $nm -Directory -ErrorAction SilentlyContinue)
    $total = (Get-ChildItem -LiteralPath $nm -Recurse -File -ErrorAction SilentlyContinue | Measure-Object).Count
    Write-Ok ("node_modules\ 存在，顶层 {0} 个包目录，共 {1} 个文件" -f $pkgDirs.Count, $total)

    # 关键依赖逐个点名
    $critical = @(
        @{ P = '@modelcontextprotocol\sdk'; Name = '@modelcontextprotocol/sdk' },
        @{ P = '^zod$';                   Name = 'zod' },
        @{ P = '^js-yaml$';               Name = 'js-yaml' }
    )
    $allPresent = $true
    foreach ($c in $critical) {
        $hit = @(Get-ChildItem -LiteralPath $nm -Directory -ErrorAction SilentlyContinue |
                Where-Object { $_.Name -match $c.P })
        if ($hit.Count -gt 0) {
            Write-Ok ("关键依赖 {0}" -f $c.Name)
        } else {
            Write-Err ("关键依赖 {0} 缺失" -f $c.Name)
            $allPresent = $false
        }
    }
    if (-not $allPresent) {
        Write-Info "补： cd `"$root`" ; npm.cmd install --registry=https://registry.npmmirror.com"
        $missing += 'node_modules(内容不全)'
    }
}

# --------------------------------------------------------------------------
Write-Step "3/3  可选文件（缺了不影响运行）"

$optional = @('README.md', 'package-lock.json', 'test-memory-server.js', 'test-vector-path.js', 'test-instructions.mjs')
foreach ($o in $optional) {
    $f = Join-Path $root $o
    if (Test-Path -LiteralPath $f) {
        Write-Ok ("{0,-24} {1,8} bytes" -f $o, (Get-Item -LiteralPath $f).Length)
    } else {
        Write-Info ("{0,-24} 没有（可选，不影响）" -f $o)
    }
}

# --------------------------------------------------------------------------
Write-Host ""
Write-Host "  ---------------- 结论 ----------------" -ForegroundColor White
Write-Host ""
if ($missing.Count -eq 0) {
    Write-Ok "5 项必需内容齐全，可以装："
    Write-Host ""
    Write-Host "  powershell -ExecutionPolicy Bypass -File .\memory-bank\setup-memory.ps1" -ForegroundColor Yellow
    Write-Host ""
    Write-Info "装完记得重启 dsh（MCP 是启动时加载的）："
    Write-Host "  powershell -ExecutionPolicy Bypass -File .\start-dsh-background.ps1 -Stop" -ForegroundColor DarkGray
    Write-Host "  powershell -ExecutionPolicy Bypass -File .\start-dsh-background.ps1" -ForegroundColor DarkGray
} else {
    Write-Err ("还缺： " + ($missing -join ', '))
    Write-Host ""
    Write-Host "  最省事：解压 memory-bank.zip 到 F:\ ，覆盖掉现有的 memory-bank 文件夹" -ForegroundColor Yellow
    Write-Host ""
    Write-Info "或者只补依赖："
    Write-Host "  cd `"$root`"" -ForegroundColor DarkGray
    Write-Host "  npm.cmd install --registry=https://registry.npmmirror.com" -ForegroundColor DarkGray
}
Write-Host ""
