# 贡献指南 · Contributing

感谢参与。这个仓库的价值全在**踩坑记录**上，所以：

## 提交一个坑

请写清楚四件事，缺一不可：

1. **现象** —— 屏幕上**原样**看到什么？（贴原始输出，不要转述）
2. **真因** —— 根子在哪儿？是语言语义 / 系统默认行为 / 上游项目？
3. **解法** —— 改了什么，为什么这么改能解决
4. **怎么自证** —— 怎么验证确实修好了（命令 + 期望输出）

最欢迎的补充是**对照组实验**：改 A / 删 A / 换顺序，看生效值变不变。
这是把「我猜修好了」变成「我证明了修好了」的唯一办法。

## 提交一个脚本

硬性要求（仓库的 `scripts/tools/validate-delivery.mjs` 会检查）：

| 要求 | 原因 |
|---|---|
| **UTF-8 with BOM，且只有一个 BOM** | PS 5.1 按 ANSI(936) 读无 BOM 的 `.ps1`，中文注释全乱码 |
| 开头 `[Console]::OutputEncoding = UTF8` + `$OutputEncoding = UTF8` | 终端输出不乱码 |
| **只兼容 Windows PowerShell 5.1** | 目标机大多没有 PS 7 |
| 禁用 PS 7 语法 | `? :`、`??`、`?.`、`&&`、`-Parallel`、`-AsHashtable`、`Join-String`、`Test-Json`、`$IsWindows` |
| 读文件显式指定编码 | `Get-Content` 不带 `-Encoding` 时 5.1 与 7 行为不同 |
| 写文件显式指定编码 | `Set-Content -Encoding UTF8` 在 5.1 上会写 BOM |
| 写文件的脚本用 `$ErrorActionPreference = 'Stop'` + `trap` | 防静默失败（A5） |
| 写回前 + 写回后各做一次自检 | 防止写出半成品配置 |
| **绝不写死用户的绝对路径** | 用 `$env:USERPROFILE` / `$env:APPDATA` 展开 |
| 绝不内嵌任何密钥 | 一律走环境变量或 Windows 凭据管理器 |

提交前跑一遍：

```powershell
node .\scripts\tools\validate-delivery.mjs .\
```

## 提交一个改动

1. **一个坑一条提交**，不要打包
2. commit message 里写清「现象 → 真因 → 解法」
3. 如果改了脚本逻辑，**同时更新** `docs/pitfalls.md` 对应条目
4. 不要提交 `.bak` / `*.orig` / `*.db` / 密钥类文件（`.gitignore` 已挡）

## 环境

见 `docs/reference-environment.md`。
