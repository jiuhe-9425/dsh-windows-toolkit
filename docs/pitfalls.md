# 踩坑手册 · Windows 11（dsh / square-formation）

> 这份手册记录的是在 **Windows 11 26H2 + Windows PowerShell 5.1 + dsh 0.2.2-rc.5 + Ollama 0.40.18** 上
> 把 DeepSeek Harness 部署成「本地 8B 模型 + 长期记忆 + 后台常驻 + 防银狐加固」时**真实踩到**的坑。
>
> 2026-12 起，**square-formation（方阵变阵工作台）** 的启动器与发布流水线也并进这份手册。
> 它的 **H 组**条目全是「双击就能跑」的 Windows 启动器 / 打包分发这条线上的真坑，
> 与 DSH 共用同一批底层知识：**PS 5.1 的语言语义、cmd.exe 的解析规则、.NET 程序集的加载时机**。
>
> 2026-12 起，**AutoCAD 出图卡死**这类 Windows 打印问题也并进这份手册，编为 **I 组**。
> 主题是**第三方虚拟打印机**、**绘图设备列表**和**自动保存文件**。
>
> 每条统一给出：**现象 → 真因 → 解法 → 怎么自证**。
>
> 先说清楚一件事：**绝大多数不是 dsh 的 bug**，而是 **PowerShell 5.1 的语言语义** 和
> **Windows 的默认行为**。dsh 只是把它们放大了。
> 所以换一台机器、换一个 PowerShell 版本，这条手册大部分仍然适用。

## 目录

