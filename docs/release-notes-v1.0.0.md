# dsh-windows-toolkit v1.0.0

> 在 **Windows 11** 上把 [DeepSeek Harness](https://github.com/deepseek-ai) 部署成
> **本地模型 + 跨会话长期记忆 + 后台常驻 + 防银狐加固** 的一整套脚本与踩坑手册。

本仓库的第一个正式发布。内容全部来自实际跑过的机器与实际验证过的脚本。

---

## 本仓库最有价值的部分不是脚本，是踩坑手册

**[docs/pitfalls.md](docs/pitfalls.md)** —— **70 个具名坑 + 10 条通用自检纪律**，分 9 个主题组：

| 组 | 主题 | 条数 |
|---|---|---|
| A | PowerShell 语言语义坑 | 13 |
| B | 编码坑 | 5 |
| C | dsh 自身的坑 | 8 |
| D | Defender / ASR / SAC | 7 |
| E | Ollama 与本地模型 | 16 |
| F | 记忆库（MCP） | 2 |
| G | 方法论：十条自检纪律 | 10 |
| H | Windows 启动器与打包分发 | 13 |
| I | Windows 打印与出图 | 4 |

每一条都写成 **现象 → 真因 → 解法 → 怎么自证**，最后一段是「怎么证明这个修法真的生效」——
这正是它和网上那些「记录一下报错」的区别。

> 行数会随订正标注增长，**引用前请按当时实测重数**，别照抄别处抄来的数字。

## 里面有什么

| | |
|---|---|
| **48 个 PowerShell 脚本 + 1 个自研 Node 记忆服务 + 5 个 Node 工具** | 从零安装到后台常驻、开机自启、长期记忆、安全加固，全流程覆盖 |
| **9 个脚本目录** | `scripts/config` · `scripts/diagnose` · `scripts/install` · `scripts/memory` · `scripts/security` · `scripts/tools` |
| **参考环境文档** | [docs/reference-environment.md](docs/reference-environment.md)：硬件/软件/路径/最终参数 + 换机器检查清单 |
| **贡献规范** | [CONTRIBUTING.md](CONTRIBUTING.md)：提交一个坑 / 一个脚本要满足什么 |

**目标环境**：Windows 11 26H2 · Windows PowerShell **5.1 only** ·
Intel Arc 核显（无独显）· dsh 0.2.2-rc.5 · Ollama 0.40.x

**许可**：MIT

## 怎么用

这是一个**脚本集合**，没有二进制附件，直接 clone 或从上面目录下载后按 README 走：

```powershell
git clone https://github.com/jiuhe-9425/dsh-windows-toolkit.git
cd dsh-windows-toolkit
# 先读再跑
Get-Content .\docs\pitfalls.md -Encoding UTF8 -TotalCount 60
```

## ⚠️ 使用前必读

- 本仓库与 **DeepSeek / 联想 / Ollama 官方没有任何关系**，纯属个人实践整理。
- 部分脚本会**修改系统安全设置、注册表、装卸软件**：
  - `harden-defender.ps1` 需要**管理员权限**，会下发 ASR 规则（7 阻止 + 8 审核 + 1 禁用）
  - `fix-smart-app-control.ps1` 会改 SAC（智能应用控制）状态
  - `install-ollama-cn.ps1` 会装软件；`fix-ollama-dual-instance.ps1` 会改开机自启项
- **先读再跑**。凡是要真正动手的脚本，默认都是**只读/只报告**模式，
  必须显式加 `-Apply` 才会改东西。
- 脚本是针对 **Windows 11 26H2 + Windows PowerShell 5.1** 写的。

## 本次发布包含的改动

相对上一次推送（`afe1bc70`），本次发布新增：

- **README 里的三个数字订正**：坑数 53 → **70**（另 10 条通用自检纪律）、
  行数 1442 → 去掉写死值（改为「引用前按当时实测重数」）、
  英文版原本写 52 条（与中文版 53 自相矛盾）→ 统一为 70。
  这是坑记手册第 5 条通用纪律「**发布前，把 README 里的每个数字重新数一遍**」的直接执行。
- **本次发布的说明文件**（本文件）。

同时包含上一次推送的三个文件：
`docs/pitfalls.md`（+395 / −4）、`scripts/security/check-gpu-asr.ps1`（+4 / −3）、
`scripts/security/harden-defender.ps1`（+8 / −2）。

## 验证状态

- 踩坑手册经 **四轮独立复核**，逐轮订正事实错误、收窄绝对表述、统一计数口径；
  最后一轮「活的主张」里残留的绝对化表述为 **0 处**。
- `harden-defender.ps1` 下发 ASR 后**回读验证**：16 条规则 = 7 阻止 + 8 审核 + 1 禁用，
  在 Block 模式下 12 次重启实测 **0 条误命中**。
- 手册里所有「实测/证伪」类结论都标注了**观察窗口**，不把一次性观测说成定论。

## 已知边界

- 手册与文档里记录的**本机绝对路径**（如 `D:\deliver\...`、`E:\Anaconda3\python.exe`）
  是**记录当时的实际环境**，不是可移植路径；脚本本身一律用 `$env:USERPROFILE` /
  `$env:LOCALAPPDATA` 展开。
- `docs/pitfalls.md` 里引用的 `dsh-DECISIONS.md` 与 `本机环境适配速查.md`
  在**本地踩坑记录合集**里，不在本仓库中。

---

*发布于 2026-12-28。内容均来自当次实测；标注「未验证」的条目请以本仓库后续修订为准。*
