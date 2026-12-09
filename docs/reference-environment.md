# 参考环境 · Reference Environment

> 这台机器是本仓库所有脚本的**开发与验证环境**。
> 换机器时，先对照本表调整脚本里的**参数**（不是改逻辑）。
>
> ⚠️ 凡是写死的盘符（`D:\`、`F:\`）都是**示例**，按你自己的布局改。

## 硬件

| 项 | 值 |
|---|---|
| 机型 | 联想 ThinkBook 14+ |
| CPU | Intel Core Ultra 5 |
| 内存 | 32 GB |
| 硬盘 | 1 TB SSD |
| 显卡 | **Intel Arc 130T 核显（16 GB 专用显存），无独显** |
| 显卡驱动 | 32.0.101.8243（2025-10-13） |

> 「无独显 + 核显 16GB」这个组合决定了后面几个关键选择：
> 本地模型必须**完全走 GPU**（`ollama ps` 里 PROCESSOR 必须是 `100%`），
> 上下文窗口不能开太大（显存 + 内存双重约束），工具集必须精简。

## 软件

| 项 | 版本 | 说明 |
|---|---|---|
| 操作系统 | **Windows 11 26H2** | 产品版本 4.18.26100.4 |
| Shell | **Windows PowerShell 5.1** | ⚠️ 机器上**没有** PowerShell 7，所有脚本禁用 PS7 语法 |
| Node.js | v26.13.1 | |
| npm | 11.20.0 | 11.16+ 默认拦依赖的 install 脚本 |
| dsh | 0.2.2-rc.5 | `@deepseek-ai/dsh`，Web profile |
| Ollama | 0.40.18 | 后端 `llamacpp` + Vulkan（核显） |
| 本地模型 | `qwen3:8b-q4_K_M` | 100% GPU |
| 嵌入模型 | `nomic-embed-text:latest` | 100% GPU，llamacpp runner |

## dsh 关键路径

```
dsh home   : %USERPROFILE%\.dsh
profile    : web
patch      : %USERPROFILE%\.dsh\profiles\web\cordis.patch.yml
可执行     : %APPDATA%\npm\dsh.cmd      # 必须用 .cmd，不用 dsh.ps1
会话日志   : %USERPROFILE%\.dsh\sessions\<会话ID>\session.vN.jsonl
记忆库     : %USERPROFILE%\.dsh\memory\memory.db
```

## 调优后的最终参数

| 参数 | 值 | 在哪 |
|---|---|---|
| `contextWindow` | 32768 | patch → `llm-pi-ai` → `providers.ollama-local` → `models[0]` |
| `maxTokens` | 2048 | 同上 |
| `headroomTokens` | 1024 | patch → `preset-standard` → `plugins[compaction]` → `compaction-basic` |
| 模型可见工具数 | **41 → 18** | 同上（摘掉 job / schedule / goal / delegation / present 等） |
| Ollama `num_ctx` | 32768 | 必须 ≥ dsh 的 `contextWindow` |

压缩预算（照 dsh 的公式算）：

```
messageBudget  = 32768 - 2048 = 30720
pressureBudget = 30720 - 1024 = 29696
threshold      = min(32768 * 0.8, 29696) = 26214
retain         = 30720 * 0.16 = 4915
```

## 安全配置（防银狐，行为层）

| 项 | 状态 |
|---|---|
| 实时保护 / 篡改防护 / 云保护高级 / 样本提交 / 网络保护 | ✅ 全部开启 |
| 受控文件夹访问 | ✅ 审核模式 |
| ASR（攻击面减少规则） | ✅ **16 条 = 7 阻止 + 8 审核 + 1 禁用**（驱动规则 `56a863a9` 按 D12 永久禁用） |
| Defender 排除项 | 保持原样（dsh 的未签名 `.node` 依赖它） |
| SAC（智能应用控制） | **永久关闭，不再评估**（与未签名 `.node` 结构性冲突，见 pitfalls D7；本机决策 D22） |

ASR 规则清单与逐条状态见 `scripts/security/` 里的脚本输出。

## 换机器时的检查清单

1. **PowerShell 版本** → 是 5.1 还是 7+？脚本里有没有误用 7+ 语法？
2. **显卡** → 有没有独显？核显跑得动多大窗口？
3. **用户名是不是中文** → 是的话，所有路径必须用 `$env:USERPROFILE` 展开（pitfalls B1）
4. **Windows 版本** → `Get-MpAttackSurfaceReductionRule` 在 26H2 上不存在（pitfalls D2）
5. **npm 版本** → ≥11.16 要先 `npm config set allow-scripts=...`
