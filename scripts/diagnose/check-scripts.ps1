<#
.SYNOPSIS
    交付脚本体检 —— 在运行任何 .ps1 之前先跑这个。

.DESCRIPTION
    用【真正的 PowerShell 解析器】逐个检查 .ps1 文件，
    这是和真机完全一致的判定标准（tree-sitter 之类的第三方解析器会漏）。

    额外检查：
      * BOM 数量 —— 多重 BOM 会让 "<#" 块注释不生效，
        整份脚本被当成代码解析，然后撞上 "<" 保留运算符直接 ParserError
      * U+FFFD 替换字符 —— 文件里有坏字节（内容已损坏）
      * BOM 之后是否还有游离的 U+FEFF

    兼容 Windows PowerShell 5.1（用 .NET 的 Language.Parser，不需要装任何东西）。

.PARAMETER Path
    要检查的目录或文件。默认当前目录。

.PARAMETER Fix
    自动修复"缺少 BOM"的问题（在文件头补 BOM，原文件留一份 .bak）。
    其余问题（语法错误、坏字节）只报告不自动改 —— 那种必须由我改。

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\check-scripts.ps1
    powershell -ExecutionPolicy Bypass -File .\check-scripts.ps1 -Path F:\ -Fix

.NOTES
    退出码：0 = 全部通过，1 = 有问题
#>

[CmdletBinding()]
param(
    [string] $Path = '.',
    [string[]] $Exclude = @(),
    [switch] $Fix
)

try {
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
} catch {
}
$OutputEncoding = [System.Text.Encoding]::UTF8

$ErrorActionPreference = 'Continue'

$script:Bad = 0
$script:Checked = 0
$script:FixedCount = 0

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
}
function Write-Info {
    param([string]$m)
    Write-Host "         $m" -ForegroundColor DarkGray
}

# ---------------------------------------------------------------------------
# 取文件字节，统计 BOM 数量
function Get-BomCount {
    param([string]$File)
    try {
        $bytes = [System.IO.File]::ReadAllBytes($File)
        $n = 0
        $i = 0
        while ($i + 2 -lt $bytes.Length) {
            if ($bytes[$i] -eq 0xEF -and $bytes[$i + 1] -eq 0xBB -and $bytes[$i + 2] -eq 0xBF) {
                $n++
                $i += 3
            } else {
                break
            }
        }
        return $n
    } catch {
        return -1
    }
}