| 分组 | 条数 | 主题 |
|---|---|---|
| [A. PowerShell 语言语义坑](#a-powershell-语言语义坑) | 13 | 跟 dsh 无关，换台机器也会踩 |
| [B. 编码坑](#b-编码坑) | 5 | 中文用户名的重灾区 |
| [C. dsh 自身的坑](#c-dsh-自身的坑) | 8 | patch 语义 / preset / 工具挂载 |
| [D. Defender / ASR / SAC](#d-defender--asr--sac) | 7 | 安全加固 |
| [E. Ollama 与本地模型](#e-ollama-与本地模型) | 16 | 推理后端 |
| [F. 记忆库（MCP）](#f-记忆库mcp) | 4 | 跨会话长期记忆 |
| [G. 方法论](#g-方法论十条自检纪律) | 10 | 怎么不踩坑 |
| [H. Windows 启动器与打包分发](#h-windows-启动器与打包分发) | 13 | 双击就能跑的那种软件怎么写 |
| [I. Windows 打印与出图](#i-windows-打印与出图) | 4 | 虚拟打印机 / 绘图设备 / 自动保存 |

---

## A. PowerShell 语言语义坑

### A1. `+` 是**左操作数定类型**的

```powershell
"abc" + 1   # -> "abc1"     左边是 string，走连接
1 + "abc"   # -> 报错「无法将值"abc"转换为类型 System.Int32」
```

**凡是拼数字，一律用 `-f`**：

```powershell
Write-Warn2 ("{0} 条规则…" -f $missing.Count)   # 对
Write-Warn2 ($missing.Count + " 条规则…")        # 错，抛异常
```

> 排查提示：看到 `System.Int32` / 「输入字符串的格式不正确」→ 去找「数字在左边的 `+`」。

---

### A2. `[regex]::Replace` 的替换串有**自己的 `$` 语法**

.NET 替换串里：`$1`=组引用、`$'`=**匹配点之后的原文**、`$``=**之前的原文**、`$$`=字面 `$`。
PowerShell 风格的 `$($2.Length)` **在 .NET 里不存在**，会被原样吐出来：

```powershell
# 错：会把整个密钥打印出来
[regex]::Replace($t, $pat, '$1****($($2.Length)字符)$3')
# 对：MatchEvaluator 的返回值按字面处理
[regex]::Replace($t, $pat, { param($m) $m.Groups[1].Value + '****(' + $m.Groups[2].Value.Length + '字符)' + $m.Groups[3].Value })
```

**铁律：替换串可能含 `$` 时一律用 MatchEvaluator。** JS 的 `String.replace` 同理（`$&` / `$'`）。

> 这个坑**同一天栽了两次**：第一次是交付脚本里的**密钥泄露**（掩码码被原样打印），
> 第二次是写测试补丁时把 inline 脚本里的 `$Action` 当成组引用，**文件被撑成两倍**。

---

### A3. 数组**没有**实例方法 `.ToArray()`

`ArrayList` / `List<T>` 有；**`object[]` / `string[]` 没有**。
PowerShell 会退化成「成员枚举」，逐个元素去找那个方法，于是报出**完全误导**的错：

```
Method invocation failed because [System.String] does not contain a method named 'ToArray'
```

明明是**数组**缺方法，报错却说 **String** 缺方法。

成因链（每一环单独看都没问题）：

```
return ,$new.ToArray()      # 返回的是 object[]
   -> 下游 $lines.ToArray()  # 炸
```

**通用写法**：不要 `.ToArray()`，直接类型转换 —— 对 `ArrayList`/`string[]`/`List<T>` 都成立：

```powershell
[string[]]$x = $lines                        # 安全
Get-BlockEnd -Lines ([string[]]$lines) -Start $i -Indent $n
```

函数返回数组一律：`[string[]]$out = $new.ToArray(); return ,$out`。

---

### A4. 参数模式下 `+` **不是拼接**

```powershell
Write-Info 'abc' + $var
```

这里的 `+ $var` 是**多余的位置参数**，不是拼接：

- `Write-Info`（单参数函数）→ 只拿到 `'abc'`，**后面的被丢掉，而且不报错** →
  屏幕上会出现 `set-ollama-ctx.ps1 -ContextWindow `（**参数是空的**），
  用户一复制粘贴就是条**废命令**
- `Write-Host`（接受剩余参数）→ 打成 `abc + 32768`（多一个 `+`）

**通用写法**：要拼接就**加括号** `Write-Info ('abc' + $var)`。

> 另外：想捕获 `Write-Host` 的输出要用 `*>&1` —— `2>&1` **抓不到**。

**这个坑的实际规模（2026-12-04 一次扫出 23 处）**：

用正则 `Write-[A-Za-z0-9]+ +"[^"]*" *+` 全仓一扫，**13 个脚本里 23 处**中招。

**补一条自证案例（2026-12-05）**：写 `github-oneclick.ps1` 时又犯了 **2 处**，
是交付体检当场抓出来的 —— 靠眼睛真的看不出来，因为那两行**跑起来也「有输出」**，
只是输出的内容少了一半（后半截被当成多余的位置参数丢掉了）。

其中最要命的是**给用户直接复制的命令**，参数被吞了：

```powershell
Write-Info "调用： node memory-server.js --register --profile " + $Profile
# 屏幕上是： 调用： node memory-server.js --register --profile
# 用户复制过去 -> 参数没了
```

还有一批是**排障信息全丢**，让人没法自查：

| 吞掉的内容 | 后果 |
|---|---|
| `OLLAMA_MODELS = <路径>` | 看不到模型到底在哪 |
| `备份在 <文件名>` | 不知道去哪还原 |
| `没在 <provider> 块里找到 contextWindow` | 不知道查的是哪个 provider |
| `Level <n> 没能解决` | 不知道现在试到第几档 |
| `set OLLAMA_CONTEXT_LENGTH=<值>` | 命令缺参数值 |

**所以最后加了交付门禁**（`validate-delivery.mjs` 里的一条规则），
这种写法以后**进不了交付**：

```
[X] bad.ps1
      - 第 3 行 Write-Info "abc" + —— 参数模式下 "+ 变量" 是多余的位置参数，不是拼接。
        单参数函数会**静默丢掉**后面的内容（路径/端口/命令参数全丢），Write-Host 会多打一个 "+"。
        修法：把拼接整体套上括号。
```

> **教训**：这个坑**我自己写进新脚本里过**（写 `clear-store-pending.ps1` 时又犯了一次）。
> 写完不扫一遍、也没有门禁，就靠「我以为我加了括号」。
> **能给别人的工具，也要能抓住自己犯的错。**

---

### A5. `$ErrorActionPreference = 'Continue'` 是**静默失败制造机**

一个会抛异常的调用 + `Continue` = 脚本**报着错继续跑完**，还会照常打印 `[OK]`，
最后写回一份**半成品**配置。

实例：`Replace-Block` 静默失败 → 脚本照样打印 `[OK] 已就地更新 preset-standard`，
实际 preset 块**根本没写回**。因为 preset 本来就是好的，这个 bug 被藏了好几轮。

**铁律**：写文件的脚本用 `'Stop'` + `trap`，并且**写回前 + 写回后各做一次自检**，不过就 `exit 1`。

```powershell
$ErrorActionPreference = 'Stop'
trap {
    Write-Host ('出错：' + $_.Exception.Message)
    Write-Host ('位置：第 ' + $_.InvocationInfo.ScriptLineNumber + ' 行')
    exit 1
}
```

注意 `Stop` 会让**原生命令往 stderr 写一行**也变成终止错误（NativeCommandError）——
调外部命令时临时降回 `Continue`：

```powershell
$prev = $ErrorActionPreference; $ErrorActionPreference = 'Continue'
$out = & $someExe 2>&1 | Out-String
$ErrorActionPreference = $prev
```

---

### A6. 集合展开：函数返回数组要 `return ,$arr`

PowerShell 的管道会自动展开集合。函数想返回**数组本身**而不是它的元素，
必须用一元逗号包一层：`return ,$arr`。

不包的话，返回的是 `object[]`，调用方再 `.ToArray()` 就撞上 A3。

---

### A7. `Start-Job` 是**独立进程**

脚本块引用的外层变量全是 `$null` → 出现「管道元素中的 `$` 后面的表达式生成无效的对象」
这种看不懂的报错。

**解法**：用 `-ArgumentList` 显式传参，或在脚本块里自己重新解析依赖。
另外，后台作业的输出**别当成「命令失败」直接吞掉**——它经常是真相。

---

### A8. PowerShell 7+ 才有的语法在 5.1 上直接报错

禁用清单：`? :`、`??`、`?.`、`&&`/`||`、`-Parallel`、`-AsByteStream`、
`-AsHashtable`、`Join-String`、`Test-Json`、`$IsWindows`。

目标机通常只有 **Windows PowerShell 5.1**，写脚本前先按这份清单自查。

---

### A9. `Set-Content -Encoding UTF8` **会写 BOM**（PS 5.1）

同一参数，PS 5.1 写 BOM、pwsh 7 默认不写 —— **两台机器行为不同**。

- 目标文件由 JS/Python 侧解析（YAML/JSON）→ 用
  `[System.IO.File]::WriteAllText($f, $text, (New-Object System.Text.UTF8Encoding($false)))`
- 交付给用户的 `.ps1` → 必须是 **UTF-8 with BOM 且只有一个 BOM**
  （PS 5.1 按 ANSI 936 读无 BOM 的文件会乱码）

### A10. 裸词回退成字符串是 **PS 5.1 独有**的 —— `= UTF8` 在 pwsh 7 上直接报错

A8 是「7 有的、5.1 没有」；这条是**反过来的**：**5.1 有的、7 没有**。

社区脚本里满地都是这种写法：

```powershell
[Console]::OutputEncoding = UTF8
$OutputEncoding = UTF8
```

在 **Windows PowerShell 5.1** 上它能跑 —— 因为 5.1 会把右边这个「解析不出命令」的裸词
**回退成字符串**。**pwsh 7 取消了这个回退**，`UTF8` 被当成命令名，直接报：

```
The term 'UTF8' is not recognized as a name of a cmdlet, function, script file, or executable program.
```

**为什么这条特别危险**：它**语法完全合法**。
tree-sitter 绿、真 PowerShell 解析器绿、交付体检绿 —— **全都拦不住**，
只有真的执行才会炸。而目标机是 5.1（能跑），
开发者如果拿 pwsh 7 开发就踩、只用 5.1 测就**永远发现不了**。

**解法**：写全类型名，不要用裸词

```powershell
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$OutputEncoding = [System.Text.Encoding]::UTF8
```

**怎么自证**

```powershell
# 两个版本各跑一次，结果必须一致
powershell.exe -NoProfile -Command "[Console]::OutputEncoding = UTF8; 'ok'"
pwsh          -NoProfile -Command "[Console]::OutputEncoding = UTF8; 'ok'"
```

> 本仓库 48 个 `.ps1` **全部**用 `[System.Text.Encoding]::UTF8`，就是为了这一条。
> 写新的交付脚本时，**不要照抄网上那行**。

### A11. .NET 会**自动重试**被重置的连接 —— 你以为的「第一次失败」，PowerShell 层根本看不见

写网络诊断脚本时，一个很自然的想法是「手动重试，统计失败次数」。
但 .NET 的 `HttpWebRequest` **内部已经带了一次自动重试**：
连接被 reset、TLS 握手失败时，它会自己重发一次。

后果是：脚本里的 `try/catch` **根本没进过 catch**——
你会看到「试 1 就成功了」，但实际 .NET 已经悄悄重试过一次。

**更坑的是耗时**：这次重试加上线路抖动，真实耗时可能到 **20~30 秒**，
而脚本只看到「一次成功，耗时 28 秒」——
你以为网络没问题，其实它已经慢到网页前端会超时。

**解法**：不要靠「失败了几次」判断线路质量，要靠**耗时**

- 记录每次尝试的耗时，超过阈值（本项目取 5000 ms）就标「慢」
- 结论里必须把「慢」单独拎出来：**慢和不通都是网络问题**
- 想真正看见失败，就用 `HttpClient` 配 `HttpRequestMessage`（没有自动重试），
  或者用 `Test-NetConnection` 测端口（完全绕开 HTTP 层）

**怎么自证**

```powershell
# 本地起一个「第一次连接就断」的服务器，看客户端什么反应
node -e "require('http').createServer((q,s)=>{q.socket.destroy()}).listen(8899)"
# 然后用 Invoke-WebRequest 打它：catch 不会进，脚本看到的是「一次成功」
```

> 本仓库的 `check-github-access.ps1` 第一版就栽在这：
> 把「28 秒但返回 200」判成「不是网络问题」，
> 第二版把耗时纳入判定之后，**同一个错误页，结论完全相反**。

### A12. 传给原生命令的**空字符串参数会被 PS 5.1 丢掉** —— 少一个，后面全部左移

这是实测踩到的，症状**极具误导性**。

**现象**：脚本把参数传给了 node，node 却报了一个跟真凶毫无关系的错：

```
目标仓库 : dsh-windows-toolkit/--create-repo
待上传文件 : 0 个
Error: POST https://api.github.com/repos/dsh-windows-toolkit/--create-repo/git/trees -> 404 Not Found
```

**真因**：脚本里某个参数算出来是**空字符串**（当时是「没找到仓库根目录」，返回了 `''`）。
然后 `@('a', '', 'b', 'c')` 传给原生命令时，
**Windows PowerShell 5.1 会把这个空串丢掉** ——
于是 node 收到的是 `a b c`，**后面每一个参数都左移了一位**。

**最阴险的地方**：owner 变成了仓库名、`--create-repo` 变成了仓库名，
报出来的是 **404 Not Found**，跟真凶（路径算空了）八竿子打不着。

**而且这个坑在 pwsh 7 上测不出来**：pwsh 7 **保留**空字符串，参数不会错位。
同一个脚本在 pwsh 7 上测一百遍都是好的，**只有用户的 PS 5.1 上才炸**。
（这跟 A10 是同一个道理：**用 pwsh 7 当默认环境，会漏掉一整类只影响 5.1 的坑**。）

**解法**：三层防护，缺一不可

1. **根上**：算出来的值如果是空的，**当场退出**，不要往下传
2. **传之前**：逐个断言 `root` / `owner` / `repo` 都非空
3. **被调方也要防**：参数解析时检查「某个位置上的值长得像开关（`--xxx`）」，
   命中就报「参数错位」，并把收到的原始参数原样打出来

**怎么自证**

```powershell
# 证明「空串会被 5.1 丢掉、7 会保留」
$a = @('A', '', 'B', 'C')
node -e "console.log(JSON.stringify(process.argv.slice(1)))" @a
# pwsh 7 : ["A","","B","C"]   <- 保留了
# PS 5.1 : ["A","B","C"]      <- 空串没了，后面全左移
```

> 这跟 **A4**（参数模式下 `+` 不是拼接）是同一类：
> 都是「PowerShell 调外部程序或函数时，参数到底怎么被解析」，
> 都是**语法合法、跑起来有输出、但结果悄悄不对**。

### A13. 逗号优先级高于 `+` —— 二维数组下标里带 `+` 就炸

**现象**：写差分脚本时索引一个二维数组，报了一个跟索引毫不相干的错：

```
方法调用失败，因为 [System.Object[]] 不包含名为"op_Addition"的方法。
```

**真因**：PowerShell 里 **`,` 的优先级比 `+` 高**。

| 写法 | 实际被解析成 | 结果 |
|---|---|---|
| `$dp[$i, $j]` | 下标 `@($i, $j)` | ✅ |
| `$dp[$i + 1, $j]` | `$i + @(1, $j)` | ❌ op_Addition |
| `$dp[$i, $j + 1]` | `@($i, $j) + 1` → **三个**下标 | ❌ 「无法使用索引 [2,3,1] 对 2 维数组进行索引」 |
| `$dp[($i + 1), $j]` | 下标 `@($i+1, $j)` | ✅ |
| `$dp[$i, ($j + 1)]` | 下标 `@($i, $j+1)` | ✅ |

同理 `1 + 2,3` 会炸（= `1 + @(2,3)`），而 `1,2 + 3` = `@(1,2) + 3` = `1,2,3`。

**解法**：**下标里只要出现运算符，每个下标一律加括号**：

```powershell
$dp[($i + 1), ($j + 1)] = $dp[$i, ($j + 1)] + 1   # 对
$dp[$i + 1, $j + 1]                               # 错
```

**怎么自证**

```powershell
$dp = New-Object 'int[,]' 6,6
$i = 2; $j = 3
$dp[$i + 1, $j + 1]          # -> 报 op_Addition
$dp[($i + 1), ($j + 1)]      # -> 正常的 Int32
```

> 这跟 **A1**（`+` 由左操作数定类型）是同一族的坑：
> **PowerShell 的运算符优先级跟 C 系语言不一样，靠"看起来对"猜一定会栽。**
> 而且这里两种错误信息（`op_Addition` / 「索引 [2,3,1]」）**都跟真正的原因毫无关系**，
> 第一次遇到根本猜不到是下标的问题 —— 报错信息指向不了根因时，
> 就该去查「这段表达式的求值顺序」。

---

## B. 编码坑

### B1. 中文用户名 → 路径被读成 `???`

`cmd.exe` / 批处理按 **ANSI(936)** 读文件，UTF-8 里的中文变成 `???`，
开机自启就报「找不到文件 `C:\Users\???\start-ollama-gpu.cmd`」。

**解法**：脚本里**一律用环境变量、运行时展开**，绝不写字面中文路径：

```powershell
$env:USERPROFILE    # 而不是 C:\Users\<中文用户名>
$env:APPDATA
$env:LOCALAPPDATA
```

---

### B2. PS 5.1 按 ANSI(936) 读**无 BOM** 的 `.ps1`

脚本自己的中文注释全变乱码，用户根本没法读报错信息。

**解法**：交付的 `.ps1` 存成 **UTF-8 with BOM**，开头加：

```powershell
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$OutputEncoding = [System.Text.Encoding]::UTF8
```

---

### B3. YAML 裸标量里的中文路径

```yaml
MEMORY_DB: C:/Users/<中文用户名>/.dsh/memory/memory.db
```

裸标量虽然合法 YAML，但**后面接引号/反斜杠/冒号时就会坏**。
**解法**：路径一律**用正斜杠 + 加引号**。

---

### B4. 解码原生命令输出时，会把路径里的**反斜杠吃进前一个汉字**

ANSI(936) 是双字节编码，汉字后面紧跟 `\` 时会被当成双字节字符的一部分，
结果路径变成 `C:/Users/寮犱笁?銆?/.dsh/` —— 看起来像「中文被转义了」，
其实是**解码边界错了**。

> 上面的乱码是「张三」的 UTF-8 字节被当成 GBK 读的结果 —— 换成任何中文名都长这样。

**解法**：**不要解析原生命令的输出**。路径用 `$env:APPDATA` 之类的环境变量推导，
让程序自己去读。

> 这条坑的隐蔽之处在于：同一个「看起来是中文坏了」的现象，可能有三个完全不同的真因
> （写文件编码 / 读取编码 / 解码边界）。**先确认字节，再下结论。**

---

### B5. 读文件也要**显式**指定编码

```powershell
[System.IO.File]::ReadAllText($f, [System.Text.Encoding]::UTF8)
```

`Get-Content` 不带 `-Encoding` 时，PS 5.1 用 ANSI，PS 7 用 UTF-8 —— **同一条命令两种结果**。

---

## C. dsh 自身的坑

### C1. 工具和压缩策略**住在 preset 里**，顶层 patch 打不到

这是 dsh 最反直觉的一点。

`dsh-agent-preset` 的结构是：

```
- id: preset-standard
  config:
    plugins:            # <- 普通条目列表，**不支持再 patch**
      - id: compaction
        config:
          - id: compaction-basic    # <- 真正生效的那个
            config:
              headroomTokens: 1024
```

你在 patch **顶层**写 `compaction-basic` 或 `tool-jobs`，改的**不是**上面那个。

**解法**：要改工具集和压缩策略，就改 **preset 块**。
`tune-local-profile.ps1` 干的就是这件事。

---

### C2. patch 合并是**构建期快照**

`applyPatches` 的核心：

```js
const buildMap = (entries) => {
  for (const entry of entries) {
    if (entry.id) entryMap.set(entry.id, entry);                          // 顶层有 id 的也进 map
    if (entry.group && Array.isArray(entry.config)) buildMap(entry.config); // 只递归 group
  }
};
// 非 insert 的 patch：target = entryMap.get(id)；name 不匹配才跳过；overrides 整体覆盖 target
```

两个后果：

1. **map 是构建期的**。后面你重述某个父条目整行时，父里的子条目换成了**新对象**，
   map 仍指向**旧对象** → 后续对子 id 的 patch 写进了一个**没人引用的对象**，
   而且**连 warning 都不报**
2. **「顶层 patch 某个 id」不一定等于「改 preset 里那个同名 id」**，
   取决于 map 里那个 id 当时指向谁

---

### C3. 顶层同名条目被 dsh **自己** `disabled`

`dsh-web-app` 的 `cordis.patch.yml` 里有：

```yaml
- id: compaction-basic
  disabled: true
```

web profile 改走 preset 提供压缩插件，所以顶层这行是**关着的**。
你 patch 里改它 config 永远没用 —— 它根本不会被挂载。

---

### C4. 「死条目」：改了没反应

同一个配置写两遍，其中一份是死的，是 dsh 配置里最容易骗人的形态：

- 你改的是**死的那份** → 脚本打印 `[OK]`、文件也变了，**但 dsh 的行为一点没变**
- 症状是「我明明改了配置，怎么没反应」

**实测方法**（本仓库 `tools/` 里有模拟器）：

| 实验 | 设置 | 生效值 |
|---|---|---|
| B | 顶层(9999) + preset 内(1024) | **1024** |
| C | 删掉顶层那条 | **1024**（与 B 完全相同） |
| D | 顶层(9999) + preset 内不写 | **undefined**（顶层的值根本进不来） |
| E | 交换顺序 | **1024**（与顺序无关） |

再加上**整树 deep-diff**（合并后每个条目逐条比）—— 只有「顶层那行的 config」这一处不同，
而那行 `disabled: true`。**结论：删掉它 = 语义零变化。**

> **教训**：改配置之前先证明「我改的那份就是生效的那份」。
> 否则你会在一个没人读的对象上调试很久。

---

### C5. 必须用 `dsh.cmd`，不是 `dsh`

PS 5.1 的执行策略会拦 `dsh.ps1`（`UnauthorizedAccess`）。
`dsh.cmd` 绕开这个问题。

**解法**：脚本里一律用 `$env:APPDATA\npm\dsh.cmd`，
不要用 `Get-Command dsh`（会先命中 `.ps1`）。

---

### C6. 老会话**保留旧的 preset 版本**

改了 preset 之后，**已有会话**不会用新配置，必须**新开会话**。
这一点很容易被忽略，表现是「我改了没反应」。

**自检**：`node scripts/tools/print-tools.mjs` —— 量一下当前会话实际发了多少工具给模型。

---

### C7. `num_ctx` 两边必须对齐

dsh 侧 `contextWindow` 和 Ollama 侧 `num_ctx` 必须 **dsh ≥ Ollama**，
否则模型答到一半会被 Ollama 截断，报 context limit。

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\config\set-ollama-ctx.ps1 -ContextWindow 32768
```

改完要**完全退出并重启 Ollama** 才生效。

---

### C8. 会话日志是唯一的真相源

想确认 dsh **实际**发了什么（工具清单、真实 token 数、系统提示词），
别看配置，直接读会话日志：

```
%USERPROFILE%\.dsh\sessions\<会话ID>\session.vN.jsonl
```

`request/header` 事件里带**实际发出的工具定义**。
本仓库的 `scripts/tools/diag-session-err.mjs` 就是按关键词从这里捞错误。

---

## D. Defender / ASR / SAC

### D1. 「读不到」**≠「不存在」**

`Get-MpPreference` 读 ASR 表失败时，如果直接判成「本机没有这条规则」，
就会**静默跳过全部 16 条**，脚本还打印「改动 0 条，跳过 16 条」—— **没有任何报错**。

**铁律**：门禁条件要用「**一定会报错**」的事实
（比如 `Add-MpPreference` 写错 GUID 会抛错），
不要用「**可能读不到**」的推断。

> 这个坑的本质和 A5 一样：**把「我不知道」当成「它不存在」**。

---

### D2. `Get-MpAttackSurfaceReductionRule` 在 26H2 上**压根不存在**

它属于 `Microsoft.Windows.Defender.Assessment` 模块，
Windows 11 26H2 不再随系统提供该模块 → `CommandNotFoundException`。

**微软官方的读法本来就不是它**：

```powershell
Get-MpPreference | Select-Object -ExpandProperty AttackSurfaceReductionRules_Ids
Get-MpPreference | Select-Object -ExpandProperty AttackSurfaceReductionRules_Actions
```

写用 `Add-MpPreference -AttackSurfaceReductionRules_Ids <guid> -AttackSurfaceReductionRules_Actions 1|2`
（1=阻止，2=审核），**逐条加** —— `Set-MpPreference` 会覆盖整张规则表。

> **依赖要选最基础、最不可能消失的那个。**
> 一个 cmdlet 消失时，报错是 `CommandNotFoundException`，而不是「返回空」——
> 所以它一定会被看见，不会像 D1 那样静默。

---

### D3. 通用排除项**对 ASR 不生效**

ASR 只认自己的 `AttackSurfaceReductionOnlyExclusions`。
你在 Defender 通用排除项里给 dsh 加的豁免，对 ASR **一点用没有**。

**解法**：要兜底得加 ASR 专属排除项。
脚本只**打印命令、不自动执行** —— 安全权衡留给你自己决定。

---

### D4. 驱动类规则**延迟发作**

`56a863a9`（易受攻击驱动）只拦微软「已被利用的易受攻击驱动」清单里的驱动，
而且微软明说 **「已加载的驱动要重启才拦」**。

症状：今天配完没事，**几天后重启，GPU 没了 / Ollama 掉到 CPU**。极难排查。

**解法**：驱动规则一律先设**审核**；审计日志里确认没有驱动命中再转阻止；
并且留好一键撤销命令。

> 🕒 **2026-12-26 订正（只加标注，不改本条历史输出）**
> - **本条「解法」在本机已被 D12 / D26 取代**：驱动规则 `56a863a9` 现在是 **`Action=0`（永久禁用）**，**既不转审核、也不得转阻止**（2026-12-26 22:48:44 已写回并复测通过）。
> - **本条描述的症状在这台机器上没有按这个原因发生**：2026-12-26 实测证实那次 GPU 消失是**核显 Vulkan 上游 bug**（2026-11-27 20:01），比该规则首次配置**早 28 小时**；该规则在 **Block 模式实跑 12 次重启、1121/1122 命中 0 条**、GPU 一直正常 → **本机可观测到的驱动拦截来自 OS 层阻止清单 + HVCI**。D26 保留「禁用」的决定、只更正理由；**D27 已把「已被实测证伪」收窄为「本机观察期内未观测到」**。
> - 详见 `dsh-DECISIONS.md` D26、`本机环境适配速查.md § 5.9`、`D:\deliver\asr\ASR-DECISION-BRIEF-20261226.md`。

---

### D5. 审计日志要**按 GUID 分类**，不能靠关键词猜

ASR 事件的 Message 里印的是「哪条规则」+「谁触发的」，
但**关键词藏在后面的 `Process:` 行里**，而消息只印了前 3 行。

**解法**：按 `ID: <GUID>` 分类，别猜。

---

### D6. 事件 ID 语义

| ID | 含义 |
|---|---|
| **1121** | 阻止模式**真的拦了** |
| **1122** | 审核模式**只记录** |

1121 出现**不等于**你的程序有问题 —— Windows 内置服务
（例：`svchost.exe -k LocalServiceNoNetwork -s DPS`）也会命中。
要结合 `Process:` 和 `User:` 一起看。

---

### D7. SAC（智能应用控制）与未签名 `.node` 是**结构性冲突**

SAC 拦未签名原生 `.node`（dsh 的依赖），而且：

- 它的拦截**不写入保护历史记录**（没有事件日志可查）
- SAC **没有排除项机制**，**Defender 排除项也救不了它**

**结论**：SAC 和 dsh 二选一。关掉 SAC 的代价是失去一层纵深防御；
但 dsh 的原生依赖无法签名。

**解法**（关 SAC）：

```powershell
reg add "HKLM\SYSTEM\CurrentControlSet\Control\CI\Policy" /v VerifiedAndReputablePolicyState /t REG_DWORD /d 0 /f
# 重启生效；恢复把 0 改回 1
```

> 防银狐**不靠 SAC**，靠的是 Defender 的行为层：
> 实时保护 + 云保护高级 + 样本提交 + 网络保护 + 受控文件夹访问 + ASR。

---

## E. Ollama 与本地模型

### E1. 直连测试**必须模拟 dsh 的真实参数**

你用 curl 直接打 Ollama 测通了，不代表 dsh 里能用 ——
dsh 会带自己的 `contextWindow` / `maxTokens` / 工具定义。

**解法**：测试参数要和 dsh 的配置**逐字一致**。

---

### E2. 核显（Intel Arc）Vulkan 已知 bug

Ollama 0.40.x 在部分 Intel Arc 核显上会在 `llama_decode` 阶段崩溃（`0xe06d7363`）。

**症状**：模型加载成功、跑一两轮就崩。
**解法**：确认 `ollama ps` 里 PROCESSOR 是 `100% GPU`；崩了就换版本 / 换后端。

---

### E3. 模型 ID 填错

provider 配置里的 `id:` 必须和 `ollama list` 里的**完全一致**
（`qwen3:8b-q4_K_M` 和 `qwen3:8b` 是两个模型）。

**自检**：`ollama list` 对一遍。

---

### E4. 升级后体检脚本的**假警报**

Ollama / dsh 升级后，字段名和返回格式会变，老脚本会误报。

**解法**：体检脚本要**逐字段判空 + 区分「读不到」和「值不对」**（同 D1）。

### E5. 升级后 `num_ctx` 被打回默认值 —— 模型答到一半断掉，**但不报错**

Ollama 一次升级 = 一次重装。`OLLAMA_CONTEXT_LENGTH` 这个环境变量
（它决定真正喂给模型的窗口）**会被打回默认值**。

于是：dsh 那边 `contextWindow` 还是 32768，Ollama 这边只剩默认的 4096/8192。

**症状极其难查**：

- 连接是好的，HTTP 状态码是 200，**全程零报错**
- 但模型的回答**经常在中间断掉**，或者「莫名其妙不完整」
- 同样的问题，问长问题必现、问短问题看不出 —— 很像「模型不行」

**判据（按可信度）**：

```powershell
# 最权威：模型加载时的真实窗口
ollama ps
Invoke-RestMethod http://127.0.0.1:11434/api/ps | Select-Object -ExpandProperty models |
    Select-Object name, context_length
```

注意 `/api/ps` **只有模型已加载时才有数据**。没加载就测不出来——
所以体检脚本要先问「模型加载了吗」，不能拿空值当 0。

**修**：

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\config\set-ollama-ctx.ps1 -ContextWindow 32768
# 然后【完全退出并重启 Ollama】—— 环境变量要新进程才继承
```

> **顺带一个教训**：这个漏洞是我们**自己写的体检脚本漏掉的**。
> 七层体检里没有 `num_ctx` 这一层，而它恰恰是升级后最常坏的一项。
> 写体检脚本时要问自己：**「这次升级最可能坏掉什么？」**——
> 把你自己的已知脆弱点列成检查项，而不是等用户来报 bug。

### E6. 更新装到一半被拦下 —— 别删安装包，要查**进程**

应用商店的自动更新下到 86% 被用户中断，是很常见的一步。

**第一反应往往是「把那个没用的安装包删了」。别。**

| 做法 | 后果 |
|---|---|
| 手动删商店缓存里的安装包 | 商店的状态机和你的操作不一致，它下次照样重下；最坏情况是商店以为已安装、实际没有 |
| **不管安装包，去查有没有残留进程** | ← **正确做法** |

**真正的风险只有一个**：**安装器进程可能还在后台跑**。
你以为拦住了，它可能只是换了后台线程继续下 —— 某天商店重启、或者你重启电脑，
它就把更新装完了，而且**没有任何提示**。

**查法**（按命令行判断，不能只看进程名 —— `ollama.exe serve` 是正常服务）：

```powershell
Get-CimInstance Win32_Process |
  Where-Object { $_.CommandLine -match 'ollama' -and
                 $_.CommandLine -match '(?i)(setup|install|msi|upgrade|update)' } |
  Select-Object Name, ProcessId, CommandLine
```

有输出就 `Stop-Process -Id <PID> -Force` 结束掉。

**顺便查两样**：

- 安装目录里有没有半成品临时文件（`.tmp` / `.partial` / `.new` / `.old`）
- `%LOCALAPPDATA%\Programs` 下有没有**多于一个** Ollama 目录（旧版没卸干净 = 两个实例抢 11434）

> **又是同一条纪律**：读不到进程信息 ≠ 没有残留进程。
> 体检脚本里这一项必须区分「**确认没有**」和「**没测成**」——
> 前者可以放心，后者得用管理员权限重跑。

### E7. 版本基线写死 —— 「更新成功」的**假信号**

体检脚本里原本有一行：

```powershell
$OldVersion = '0.40.17'   # 写死的「升级前版本」
```

用它和实际版本一比，就得出「比升级前新了 -> **升级成功**」。

**问题**：本机实际已经是 **0.40.18** 了，而基线还写着 0.40.17。
于是「更新被拦下、**根本没升级**」被报成「**升级成功**」——
**一个假的安全信号**，比报错更危险。

**更深一层的问题**：脚本凭什么知道「用户是不是期待这次升级」？
它**不知道**。所以：

| 情况 | 正确做法 |
|---|---|
| 用户没说要升级到哪个版本 | 版本比较**只作提示**，不参与 OK/FAIL 判定 |
| 用户明确说了「我期望 0.40.20」 | 才能做**明确判定**：实际 < 期望 -> **FAIL「更新没落地」** |

**修法**：

1. 基线**可指定、可自动跟踪**（记在状态文件里），内置默认值 = 本机最后确认可用的版本
2. 加 `-ExpectVersion <你期望的版本>`，**有它才做严格判定**
3. 状态文件**只在版本真的变了的时候**才更新 —— 否则「没变化」这个信息下一次就丢了

**同一类毛病还有两处**：装 Ollama 的脚本在 GitHub API 连不上时，
**回退到一个写死的旧版本**（当时写的是 0.40.16）。
而 Intel Arc 上已知的 GPU 崩溃 bug（`0xe06d7363`）**恰好就在 0.40.x 这一系列** ——
静默装一个旧版 = 可能给你装一个「已知会崩」的版本。

**改法**：回退到「**本机当前已装、已验证可用**」的版本；
本机也没装 -> **明确报错**，让你手动指定，**绝不瞎猜**。

> **教训（比这个 bug 本身重要）**：
> **任何写死的「期望值」都会过期。**
> 写脚本时问自己：这个数字半年后还成立吗？
> 如果不成立，就让它**可配置**，并且**能从现场推导出来**（比如「本机已装的版本」）。
> 更要命的是：**「假成功」比「报错」危险** ——
> 报错用户会来问，假成功用户就走了。

---

### E8. `OLLAMA_NO_AUTO_UPDATE` 这个环境变量**根本不存在** —— 安全通告也会写错变量名

**现象**

网上（含某些 CVE 处置建议）说：Windows 上的 Ollama 有个静默自动更新漏洞，
处置办法是设环境变量 `OLLAMA_NO_AUTO_UPDATE=1`。

照着设了 → **什么也没发生**。

**真因**

那个变量在 Ollama 源码里**不存在**。

源码级证据（仓库 `ollama/ollama`，`main` 分支）：

| 检查 | 结果 |
|---|---|
| `app/updater/updater.go` 里 `Getenv` / `LookupEnv` 出现次数 | **0** |
| grep.app 全局搜 `OLLAMA_NO_AUTO_UPDATE` | **0 命中** |
| 同一搜索器搜 `OLLAMA_MODELS`（必然存在） | **2222 命中** ← **对照组，证明检索本身有效** |

**安全通告会写错变量名 ——「官方建议」不等于「官方实现」。**
所以拿到一个「设某个环境变量」的处置建议，第一件事是**去源码里搜这个字符串**。

**解法**

真正的开关是一个**数据库字段**，不是环境变量：

- 库：`%LOCALAPPDATA%\Ollama\db.sqlite`
- 表：`settings`（单行 `id = 1`）
- 字段：`auto_update_enabled BOOLEAN NOT NULL DEFAULT 1`

界面等价物：托盘 → Settings → **Auto-download updates**。

**自证**

```powershell
# Windows 自带没有 sqlite3，但 Node 自带 node:sqlite
node -e "const{DatabaseSync}=require('node:sqlite');const d=new DatabaseSync(process.env.LOCALAPPDATA+'/Ollama/db.sqlite');console.log(d.prepare('SELECT auto_update_enabled FROM settings WHERE id=1').get())"
```

本仓库的 `scripts/security/guard-ollama-updates.ps1` 就用它读，且 `-Apply` / `-Undo` 可撤销。

---

### E9. 自动更新的开关住在**桌面托盘应用**里，`ollama serve` 没有

**现象**

「我明明只用 `ollama serve`，怎么还会被自动升级？」

**真因**

Ollama 有两个程序，**进程名都是 `ollama.exe`**：

| 程序 | 路径 | 会自更新吗 |
|---|---|---|
| 推理服务器 | `%LOCALAPPDATA%\Programs\Ollama\ollama.exe serve` | **不会** |
| 桌面托盘应用 | `%LOCALAPPDATA%\Programs\Ollama\Ollama.exe` | **会** |

更新逻辑（`app/updater/`、`app/cmd/app/app.go`）**全在桌面应用里**，
服务器那份二进制里没有一行更新代码。

**只按进程名判断必然出错**，必须看**命令行**：

```powershell
Get-CimInstance Win32_Process -Filter "Name='Ollama.exe'" |
  Where-Object { $_.CommandLine -notmatch '(?i)(^|\s)serve(\s|$)' }
```

**解法**

- 只跑 `ollama serve`（脚本自启）→ 这条通道**不成立**
- 装过桌面应用但从不打开 → 基本不成立
- 桌面应用后台常驻 → 成立，必须关它的设置

**自证**

看 `%LOCALAPPDATA%\Programs\Ollama\Ollama.exe` 在不在，
再跑上面那条命令看有没有输出。

---

### E10. 「我没点更新」≠「我没被升级」—— 下次启动会**静默装上**

**现象**

「更新弹窗我点了『稍后』，应该没事吧？」

**真因**

`app/cmd/app/app.go`：

```go
if updater.IsUpdatePending() {
    if settings.AutoUpdateEnabled {
        updater.DoUpgradeAtStartup()   // 直接装
    } else {
        UpdateAvailable("")            // 只弹通知
    }
}
```

而 `DoUpgrade()`（`app/updater/updater_windows.go`）执行的是：

```
OllamaSetup.exe ... /SILENT /VERYSILENT /SUPPRESSMSGBOXES
```

`/VERYSILENT` 是 Inno Setup 的**完全静默**模式 —— **没有确认框**。
所以：**更新包一旦落到磁盘上，下次启动桌面应用就会被装上**，
跟你「当时点没点那个弹窗」无关。

暂存目录：`%LOCALAPPDATA%\Ollama\updates_v2\<etag>\*.exe`

**解法**

1. 想彻底不自动 → 关掉 `auto_update_enabled`（界面上的 Auto-download updates）
2. 想清理「已经下好还没装」的包 → 删 `%LOCALAPPDATA%\Ollama\updates_v2`
3. 想知道到底升级过没 → 看 `%LOCALAPPDATA%\Ollama\upgrade.log` 和 `upgraded` 标记文件

**自证**

`guard-ollama-updates.ps1` 会把 `updates_v2` 里待装的包逐个列出来。

---

### E11. 官方文档自己说了「它不会自动下载」—— 用来定位**真正的推手**

**现象**

「是联想应用商店在自动给我推 Ollama 更新。」

**真因**

联想应用商店官方 FAQ（升级类 / 下载类）里明确写着：

> 「**应用商店是不会自动下载安装软件和弹出垃圾广告的**」
> —— 对应问题「电脑总是下载软件并在隐藏托盘中出现广告」

也就是说，**商店自己不下**。那个更新包更可能是：

- **联想电脑管家**（另一套更新系统）推的；
- 或者有人在商店「软件升级」列表里点了「全部升级」。

**这直接改变了该去哪儿堵**：堵商店没用，要堵管家。

**解法**

按「谁在推」而不是按「用户以为谁在推」来排优先级。
厂商自带的多个更新渠道常常是**各自独立**的，关掉一个不影响另一个。

**自证**

- 联想商店 FAQ（应用商店FAQ，联想乐享知识库）
- 两条通道分别体检：商店进程/缓存 vs 管家进程/设置

---

### E12. 诊断脚本不能把「**进程存在**」当成「**通道开着**」—— 过度断言比漏报更坏

**现象**

体检脚本报：

```
  [!]    通道2  联想电脑管家   WARN  电脑管家在，它的更新通道也够得着 Ollama
```

用户明明已经在界面里把更新设置关掉了，却不知道怎样才能让它变成 OK，
开始反复点设置、甚至想改注册表。

**真因**

脚本的判定逻辑就一行：

```powershell
if ($mgrInstalled -or $mgrProc.Count -gt 0) {
    Set-Result '3' 'WARN' '电脑管家在，它的更新通道也够得着 Ollama'
}
```

它只检测了「**进程在不在**」，就断言「**更新通道开着**」——
这两件事**没有逻辑关系**。联想官方在社区里还明确说过管家升级是「弹窗提示」的。

**危害：过度断言比漏报更坏。**

| 错误类型 | 用户反应 |
|---|---|
| **漏报**（有风险说没风险） | 用户以为安全，继续用 |
| **过度断言**（没风险说有风险） | 用户以为自己没关成功 → 反复折腾 → 改注册表 → 把软件改坏 |

**解法**

1. 判定只能基于**直接证据**（读到了开关的实际值），不能基于**间接迹象**（进程存在）
2. 读不到开关状态 → 标 **`?`（没测成）**，并明确写「这一步只能你在界面里确认」
3. 四档语义固定下来：

   | 档 | 含义 |
   |---|---|
   | `OK` | 不成立或已关（有证据） |
   | `WARN` | 确实开着（有证据） |
   | `?` | **没测成**（读不到） |
   | `FAIL` | 已下载好、正等着被装上 |

4. **「没测成」绝不并进「OK」**

**自证**

`guard-ollama-updates.ps1` v2：通道 2 改成 `?`；
通道 3 改成按官方策略键 `AutoUpdateEnabled` 精确判定；
新增「托盘应用开机自启」检查（Startup 快捷方式 + Run 键）。

**连带修正**：上一版文档里那句「Vantage 的更新通道也够得着 Ollama」
也是**没有证据的断言** —— Vantage 推的是驱动固件，
「它能不能推第三方应用」查不到依据，已一并改成「无证据」。

---

### E13. 「忽略**单个版本**」是**临时的** —— 版本一更新就失效

**现象**

在联想应用商店里把 Ollama **0.40.20**「忽略」了，觉得这事算彻底了。

**真因**

联想 FAQ 升级类 Q2 原文：

> 「忽略后将不再出现在升级列表中，**待下次软件有新版本后才会显示**」

「忽略」锁的是**版本号**，不是**软件**。
下一个版本（0.40.21）发布后，它会**重新出现在升级列表里**。

真正的**永久**操作在 Q3：「已忽略软件」里可以「恢复升级」**或「忽略所有版本**」。

| 操作 | 效果 | 新版本出来时 |
|---|---|---|
| 忽略**当前版本** | 这版不推 | **会重新出现** |
| **忽略所有版本** | 一直不推 | 一直不出现（要手动「恢复升级」才回来） |

**解法**

1. 「忽略」当前版本（挡住手头这一版）
2. 再进「已忽略软件」→ 找「**忽略所有版本**」（永久，且随时能「恢复升级」撤回）

**怎么发现自己漏了这一步**

截图里那行写的是「**已忽略版本：0.40.20**」——
它显示的是**版本号**，这本身就是线索。

> 这跟 E7（版本基线写死）是同一条线：
> **凡是以「版本」为粒度的开关，都是临时的。**

---

### E14. 两个**同名**进程要靠**父进程**分辨 —— 光看命令行不够

**现象**

体检脚本说「托盘应用没跑 + 无自启 + 自动更新已关」（全绿），
但 DSH 查日志发现「**有两个 Ollama 在抢 11434 端口**」。
两个结论直接矛盾，必有一个错。

**真因**

脚本的判定只有一行：

```powershell
if ($cl -match '(?i)(^|\s)serve(\s|$)') { $serverRunning = $true }
else { $trayRunning = $true }
```

**但桌面托盘 App 拉起来的那个 server，命令行里【也】有 `serve`。**
于是它被当成「正常的那个 server」，托盘 App 反倒被判成「没跑」。

两个程序**进程名一样**（`Ollama.exe`），命令行**也几乎一样**，
唯一能区分的是**父进程**：

| 谁拉起来的 | 父进程长什么样 |
|---|---|
| 你的 `start-ollama-gpu.cmd` | `cmd.exe` → `ollama.exe serve` |
| 桌面托盘 App | `Ollama.exe`（命令行里**不带** serve） |
| 计划任务 | `svchost.exe` / TaskScheduler |
| 用户手动双击 | `explorer.exe` |

**解法**

1. 进程判定看**父进程链**，不是命令行
2. `Get-CimInstance Win32_Process` 一次拿全量，自己建「PID → 父进程」映射表
3. **「谁在自动更新」和「谁抢端口」要用不同的证据**：
   - 自更新看的是「桌面托盘 App 在不在跑」
   - 端口冲突看的是「有几个 server 在跑」

**自证**

新增 `diag-ollama-port-conflict.ps1`：打印每个 Ollama 进程的
PID / 父 PID / 完整命令行 / 启动时间，再往上追 3 层父进程，
直接告诉你「**谁把它拉起来的**」。

**连带修正**：`guard-ollama-updates.ps1` 原来只看命令行 → 已改成看父进程。

> 附带一条好消息：用户的 `start-ollama-gpu.cmd` 开头本来就有
> `taskkill /F /IM ollama.exe`，所以**开机自启本身不会打架** ——
> 出问题的是「开机之后又有别的东西把 Ollama 拉起来了」。

---

### E15. Windows **文件名大小写不敏感** —— 查 `Ollama.exe` 等于查 `ollama.exe`

**现象**

体检脚本报「托盘应用**没跑** + 无自启 + 自动更新已关」（全绿），
但 `server.log` 里 1341 行全是端口冲突错误 —— 明显有一个托盘 App 在跑。

**真因（两层叠加）**

**第一层：托盘 App 的真名是 `ollama app.exe`**

官方安装器（Inno Setup 脚本 `app/ollama.iss`）里写得很清楚：

```
#define MyAppName          "Ollama"
#define MyAppExeName       "ollama app.exe"       <- 桌面托盘 App
#define LlamaServerExeName "llama-server.exe"     <- 推理服务器
```

所以装完目录里有**三个** exe：

| 文件 | 角色 | 会自更新 | 会抢 11434 |
|---|---|---|---|
| `ollama app.exe` | 桌面托盘 App | **会**（更新逻辑在这里） | 会（它拉起 server） |
| `ollama.exe` | CLI / `ollama serve` | 不会 | 会 |
| `llama-server.exe` | 真正的推理服务器 | 不会 | 会 |

而我查进程用的是 `Name='Ollama.exe'` —— **匹配不到 `ollama app.exe`**。

**第二层：Windows 文件名大小写不敏感**

判断「托盘应用装了没」用的是
`%LOCALAPPDATA%\Programs\Ollama\Ollama.exe` 存在与否 ——
在 Windows 上这个路径**就是** `ollama.exe`（CLI 那个）！

所以「托盘应用装了」**永远为真**，「托盘应用没跑」**永远为假**。

**两个错误叠加 = 通道 4 永远显示「假全绿」。**

**解法**

1. 托盘 App 的进程名要查 `ollama app.exe`，**不能**查 `Ollama.exe`
2. 判断「某个 exe 装没装」**必须用它的真名**，别用大小写不同的变体
3. 官方安装器注册**两处**自启，两处都要查：
   - `[Run]` 段 → Run 键（值里含 `ollama app.exe`）
   - `{userstartup}\Ollama.lnk` → 指向 `ollama app.exe`

**自证**

官方安装器脚本 `app/ollama.iss` 的 `#define MyAppExeName "ollama app.exe"`。

> 这跟 E14 是同一条线的两端：
> **同名进程要看父进程**，**大小写不同的文件名要看真名**。
> 两者都搞错，就会得到一个「全绿但完全错」的体检结果。

---

### E16. 「清理注册表自启」的条件写成「值含 start-ollama」—— 官方那一项**永远匹配不上**

**现象**

`fix-ollama-autostart.ps1` 明明说它会「清理所有坏的启动项
（Startup 目录下引用 ollama 的 .cmd/.vbs/.bat + **旧注册表项**）」，
但每次开机，**Ollama 桌面托盘 App 还是自己起来**，抢 11434。

**真因**

清理 Run 键那一段的条件是：

```powershell
if (($p.Name -match '(?i)ollama') -or (("$($p.Value)") -match '(?i)start-ollama')) {
```

而官方安装器（`app/ollama.iss`）的 `[Run]` 段注册的那一项长这样：

```
cmd /C set PATH=C:\Users\[用户名]\AppData\Local\Programs\Ollama;%PATH% &
    "C:\Users\[用户名]\AppData\Local\Programs\Ollama\ollama app.exe"
```

- **名字**：Inno Setup 生成的，**不含** `ollama`
- **值**：含 `Ollama`（路径里），但**不含** `start-ollama`

→ **两个条件都不匹配 → 一直没被删掉。**

而 Startup 里的 `Ollama.lnk` 因为**文件名**含 `ollama`，**被删了**。
于是变成「快捷方式没了，Run 键还在」→ 每次开机 Run 键照样把托盘 App 拉起来。

**教训**

1. **清理条件要按【值的内容】判断，不能靠猜关键词。**
   正确区分：
   - 官方托盘自启：值里含 `ollama app.exe` → **删**
   - 你自己的：值里含 `start-ollama` 或 `ollama.exe serve` → **保留**
2. 写「清理 X 的脚本」时，要**拿真实数据验证条件命中**，
   而不是「我以为它长这样」。这次是官方安装脚本 `app/ollama.iss` 给了答案。

**⚠ 但「官方会注册」≠「你这台机器上有」**

实测这台机器：`fix-ollama-dual-instance.ps1` 报告
「**没找到官方桌面托盘 App 的自启项**」——
Run 键里**没有**那一项，Startup 里也只有用户自己的 `Ollama-Autostart.vbs`。

**所以托盘 App 不是开机自启拉起来的**，而是**某次手动打开后一直常驻**
（托盘应用的设计就是「关窗口不退出」）。
而用户的 `start-ollama-gpu.cmd` 开头本来就有
`taskkill /F /IM "ollama app.exe"` —— 开机路径上它一定被杀掉。

> **我上一轮把「官方注册了这一项」直接当成了「你机器上有这一项」，
> 这是又一次「有证据的推断 ≠ 事实」。**
> 判据：**推断要标成推断**，并且**让脚本实测去证实它**。

**自证**

`fix-ollama-dual-instance.ps1`（新）：把自启源分成【官方托盘】和【你自己的】两类，
只删第一类，删之前先备份，删完复核；还能 `-Restore` 恢复。

**连带修正**：`fix-ollama-autostart.ps1` 的 Run 键清理条件已改。

---

## F. 记忆库（MCP）

### F1. 「库里是空的」是误报

脚本查的**根本不是 dsh 在用的那个库**（路径错位：一处是
`%USERPROFILE%\.dsh\memory\memory.db`，另一处是
`%LOCALAPPDATA%\dsh-memory\memory.db`）。

**自检**：读 MCP 配置里的 `env.MEMORY_DB`，**别猜路径**。

---

### F2. 「双库校验」自己会误报

为了保险做两个库互校，结果两边校验逻辑不一致时自己报不通过。

**解法**：校验器**自己不能崩** —— 任何异常都要变成一行「跳过该检查」，
而不是抛错。

---

### F3. `kind` 取值必须是 `fact`/`decision`/`…`

服务端对 `kind` 有枚举校验，写别的值会被拒。

---

### F4. MCP 连不上：`server is disconnected`

先看三件事：**`command` 是不是绝对路径**、**`args` 里的 js 文件在不在**、
**`env` 里的路径是不是展开过的**。

```powershell
# 看 dsh 实际拿到的配置
node .\scripts\tools\print-tools.mjs
# 从会话日志捞 MCP 错误
node .\scripts\tools\diag-session-err.mjs
```

---

## G. 方法论：十条自检纪律

这十条是这份手册里最值钱的部分 —— 它们能挡住上面 **80%** 的坑。

### 1. 「读不到」≠「不存在」≠「值为 0」

任何**读取失败**都要走单独分支，不能落到默认值。
错误信息要区分：**权限不足 / 平台不支持 / 超时 / 真的没有**。
判据要用「**一定会报错**」的事实，不要用「**可能读不到**」的推断。

### 2. 写文件的脚本：**`Stop` + `trap` + 写前写后双自检

写回前自检「改动确实在内存里」，写回后自检「改动确实在文件里」。
任一不过 → `exit 1`，**不要写**。

### 3. 改配置前先证明「我改的那份就是生效的那份」

- dsh：用整树 deep-diff 看**合并后**的最终状态，别看自己的 patch 文本
- 通用：做**对照组实验**（改 A / 删 A / 换顺序），看生效值变不变

### 4. 告警文案必须有对应的**关闭路径**

「没有问题」和「有个问题但我不敢动」是两件事，**屏幕文案必须能区分**。
否则用户每次跑都要停下来问「这要不要管」——
（这条是本手册第 15 个坑的教训：安全闸把「条目不存在」和「参数不一致」混成了一种，
于是每次跑都误报。）

### 5. 发布前，把 README 里的**每个数字**重新数一遍

公开仓库里，**数字是最容易被当成事实引用**的东西。
本项目准备公开时，README 还写着：

| README 写的 | 实际 |
|---|---|
| 「41 个 PowerShell 脚本」 | **45** |
| 「~35 个坑」 | **49** |
| 「600 行踩坑手册」 | **1200 行** |
| 「41/41 自动校验通过」 | **45/45** |

**特别容易误伤的一处**：「模型可见工具从 **41** 砍到 18」里的 41 是
**工具数量**，跟脚本数**完全无关** —— 全局替换会把这句话改错。

**做法**

1. 用脚本数文件，不要靠印象：§find . -name '*.ps1' | wc -l§
2. 数条目用锚点正则：§grep -cE '^### [A-G][0-9]+\.' docs/pitfalls.md§
3. 改完**逐条 grep 剩下的旧数字**，人工确认每一个是「该改的」还是「碰巧同数」
4. 改完让脚本自检：断言不该动的那个数字还在

> 这条和 E17 一样：
> **凡是能被别人当成事实引用的东西，都必须实测核对，不能靠记忆。**

### 6. **语法合法 ≠ 行为一致** —— 校验体系只能证明「能解析」，证明不了「能跑对」

本项目的校验体系有四层：真 PowerShell 解析器、tree-sitter、交付体检、夹具功能测试。
**前两层只能证明语法合法。**

A10 就是从这套体系的缝里漏过去的：裸词 `UTF8` 语法完全合法，
四道关全绿，但换到 pwsh 7 上**执行**就炸。
如果当时只用 PS 5.1 跑，这个 bug 会一路活到用户手上。

**做法**

1. 新写的**执行入口**脚本，**至少在一个非目标版本上真跑一遍**——
   哪怕只是 `pwsh -NoProfile -File xxx.ps1` 敲一下
2. 报错里出现「不认识的命令名」（`The term 'xxx' is not recognized`），
   第一反应查**是不是裸词**
3. 凡是交付给别人的脚本，**自己先当一次用户**：照着 README 里的命令原样敲一遍
4. 判据用**直接证据**：读到值才算数，读不到就标「没测成」，
   不要因为「语法没问题」就当成「行为没问题」

> 这条的适用范围不止 PowerShell：
> **静态检查能证明「格式对」，只有真跑能证明「行为对」。**

### 7. 诊断结论必须分三档：**通 / 慢 / 不通** —— 「能通」不等于「正常」

写诊断脚本最容易犯的错：把「请求成功」直接当成「没问题」。

真实案例：GitHub 网页报 `Something went wrong!`，
诊断脚本测出来 5 个地址全返回 HTTP 200，于是结论写了
「不是网络问题，是账号或表单层面」。
但其中一个地址**花了 28 秒**。
而 GitHub 网页前端等 28 秒就会超时 → 甩一张通用错误页 → **恰恰就是那个报错**。

**慢和不通，都是网络问题。** 判据要分三档：

| 档位 | 判据 | 含义 |
|---|---|---|
| 通 | HTTP 200 且耗时 < 5 秒 | 正常 |
| 慢 | HTTP 200 但耗时 >= 5 秒 | **网络问题**，只是没断 |
| 不通 | 连接失败 / 超时 | 网络问题 |

**做法**

1. 任何「可达性」结论，都必须**同时给出耗时**
2. 设一个明确的「慢」阈值（本项目取 5000 ms），超过就单独标出来
3. 结论文案里把「慢」写成和「不通」同一等级，别混进「正常」
4. **诊断脚本自己也可能骗你**——本项目有个脚本因为注册表路径的反斜杠被生成器吃掉，
   静默走进了错误的分支（见下一条）

### 8. 用代码生成的文件，必须**回读校验** —— 你写的字符串可能不是你以为的那个

用 JS / Python 批量生成 .ps1 时，字符串里的**反斜杠**会被转义规则吃掉：

- JS 模板字符串里 `\S` `\W` `\I` 是**无效转义**，直接被丢弃
- 于是 `'HKCU:\Software\Microsoft\Windows\...'` 变成了 `'HKCU:SoftwareMicrosoftWindows...'`

后果**不是报错**，而是**静默走错分支**：
`Get-ItemProperty` 读不到 → 走 catch → 脚本以为「系统没有代理」→
整个诊断结论反过来，而屏幕上什么都看不出来。

**做法**

1. 生成完**立刻回读**，把关键行 grep 出来看：
   ```powershell
   Select-String -Path x.ps1 -Pattern 'HKCU:'   # 确认反斜杠还在
   ```
2. 生成器里反斜杠要**写两遍**（或用 raw string）
3. **交付门禁要能抓住这类问题**：本仓库的 `validate-delivery.mjs` 现有两条规则专拦它——
   注册表路径缺反斜杠、用了 PS 5.1 解析不出来的 .NET Core 类型
4. 门禁规则本身也要**反向测试**：造一个带 bug 的文件，确认它会被拦下来。
   只测「现有代码不报错」**只能证明没误报，证明不了能抓**

### 9. 回归测试要断言**产物**，不要断言**代码**

断言「函数返回了正确的值」和断言「用户看到的那一屏是对的」是两件事。
本项目（square-formation）里最贵的一条：GUI 的检测逻辑**完全正确**，
但界面上一直转圈——因为刷新界面的那个计时器没启动（见 H5）。
如果测试只断言「后台任务算出了正确的解释器路径」，它会一直绿。

**做法**

1. 断言**用户能看见的东西**：日志里出现了那一行、界面上没有多余的 ✗、
   打包出来的 zip 里没有那个目录
2. 断言的层级要选**最外层**能自证的那层：
   - 启动器 → 断言「状态日志里出现了 `detect done`」
   - 打包 → 断言「包内文件清单里没有 `egg-info/`」
   - 前端 → 在浏览器里真跑一次，看条件区有没有多余的 ✗
3. 别用「旁路模式」当回归：`-NoGui` 分支会绕开 GUI 才有的机制（见 H6）

### 10. 「CI 是绿的」和「用户那条路能走」之间，隔着一个问号

问的是：**这条 CI 到底跑的是哪条路？**

本项目（square-formation）的 CI 跑的是 `-NoGui`：它自己轮询任务句柄，
**根本不经过 GUI 的刷新机制**；而同一个脚本在 GitHub 的 runner 上 `System.Drawing` 能解析，
在用户机器上却不能（见 H1）。两头一凑，CI 绿灯，用户的机器上永远转圈。

**做法**

1. CI 里要有一条**真走用户路径**的作业（真 GUI、真 .cmd、真解压后的包）
2. 加完这条 CI 之后，**故意制造一次故障**（删掉那个 `Start()`），确认它**会红**
   —— 不红就说明这条 CI 根本没测到你以为的那一段
3. CI 的作业名要写清楚**跑的是哪条路**，别都叫「smoke test」

---

## H. Windows 启动器与打包分发

> 这一组全是 square-formation 踩出来的，主题是：**怎么让一个「双击就能用」的 Windows 程序可靠地跑起来**。
> 核心结论一句话：**启动器是独立的软件，它有自己的语法（cmd.exe）、自己的运行时（.NET 程序集加载时机）、
> 自己的分发格式（zip 目录层级）。把这三样当「附属品」写，出问题的一定是这三样。**

### H1. PS 5.1 里 `System.Drawing` / `System.Windows.Forms` **不会自动加载**

**现象**：GUI 启动器**一闪而过**，命令行里只剩一行
`Unable to find type [System.Drawing.Color].`，退出码 1。

**真因**：Windows PowerShell 5.1（.NET Framework）把这两个程序集放在 GAC 里，**不自动加载**。
脚本顶层写了 `$clrNavy = [System.Drawing.Color]::FromArgb(...)`，脚本**一加载就崩**。
而 `Add-Type -AssemblyName System.Drawing` 藏在 `New-WizardForm` 里面——
那个函数要等向导被调用才执行，**比顶层晚了一步**。

**解法**

```powershell
# 必须是脚本的早期动作，排在任何 [System.Drawing.*] / [System.Windows.Forms.*] 之前
try { Add-Type -AssemblyName System.Windows.Forms -ErrorAction Stop } catch { }
try { Add-Type -AssemblyName System.Drawing    -ErrorAction Stop } catch { }
try { $null = [System.Reflection.Assembly]::LoadWithPartialName("System.Drawing") } catch { }
```

再把颜色改成**惰性求值**（放进一个函数里，等程序集就绪才算），脚本顶层就不该出现任何类型字面量。

**怎么自证**

1. 裸 PS 5.1 里试 `[System.Drawing.Color]::FromArgb(1,2,3)` —— 报 TypeNotFound 就是会中招的机器
2. CI 里必须用 `shell: powershell`（真 5.1）跑，**不能只用 pwsh**（PS 7 里 `System.Drawing.Primitives` 本来就在运行时里）

### H2. cmd.exe 的 `if ( ... )` 块里，**裸的 `)` 会提前闭合代码块**

**现象**：双击 `.cmd`，黑窗一闪，屏幕上只留下一句
`nor was unexpected at this time.`，退出码 255，**后面的命令一条都没执行**。

**真因**：

```cmd
if not defined PSEXE (
  echo [ERROR] Neither PowerShell 7 (pwsh) nor Windows PowerShell 5.1 was found.
)
```

`(pwsh)` 的右括号把代码块**提前关掉了**。cmd.exe 解析这条复合语句时就把错误报出来——
**跟条件成不成立无关**，哪怕 `PSEXE` 定义得好好的也一样炸。
报错信息里的 `nor` 就是那个括号后面的半句被当成了命令。

**解法**：块内要打印括号就转义 `^(pwsh^)`；或者干脆不用括号（写成 `pwsh -`）。

**怎么自证**

1. `cmd /c xxx.cmd` 看**退出码**（255 = 解析失败，不是业务失败）
2. 门禁里给 `.cmd` 加一条**括号配对计数**规则（允许 `^` 转义）
3. 注意：`rem` 注释行里的括号在块**外**无害，但在块**内**同样会提前闭合

### H3. `set "VAR=""`（3 个引号）把值设成**一个引号字符**，不是空

**现象**：`if not defined PSEXE` 永远为假，回退分支永远不执行；
`start "" "%PSEXE%" ...` 报 `The system cannot find the file`。

**真因**：cmd 的 `set "名=值"` 写法会剥掉**首尾**两个引号。
`set "PSEXE=""`（3 个引号）剥掉首尾之后剩下 `PSEXE="` —— 值是**一个引号字符**，不是空字符串。
于是「未定义」这个判断永远不成立。

**解法**：清空变量就写 `set "VAR="`（**2 个引号**）。

**怎么自证**

```cmd
cmd /c 'set "V="" & if defined V (echo DEFINED) else (echo UNDEFINED)'   :: DEFINED  <- 错
cmd /c 'set "V="  & if defined V (echo DEFINED) else (echo UNDEFINED)'   :: UNDEFINED <- 对
```

### H4. `ProcessStartInfo.Arguments` 里 **6 个双引号 = 2 个引号字符**

**现象**：向导点了「打开」，python 报
`can't open file 'C:\...\run.py 8799'` —— **路径和端口被粘成了一个文件名**，退出码 2。

**真因**：

```powershell
# 错：开头是 6 个引号（=2 个引号字符），结尾是 4 个（=1 个），引号不配对
$psi.Arguments = """""" + $runPy + """" + " " + $port
```

PowerShell 里 4 个双引号 = **1 个**引号字符，6 个 = **2 个**。
所以实际拼出来的是 `""C:\...\run.py" 8799` —— 开头多一个引号，
路径和端口就并成了一个参数。

**解法**

```powershell
$psi.Arguments = '"' + $runPy + '" ' + $port            # 对
```

**怎么自证**：**别只看拼出来的字符串**——真的起一个进程，把 argv 打出来：

```powershell
python -c "import sys;print(sys.argv)"   # 看清楚到底切成了几个参数
```

### H5. WinForms `Timer` **不 Start 就永远不会触发**

**现象**：窗口正常弹出来，**不报错、不闪退**，但界面永远停在「正在检查 Python…」，
用户等一分钟也不动，只能自己关掉。

**真因**：GUI 的心跳是 `$timer.Add_Tick({ On-Tick })`；`On-Tick` 负责
「问后台任务好了没 → 拿到结果 → 刷新界面」。计时器被创建、被 `Stop()`，
**从头到尾没有 `Start()`** —— 于是这段逻辑一次都没跑过。
脚本语法完全合法，CI 也绿（见 H6）。

**解法**

```powershell
$timer.Start()        # 放在 [void]$form.ShowDialog() 之前
```

**怎么自证**：**别看代码，看日志**。让脚本在**每个状态转换处**写一行日志：

```
20:48:37  wizard start
20:48:38  form shown (the GUI is up)
20:48:38  detect done: VerOk=True Path=E:\Anaconda3\python.exe
```

卡死的脚本，日志会**停在某一行不动**；正常推进的脚本，日志会一行行往下走。
这一行日志比任何静态检查都值钱。

### H6. CI 跑的是「旁路模式」，绿了也证明不了 GUI 能用

**现象**：CI 全绿，用户电脑上 GUI 永远转圈。

**真因**：CI 跑的是 `-NoGui` 分支，它自己 `while (-not $job.Handle.IsCompleted)` 轮询，
**根本不经过 GUI 那套 Timer**；另一边，GitHub runner 上 `System.Drawing` 能解析，
用户机器上不能（见 H1）。两头一凑，就出现「CI 绿 / 用户机器死」。

**解法**：CI 里加一条**真跑 GUI 路径**的作业，并断言日志里出现了预期的那一行。

**怎么自证**：加完这条 CI 之后，**故意制造一次故障**（把 `Start()` 删掉）跑一次 CI，
确认它**会红**。不红就说明这条 CI 没测到你以为的那一段。

### H7. 压缩包**自带一层目录** + 解压进同名目录 = 入口套两层

**现象**：用户说「PowerShell 找不到对应文件」「环境套了太多层」。

**真因**：zip 内部是 `square-formation/...`，用户又把它解压进 `F:\square-formation\`，
结果变成 `square-formation\square-formation\`，入口文件（`Start.cmd`）藏到了第二层。

**解法**：二选一——

1. 包做**扁平**（zip 根目录直接是 `Start.cmd` / `run.py` / `launcher`）
2. 保持分层，但在 README 和 `.cmd` 里写清「解压到哪里，入口就在哪里」，
   并在 `.cmd` 里做一层兜底查找（先找 `.\launcher\`，再找 `.\square-formation\launcher\`）

**怎么自证**：把包解压到**空目录**里跑一遍，看 `Start.cmd` 在不在第一层。

### H8. `.gitignore` 必须是**唯一事实源** —— 打包和上传都去读它

**现象**：`pip install -e .` 生成的 `src/*.egg-info/` 被打进了给用户的 zip，
还**传进了 GitHub 仓库**。

**真因**：打包脚本和上传脚本各自写死了一份「跳过名单」，
跟 `.gitignore` 越走越远，`.gitignore` 里新加的规则它们根本不知道。

**解法**：两个脚本都**直接解析 `.gitignore`**（目录规则 / 文件名通配 / 相对路径三类分开处理）。

**怎么自证**：往副本里**故意注入** `egg-info/`、`runtime/`、`env/`、`.coverage`、
`__pycache__/`，跑一次打包，断言包内一个都没有（本次实测：注入 10 个垃圾文件，
包内仍是 55 个，垃圾全挡住）。

### H9. 测试里写死**绝对路径** → CI 必红

**现象**：本地全绿，CI 挂在「找不到文件」。

**真因**：测试指向作者自己机器上的 `/workspace/attachments/.../名册.docx`，
仓库里没有这个文件，也没有兜底。

**解法**：外部文件一律走**环境变量**（本项目用 `SF_ROSTER`），
并且**拿不到就 `skip`**，绝不能让 CI 因为缺外部依赖变红。

**怎么自证**：不设环境变量跑一遍 pytest，应该看到 `skipped` 而不是 `failed`
（本次实测：22 passed / 1 skipped，退出码 0）。

### H10. 「不适用」的条件也画成红叉 → 用户以为算错了

**现象**：条件核验区永远挂着一个红叉「✗ 条件4 整列递增」，
而同一份结果的 `violations` 明明是 **0**。

**真因**：后端返回了**全部**检查项，前端全部渲染；
可这个队形的排列方式根本不需要那一条（`required_keys(order)` 决定哪几条才算数）。
用户看到红叉，第一反应是「这软件算错了」。

**解法**：后端多返回一个 `required_conditions` 列表，前端只渲染这几条：

```javascript
const required = data.required_conditions || null;
Object.entries(data.conditions || {}).forEach(([key, ok]) => {
  if (required && required.indexOf(key) < 0) { return; }
  // ...
});
```

**怎么自证**：在浏览器里真跑一次计算，看条件区还有没有多余的 ✗。

### H11. i18n 函数**少传语言参数**会静默回退成中文

**现象**：英文界面里混进中文句子——标题是英文，正文是中文。

**真因**：`Get-Text "block_hint"` 少了 `-Lang`；取不到语言时它**默认回退中文表**，
而且**不报错**。`Get-Text "btn_self" $Lang`（传了）和 `Get-Text "pick_manual"`（没传）
挨在一起，肉眼很难发现。

**解法**：语言参数一律显式传；门禁加规则，检查 `Get-Text` / `Format-Text` 的调用。

**怎么自证**：切成英文，把每个页面都走一遍。

### H12. 启动失败必须**留痕**，否则「一闪而过」没法查

**现象**：双击启动器，什么都没发生，用户只能描述一句「运行不了」。

**真因**：脚本在加载期就退出，而控制台被 `-WindowStyle Hidden` 关掉了，
屏幕上什么都不剩 —— **连报错都没有，更没有日志可查**。

**解法**

1. 脚本顶层加 `trap`：任何没被接住的错误都写 `startup.log`（**第几行 + 什么错**）
2. 同时写一个失败标记文件（`wizard-err.flag`）；`.cmd` 等这个文件，失败就把日志**显示出来**
3. 成功也写一个标记（`wizard-ok.flag`），`.cmd` 据此判断「向导起来了」
4. `.cmd` 等待要有**上限**（本项目 30 次约 30 秒），超时要当失败处理，别静默退出 0

**怎么自证**：故意让脚本在第 N 行抛异常，跑 `.cmd`，看它是否把 `startup.log` 打出来。

---

### H13. i18n 模板的**占位符个数**和**实参个数**必须对得上，且不能拼出重复词

**现象**：向导界面显示「找到了 **Python Python**（版本 3.13）。」—— 同一个词连着出现两次。

**真因**：模板里硬编码了 `Python`，调用点又传了一个 `"Python"`，两处撞在一起。
同一个 key 在**中文表和英文表里各有一份**，两边的占位符个数还可能不一样 ——
按 key 去重的话，中英文的不一致会被悄悄吃掉。

**解法**

1. 模板占位符个数 == 调用点实参个数（少传一个，模板里的**字面量**就原样露在文案上）
2. 拼装结果里不能出现**相邻重复词**（英文词重复、中文词重复都要管）
3. 中英文两张表**分别**校验，按定义逐条查，不要按 key 合并
4. 变量参数静态不可知时，把占位符填成 `⟦n⟧` 标记再查重复 —— 照样能抓出
   「模板字面量 + 参数撞车」这一类

**怎么自证**：门禁加两条规则（`I18N-002` 查数量、`I18N-003` 查重复词），然后
**故意把真文件改回 bug 版**跑一次门禁，确认它会红；再还原，确认字节一致。

> 本次实测：注入 2 处 bug → 命中 `I18N-002`/`I18N-003` 各 1 条 → 门禁退出码 1 →
> 还原后 sha256 完全一致 → 退出码 0。**只靠"反向自测"不算数，必须拿真文件试一次。**

---

## I. Windows 打印与出图

> 这一组来自 2026-12-18 的一次真机事故：AutoCAD 2027 出图时**整机卡死**。
> 主题是**第三方虚拟打印机**、**绘图设备列表**，以及**出图前的保命文件**。
> 和 A–H 组一样，根子都在 **Windows 的默认行为**，不在任何一方软件的 bug。

### I1. 第三方虚拟打印机能把宿主软件一起挂死

**现象**：AutoCAD 里点「打印到 PDF」，等两分钟没反应，任务管理器里 `acad.exe` 变成「未响应」，
整台机器跟着卡住；任务管理器里还看到 WPS 的进程在跑。

**真因**：选的设备「导出为WPS PDF」其实是 **WPS 装进系统的虚拟打印机**
（驱动 `Kingsoft Virtual Printer Driver`，文件在 `C:\Windows\System32\spool\DRIVERS\x64\3\kvpui64.dll`）。
AutoCAD 选 **Windows 系统打印机**时走的是 **GDI 打印子系统**，把绘图数据喂给那个驱动；
驱动那边挂住了，AutoCAD 就一直等它返回 —— **AutoCAD 本身没问题**。

**怎么定位**：AutoCAD 自己记了出图日志
`%LOCALAPPDATA%\Autodesk\AutoCAD <版本>\<语言>\PlotandPublishLog.CSV`，
每笔作业都带**设备名 / 开始时间 / 完成时间 / 最终状态**。对着看，
挂死那笔写着「被取消」且耗时异常（本次：2 分 03 秒）。

**解法**

1. 出图只用 AutoCAD 原生 **PC3** 设备：`DWG To PDF.pc3` 实测 **1–3 秒**，
   `Microsoft Print to PDF` 要 **17–57 秒**，第三方虚拟打印机会**挂死**
2. 或者把这个系统打印机从绘图对话框里藏掉（见 I2）
3. 别的软件（Word / PPT / 浏览器打印 PDF）走的是同一套 GDI 打印栈，**会踩同一个坑**；
   必要时直接从系统里删掉那个打印机（驱动和端口可留，可还原）

**怎么自证**：出图日志里逐笔核对「设备名 + 耗时」；换 `.pc3` 再出一次，耗时应该掉到几秒。

### I2. AutoCAD 的 `HideSystemPrinters` 开关，**只能在 AutoCAD 里改**

**现象**：想用注册表把绘图对话框里的系统打印机藏掉，改完注册表、重启 AutoCAD —— 没用，还是那个列表。

**真因**（三条叠在一起）

1. `HideSystemPrinters` **不是系统变量**，是 AutoLISP 环境变量；
   注册表键在 `HKCU\Software\Autodesk\AutoCAD\Rxx.x\<产品码>\Profiles\<配置名>\General`
2. **AutoCAD 退出时会把内存里的设置写回注册表** —— 运行期间手改注册表，退出时就被覆盖
3. 你机器上 `LISPSYS = 1`，**AutoLISP 整个被禁用**；网上常见的
   `(setenv "HideSystemPrinters" "1")` 在命令行会被直接拒绝

**解法**：`OPTIONS` →「打印和发布」→ 勾选「**隐藏系统打印机**」→ 确定。
点确定后，AutoCAD 自己就把注册表写成 1。

**怎么自证**：改完看 `Profiles\<配置名>\General\HideSystemPrinters` 是不是 1 ——
**必须是 AutoCAD 自己写进去的才算数**（手改的不算数，见第 2 条）。

### I3. 崩溃 / 挂死之前，`.sv$` 才是真正的救命文件

**现象**：AutoCAD 卡死后满世界找图，发现磁盘上**根本没有那个 `.dwg`**。

**真因**：`%TEMP%` 里的 `*.sv$` 是 AutoCAD 的**自动保存 / 自动恢复文件**，
AutoCAD 崩溃或被强杀后就是靠它恢复的。它的文件头是 `AC1032`，
**就是合法 DWG 格式**，改扩展名就能直接打开。

**解法**：出图这类容易出事的操作前，先确认 `%TEMP%` 里有对应的 `.sv$`；
一旦出事，整目录复制走，再改名成 `.dwg` 存档。

**怎么自证**：`Get-ChildItem $env:TEMP -Filter '*.sv$'` 看时间戳跟最后一次操作对不对得上
（本次实测：卡死后自动保存停在 22:42:34，抢在丢图前复制出来，头部校验 `AC1032`）。

### I4. 系统删打印机这类动作，**别指望自己一把梭**

**现象**：想用脚本直接删掉那个虚拟打印机，脚本被本地安全策略拦了。

**真因**：删除类命令（`Remove-Printer` 之类）在带安全策略的环境里会被拦，
而且策略往往**明确禁止**用别的命令、脚本或 API 绕道 —— 那是设计意图，不是故障。

**解法**：把最后一步交给人。脚本只负责**把窗口开到该点按钮的地方**
（本例：打开该打印机的属性窗口），删除按钮由用户自己点。
需要可还原的话，先存一份完整快照（打印机 / 驱动 / 端口），照着加回来即可。

**怎么自证**：跑完脚本确认目标**还在**（没被偷偷删掉），再由用户点删除。

---

## 附：这些问题**不是** dsh 的 bug

| 现象 | 真正的归属 |
|---|---|
| 路径变 `???` | cmd.exe 按 ANSI(936) 读 UTF-8 |
| 脚本注释乱码 | PS 5.1 按 ANSI 读无 BOM 的 .ps1 |
| `Cannot convert System.String[] to System.Int32` | PowerShell 集合/类型语义（A1/A3/A6） |
| 「已就绪」但行为没变 | 告警文案把「没做」和「做了但没生效」混了（A5/C4） |
| ASR 一条没设上 | 把「读不到」当成了「不存在」（D1） |
| GPU 重启后没了 | 驱动类 ASR 规则延迟发作（D4） |
| dsh 崩了但没日志 | SAC 的拦截不写保护历史记录（D7） |
| GUI 一闪而过 | PS 5.1 不自动加载 `System.Drawing`（H1） |
| `.cmd` 报 `nor was unexpected` | cmd.exe 的代码块被裸 `)` 提前闭合（H2） |
| 启动器窗口一直转圈 | WinForms Timer 没 `Start()`（H5） |
| CI 绿但用户机器上死 | CI 跑的是旁路模式（H6） |
| 出图时整机卡死 | 第三方虚拟打印机挂死，宿主软件在等它返回（I1） |
| 改了注册表不生效 | AutoCAD 退出时会把内存里的设置写回注册表（I2） |
| 找不到刚画的图 | `.sv$` 自动保存文件才是救命的那一份（I3） |
