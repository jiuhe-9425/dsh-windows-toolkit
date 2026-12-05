#Requires -Version 5.1
<#
    guard-ollama-updates.ps1  ——  Ollama「自动升级」的 4 条通道体检 + 精确关法

    为什么要这个脚本
    ----------------
        你在联想应用商店里看到 Ollama 0.40.20 的更新，下到 86% 被你拦下了。
        担心的是：以后会不会有别的途径，把这个「已经验证 100% 跑在核显上」的好版本偷偷换掉？

        查清楚之后，结论是：**「自动升级」其实有 4 条完全不同的路**，
        而且这 4 条**全都有官方开关**，所以既不用卸载、也不用锁死任何软件的功能。

        通道 1  联想应用商店     商店后台推包 + 自己装              最霸道的一条
        通道 2  联想电脑管家     管家自己的更新通道也能动 Ollama
        通道 3  Lenovo Vantage  Vantage / 系统更新通道也能动 Ollama
        通道 4  Ollama 自己      桌面托盘应用每小时查一次，可静默装上

        每条通道的官方开关：
          通道 1  联想应用商店 设置中心 -> 关闭「开启升级弹窗」
          通道 2  联想电脑管家 设置中心 ->「发现新版本时」-> 选「提醒我，由我决定是否升级」
          通道 3  联想官方文档给的注册表策略键（一条命令可撤销）
          通道 4  Ollama 自己的设置 -> 关掉「Auto-download updates」
                   （写的是它自己数据库里的一个字段，不是锁权限）

    本脚本做什么
    ------------
        默认**只读**：体检 4 条通道各自的真实状态，并给出「你该点哪里」的精确指引。
        -Apply  **只做一件事**：把 Ollama 自己的 auto_update_enabled 写成 0（官方开关，可 -Undo 撤销）。
        -Undo   把它写回 1。
        联想那 3 条**脚本一律不替你改** —— 它们的开关在图形界面里，
        脚本硬改反而容易把软件改坏（这正是「锁死软件功能」会出的问题）。

    判定分四档，**「软件装没装」和「更新通道开没开」是两件事**，脚本不混为一谈：

        [OK]   这条通道不成立，或者已经被关掉了
        [WARN] 这条通道确实开着（有证据支撑）
        [?]    **没测成**（读不到开关状态）—— 需要你在图形界面里确认
        [FAIL] 已经下载好、正等着被装上（最紧急）

    ⚠ 别把 [?] 当成 [OK]：读不到 ≠ 没问题。

    跑法
    ----
        powershell -ExecutionPolicy Bypass -File .\guard-ollama-updates.ps1
        powershell -ExecutionPolicy Bypass -File .\guard-ollama-updates.ps1 -Apply
        powershell -ExecutionPolicy Bypass -File .\guard-ollama-updates.ps1 -Undo

    只装 Windows PowerShell 5.1 就能跑，不需要管理员权限（除非要读 HKLM 策略键，那部分会读不到就说读不到）。
#>

param(
    # 把 Ollama 自己的「自动下载更新」关掉（写它自己的数据库字段，可撤销）
    [switch] $Apply,
    # 撤销上面那一步，恢复成开
    [switch] $Undo,
    # 覆盖 Ollama 的数据目录（默认 %LOCALAPPDATA%\Ollama，一般不用改）
    [string] $OllamaDataDir = ''
)