# ---------------------------------------------------------------------------
# 检查：文件【读】和【写】有没有显式指定编码
#
# 为什么这是生死线：
#   Windows PowerShell 5.1 的 Get-Content / Set-Content 默认按【ANSI】
#   （中文系统 = GBK/936）读写，不是 UTF-8。
#   链条：读 UTF-8 文件 -> 按 GBK 解码 -> 中文路径变成乱码
#         -> 写回时按 UTF-8 存 -> 文件里的中文被【永久写坏】
#         -> 脚本拿乱码路径去找文件 -> 找不到 -> 另建一个 -> "数据丢了"
#   实机踩过：fix-llama-crash.ps1 按 GBK 读 cordis.patch.yml，
#   改完按 UTF-8 写回，把 MEMORY_DB 里的中文用户名写坏了。
#
#   "加不了就不跑"：这里报出来的脚本，要么补上 -Encoding，要么就别运行。
# ---------------------------------------------------------------------------
function Get-EncodingProblems {
    param([string]$Text)

    $out = @()
    $seen = @{}
    $lines = @($Text -split "`r?`n")

    # 先把每一行处理成：剥掉字符串后的代码 + 真实行号
    $pieces = @()
    for ($i = 0; $i -lt $lines.Count; $i++) {
        $raw = $lines[$i]
        $t = $raw.Trim()
        if (-not $t) { continue }
        if ($t.StartsWith('#')) { continue }
        $code = ($raw -replace "'[^']*'", "''") -replace '"[^"]*"', '""'
        if ($code.Trim() -eq '') { continue }
        $pieces += ,([pscustomobject]@{
            Code   = $code
            LineNo = ($i + 1)
            Indent = ($raw.Length - $raw.TrimStart().Length)
        })
    }

    for ($i = 0; $i -lt $pieces.Count; $i++) {
        # 命令窗口 = 本行 + 后面【缩进更深】的行（跨行参数也算这条命令）
        $win = @()
        for ($j = $i; $j -lt $pieces.Count; $j++) {
            if ($j -gt $i -and $pieces[$j].Indent -le $pieces[$i].Indent) { break }
            $win += $pieces[$j]
        }

        $winText = ''
        foreach ($w in $win) { $winText += ' ' + $w.Code }

        foreach ($cmd in @('Get-Content', 'Set-Content', 'Add-Content', 'Out-File')) {
            # 在【每一行】里找 cmdlet —— 这样报出来的行号才是真的那一行
            # 注意：$win 的下标是从 0 开始的，不是从 $i 开始
            for ($k = 0; $k -lt $win.Count; $k++) {
                $idx = $win[$k].Code.IndexOf($cmd)
                if ($idx -lt 0) { continue }

                # 参数段：从 cmdlet 之后一直看到窗口结束（或遇到管道）
                $seg = ''
                for ($m2 = $k; $m2 -lt $win.Count; $m2++) {
                    $seg += ' ' + $win[$m2].Code
                    if ($m2 -gt $k -and $win[$m2].Code.IndexOf('|') -ge 0) { break }
                }
                $seg = $seg.Substring($idx + $cmd.Length)
                $stop = $seg.IndexOf('|')
                if ($stop -ge 0) { $seg = $seg.Substring(0, $stop) }
                if ($seg -notmatch '-Encoding') {
                    $key = "$($win[$k].LineNo)|$cmd"
                    if (-not $seen.ContainsKey($key)) {
                        $seen[$key] = $true
                        $out += ("第 " + $win[$k].LineNo + " 行 " + $cmd + " 没有显式指定 -Encoding（PS 5.1 默认按 ANSI/GBK 读写，中文路径会被写坏）")
                    }
                }
                break
            }
        }

        # [IO.File]::WriteAllText / ReadAllText / ReadAllLines 的编码参数
        foreach ($w in $win) {
            foreach ($m in [regex]::Matches($w.Code, '\[(?:System\.)?IO\.File\]::(WriteAllText|ReadAllText|ReadAllLines)\s*\(')) {
                $need = 3
                if ($m.Groups[1].Value -ne 'WriteAllText') { $need = 2 }
                $openPos = $m.Index + $m.Length - 1
                $depth = 0
                $commas = 0
                $closed = $false
                for ($k = $openPos; $k -lt $w.Code.Length; $k++) {
                    $ch = $w.Code[$k]
                    if ($ch -eq '(') { $depth++ }
                    elseif ($ch -eq ')') { $depth--; if ($depth -eq 0) { $closed = $true; break } }
                    elseif ($ch -eq ',' -and $depth -eq 1) { $commas++ }
                }
                if ($closed -and ($commas + 1) -lt $need) {
                    $key = "$($w.LineNo)|$($m.Groups[1].Value)"
                    if (-not $seen.ContainsKey($key)) {
                        $seen[$key] = $true
                        $out += ("第 " + $w.LineNo + " 行 [IO.File]::$($m.Groups[1].Value) 没有显式指定编码参数（不指定就按 ANSI/GBK，中文会被写坏）")
                    }
                }
            }
        }
    }
    return ,$out
}

# ---------------------------------------------------------------------------
# 检查单个文件
function Test-ScriptFile {
    param([string]$File)

    $name = Split-Path -Leaf $File
    $problems = @()
    $fixed = $false

    # 1) BOM 数量
    $bom = Get-BomCount -File $File
    if ($bom -lt 0) {
        $problems += "读不了文件"
    } elseif ($bom -eq 0) {
        if ($Fix) {
            try {
                $bytes = [System.IO.File]::ReadAllBytes($File)
                $bak = $File + '.bak'
                Copy-Item -LiteralPath $File -Destination $bak -Force
                $new = New-Object byte[] ($bytes.Length + 3)
                $new[0] = 0xEF; $new[1] = 0xBB; $new[2] = 0xBF
                [System.Array]::Copy($bytes, 0, $new, 3, $bytes.Length)
                [System.IO.File]::WriteAllBytes($File, $new)
                $fixed = $true
                Write-Host ("  [FIX]  " + $name + "  已补 BOM（原文件备份为 .bak）") -ForegroundColor Yellow
            } catch {
                $problems += ("补 BOM 失败：" + $_.Exception.Message)
            }
        } else {
            $problems += "缺少 BOM（PS 5.1 读中文会乱码）—— 加 -Fix 可自动修"
        }
    } elseif ($bom -gt 1) {
        $problems += ("多重 BOM x" + $bom + " —— 真机必炸：<# 块注释会被顶开")
    }

    # 2) U+FFFD 坏字节
    try {
        $text = [System.IO.File]::ReadAllText($File, [System.Text.Encoding]::UTF8)
        $fffd = 0
        foreach ($ch in $text.ToCharArray()) {
            if ([int]$ch -eq 0xFFFD) { $fffd++ }
        }
        if ($fffd -gt 0) {
            $problems += ("U+FFFD 替换字符 x" + $fffd + "（文件内容有坏字节）")
        }
        # 3) BOM 之后还有游离的 U+FEFF
        if ($text.Length -gt 0 -and [int]$text[0] -eq 0xFEFF) {
            if ($text.Length -gt 1 -and [int]$text[1] -eq 0xFEFF) {
                $problems += "BOM 之后紧跟第二个 U+FEFF —— 这就是真机 ParserError 的根因"
            }
        }
    } catch {
        $problems += "按 UTF-8 读取失败"
    }

    # 3.5) 文件读写必须显式指定编码
    try {
        $encTxt = [System.IO.File]::ReadAllText($File, [System.Text.Encoding]::UTF8)
        $encProblems = Get-EncodingProblems -Text $encTxt
        foreach ($ep in $encProblems) { $problems += $ep }
    } catch {
        $problems += "按 UTF-8 读取失败（做不了编码检查）"
    }

    # 4) 真正的 PowerShell 解析器（修完 BOM 要重新读一遍）
    if ($fixed) { $bom = Get-BomCount -File $File }
    $errs = $null
    try {
        [System.Management.Automation.Language.Parser]::ParseFile($File, [ref]$null, [ref]$errs) | Out-Null
    } catch {
        $errs = $null
    }
    if ($errs -and $errs.Count -gt 0) {
        foreach ($e in $errs) {
            $msg = $e.Message
            $problems += ("第 " + $e.Extent.StartLineNumber + " 行：" + $msg)
        }
    }

    if ($problems.Count -eq 0) {
        Write-Ok $name
        return $true
    }
    Write-Bad $name
    foreach ($p in $problems) { Write-Host ("        - " + $p) -ForegroundColor Red }
    return $false
}

