# dsh-windows-toolkit

> 在 **Windows 11** 上把 [DeepSeek Harness](https://github.com/deepseek-ai) 部署成
> **本地模型 + 跨会话长期记忆 + 后台常驻 + 防银狐加固** 的一整套脚本与踩坑手册。

---

## English summary

A battle-tested script kit for deploying **DeepSeek Harness (dsh)** on Windows 11,
wired to a **local Ollama model**, with a **zero-dependency long-term memory MCP server**,
**background/auto-start**, and **Defender hardening**.

The real value of this repo is not the scripts — it is
**[docs/pitfalls.md](docs/pitfalls.md)**: 70 hard-won traps, each written as
**symptom → root cause → fix → how to prove the fix**, covering
PowerShell 5.1 language semantics, Chinese-username encoding disasters,
dsh's patch/preset merge semantics, Defender ASR behaviour, and Ollama/GPU quirks.

- Full English version: **[README.en.md](README.en.md)**
- Pitfall manual: **[docs/pitfalls.md](docs/pitfalls.md)** (Chinese)
- Reference environment: **[docs/reference-environment.md](docs/reference-environment.md)**

**Target environment:** Windows 11 26H2 · Windows PowerShell **5.1 only** ·
Intel Arc integrated GPU (no dGPU) · dsh 0.2.2-rc.5 · Ollama 0.40.x

**License:** MIT

---

## ⚠ 使用前必读 · Disclaimer

- 本仓库与 **DeepSeek / 联想 / Ollama 官方没有任何关系**，纯属个人实践整理。
- 部分脚本会**修改系统安全设置、注册表、装卸软件**：
  - `harden-defender.ps1` 需要**管理员权限**，会下发 ASR 规则（7 阻止 + 8 审核 + 1 禁用）
  - `fix-smart-app-control.ps1` 会改 SAC（智能应用控制）状态
  - `install-ollama-cn.ps1` 会装软件；`fix-ollama-dual-instance.ps1` 会改开机自启项
- **先读再跑**。凡是要真正动手的脚本，默认都是**只读/只报告**模式，
  必须显式加 `-Apply` 才会改东西。
- 脚本是针对 **Windows 11 26H2 + Windows PowerShell 5.1** 写的，
  换版本/换系统行为可能不同。
- **任何脚本出问题，先看它自己末尾的摘要表**（很多脚本的结论就写在那里），
  不要只看中间某一行就下结论。

### 这个仓库**故意不包含**什么

| 不包含 | 为什么 |
|---|---|
| 简历 / 求职材料 | 个人材料不放公开仓库 |
| 任何密钥、token、邮箱、真实用户名 | 已全量脱敏；发布前有自动扫描门禁（真名 / 邮箱 / token / 手机号 / 身份证 / 绝对路径） |
| 模型权重、记忆库文件 | 体积大且属于本机数据，`.gitignore` 已排除 |
| 联想应用商店 / 电脑管家的私有配置 | 只在文档里讲**原理和官方开关**，不附带任何人的实际配置 |

## 我做了什么 · What I built

> **一句话**：一个非科班学生，为了让自己的笔记本变成一台「能长期用、不联网也能用、还不会被银狐偷走」的本地 AI 助手，
> 逆向了一个新工具的内部机制、踩了 70 个坑、把每一个坑都写成了可复现的文档。

### 成果

| | |
|---|---|
| **48 个 PowerShell 脚本 + 1 个自研 Node 服务 + 5 个 Node 工具** | 从零安装到后台常驻、开机自启、长期记忆、安全加固，全流程覆盖 |
| **踩坑手册** | 70 个真实陷阱 + 10 条通用自检纪律（2026-12-28 实测；手册随订正增长，引用前请按当时实测重数），每条写成「现象 → 真因 → 解法 → **怎么自证**」 |
| **48/48 自动校验通过** | 真 PowerShell 解析器 + tree-sitter + 交付体检三道关，全绿；门禁另有**反向测试**兜底 |
| **零外部服务** | 长期记忆库用 Node 内置 `node:sqlite` 实现，不依赖任何第三方记忆 SaaS |
| **本地模型 100% 跑在 GPU 上** | Intel Arc 核显，无独显；上下文压到 32768，模型可见工具从 **41 砍到 18** |
| **Defender 行为层加固** | ASR 16 条规则（7 阻止 + 8 审核 + 1 禁用），每条**下发后回读验证** |

### 真正难的，不是写代码

写这些脚本本身不难——难的是**搞清楚它为什么不对**：

- **上游工具的配置语义**是黑盒。同一份配置写两遍，其中一份永远不生效、**还不报错**。
  我用**对照组实验**（改 A / 删 A / 换顺序）证明了它确实是死的，才敢动手删。
- **脚本报着错继续跑还打印 `[OK]`**。一层是 PowerShell 的语言语义，一层是
  `$ErrorActionPreference = 'Continue'`。结果是我以为改成功了，文件其实没变。
  修完我加了**写回前 + 写回后双自检**，不过就退出。
- **安全策略里藏着一个「读不到 ≠ 不存在」的陷阱**：读表失败被当成「本机没这条规则」，
  于是 16 条规则一条没设上，**全程零报错**。
- **中文用户名 + PowerShell 5.1** 的 ANSI 解码，让路径变成了 `???`，
  而且同一个现象其实有**三个完全不同的真因**，必须先看字节再下结论。

### 方法

1. **不猜，只对照** —— 改一个值，同时跑「改 / 删 / 换序」三组，用生效值说话
2. **脚本自己体检** —— 写系统的脚本先备份、写前写后各自检一次，不过就 `exit 1`
3. **每个坑都留证据** —— 整棵配置树的逐条 diff、事件日志的 GUID 分类、回读验证
4. **写下来** —— 整整一本手册，所以**下一个人不用再踩一遍**

> 详细清单见 **[`docs/pitfalls.md`](docs/pitfalls.md)**。

---

## 这是什么

把 dsh 跑起来这件事，真正难的不是「装个 npm 包」，而是后面这一串：

- 让**本地 8B 模型**当引擎（而不是每次都调云端 API）
- 上下文窗口**别把模型撑爆**（核显 16GB 显存 + 32GB 内存）
- 给它接一个**跨会话的长期记忆**（不依赖任何第三方记忆服务）
- 让它**关掉终端还活着**、**开机自启**
- 在**防银狐**的前提下别把 dsh 自己拦死

这五件事里有**几十个坑**，而且绝大多数是 **PowerShell 5.1 的语言语义** 和
**Windows 默认行为**踩出来的。本仓库把这套东西打包成 **48 个脚本 + 一本踩坑手册**。

> ⚠️ **脚本会改你的系统配置**（Defender 规则、注册表 SAC 开关、用户目录下的 patch 文件）。
> 每一个会写系统的脚本都**先备份、后自检**，并且默认只打印不改；
> 真正生效需要显式加开关（如 `-Apply`）。

## 快速开始

> 所有命令在 **Windows PowerShell 5.1** 里跑。**不要**用 PowerShell 7 ——
> 脚本刻意只兼容 5.1（很多目标机上根本没有 7）。

### 0. 准备

```powershell
# 下载本仓库到任意目录（示例用 F:\dsh-toolkit）
cd F:\dsh-toolkit

# 确认你的 PowerShell 版本 —— 必须是 5.1
$PSVersionTable.PSVersion
```

### 1. 装 dsh

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\install\setup-dsh.ps1 -Port 3080
```

### 2. 装 Ollama + 拉本地模型

国内网络先跑 `install-ollama-cn.ps1`（换镜像源）：

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\install\install-ollama-cn.ps1
powershell -ExecutionPolicy Bypass -File .\scripts\install\setup-ollama-local.ps1 -Model qwen3:8b -ContextLength 32768 -AutoStart
```

验证**真的跑在 GPU 上**（核显机器必须 100% GPU，掉 CPU 就是没成）：

```powershell
ollama ps
```

### 3. 记忆库（零依赖单文件 MCP 服务）

```powershell
# 3.1 把 memory-server.js 放到一个**纯 ASCII 路径**（中文路径会被 ANSI 吃掉）
Copy-Item .\scripts\memory\memory-server.js F:\memory-server.js

# 3.2 初始化并注册到 dsh
powershell -ExecutionPolicy Bypass -File .\scripts\memory\setup-memory.ps1 -Profile web

# 3.3 修 patch（中文路径 / 路径错位都在这一步修）
powershell -ExecutionPolicy Bypass -File .\scripts\memory\fix-mcp-memory.ps1 -Profile web -ServerJs F:\memory-server.js
```

### 4. 配 API Key（走 Windows 凭据管理器，不落盘明文）

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\config\setup-deepseek-api-key.ps1
```

### 5. 调优：窗口 / 工具集 / 压缩策略

这是**最重要的一步**。它做三件事：

1. 把 `contextWindow` / `maxTokens` 调到本地模型跑得动的值
2. 把模型可见工具从 **41 个精简到 18 个**（本地 8B 扛不住那么多工具定义）
3. 把**压缩策略配到 preset 里**（dsh 的工具和压缩策略都住在 preset 里，顶层 patch 打不到）

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\config\tune-local-profile.ps1 -ContextWindow 32768 -MaxTokens 2048 -HeadroomTokens 1024

# Ollama 侧必须 >= dsh 侧，否则模型答到一半被截断
powershell -ExecutionPolicy Bypass -File .\scripts\config\set-ollama-ctx.ps1 -ContextWindow 32768
```

改完**完全退出并重启 Ollama 和 dsh**，并**新开一个会话**（老会话保留旧 preset）。

### 6. 后台常驻 + 开机自启

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\install\start-dsh-background.ps1
# 停止：
powershell -ExecutionPolicy Bypass -File .\scripts\install\start-dsh-background.ps1 --Stop
```

### 7. 防银狐加固（可选但推荐）

先**看**再**改**：

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\security\diag-asr.ps1
powershell -ExecutionPolicy Bypass -File .\scripts\security\harden-defender.ps1
```

确认无误后真正下发（会写 Defender 全局配置，**先备份**）：

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\security\harden-defender.ps1 -Apply
powershell -ExecutionPolicy Bypass -File .\scripts\security\check-gpu-asr.ps1
```

### 8. 核验

```powershell
# 量一下当前会话实际发了多少工具给模型
node .\scripts\tools\print-tools.mjs

# 从会话日志捞错误
node .\scripts\tools\diag-session-err.mjs

# 交付文件自检（BOM / 乱码 / PS 5.1 兼容 / 集合展开安全）
node .\scripts\tools\validate-delivery.mjs .
```

### 9. Ollama 升级后体检（**每次升级都跑一次**）

Ollama 升级 = 重装，会动到模型目录、自启链、镜像环境变量，
**还可能把上下文窗口（num_ctx）打回默认值** —— 最后这个最阴，
表现为「模型答到一半断掉」但**全程零报错**。

`check-after-upgrade.ps1` 做 **9 层体检**，
末尾有一张摘要表，**截图那一张就够**：

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\diagnose\check-after-upgrade.ps1
```

> **想知道「这次更新到底落地没有」**，加上 `-ExpectVersion`：
>
> ```powershell
> # 联想商店这次推的是 0.40.20 —— 实际低于它就报「更新没落地」
> powershell -ExecutionPolicy Bypass -File .\scripts\diagnose\check-after-upgrade.ps1 -ExpectVersion 0.40.20
> ```
>
> **不给这个参数时，版本比较只作提示、不参与 OK/FAIL** ——
> 因为脚本无从得知「你是不是期待这次升级」。
> 硬把「版本和上次一样」判成「升级成功」，就是在给你**假的安全信号**。

| 层 | 查什么 |
|---|---|
| 1 | 服务与版本（顺便判断是不是降级） |
| 2 | 对话模型 / 嵌入模型还在吗 |
| 3 | 模型目录还在吗、占多少空间 |
| 4 | 魔搭镜像环境变量（升级后最容易丢） |
| 5 | 有几份 `ollama.exe`（多于一份 = 有重复实例） |
| 6 | 开机自启链完整吗、11434 被几个进程监听 |
| 7 | thinking 还能不能关（用实测 token 数判断，不看配置文本） |
| 8 | **上下文窗口（num_ctx）对得上吗** |
| 9 | **安装残留**：更新被拦下后，安装器进程还在不在 |

## 脚本清单

### `scripts/install/` —— 部署

| 脚本 | 作用 | 关键参数 |
|---|---|---|
| `setup-dsh.ps1` | 装 dsh（npm + Web UI + 工作区） | `-Port` `-Workspace` `-SkipInstall` `-NoLaunch` |
| `setup-ollama-local.ps1` | 装/配 Ollama，拉模型、设 num_ctx、建自启 | `-Model` `-ContextLength` `-Install` `-AutoStart` |
| `install-ollama-cn.ps1` | 国内网络：换镜像源 | — |
| `fix-ollama-autostart.ps1` | 修「开机找不到 start-ollama-gpu.cmd」（中文路径被读成 ???） | — |
| `fix-ollama-dual-instance.ps1` | 封死**官方桌面托盘 App** 的开机自启，消除「两个 Ollama 抢 11434」 | `-Apply` `-Restore` `-KeepTrayApp` |
| `finish-setup.ps1` / `continue-setup.ps1` | 收尾 / 断点续装 | — |
| `start-dsh-background.ps1` | 后台常驻 + 开机自启 | `--Stop` `-Port` `-Open` |

### `scripts/config/` —— 配置调优

| 脚本 | 作用 | 关键参数 |
|---|---|---|
| `tune-local-profile.ps1` | **窗口 + 工具集 + 压缩策略**（主力脚本） | `-ContextWindow` `-MaxTokens` `-HeadroomTokens` `-Profile` `-DshHome` `-KeepAllTools` `-WhatIf` |
| `set-context-window.ps1` | 只改 contextWindow | — |
| `set-ollama-ctx.ps1` | 设 Ollama 的 num_ctx | `-ContextWindow` `-Scope User/Machine/Both` |
| `set-thinking-off.ps1` | 关掉「雷霆大思考」（reasoningEfforts.off = none） | — |
| `setup-deepseek-api-key.ps1` | 密钥入库（**掩码显示，不打印明文**） | `-Key` `-SkipRestart` |

### `scripts/security/` —— Defender / SAC

| 脚本 | 作用 | 关键参数 |
|---|---|---|
| `harden-defender.ps1` | 实时保护/云保护/网络保护/CFA/ASR 一键加固 + **回读验证** | `-Apply`（不加只预览） |
| `diag-asr.ps1` | 体检：Windows SKU / Defender 模块 / **能不能设 ASR** / 当前规则 | — |
| `check-gpu-asr.ps1` | 显卡基线 + 显示设备健康 + Ollama GPU 占用 + ASR 事件**按 GUID 分类** | `-Warmup` |
| `check-sac.ps1` | 智能应用控制状态与拦截日志 | — |
| `fix-smart-app-control.ps1` | SAC 开关（0=关 1=开 2=评估） | `-State` `-ShowCmd` |
| `fix-native-addon.ps1` / `fix-native-deps.ps1` | 修未签名原生 .node 依赖 | — |
| `guard-ollama-updates.ps1` | Ollama 自动升级的 **4 条通道**体检 + 精确关法（用**官方开关**，不锁死任何软件） | `-Apply` `-Undo` |

### `scripts/memory/` —— 长期记忆

| 脚本 | 作用 | 关键参数 |
|---|---|---|
| `memory-server.js` | **零依赖单文件** MCP 记忆服务（node:sqlite + FTS5 trigram + 可选向量 RRF） | — |
| `setup-memory.ps1` | 初始化库、注册 MCP、拉嵌入模型 | `-Profile` `-EmbedModel` `-Unregister` |
| `fix-mcp-memory.ps1` | 修 patch 里的中文路径 / 路径错位 | `-Profile` `-ServerJs` |
| `verify-memory.ps1` | 权威验收：**绕过模型直接查库** | — |
| `check-memory-tools.ps1` / `check-memory-bank.ps1` | 工具可见性 / 旧库迁移 | `-Path` |
| `diag-memory.ps1` / `diag-mcp-memory.ps1` | 诊断 | `-Dir` |

### `scripts/diagnose/` —— 诊断

`diagnose-stall` · `check-after-upgrade` · `check-provider` · `check-scripts` ·
`check-balance` · `check-toolset` · `check-ollama-mirror` · `test-network` ·
`test-local-model` · `identify-local-models` · `bench-download` ·
`diag-context-err` · `diag-llama-crash` · `diag-ollama-model` · `fix-llama-crash` ·
`diag-ollama-port-conflict`（**两个 Ollama 抢 11434 端口**，靠父进程链定位真凶）
`check-github-access`（**测你能不能到达 GitHub**，分清「网页挂了」和「表单填错了」）

### `scripts/tools/` —— 工具

| 脚本 | 作用 |
|---|---|
| `print-tools.mjs` | 量一下**当前会话实际发了多少工具**给模型 |
| `diag-session-err.mjs` | 从会话日志按关键词捞错误 |
| `clear-store-pending.ps1` | 清掉联想应用商店里挂着的待更新安装包（默认**只读**，`-Delete` 才删） |
| `validate-delivery.mjs` | 交付文件体检（BOM / 乱码 / PS 5.1 兼容 / 集合展开安全 / **参数模式截断** / **ASR 整表重写** / **Defender 枚举比较** / **行尾 LF**） |
| `validate-delivery.reverse-test.mjs` | 门禁的**反向测试**：造一批故意写坏的文件，断言门禁真的拦得住、且不冤枉好文件（门禁"跑绿"只能证明没误报，证明不了能抓） |
| `upload-to-github.mjs` | **不用装 Git、不用拖拽**：用 GitHub API 把整个仓库传上去（`blobs → trees → commits → refs`），传完还能逐文件回读、比对字节是否一致 |
| `github-oneclick.ps1` | **一键上传**：问用户名 -> 打开 token 页 -> **从剪贴板读 token**（不用手打 40 位）-> 建私有库 -> 上传 -> 回读校验 |

> **关于「别让 Ollama 被自动升级」**
> `guard-ollama-updates.ps1` 体检出 **4 条互相独立**的更新通道
> （联想应用商店 / 联想电脑管家 / Lenovo Vantage / Ollama 自己的桌面托盘应用），
> 并指出每条的**官方开关**在哪 —— 全部是「把自动改成提醒我」，而不是「锁死软件功能」。
> 完整机制分析（源码级）见 [`docs/ollama-update-control.md`](docs/ollama-update-control.md)。

## 已知约束

| 约束 | 说明 |
|---|---|
| **只兼容 Windows PowerShell 5.1** | 刻意禁用 PS 7 语法。5.1 与 7 在编码、Set-Content 行为上都不同 |
| **核显机器上下文不能开太大** | 本仓库默认 32768。核显 16GB + 32GB 内存是上限所在 |
| **SAC 与 dsh 结构性冲突** | dsh 依赖未签名 .node，SAC 会全线拦截，且**不写保护历史记录**、**Defender 排除项救不了**。见 pitfalls D7 |
| **必须用 dsh.cmd** | dsh.ps1 会被执行策略拦 |
| **改 preset 后要新开会话** | 老会话保留旧 preset 版本 |
| **路径一律用环境变量展开** | 中文用户名会让字面路径变成 ??? |

## 文档

| 文件 | 内容 |
|---|---|
| **[docs/pitfalls.md](docs/pitfalls.md)** | **踩坑手册**（70 条坑 + 10 条通用自检纪律，现象→真因→解法→自证）—— 本仓库最有价值的部分 |
| **[docs/reference-environment.md](docs/reference-environment.md)** | 参考环境（硬件/软件/路径/最终参数）+ 换机器检查清单 |
| **[CONTRIBUTING.md](CONTRIBUTING.md)** | 提交一个坑 / 一个脚本要满足什么 |

## 免责声明

- 这些脚本**会修改系统配置**（Defender 规则、注册表、用户目录）。
  每个写系统的脚本都先备份再改，但**请你自己过一遍**再执行。
- 脚本里的**盘符（D:\、F:\）和端口（3080）是示例**，按自己的布局改。
- 不含任何密钥。API Key 一律走环境变量或 Windows 凭据管理器。
- 与 DeepSeek、Ollama、Microsoft 均无隶属关系。

## License

MIT —— 见 [LICENSE](LICENSE)。
