[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$OutputEncoding = [System.Text.Encoding]::UTF8

# check-github-access.ps1  --  测你到底能不能到达 GitHub
#
# 这个脚本解决什么问题
# ------------------
#   GitHub 网页上的 "Error / Something went wrong!" 是一张通用错误页，
#   不带任何原因信息。但它几乎只在一类情况下出现：
#
#     表单填错(重名 / 名字非法 / 邮箱没验证)
#         -> GitHub 会给**具体的**可读提示，而不是这种通用页
#     网络被拦 / 风控拦截 / 线路太慢 / GitHub 自己故障
#         -> 就是这种什么都不说的通用页
#
#   本脚本同时测三件事：
#     1. 能不能到达(可达性)
#     2. 有多快(耗时)          <- **慢和不通是两回事，都算网络问题**
#     3. 是不是 GitHub 自己挂了(官方状态页)
#
# 三个必须知道的技术细节
# ----------------------
#   1. 每个地址最多重试 2 遍。线路会抽风，单次失败不能当结论。
#   2. **.NET 的 HttpWebRequest 会自动重试被重置的连接**，
#      所以「第一次失败」常常在 PowerShell 层根本看不见。
#      唯一能察觉的线索是**耗时异常长**——这也是本脚本把耗时算进结论的原因。
#   3. PS 5.1 的 Invoke-WebRequest -TimeoutSec **管不住 DNS 解析阶段**，
#      所以本脚本单独测一次 DNS 耗时，把慢在哪一段说清楚。
#
# 只读，不改任何东西。

$ErrorActionPreference = 'Continue'

# 超过这个毫秒数就算「慢」——网页前端等这么久就会甩通用错误页
$SlowMs = 5000

# ---------------------------------------------------------------------------
# 把异常翻译成人话
# ---------------------------------------------------------------------------
function Get-FailDetail {
    param([System.Exception]$Ex)

    $msg = [string]$Ex.Message
    if ($msg.Length -gt 58) { $msg = $msg.Substring(0, 58) + '...' }

    # PS 5.1 的 TLS 错误是 WebException
    if ($Ex -is [System.Net.WebException]) {
        switch ($Ex.Status) {
            'TrustFailure'          { return '证书不受信任 (中间人代理 / 杀毒软件 HTTPS 扫描)' }
            'Timeout'               { return '超时 (连不上或被丢包)' }
            'NameResolutionFailure' { return '域名解析失败 (DNS 不通)' }
            'ConnectFailure'        { return '连接被拒绝或重置 (被拦 / 防火墙 / 代理)' }
            'SecureChannelFailure'  { return 'TLS 握手失败 (代理拦截或线路问题)' }
            default                 { return ('网络错误: ' + $msg) }
        }
    }

    # pwsh 7 / .NET Core 的 TLS 错误换了个类型。
    # 这里必须用**类型名的字符串**比较，不能用 -is 加方括号类型名：
    # 那个类型在 Windows PowerShell 5.1 里解析不出来 (System.Net.Http 程序集默认不加载)，
    # 一旦写上去，5.1 上会直接抛 InvalidOperationException，连后面的逻辑都跑不到。
    $typeName = [string]$Ex.GetType().FullName
    if ($typeName -eq 'System.Net.HttpRequestException') {
        return 'HTTPS/TLS 握手失败 (证书被拦 / 代理拦截 / 线路问题)'
    }

    return $msg
}

# ---------------------------------------------------------------------------
# 测一个地址，最多重试 2 遍；记录每一次的耗时
# ---------------------------------------------------------------------------
function Test-Url {
    param([string]$Url)

    $tries = @()
    for ($i = 1; $i -le 2; $i++) {
        $sw = [System.Diagnostics.Stopwatch]::StartNew()
        try {
            $resp = Invoke-WebRequest -Uri $Url -UseBasicParsing -TimeoutSec 20 -Headers @{ 'User-Agent' = 'dsh-toolkit-check' }
            $sw.Stop()
            $tries += [pscustomobject]@{
                No     = $i
                Ok     = $true
                Ms     = [int]$sw.ElapsedMilliseconds
                Detail = ('HTTP ' + [string]$resp.StatusCode)
            }
            $sum = 0
            foreach ($t in $tries) { $sum = $sum + $t.Ms }
            return [pscustomobject]@{
                Ok       = $true
                Detail   = ('HTTP ' + [string]$resp.StatusCode)
                Ms       = $sum
                Tries    = $tries
                Unstable = ($tries.Count -gt 1)
            }
        }
        catch {
            $sw.Stop()
            $d = Get-FailDetail $_.Exception
            $tries += [pscustomobject]@{
                No     = $i
                Ok     = $false
                Ms     = [int]$sw.ElapsedMilliseconds
                Detail = $d
            }
            Start-Sleep -Milliseconds 800
        }
    }

    $sum = 0
    foreach ($t in $tries) { $sum = $sum + $t.Ms }
    $last = $tries[$tries.Count - 1]
    return [pscustomobject]@{
        Ok       = $false
        Detail   = $last.Detail
        Ms       = $sum
        Tries    = $tries
        Unstable = $false
    }
}

$targets = @(
    @{ name = '网页版总入口'; url = 'https://github.com';                           need = '拖拽上传 / 建库' },
    @{ name = '建库页';       url = 'https://github.com/new';                       need = '网页建库' },
    @{ name = 'token 页面';   url = 'https://github.com/settings/tokens/new';       need = '拿 token 走脚本' },
    @{ name = 'API 端点';     url = 'https://api.github.com/rate_limit';            need = 'upload-to-github.mjs' },
    @{ name = 'GitHub 状态';   url = 'https://www.githubstatus.com/api/v2/status.json'; need = '判断是不是 GitHub 自己挂了' }
)

Write-Output ''
Write-Output '=== GitHub 连通性检测 ==='
Write-Output ''

$results = @()
foreach ($t in $targets) {
    $r = Test-Url -Url $t.url

    $flag = 'FAIL'
    if ($r.Ok) { $flag = 'OK' }

    $mark = ''
    if ($r.Ok -and $r.Ms -gt $SlowMs) { $mark = '  [慢]' }

    $line = '  [' + $flag.PadRight(4) + '] ' + $t.name.PadRight(13) + $r.Detail.PadRight(42) + ([string]$r.Ms).PadLeft(7) + ' ms' + $mark
    Write-Output $line

    # 把每一次尝试都摊开, 这样「到底试了几遍」一目了然
    foreach ($tr in $r.Tries) {
        $tflag = 'x'
        if ($tr.Ok) { $tflag = 'o' }
        Write-Output ('           试 ' + [string]$tr.No + ': ' + $tflag + ' ' + $tr.Detail + '  (' + [string]$tr.Ms + ' ms)')
    }

    $results += [pscustomobject]@{
        Name = $t.name
        Url  = $t.url
        Need = $t.need
        Ok   = $r.Ok
        Ms   = $r.Ms
        Detail = $r.Detail
        Tries = $r.Tries
        Slow  = ($r.Ok -and $r.Ms -gt $SlowMs)
    }
}

Write-Output ''
Write-Output '=== 代理与 DNS ==='

$proxyText = '读不到 (不影响判断)'
try {
    $ie = Get-ItemProperty -Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings' -ErrorAction Stop
    if ([bool]$ie.ProxyEnable -and [string]$ie.ProxyServer -ne '') {
        $proxyText = '已开启 -> ' + [string]$ie.ProxyServer
    }
    elseif ([bool]$ie.ProxyEnable) {
        $proxyText = '开关开着但地址为空 (可能有 PAC 脚本, 不影响判断)'
    }
    else {
        $proxyText = '未开启'
    }
}
catch {
    # 注册表读不到就换 .NET 的系统代理, 这条在部分环境更准
    try {
        $wp = [System.Net.WebRequest]::GetSystemWebProxy()
        $puri = [string]$wp.GetProxy([uri]'https://github.com').AbsoluteUri
        if ($puri -ne '' -and $puri -ne 'https://github.com/') {
            $proxyText = '已开启 -> ' + $puri
        }
        else {
            $proxyText = '未开启 (注册表读不到, 但 .NET 也没发现代理)'
        }
    }
    catch {
        $proxyText = '读不到 (不影响判断)'
    }
}
Write-Output ('  系统代理 : ' + $proxyText)

$dnsMs = 0
$dnsText = '解析失败'
try {
    $sw2 = [System.Diagnostics.Stopwatch]::StartNew()
    $dns = [System.Net.Dns]::GetHostAddresses('github.com')
    $sw2.Stop()
    $dnsMs = [int]$sw2.ElapsedMilliseconds
    $dnsText = '正常 -> ' + [string]$dns[0]
}
catch {
    $dnsText = '失败 -> ' + $_.Exception.Message
}
Write-Output ('  DNS 解析 : ' + $dnsText + '  (' + [string]$dnsMs + ' ms)')

# ---------------------------------------------------------------------------
# 结论
# ---------------------------------------------------------------------------
$web = ($results | Where-Object { $_.Name -eq '网页版总入口' })
$api = ($results | Where-Object { $_.Name -eq 'API 端点' })
$tok = ($results | Where-Object { $_.Name -eq 'token 页面' })
$sta = ($results | Where-Object { $_.Name -eq 'GitHub 状态' })

$slow = @($results | Where-Object { $_.Slow })
$failed = @($results | Where-Object { -not $_.Ok })

Write-Output ''
Write-Output '=== 结论 ==='
Write-Output ''

$ghDown = $false
if ($sta.Ok) {
    try {
        $st = Invoke-RestMethod -Uri $sta.Url -TimeoutSec 20 -Headers @{ 'User-Agent' = 'dsh-toolkit-check' }
        $ind = [string]$st.status.indicator
        $desc = [string]$st.status.description
        Write-Output ('  GitHub 官方状态 : ' + $ind + ' - ' + $desc)
        if ($ind -ne 'none') {
            $ghDown = $true
            Write-Output '  => 是 GitHub 官方服务故障, 不是你的问题. 等它恢复再试.'
        }
    }
    catch {
        Write-Output '  GitHub 官方状态 : 读不到内容 (不影响主判断)'
    }
}
else {
    Write-Output '  GitHub 官方状态 : 状态页也连不上 -- 这本身就是一条线索'
}

if (-not $ghDown) {
    if ($failed.Count -eq $results.Count) {
        Write-Output '  => 网页和 API 都不通. 这是网络层的问题, 先解决网络, 其他都是白搭.'
        Write-Output '  => 依次试: 手机热点 -> 关掉代理 -> 换 DNS (223.5.5.5 / 119.29.29.29)'
    }
    elseif ($failed.Count -gt 0) {
        Write-Output ('  => 有 ' + [string]$failed.Count + ' 个地址不通, ' + [string]($results.Count - $failed.Count) + ' 个通. 部分被拦.')
        Write-Output '  => 优先用通的那个: 走 API 路线只依赖 API 端点.'
    }
    elseif ($slow.Count -gt 0) {
        Write-Output ('  => 都能通, 但有 ' + [string]$slow.Count + ' 个地址慢(超过 ' + [string]$SlowMs + ' 毫秒).')
        Write-Output '  => **这同样算网络问题.** GitHub 网页前端等不到响应就会甩一张'
        Write-Output '     "Something went wrong!" 的通用错误页 -- 很可能就是你遇到的那个.'
        Write-Output '  => 走 API 路线: 它自己管超时和重试, 慢一点也能跑完.'
    }
    else {
        Write-Output '  => 全部秒通. 不是网络问题, 是账号或表单层面.'
        Write-Output '  => 走 API 路线 (upload-to-github.mjs), 它不经过网页表单, 碰不到那个错.'
    }
}

if ($slow.Count -gt 0 -and $web.Ok -and $web.Ms -gt 10000) {
    Write-Output ''
    Write-Output ('  注意: 网页版总入口花了 ' + [string]([math]::Round($web.Ms / 1000.0, 1)) + ' 秒.')
    Write-Output '  .NET 会在连接被重置时**自动重试一次**, PowerShell 层看不见那次失败,'
    Write-Output '  所以上面只显示「试 1」是正常的. 慢就慢在重试 + 线路抖动上.'
}

if ($dnsMs -gt 3000) {
    Write-Output ''
    Write-Output ('  注意: DNS 解析花了 ' + [string]([math]::Round($dnsMs / 1000.0, 1)) + ' 秒.')
    Write-Output '  PS 5.1 的 Invoke-WebRequest -TimeoutSec **管不住 DNS 解析**,'
    Write-Output '  所以 DNS 慢会直接算进总耗时里. 换 DNS (223.5.5.5 / 119.29.29.29) 能立竿见影.'
}

if (-not $tok.Ok) {
    Write-Output ''
    Write-Output '  注意: token 页面目前不通.'
    Write-Output '  token 只需要在能打开 GitHub 的网络里生成一次 (手机热点也行),'
    Write-Output '  拿到之后回到这台机器用 $env:GITHUB_TOKEN 用即可.'
}

Write-Output ''
Write-Output '(本脚本只做只读检测, 没有修改任何东西)'
Write-Output ''

exit 0