[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$OutputEncoding = [System.Text.Encoding]::UTF8
$ErrorActionPreference = 'Continue'

# ---------------------------------------------------------------------------
# 基础工具
# ---------------------------------------------------------------------------

$script:Rows = @(
    @{ Key = '1'; Name = '通道4  Ollama 自己更新'; Status = '?'; Msg = '' }
    @{ Key = '2'; Name = '通道1  联想应用商店';   Status = '?'; Msg = '' }
    @{ Key = '3'; Name = '通道2  联想电脑管家';   Status = '?'; Msg = '' }
    @{ Key = '4'; Name = '通道3  Lenovo Vantage'; Status = '?'; Msg = '' }
)

function Get-Worse([string]$a, [string]$b) {
    $rank = @{ '?' = 0; 'OK' = 1; 'WARN' = 2; 'FAIL' = 3 }
    if (-not $rank.ContainsKey($a)) { $a = '?' }
    if (-not $rank.ContainsKey($b)) { $b = '?' }
    if ($rank[$b] -gt $rank[$a]) { return $b }
    return $a
}

function Set-Result {
    param([string]$key, [string]$status, [string]$msg)
    for ($i = 0; $i -lt $script:Rows.Count; $i++) {
        if ($script:Rows[$i].Key -eq $key) {
            $script:Rows[$i].Status = (Get-Worse $script:Rows[$i].Status $status)
            if ($msg) {
                if ($script:Rows[$i].Msg) {
                    $script:Rows[$i].Msg = ($script:Rows[$i].Msg + '；' + $msg)
                } else {
                    $script:Rows[$i].Msg = $msg
                }
            }
            return
        }
    }
}

function Write-Head([string]$t) {
    Write-Host ''
    Write-Host ("=== " + $t + " ") -ForegroundColor Cyan -NoNewline
    Write-Host ('-' * 62) -ForegroundColor DarkCyan
}
function Write-Ok([string]$t)    { Write-Host ("  [OK]   " + $t) -ForegroundColor Green }
function Write-Bad([string]$t)   { Write-Host ("  [X]    " + $t) -ForegroundColor Red }
function Write-Warn2([string]$t) { Write-Host ("  [!]    " + $t) -ForegroundColor Yellow }
function Write-Info([string]$t)  { Write-Host ("         " + $t) -ForegroundColor Gray }
function Write-Done([string]$t)  { Write-Host ("  [做]   " + $t) -ForegroundColor Magenta }

# 中文字符在终端里占两格，补空格要按显示宽度算，否则表格会歪
function Get-DisplayWidth([string]$s) {
    if (-not $s) { return 0 }
    $w = 0
    foreach ($ch in $s.ToCharArray()) {
        $c = [int]$ch
        if (($c -ge 0x1100 -and $c -le 0x115F) -or
            ($c -ge 0x2E80 -and $c -le 0xA4CF) -or
            ($c -ge 0xAC00 -and $c -le 0xD7A3) -or
            ($c -ge 0xF900 -and $c -le 0xFAFF) -or
            ($c -ge 0xFE30 -and $c -le 0xFE6F) -or
            ($c -ge 0xFF00 -and $c -le 0xFF60) -or
            ($c -ge 0xFFE0 -and $c -le 0xFFE6)) {
            $w += 2
        } else {
            $w += 1
        }
    }
    return $w
}

function Pad-Display([string]$s, [int]$Width) {
    if ($null -eq $s) { $s = '' }
    $pad = $Width - (Get-DisplayWidth $s)
    if ($pad -lt 0) { $pad = 0 }
    return ($s + (' ' * $pad))
}

function Join-Safe {
    param([string]$Base, [string]$Leaf)
    if (-not $Base) { return $null }
    if (-not $Leaf) { return $null }
    return (Join-Path $Base $Leaf)
}

# ---------------------------------------------------------------------------
# 启动外部进程并抓输出（带超时，防止外部命令挂住）
# ---------------------------------------------------------------------------
function Run-ProcessCapture {
    param([string]$FilePath, [string]$Arguments, [int]$TimeoutMs = 25000)

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $psi.Arguments = $Arguments
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true

    $p = $null
    try {
        $p = [System.Diagnostics.Process]::Start($psi)
    } catch {
        return @{ Ok = $false; Out = ''; Err = ('启动失败：' + $_.Exception.Message) }
    }
    if (-not $p) {
        return @{ Ok = $false; Out = ''; Err = '进程没起来' }
    }

    $outTask = $p.StandardOutput.ReadToEndAsync()
    $errTask = $p.StandardError.ReadToEndAsync()

    if (-not $p.WaitForExit($TimeoutMs)) {
        try { $p.Kill() } catch { }
        try { $p.Dispose() } catch { }
        return @{ Ok = $false; Out = ''; Err = ('超时（' + $TimeoutMs + ' ms）没返回，已经杀掉') }
    }

    $o = ''
    $e = ''
    try { $o = $outTask.Result } catch { }
    try { $e = $errTask.Result } catch { }
    $code = $p.ExitCode
    try { $p.Dispose() } catch { }

    return @{ Ok = ($code -eq 0); Out = $o; Err = $e }
}

function Quote-Arg([string]$s) {
    if ($null -eq $s) { return '""' }
    return ('"' + $s.Replace('"', '\"') + '"')
}

function Invoke-NodeJson {
    param([string]$JsFile, [string[]]$NodeArgs, [int]$TimeoutMs = 25000)

    $cmd = Get-Command 'node' -ErrorAction SilentlyContinue
    if (-not $cmd) {
        return @{ Ok = $false; Json = $null; Err = '这台机器上找不到 node' }
    }
    $exe = $cmd.Source
    if (-not $exe) { $exe = $cmd.Path }
    if (-not $exe) { $exe = 'node' }

    $argList = @()
    $argList += (Quote-Arg $JsFile)
    foreach ($a in $NodeArgs) { $argList += (Quote-Arg $a) }
    $argString = ($argList -join ' ')

    $res = Run-ProcessCapture -FilePath $exe -Arguments $argString -TimeoutMs $TimeoutMs
    if (-not $res.Ok) {
        # 老版本 node 需要 --experimental-sqlite 才认 node:sqlite，补一次
        if ($res.Err -match 'Cannot find module|ERR_UNKNOWN_BUILTIN_MODULE|node:sqlite') {
            $res2 = Run-ProcessCapture -FilePath $exe -Arguments ('--experimental-sqlite ' + $argString) -TimeoutMs $TimeoutMs
            if ($res2.Ok) { $res = $res2 }
        }
    }
    if (-not $res.Ok -and -not $res.Out) {
        return @{ Ok = $false; Json = $null; Err = $res.Err }
    }

    $txt = $res.Out
    if (-not $txt) {
        return @{ Ok = $false; Json = $null; Err = ('node 没输出内容。stderr: ' + $res.Err) }
    }
    try {
        $obj = $txt | ConvertFrom-Json
    } catch {
        $short = $txt
        if ($txt.Length -gt 200) { $short = $txt.Substring(0, 200) }
        return @{ Ok = $false; Json = $null; Err = ('node 输出的不是合法 JSON：' + $short) }
    }
    return @{ Ok = $true; Json = $obj; Err = $res.Err }
}

# ---------------------------------------------------------------------------
# 读 Ollama 自己的设置数据库
#
#   数据库：%LOCALAPPDATA%\Ollama\db.sqlite
#   表：settings（单行，id = 1）
#   字段：auto_update_enabled  BOOLEAN NOT NULL DEFAULT 1
#
#   为什么要用 node 读：Windows 自带没有 sqlite3 命令行，
#   而 Node 自带 node:sqlite 模块（Node 22.5+ 有，23.4+ 不用加参数）。
# ---------------------------------------------------------------------------
$NodeJs = @'
const dbPath = process.argv[2];
const mode = process.argv[3] || 'read';
function emit(o) { process.stdout.write(JSON.stringify(o)); }

let sqlite;
try {
  sqlite = await import('node:sqlite');
} catch (e) {
  emit({ ok: false, needFlag: true, error: (e && e.message) ? e.message : String(e) });
  process.exit(3);
}
const DatabaseSync = sqlite.DatabaseSync;

try {
  let db = null;
  if (mode === 'read') {
    try { db = new DatabaseSync(dbPath, { readOnly: true }); }
    catch (e) { db = new DatabaseSync(dbPath); }
  } else {
    db = new DatabaseSync(dbPath);
  }

  const row = db.prepare('SELECT auto_update_enabled FROM settings WHERE id = 1').get();
  if (!row) {
    emit({ ok: false, error: 'NO_SETTINGS_ROW' });
    process.exit(0);
  }

  if (mode === 'write') {
    const v = (process.argv[4] === '1') ? 1 : 0;
    db.prepare('UPDATE settings SET auto_update_enabled = ? WHERE id = 1').run(v);
    const chk = db.prepare('SELECT auto_update_enabled FROM settings WHERE id = 1').get();
    emit({ ok: true, value: Number(chk.auto_update_enabled) });
  } else {
    emit({ ok: true, value: Number(row.auto_update_enabled) });
  }
  try { db.close(); } catch (e) { }
} catch (e) {
  emit({ ok: false, error: (e && e.message) ? e.message : String(e) });
  process.exit(1);
}
'@

$script:JsFile = $null
function Get-NodeHelper {
    if ($script:JsFile -and (Test-Path -LiteralPath $script:JsFile)) { return $script:JsFile }
    $tmpDir = $env:TEMP
    if (-not $tmpDir) { $tmpDir = [System.IO.Path]::GetTempPath() }
    $jsPath = Join-Safe $tmpDir 'ollama-autoupd-read.js'
    if (-not $jsPath) { return $null }
    $enc = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($jsPath, $NodeJs, $enc)
    $script:JsFile = $jsPath
    return $jsPath
}

# ===========================================================================
# 通道 4：Ollama 自己更新自己
# ===========================================================================
Write-Head '通道 4  Ollama 自己更新自己'

$dataDir = $OllamaDataDir
if (-not $dataDir) {
    $lad = $env:LOCALAPPDATA
    if ($lad) { $dataDir = Join-Safe $lad 'Ollama' }
}
if (-not $dataDir) {
    Write-Warn2 '读不到 %LOCALAPPDATA%，这一条没法测'
    Set-Result '1' '?' '读不到 %LOCALAPPDATA%'
} else {
    $dbPath  = Join-Safe $dataDir 'db.sqlite'
    $stageDir = Join-Safe $dataDir 'updates_v2'
    $marker  = Join-Safe $dataDir 'upgraded'
    $upgLog  = Join-Safe $dataDir 'upgrade.log'

    # --- 桌面托盘应用装没装 ---
    # ⚠ 托盘 App 的真名是【ollama app.exe】，不是 Ollama.exe！
    #   官方安装器脚本 app/ollama.iss：#define MyAppExeName "ollama app.exe"
    #   而 Windows 文件名【大小写不敏感】—— 查 'Ollama.exe' 实际查到的是 CLI 的 ollama.exe，
    #   会导致「托盘应用装了」永远为真、「托盘应用没跑」永远为假，通道 4 永远假全绿。
    $trayExe = Join-Safe (Join-Safe (Join-Safe $env:LOCALAPPDATA 'Programs') 'Ollama') 'ollama app.exe'
    $trayInstalled = $false
    if ($trayExe -and (Test-Path -LiteralPath $trayExe)) { $trayInstalled = $true }

    # --- 托盘应用现在在不在跑（要按命令行区分，ollama.exe serve 是服务器，不是托盘）---
    $trayRunning = $false
    $serverRunning = $false
    $serverByTray = $false
    $otherOllama = $false
    $cmdReadOk = $false
    $cimCmd = Get-Command 'Get-CimInstance' -ErrorAction SilentlyContinue
    if ($cimCmd) {
        try {
            $allProcs = @(Get-CimInstance -ClassName Win32_Process -ErrorAction Stop)
            $cmdReadOk = $true
            # 父进程映射表：用来判断「这个 server 是谁拉起来的」
            $ppidMap = @{}
            foreach ($ap in $allProcs) { $ppidMap[[int]$ap.ProcessId] = $ap }
            # 三个不同的 exe，别混：
            #   ollama app.exe    -> 桌面托盘 App（唯一会自更新的那个）
            #   ollama.exe serve  -> CLI 包装的 serve
            #   llama-server.exe  -> 真正的推理服务器
            $procs = @($allProcs | Where-Object {
                ([string]$_.Name -match '(?i)^ollama') -or ([string]$_.Name -match '(?i)^llama-server')
            })
            foreach ($pr in $procs) {
                $cl = ''
                if ($pr.CommandLine) { $cl = [string]$pr.CommandLine }
                $nm = ''
                if ($pr.Name) { $nm = [string]$pr.Name }
                if ($nm -match '(?i)^llama-server') {
                    $serverRunning = $true
                } elseif ($nm -match '(?i)^ollama\s*app\.exe') {
                    $trayRunning = $true
                    Write-Info ('桌面托盘 App 在跑：PID ' + [int]$pr.ProcessId + '  ' + $nm)
                } elseif ($cl -match '(?i)(^|\s)serve(\s|$)') {
                    $serverRunning = $true
                    # 关键：命令行里带 serve 不代表就是「你的脚本起的」。
                    # 如果它的父进程是【ollama app.exe】（桌面托盘 App），
                    # 那说明是桌面 App 拉起来的 server —— 托盘 App 其实在跑，
                    # 而且它会和你自己的 serve 抢 11434。
                    $pp = [int]$pr.ParentProcessId
                    if ($ppidMap.ContainsKey($pp)) {
                        $parent = $ppidMap[$pp]
                        $pname = ''
                        if ($parent.Name) { $pname = [string]$parent.Name }
                        if ($pname -match '(?i)^ollama\s*app\.exe') {
                            $trayRunning = $true
                            $serverByTray = $true
                            Write-Info ('注意：有个 server 是被【桌面托盘 App】拉起来的（父进程 PID ' + $pp + '）')
                        }
                    }
                } else {
                    $otherOllama = $true
                }
            }
        } catch {
            Write-Warn2 ('读不到进程命令行（WMI/CIM 没响应）：' + $_.Exception.Message)
        }
    } else {
        Write-Warn2 '这台机器上没有 Get-CimInstance，进程判断没测成'
    }

    Write-Info ('数据目录：' + $dataDir)
    Write-Info ('桌面托盘应用（ollama app.exe）：' + $(if ($trayInstalled) { '装了' } else { '没装' }))
    Write-Info ('托盘应用现在在跑（查进程 ollama app.exe）：' + $(if ($cmdReadOk) { $(if ($trayRunning) { '是' } else { '否' }) } else { '没测成' }))
    Write-Info ('推理服务器（ollama serve）在跑：' + $(if ($cmdReadOk) { $(if ($serverRunning) { '是' } else { '否' }) } else { '没测成' }))

    # --- 托盘应用会不会开机自启？（这才是通道 4 真正的风险面）---
    $autoStartItems = @()
    $trayAutoStart = @()
    $ownAutoStart = @()
    $startupDirs = @()
    $saDir = $env:APPDATA
    if ($saDir) { $startupDirs += (Join-Safe $saDir 'Microsoft\Windows\Start Menu\Programs\Startup') }
    $pdDir = $env:ProgramData
    if ($pdDir) { $startupDirs += (Join-Safe $pdDir 'Microsoft\Windows\Start Menu\Programs\Startup') }
    $shell = $null
    foreach ($sd in $startupDirs) {
        if (-not $sd -or -not (Test-Path -LiteralPath $sd)) { continue }
        try {
            $links = @(Get-ChildItem -LiteralPath $sd -Filter '*.lnk' -File -ErrorAction SilentlyContinue |
                       Where-Object { $_.Name -match '(?i)ollama' })
            foreach ($l in $links) {
                $target = '(读不出目标)'
                try {
                    if (-not $shell) { $shell = New-Object -ComObject WScript.Shell }
                    $sc = $shell.CreateShortcut($l.FullName)
                    if ($sc.TargetPath) { $target = $sc.TargetPath }
                } catch { }
                $line = ($l.FullName + '  ->  ' + $target)
                $autoStartItems += $line
                # 官方托盘 App 的自启快捷方式指向 ollama app.exe —— 这是风险项
                if ($target -match '(?i)ollama\s*app\.exe') {
                    $trayAutoStart += $line
                } else {
                    $ownAutoStart += $line
                }
            }
        } catch { }
    }
    foreach ($rk in @('HKCU:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run',
                       'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run')) {
        if (-not (Test-Path -LiteralPath $rk)) { continue }
        try {
            $rp = Get-ItemProperty -LiteralPath $rk -ErrorAction Stop
            foreach ($n in @($rp.PSObject.Properties.Name)) {
                if ($n -like 'PS*') { continue }
                $v = [string]$rp.$n
                if ($v -match '(?i)ollama') {
                    $line = ($rk + ' :: ' + $n + ' = ' + $v)
                    $autoStartItems += $line
                    if ($v -match '(?i)ollama\s*app\.exe') {
                        $trayAutoStart += $line
                    } else {
                        $ownAutoStart += $line
                    }
                }
            }
        } catch { }
    }
    if ($trayAutoStart.Count -gt 0) {
        Write-Bad '有【官方桌面托盘 App】的开机自启项 —— 它会自己拉一个 server 抢 11434：'
        foreach ($a in $trayAutoStart) { Write-Host ('         ' + $a) -ForegroundColor Red }
        Write-Info '官方安装器会放两处：Startup 里的 Ollama.lnk + Run 键里的一项'
        Write-Info '你只需要 ollama serve（dsh 用它），托盘 App 可以彻底不要'
    } else {
        Write-Ok '没有【官方桌面托盘 App】的开机自启项（Startup 的 Ollama.lnk / Run 键都没有）'
    }
    if ($ownAutoStart.Count -gt 0) {
        Write-Info '你自己写的自启（正常，保持不动）：'
        foreach ($a in $ownAutoStart) { Write-Host ('         ' + $a) -ForegroundColor DarkGray }
    }

    # --- 有没有已经下载好、随时会被装上的更新包 ---
    $staged = @()
    if ($stageDir -and (Test-Path -LiteralPath $stageDir)) {
        try {
            $staged = @(Get-ChildItem -LiteralPath $stageDir -Recurse -File -ErrorAction SilentlyContinue |
                        Where-Object { $_.Extension -match '(?i)^[.]exe$' })
        } catch { }
    }
    if ($staged.Count -gt 0) {
        Write-Bad ('已经下载好、正等着被装上的更新包 ' + $staged.Count + ' 个：')
        foreach ($f in $staged) {
            $mb = [math]::Round($f.Length / 1048576, 1)
            Write-Host ('         ' + $mb.ToString().PadLeft(8) + ' MB   ' + $f.LastWriteTime.ToString('yyyy-MM-dd HH:mm') + '   ' + $f.FullName) -ForegroundColor White
        }
        Write-Info '这些包一旦 Ollama 启动就会用 /VERYSILENT 静默装上去（源码 app/updater/updater_windows.go）'
        Set-Result '1' 'FAIL' ('有 ' + $staged.Count + ' 个更新包已经暂存')
    }

    # --- 上次升级留下的标记文件 ---
    if ($marker -and (Test-Path -LiteralPath $marker)) {
        Write-Warn2 ('有上次升级留下的标记文件（说明最近确实升级过一次）：' + $marker)
    }

    # --- 升级日志 ---
    if ($upgLog -and (Test-Path -LiteralPath $upgLog)) {
        try {
            $li = Get-Item -LiteralPath $upgLog
            Write-Info ('最近一次升级日志时间：' + $li.LastWriteTime.ToString('yyyy-MM-dd HH:mm'))
        } catch { }
    }

    # --- 读 auto_update_enabled ---
    $autoUpd = $null
    $autoState = 'unknown'
    if ($dbPath -and (Test-Path -LiteralPath $dbPath)) {
        $js = Get-NodeHelper
        if (-not $js) {
            Write-Warn2 '没地方放临时 js（%TEMP% 不可用），这一项没测成'
            $autoState = 'unknown'
        } else {
            $r = Invoke-NodeJson -JsFile $js -NodeArgs @($dbPath, 'read')
            if (-not $r.Ok) {
                Write-Warn2 ('读 Ollama 设置失败：' + $r.Err)
                $autoState = 'unknown'
            } else {
                if (-not $r.Json.ok) {
                    $e = [string]$r.Json.error
                    if ($e -match 'no such column|has no column|SyntaxError') {
                        Write-Info '这个版本的 Ollama 还没有「自动下载更新」这个开关（字段不存在）'
                        $autoState = 'absent'
                    } elseif ($e -match 'NO_SETTINGS_ROW') {
                        Write-Info 'Ollama 的设置表里还没有这一行数据（桌面应用可能从没运行过）'
                        $autoState = 'absent'
                    } else {
                        Write-Warn2 ('读 Ollama 设置失败：' + $e)
                        $autoState = 'unknown'
                    }
                } else {
                    $autoUpd = [int]$r.Json.value
                    if ($autoUpd -eq 1) {
                        Write-Bad 'Ollama 的「自动下载更新」是【开】的 —— 它每小时查一次，有新版本会在下次启动时静默装上'
                        $autoState = 'on'
                    } else {
                        Write-Ok 'Ollama 的「自动下载更新」是【关】的 —— 有新版本只会弹通知，等你点「Restart to update」'
                        $autoState = 'off'
                    }
                }
            }
        }
    } else {
        Write-Info '没有 db.sqlite —— 说明 Ollama 的桌面应用在这台机器上从没运行过'
        $autoState = 'absent'
    }

    # --- 应用 / 撤销 ---
    if ($Apply -or $Undo) {
        if (-not $dbPath -or -not (Test-Path -LiteralPath $dbPath)) {
            Write-Bad '没有 db.sqlite，没什么可改的（桌面应用都没装/没跑过）'
        } else {
            $want = '0'
            $verb = '关闭'
            if ($Undo) { $want = '1'; $verb = '恢复开启' }
            $js = Get-NodeHelper
            if (-not $js) {
                Write-Bad '没法写临时 js，操作取消'
            } else {
                $r2 = Invoke-NodeJson -JsFile $js -NodeArgs @($dbPath, 'write', $want)
                if (-not $r2.Ok) {
                    Write-Bad ('写入失败：' + $r2.Err)
                } elseif (-not $r2.Json.ok) {
                    Write-Bad ('写入失败：' + [string]$r2.Json.error)
                } else {
                    $nowVal = [int]$r2.Json.value
                    if ($nowVal -eq [int]$want) {
                        Write-Ok ('已经把 auto_update_enabled 写成 ' + $nowVal + '（' + $verb + '成功）')
                        Write-Info '改完要【完全退出并重开】Ollama 桌面应用才生效（它启动时会把设置读进内存）'
                        Set-Result '1' 'OK' ('自动更新开关已' + $verb)
                    } else {
                        Write-Bad ('写进去了但回读不一致：期望 ' + $want + '，实际 ' + $nowVal)
                        Set-Result '1' '?' '写完回读不一致'
                    }
                }
            }
        }
    }

    # --- 通道 4 的最终判定 ---
    if (-not $cmdReadOk) {
        Write-Warn2 '这一条【没测成】：读不到进程命令行'
        Set-Result '1' '?' '读不到进程命令行'
    } elseif (-not $trayInstalled) {
        if ($staged.Count -gt 0) {
            Write-Bad '这一条【成立】：更新包已经下好了，就躺在磁盘上等着被装 —— 建议直接删掉'
            Set-Result '1' 'FAIL' '更新包已暂存'
        } else {
            Write-Ok '这一条【不成立】：你没装 Ollama 桌面托盘应用（只有推理服务器），桌面应用才是会自更新的那个'
            Set-Result '1' 'OK' '没装桌面托盘应用，通道不成立'
        }
    } elseif (-not $trayRunning) {
        if ($autoState -eq 'on') {
            Write-Warn2 '这一条【半成立】：托盘应用装了但现在没跑，可它的「自动下载更新」是开着的 —— 你哪天手动打开它就会开始自动更新'
            Set-Result '1' 'WARN' '托盘应用没跑，但开关是开的'
        } elseif ($trayAutoStart.Count -gt 0) {
            Write-Warn2 '这一条【要留意】：托盘应用现在没跑，但【开机自启里有它】—— 下次开机它就起来了'
            Write-Info '它起来会拉一个 server，和你的 ollama serve 抢 11434（日志暴涨就是它干的）'
            Write-Info '好在「自动下载更新」已经关着，它不会静默升级'
            Set-Result '1' 'WARN' '托盘应用有开机自启（但自动更新已关）'
        } else {
            Write-Ok '这一条【不成立】：桌面托盘应用装了但没跑、没有开机自启，且「自动下载更新」已关'
            Write-Info '就算你手动打开它，也只会弹个通知，等你点「Restart to update」才装'
            Set-Result '1' 'OK' '托盘应用没跑 + 无自启 + 自动更新已关'
        }
    } else {
        Write-Warn2 '这一条【成立】：Ollama 桌面托盘应用正在后台跑，它自己每小时查一次更新'
        if ($serverByTray) {
            Write-Info '而且：有个 server 是被桌面托盘 App 拉起来的 —— 它可能和你的 ollama serve 抢 11434'
            Write-Info '跑 diag-ollama-port-conflict.ps1 看是不是有两个实例在抢端口'
        }
        if ($autoState -eq 'on') {
            Set-Result '1' 'FAIL' '托盘应用在跑 + 自动更新开着 = 会静默升级'
        } else {
            Write-Ok '自动下载更新已关 —— 最多弹个通知，等你点才装'
            Set-Result '1' 'OK' '托盘应用在跑，但自动更新已关'
        }
    }

    if ($staged.Count -gt 0) {
        Write-Host ''
        Write-Info '要清掉那些已下载的更新包：关掉 Ollama 桌面应用后，删掉这个目录即可'
        Write-Info ('    ' + $stageDir)
    }
}

# ===========================================================================
# 通道 1：联想应用商店
# ===========================================================================
Write-Head '通道 1  联想应用商店'

$storeProc = @()
try {
    $storeProc = @(Get-Process -ErrorAction SilentlyContinue |
                   Where-Object { $_.ProcessName -match '(?i)(lstore|lenovo|devicecenter|appstore)' })
} catch { }

$storeSvc = @()
try {
    $storeSvc = @(Get-Service -ErrorAction SilentlyContinue |
                  Where-Object { $_.Name -match '(?i)(lstore|lenovo|devicecenter|imcontroller)' })
} catch { }

if ($storeProc.Count -gt 0) {
    Write-Info ('联想商店相关进程 ' + $storeProc.Count + ' 个在跑：')
    foreach ($p in $storeProc) {
        Write-Host ('         ' + $p.ProcessName + '  (PID ' + $p.Id + ')') -ForegroundColor White
    }
} else {
    Write-Info '当前没有联想商店相关进程在跑'
}
if ($storeSvc.Count -gt 0) {
    Write-Info ('联想相关 Windows 服务 ' + $storeSvc.Count + ' 个：')
    foreach ($s in $storeSvc) {
        Write-Host ('         ' + $s.Name + '  状态=' + $s.Status + '  启动=' + $s.StartType) -ForegroundColor White
    }
}

# 商店缓存里有没有 Ollama 的包
$storeCaches = @()
$pd = $env:ProgramData
if ($pd) {
    $storeCaches += (Join-Safe $pd 'Lenovo\devicecenter\LStoreSoftsCache')
    $storeCaches += (Join-Safe $pd 'Lenovo')
}
# 联想商店 FAQ 写的默认下载路径：C:\Users\[用户名]\Downloads\LenovoAppStore
$upHome = $env:USERPROFILE
if ($upHome) {
    $storeCaches += (Join-Path (Join-Path $upHome 'Downloads') 'LenovoAppStore')
    $storeCaches += (Join-Path $upHome 'Downloads')
}
$storeCaches = @($storeCaches | Where-Object { $_ -and (Test-Path -LiteralPath $_) } | Select-Object -Unique)

$storePkgs = @()
foreach ($c in $storeCaches) {
    try {
        $hits = @(Get-ChildItem -LiteralPath $c -Recurse -File -ErrorAction SilentlyContinue |
                  Where-Object { $_.Name -match '(?i)ollama' })
        foreach ($h in $hits) { $storePkgs += $h }
    } catch { }
}

if ($storePkgs.Count -gt 0) {
    Write-Bad ('联想商店那边还挂着 ' + $storePkgs.Count + ' 个 Ollama 相关文件：')
    $total = 0
    foreach ($f in $storePkgs) {
        $mb = [math]::Round($f.Length / 1048576, 1)
        $total += $f.Length
        Write-Host ('         ' + $mb.ToString().PadLeft(8) + ' MB   ' + $f.LastWriteTime.ToString('yyyy-MM-dd HH:mm') + '   ' + $f.FullName) -ForegroundColor White
    }
    Write-Host ''
    Write-Info ('合计 ' + [math]::Round($total / 1048576, 1) + ' MB')
    Write-Info '清掉用这个（默认只读，加 -Delete 才真删）：'
    Write-Info '    powershell -ExecutionPolicy Bypass -File .\clear-store-pending.ps1 -Delete'
    Set-Result '2' 'WARN' ('商店缓存里还有 ' + $storePkgs.Count + ' 个 Ollama 文件')
} else {
    Write-Ok '联想商店的缓存目录里没找到 Ollama 的文件'
    Set-Result '2' 'OK' '商店缓存里没有 Ollama 残留'
}

Write-Host ''
Write-Done '通道 1 你要手动做的（在联想应用商店窗口里点，脚本替你点不了）：'
Write-Info '1) 左侧「软件升级」-> 找到 Ollama -> 鼠标移上去点【忽略】   <= 先做这步'
Write-Info '2) 再点【已忽略软件】-> Ollama -> 找【忽略所有版本】(有这个选项)'
Write-Info '   为什么要第 2 步：只忽略「0.40.20」是【临时的】。'
Write-Info '   联想 FAQ 原文：「忽略后…待下次软件有新版本后才会显示」'
Write-Info '   也就是说 0.40.21 一出来，它又会重新出现在升级列表里。'
Write-Info '   「忽略所有版本」才是永久的（FAQ 升级类 Q3 有这个操作）。'
Write-Info '3) 设置中心 -> 下载任务管理器 -> 把那个 86% 的任务【取消】掉'
Write-Info '4) 设置中心 -> 下载路径 -> 打开 -> 把已下的包删掉'
Write-Info '5) 设置中心 -> 关闭「开启升级弹窗」'
Write-Info ''
Write-Info '顺带一提：联想商店官方 FAQ 自己写着「应用商店是不会自动下载安装软件的」，'
Write-Info '所以当初那个 0.40.20 更可能是【联想电脑管家】推的 —— 通道 2 才是主犯。'

# ===========================================================================
# 通道 2：联想电脑管家
# ===========================================================================
Write-Head '通道 2  联想电脑管家'

$mgrProc = @()
try {
    $mgrProc = @(Get-Process -ErrorAction SilentlyContinue |
                 Where-Object { $_.ProcessName -match '(?i)(lenovo|lsf|pcmanager|pcman)' })
} catch { }

$mgrInstalled = $false
$mgrPaths = @()
$lad2 = $env:LOCALAPPDATA
$pf2 = $env:ProgramFiles
if ($pf2) { $mgrPaths += (Join-Safe $pf2 'Lenovo') }
if ($lad2) { $mgrPaths += (Join-Safe $lad2 'Lenovo') }
foreach ($p in $mgrPaths) {
    if (-not $p -or -not (Test-Path -LiteralPath $p)) { continue }
    try {
        $d = @(Get-ChildItem -LiteralPath $p -Directory -ErrorAction SilentlyContinue |
               Where-Object { $_.Name -match '(?i)(pcmanager|pcman|lsf|安全|管家)' })
        foreach ($x in $d) { $mgrInstalled = $true }
    } catch { }
}

if ($mgrInstalled -or $mgrProc.Count -gt 0) {
    Write-Warn2 '联想电脑管家装了（或正在跑）'
    Write-Info '它的「发现新版本时」开关【只存在于图形界面】，没有公开的配置接口或注册表键'
    Write-Info '所以脚本【测不出这一条关没关】—— 只能你在界面里确认'
    Write-Info '（注意：管家在 ≠ 通道开着。联想官方说管家升级是弹窗提示的）'
    Set-Result '3' '?' '管家在，开关状态读不到，需在界面确认'
} else {
    Write-Ok '没发现联想电脑管家，这条通道不成立'
    Set-Result '3' 'OK' '没发现联想电脑管家'
}

Write-Host ''
Write-Done '通道 2 你要手动做的（在联想电脑管家窗口里点）：'
Write-Info '（联想商店官方说它自己不会自动下载，所以这条才是当初推 0.40.20 的主犯）'
Write-Info '1) 右上角三条线 -> 设置中心 -> 左侧「发现新版本时」'
Write-Info '2) 右边选「提醒我，由我决定是否升级」  ← 选这个，不要选「关闭更新」'
Write-Info '3) 顺带在设置中心里检查「极速模式」那栏有没有「关闭更新」'
Write-Info '（这样还能收到提醒，只是不会在你不知情的时候自己装上）'

# ===========================================================================
# 通道 3：Lenovo Vantage
# ===========================================================================
Write-Head '通道 3  Lenovo Vantage'

$vantageInstalled = $false
$vantageHow = ''
$vantageQueryOk = $true
$appxCmd = Get-Command 'Get-AppxPackage' -ErrorAction SilentlyContinue
if ($appxCmd) {
    try {
        $pkgs = @(Get-AppxPackage -ErrorAction Stop |
                  Where-Object { $_.Name -match '(?i)vantage|lenovo' })
        if ($pkgs.Count -gt 0) {
            $vantageInstalled = $true
            $vantageHow = 'Microsoft Store 应用包'
            foreach ($pk in $pkgs) {
                Write-Info ('  ' + $pk.Name + '  ' + $pk.Version)
            }
        }
    } catch {
        $vantageQueryOk = $false
        Write-Warn2 ('读 Appx 包列表失败：' + $_.Exception.Message)
    }
} else {
    $vantageQueryOk = $false
    Write-Warn2 '这台机器上没有 Get-AppxPackage，Store 应用包的判断没测成'
}
if (-not $vantageInstalled) {
    try {
        $vs = @(Get-Service -ErrorAction Stop |
                Where-Object { $_.Name -match '(?i)(vantage|imcontroller)' })
        if ($vs.Count -gt 0) {
            $vantageInstalled = $true
            $vantageHow = 'Windows 服务'
            foreach ($s in $vs) {
                Write-Info ('  ' + $s.Name + '  状态=' + $s.Status + '  启动=' + $s.StartType)
            }
        }
    } catch {
        $vantageQueryOk = $false
        Write-Warn2 ('读 Windows 服务列表失败：' + $_.Exception.Message)
    }
}

$policyRoot = 'HKLM:\SOFTWARE\Policies\Lenovo'
$policySeen = $false
$policyAutoUpdateOff = $false
if (Test-Path -LiteralPath $policyRoot) {
    Write-Info '注册表策略目录（联想官方文档里关自动更新用的位置）：'
    try {
        $subs = @(Get-ChildItem -LiteralPath $policyRoot -ErrorAction Stop)
        foreach ($s in $subs) {
            $policySeen = $true
            Write-Host ('         ' + $s.PSChildName) -ForegroundColor White
            try {
                $props = Get-ItemProperty -LiteralPath $s.PSPath -ErrorAction Stop
                foreach ($n in @($props.PSObject.Properties.Name)) {
                    if ($n -like '*Auto*' -or $n -like '*Update*') {
                        Write-Info ('           ' + $n + ' = ' + $props.$n)
                        if ($n -eq 'AutoUpdateEnabled') {
                            try { if ([int]$props.$n -eq 0) { $policyAutoUpdateOff = $true } } catch { }
                        }
                    }
                }
            } catch { }
        }
    } catch {
        Write-Warn2 ('读策略目录失败：' + $_.Exception.Message)
    }
}

if ($vantageInstalled) {
    Write-Warn2 ('Lenovo Vantage 装了（' + $vantageHow + '）')
    if ($policyAutoUpdateOff) {
        Write-Ok '但官方策略键 AutoUpdateEnabled=0 存在 —— 它的系统更新已经被关掉了'
        Set-Result '4' 'OK' 'Vantage 在，但系统更新已按官方策略关掉'
    } else {
        Write-Info 'Vantage 的【系统更新】默认是开的（联想官方文档：每周自动扫描安装 BIOS/固件/驱动）'
        Write-Info '但它推的是【驱动固件】，不是第三方应用 —— 它能不能推 Ollama，【没有证据】'
        Write-Info '要堵这一条，请用 Vantage 界面里的「系统更新」开关（比写注册表更好撤销）'
        Set-Result '4' 'WARN' 'Vantage 在，系统更新默认开着（推驱动固件；推 Ollama 无证据）'
    }
} elseif (-not $vantageQueryOk) {
    Write-Warn2 '这一条【没测成】：读不到应用包/服务列表，不能断定 Vantage 没装'
    Set-Result '4' '?' '读不到 Appx/服务列表'
} else {
    Write-Ok '没发现 Lenovo Vantage，这条通道不成立'
    if ($policySeen) {
        Write-Info '（注册表里已经有联想的策略键，说明之前被人设过，但 Vantage 本身没装）'
    }
    Set-Result '4' 'OK' '没装 Vantage'
}

Write-Host ''
Write-Done '通道 3 你要手动做的（可选，见下面的风险提示）：'
Write-Info '联想官方文档给的开关（管理员 PowerShell，管理员身份运行）：'
Write-Info '    reg add "HKLM\SOFTWARE\Policies\Lenovo\Commercial Vantage" /v AutoUpdateEnabled /t REG_DWORD /d 0 /f'
Write-Info '撤销（把值删掉就恢复默认）：'
Write-Info '    reg delete "HKLM\SOFTWARE\Policies\Lenovo\Commercial Vantage" /v AutoUpdateEnabled /f'
Write-Host ''
Write-Warn2 '⚠ 先想清楚再动：这个开关会【连系统更新、驱动、固件一起关掉】'
Write-Info '对你这台 Intel Arc 130T 核显的机器，显卡驱动更新反而可能弄坏 GPU 加速'
Write-Info '（你现在 100% GPU 的好状态是驱动 32.0.101.8243 撑起来的）'
Write-Info '所以建议：先用通道 1 / 2（商店 + 管家）挡住，这条先留着别动'
Write-Info '真要关，Vantage 的图形界面里也有「系统更新」开关，优先用界面上的'

# ===========================================================================
# 汇总
# ===========================================================================
Write-Head '汇总'

foreach ($row in $script:Rows) {
    $line = '  '
    if ($row.Status -eq 'OK')        { $line += '[OK]   ' }
    elseif ($row.Status -eq 'WARN')  { $line += '[!]    ' }
    elseif ($row.Status -eq 'FAIL')  { $line += '[X]    ' }
    else                             { $line += '[?]    ' }
    $line += (Pad-Display $row.Name 26)
    $line += (Pad-Display $row.Status 6)
    $line += $row.Msg
    Write-Host $line
}

$bad = 0
foreach ($row in $script:Rows) {
    if ($row.Status -eq 'FAIL' -or $row.Status -eq 'WARN') { $bad++ }
}
$unknown = 0
foreach ($row in $script:Rows) {
    if ($row.Status -eq '?') { $unknown++ }
}

Write-Host ''
if ($bad -eq 0 -and $unknown -eq 0) {
    Write-Ok '4 条通道全部不成立或已被关掉 —— 不用再担心自动升级'
} else {
    Write-Host ('有 ' + $bad + ' 条通道还开着，' + $unknown + ' 条没测成') -ForegroundColor Yellow
    if ($unknown -gt 0) {
        Write-Info '「没测成」= 脚本读不到，不等于「没问题」，别当成安全'
    }
}

Write-Host ''
Write-Info '这个脚本【没有】替你锁死任何联想软件的功能。'
Write-Info '它只做两件事：告诉你哪几条路还开着、精确到该点哪个按钮。'
Write-Info '真正动手的只有 -Apply / -Undo，那两个只碰 Ollama 自己的一个字段，随时能撤销。'

# 清理临时 js
if ($script:JsFile -and (Test-Path -LiteralPath $script:JsFile)) {
    try { Remove-Item -LiteralPath $script:JsFile -Force -ErrorAction SilentlyContinue } catch { }
}

if ($script:JsFile) { $script:JsFile = $null }