# ---------------------------------------------------------------------------
Write-Host ""
Write-Host "  交付脚本体检（真正的 PowerShell 解析器判定）" -ForegroundColor White
Write-Host "  PowerShell $($PSVersionTable.PSVersion)   目标: $Path" -ForegroundColor DarkGray
Write-Host ""

Write-Step "1/2  收集文件"

$target = $null
if (Test-Path -LiteralPath $Path -PathType Leaf) {
    $target = @(Get-Item -LiteralPath $Path)
} elseif (Test-Path -LiteralPath $Path -PathType Container) {
    $target = @(Get-ChildItem -LiteralPath $Path -Filter '*.ps1' -File -ErrorAction SilentlyContinue)
} else {
    Write-Bad ("路径不存在：" + $Path)
    exit 1
}

# 排除指定的文件（第三方脚本用：比如微软 KB 离线包自带的 .ps1，
# 那些脚本读的是微软自己的数据文件，编码规则跟我们的不一样，
# 不该被我们的规矩判死）
if ($Exclude -and $Exclude.Count -gt 0) {
    $kept = @()
    $dropped = @()
    foreach ($f in $target) {
        $nm = $f.Name
        $hit = $false
        foreach ($ex in $Exclude) {
            if (-not $ex) { continue }
            if ($nm -like $ex) { $hit = $true; break }
        }
        if ($hit) { $dropped += $nm } else { $kept += $f }
    }
    $target = @($kept)
    if ($dropped.Count -gt 0) {
        Write-Info ("已排除 " + $dropped.Count + " 个文件：" + ($dropped -join ', '))
    }
}

if ($target.Count -eq 0) {
    Write-Warn "这个目录下没有 .ps1 文件"
    exit 0
}
Write-Ok ("找到 " + $target.Count + " 个 .ps1 文件")

Write-Step "2/2  逐个检查"

foreach ($f in $target) {
    $script:Checked++
    $before = (Get-BomCount -File $f.FullName)
    $r = Test-ScriptFile -File $f.FullName
    if (-not $r) { $script:Bad++ }
    if ($before -eq 0 -and (Get-BomCount -File $f.FullName) -eq 1) { $script:FixedCount++ }
}

Write-Host ""
Write-Host "  ---------------- 结论 ----------------" -ForegroundColor White
Write-Host ""
if ($script:Bad -eq 0) {
    Write-Host "  ✅ $($script:Checked) 个脚本全部通过 —— 可以放心运行" -ForegroundColor Green
    if ($script:FixedCount -gt 0) {
        Write-Host "     （其中 $script:FixedCount 个已自动补上 BOM）" -ForegroundColor DarkGray
    }
} else {
    Write-Host ("  ❌ " + $script:Bad + " / " + $script:Checked + " 个脚本有问题，先别运行") -ForegroundColor Red
    Write-Host ""
    Write-Info "把出错的文件名和行号发给我，我改好再给你。"
}
Write-Host ""
exit $script:Bad
