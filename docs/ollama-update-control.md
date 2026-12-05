# Ollama 自动升级：4 条通道的完整方案

> 这份文档解决一个具体问题：
> **你已经验证过 0.40.18 在你这台 Intel Arc 130T 核显上 100% 跑 GPU，
> 怎么才能保证它不会在你不知情的时候被换成另一个版本？**
>
> 结论先说：**不用锁死任何软件，4 条通道全都有官方开关。**
> 本文给出每条通道的机制（源码级）、官方开关在哪、以及一条「不怕升级」的兜底路线。

---

## 一、先把问题拆对：不是「一条路」，是「四条路」

直觉上「Ollama 被自动升级」是一件事。实际查下来是 **4 条完全独立的通道**，
每条的推送者、触发时机、后果都不一样。

| # | 通道 | 谁在推 | 会不会**静默装上** | 官方开关 |
|---|---|---|---|---|
| 1 | 联想应用商店 | 联想 LStore 后台 | **会**（全自动安装器） | GUI：设置中心 → 关闭「开启升级弹窗」 |
| 2 | 联想电脑管家 | 管家自带更新通道 | **会** | GUI：设置中心 →「发现新版本时」→ 选「提醒我，由我决定是否升级」 |
| 3 | Lenovo Vantage | Vantage / 系统更新 | **会** | 注册表策略键（联想官方文档 HT517468） |
| 4 | Ollama 自己 | ollama.com 桌面应用 | **会**（启动时静默装已下载的包） | 应用内设置 → 关掉「Auto-download updates」 |

**「静默装上」这一列是关键。** 它决定了「我只是没点确认」并不等于「我没被升级」。

---

## 二、通道 4：Ollama 自己（这条最反直觉）

### 2.1 机制（源码级）

Ollama 的自动更新**不在 `ollama serve` 里**，而在**桌面托盘应用**里：

- 目录：`app/`（Go 写的 Wails 桌面应用），仓库 `ollama/ollama`
- 检查频率：`app/updater/updater.go` → `UpdateCheckInterval = 60 * 60 * time.Second`（**每小时**）
- 检查地址：`UpdateCheckURLBase = "https://ollama.com/api/update"`
- 下载暂存目录：`%LOCALAPPDATA%\Ollama\updates_v2\<etag>\*.exe`
- 安装动作：`app/updater/updater_windows.go` → `DoUpgrade()`，执行：

```
  OllamaSetup.exe /CLOSEAPPLICATIONS /LOG=upgrade.log /FORCECLOSEAPPLICATIONS
                  /SP /NOCANCEL /SILENT /VERYSILENT /SUPPRESSMSGBOXES
```

`/VERYSILENT /SUPPRESSMSGBOXES` 是 Inno Setup 的「完全静默」参数 —— **没有确认框**。

### 2.2 最关键的一点：**你没点 ≠ 没升级**

`app/cmd/app/app.go`：

```go
if updater.IsUpdatePending() {
    if settings.AutoUpdateEnabled {
        // 自动升级
        updater.DoUpgradeAtStartup()
    } else {
        slog.Info("auto-update disabled, skipping automatic upgrade at startup")
        UpdateAvailable("")   // 只弹托盘通知
    }
}
```

意思是：**更新包一旦下载到磁盘上，下次启动 Ollama 桌面应用就会被静默装上**，
跟你「当时点没点那个弹窗」无关。

### 2.3 真正的开关在哪

**不在环境变量里。** 它是一个**数据库字段**：

- 数据库：`%LOCALAPPDATA%\Ollama\db.sqlite`
- 表：`settings`（单行，`id = 1`）
- 字段：`auto_update_enabled  BOOLEAN NOT NULL DEFAULT 1`

界面上的位置：托盘图标 → **Settings** → **Auto-download updates**（关掉它）。

> ⚠ **`OLLAMA_NO_AUTO_UPDATE` 这个环境变量是不存在的。**
> 网上（包括某些 CVE 处置建议里）流传的「设 `OLLAMA_NO_AUTO_UPDATE=1`」**在 Ollama 源码里查无此变量**，
> 设了没有任何效果。详见踩坑手册 E8。

### 2.4 怎么判断这条通道对你成不成立

**装完 Ollama，目录里有【三个】不同的 exe**（官方安装器脚本 `app/ollama.iss`）：
`#define MyAppExeName "ollama app.exe"`、`#define LlamaServerExeName "llama-server.exe"`。

| 进程 | 角色 | 会自更新吗 | 会抢 11434 吗 |
|---|---|---|---|
| `ollama app.exe` | **桌面托盘 App** | **会**（更新逻辑全在这里） | 会（它会拉起一个 server） |
| `ollama.exe` | CLI / `ollama serve` | 不会 | 会 |
| `llama-server.exe` | 真正的推理服务器 | 不会 | 会 |

> ⚠ **托盘 App 叫 `ollama app.exe`，不叫 `Ollama.exe`。**
> 而且 Windows 文件名**大小写不敏感** —— 你查 `Ollama.exe` 查到的是 CLI 那个。
> 两者一叠加，「托盘应用装了没」「托盘应用跑没跑」全会判错。

**判据**：
1. 进程里有没有 `ollama app.exe`（这才是会自更新的那个）
2. `%LOCALAPPDATA%\Programs\Ollama\ollama app.exe` 这个文件在不在
3. 官方安装器会注册**两处**自启，两处都要查：
   - `{userstartup}\Ollama.lnk`（Startup 里的快捷方式，指向 `ollama app.exe`）
   - `[Run]` 段写的 Run 键（值里含 `ollama app.exe`）

如果你这台机器上只有 `ollama serve`（`start-ollama-gpu.cmd` 自启），
而且**从不打开 Ollama 桌面应用**，那通道 4 对你**根本不成立**。

### 2.5 托盘 App 抢端口（日志暴涨的元凶）

桌面托盘 App 一启动，就会**自己拉一个 server**。
如果你的 `ollama serve` 已经占着 11434，它就永远抢不到，于是：

```
Error: listen tcp 127.0.0.1:11434: bind: Only one usage of each socket address...
```

**每失败一次写一行**，于是 `server.log` 刷到上千行、日志暴涨。

**关键区分**：命令行里带 `serve` 的进程**不一定**是你脚本起的 ——
如果它的**父进程**是 `ollama app.exe`，那就是托盘 App 拉起来的。
（本仓库的 `diag-ollama-port-conflict.ps1` 会把父进程链打出来。）

### 2.6 托盘 App 为什么会自己冒出来

官方安装器（`app/ollama.iss`）注册了**两处**开机自启，**都指向 `ollama app.exe`**：

| 位置 | 内容 |
|---|---|
| `[Run]` 段 → 注册表 Run 键 | `cmd /C set PATH={app};%PATH% & ""{app}\ollama app.exe""` |
| `{userstartup}Ollama.lnk` | 快捷方式，指向 `ollama app.exe` |

> ⚠ **`Ollama.lnk` 容易删掉，Run 键那一项却极易漏掉** ——
> 它的**名字**是安装器生成的（不含 ollama），**值**里含 `Ollama` 但不含 `start-ollama`。
> 按「名字含 ollama 或值含 start-ollama」这种关键词条件去清理，**一次都命中不了**。

**处理办法**（本仓库的 `scripts/install/fix-ollama-dual-instance.ps1`）：

- 把自启源分成【官方托盘】（值/目标含 `ollama app.exe`）和【你自己的】（`start-ollama` / `ollama.exe serve`）
- **只删第一类**，删之前先备份，删完复核，`-Restore` 可原样恢复
- **不删 `ollama app.exe` 文件本身** —— 官方升级安装器还要用它

**另外**：托盘 App 不要手动打开。它一启动就会拉自己的 server 抢 11434，
而你的 dsh 用的是 `ollama serve`，不需要那个 GUI。
（关窗口不算退出，托盘图标还在。）

### 2.5 还有一个「已下载待装」的检查点

`%LOCALAPPDATA%\Ollama\updates_v2` 里如果躺着 `*.exe`，
说明更新包**已经下好了**，就等你开一次 Ollama。
另外 `%LOCALAPPDATA%\Ollama\upgraded` 是上次升级留下的标记文件，
`upgrade.log` 里有升级日志 —— 这三个都是「有没有真的升级过」的直接证据。

---

## 三、通道 1：联想应用商店

### 3.1 机制

联想商店把软件更新做成一条独立的后台推送线：
下载 → 校验 → **调用自己的安装器静默安装**。这条线不经过 Ollama 自己的更新器，
所以关掉 Ollama 的设置对它**完全无效**。

联想商店官方 FAQ 里明确的操作入口：

| 目的 | 路径 |
|---|---|
| 取消正在下载的任务 | **下载任务管理器** |
| 找到已下的安装包 | 菜单栏 → **设置中心** → **下载路径** → 打开 |
| 清已完成的安装包 | 设置中心 → **安装包清理**（下载完成后 7 天自动删） |
| 以后不再弹窗 | 设置中心 → 关闭 **「开启升级弹窗」** |
| 缓存目录 | `C:\ProgramData\Lenovo\devicecenter\LStoreSoftsCache` |

⚠ 「安装包清理」清的是**下载完成**的包；被拦到一半的**半成品**可能不在清理范围内。

### 3.2 官方 FAQ 里的两个反直觉事实

**事实一：联想商店官方 FAQ 自己写着「应用商店是不会自动下载安装软件和弹出垃圾广告的」**
（对应问题 Q8「电脑总是下载软件并在隐藏托盘中出现广告」）。

也就是说：**当初那个 0.40.20 很可能不是商店自己下的**，而是

- **联想电脑管家**（通道 2）推的 —— 管家和商店是**两套**更新系统；
- 或者有人在商店「软件升级」列表里点了「全部升级」。

**事实二：商店有比「关弹窗」更精确的开关 ——「忽略」**

升级类 Q2：「如何忽略升级软件？」→ 在可升级软件列表里把鼠标移到该软件上，
会出现**「忽略」**按钮，点它即可忽略此次版本升级，
**「忽略后将不再出现在升级列表中」**；
升级类 Q3：「已忽略的软件如何再次显示出来？」
→ 在「已忽略软件」里可以**恢复升级**或**忽略所有版本**操作。

> **「忽略」比「关闭升级弹窗」彻底得多。**
> 关弹窗只是不弹窗，Ollama **还留在升级列表里** —— 谁点一次「全部升级」就装上了。
> 「忽略」是把它从列表里摘掉，而且**随时能恢复**。

**⚠ 但「忽略单个版本」是【临时的】**

Q2 原文里那句「忽略后…**待下次软件有新版本后才会显示**」是关键：
你忽略的是 **0.40.20**，等 **0.40.21** 发布，它会**重新出现在升级列表里**。

真正的永久开关是 Q3 里的另一个操作 —— **「忽略所有版本」**。

| 操作 | 效果 | 新版本出来时 |
|---|---|---|
| 忽略**当前版本**（如 0.40.20） | 这版不推 | **0.40.21 会重新出现** |
| **忽略所有版本** | 一直不推 | 一直不出现（要手动「恢复升级」才回来） |

### 3.3 要做的事（按这个顺序）

1. **左侧「软件升级」→ 找到 Ollama → 点「忽略」** ← 先做这步
2. **再点「已忽略软件」→ Ollama → 找「忽略所有版本」** ← **这步才是永久的**
3. **下载任务管理器** → 取消那个 86% 的任务（解决「这一次」）
4. **设置中心 → 下载路径 → 打开** → 删掉已下的包
   （或用本仓库的 `scripts/tools/clear-store-pending.ps1 -Delete`，默认只读）
5. **设置中心 → 关闭「开启升级弹窗」**（顺手做，防止再弹）

> 第 2 步的入口在不同版本里位置不一样（可能在「管理已忽略软件」弹窗的
> 行菜单/右键里，也可能只在「软件升级」页里）。找不到就把那个弹窗整个截给我。

> 这三步**全都在图形界面里点**。脚本替不了 —— 而且也**不该**替：
> 任何用注册表/脚本去改商店内部开关的做法，都可能让商店「废掉」。

---

## 四、通道 2：联想电脑管家

### 4.1 机制

管家自带一条独立的软件更新通道，和商店是**两套**（商店关掉，管家照样能推）。

### 4.2 要做的事

1. 右上角**三条线** → **设置中心**
2. 左侧 → **「发现新版本时」**
3. 右边选 → **「提醒我，由我决定是否升级」**

> **选这个，不要选「关闭更新」。**
> 「提醒我，由我决定是否升级」= 还能收到新版本通知，只是不在你不知情的时候自己装上。
> 这才是「把自动改成提醒」，而不是「把功能砍掉」。

顺带检查：设置中心 → **极速模式** → 有没有「关闭更新」开关。

### 4.3 ⚠ 「管家在」≠「通道开着」

联想官方在社区里对「管家是不是自动更新」的公开回复是：

> 「目前管家升级是通过**弹窗提示**升级的……**已经不是自动更新了哦**」

所以**管家进程在跑，并不能推出「它会自动推 Ollama 更新」**。

而它那个「发现新版本时」开关**只存在于图形界面**，没有公开的配置接口或注册表键
（翻遍了 HKCU/HKLM 的 Lenovo 键也没有找到对应的值）。

**结论：这一条脚本测不出来，只能你在界面上确认。**
`guard-ollama-updates.ps1` 因此把它标成 `?`（**没测成**）而不是 `WARN` ——
「没测成」和「有问题」必须分开，这是这个脚本最重要的一条纪律。

---

## 五、通道 3：Lenovo Vantage（可选，风险要知情）

### 5.1 官方开关

联想官方支持文档 **HT517468** 给的就是注册表策略键：

```
[HKEY_LOCAL_MACHINE\SOFTWARE\Policies\Lenovo\Commercial Vantage]
"AutoUpdateEnabled"=dword:00000000
```

撤销 = 把这个值删掉。

### 5.2 ⚠ 为什么我建议**先别动**

这个键会**连系统更新、驱动、固件一起关掉**。

对你这台机器，这其实是**双刃剑**：

- 坏的一面：Intel Arc 130T 核显的驱动更新可能弄坏 GPU 加速
  （你现在 100% GPU 的好状态是驱动 **32.0.101.8243** 撑起来的）
- 好的一面：你也就不会再被「显卡驱动自动更新」打断

**我的建议顺序**：
先用通道 1（商店）+ 通道 2（管家）把**软件更新**这条路堵住，
Vantage 那条**先留着**。

**为什么先留着**：Vantage 推的是 **BIOS / 固件 / 驱动**，**不是第三方应用**。
「它能不能推 Ollama」这件事**我没有找到证据**。
而它关掉以后带来的副作用（驱动不再更新）对 Intel Arc 这台机器是**实打实的**。

真要关，优先用 **Vantage 图形界面里的系统更新开关**（同样有效，但可逆性更好），
而不是写注册表。

### 5.3 判定口径

| 现状 | 判定 |
|---|---|
| 策略键 `AutoUpdateEnabled=0` 存在 | **OK** —— 系统更新已被关掉 |
| Vantage 在，键不存在 | **WARN** —— 系统更新默认开着（推驱动固件；推 Ollama 无证据） |

---

## 六、兜底：让「被升级」不再是灾难

上面五条都是「防」。但**光防不救**是不够的 —— 联想的软件是黑盒，
你没法保证 100% 不被推。所以再补一条「救」的路：

### 6.1 三条原则

1. **模型目录和程序目录分离**
   Ollama 的程序在 `%LOCALAPPDATA%\Programs\Ollama`，
   模型在 `%USERPROFILE%\.ollama\models`（或你设的 `OLLAMA_MODELS`）。
   **升级只换程序，不动模型。** —— 所以「模型消失」几乎不可能，
   真消失了通常是没继承到环境变量，不是被删了。

2. **每次升级后跑一次 9 层体检**
   `scripts/diagnose/check-after-upgrade.ps1`。它会查：
   服务与版本 / 模型 / 模型目录 / 镜像变量 / 安装路径 / 自启链 /
   thinking / **上下文窗口** / **安装残留**。
   上下文窗口那层尤其关键 —— 它会被升级**静默打回默认值**（坑 E5）。

3. **准备一个可离线回退的安装包**
   把当前这个「验证过 100% GPU」的版本安装包存一份到本地/网盘。
   真出问题时，卸载新版 → 装回旧包 → 跑一次体检 → 完事。
   版本号写进 `%LOCALAPPDATA%\dsh-toolkit\ollama-baseline.txt`，体检脚本会自动认。

### 6.2 一条更狠的（不推荐，但要知道）

把 Ollama 换成**官方安装器版**而不是商店版：官方版的后台更新是
「下载 → **等你点 Restart to update**」，不会自动装。
但这解决不了联想那三条通道（商店/管家照样能推），
而且**重装本身有风险**（你这台核显上 0.40.x 有已知 GPU 崩溃 bug）。
**所以：不建议为了「防升级」而重装。**

---

## 七、一键体检

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\security\guard-ollama-updates.ps1
```

默认**只读**，输出：

- 4 条通道各自的**真实状态**（开 / 关 / 不成立 / **没测成**）
- 每条通道**你该点哪里**的精确路径
- 已经下载好、正等着被装上的更新包

```
  [X]    通道4  Ollama 自己更新    FAIL   有 1 个更新包已经暂存
  [OK]   通道1  联想应用商店       OK     商店缓存里没有 Ollama 残留
  [!]    通道2  联想电脑管家       WARN   电脑管家在，它的更新通道也够得着 Ollama
  [OK]   通道3  Lenovo Vantage    OK     没装 Vantage
```

只有想动 Ollama 自己的开关时才加参数：

```powershell
# 关闭 Ollama 的「自动下载更新」（写 db.sqlite 的 auto_update_enabled 字段，可撤销）
powershell -ExecutionPolicy Bypass -File .\scripts\security\guard-ollama-updates.ps1 -Apply

# 撤销
powershell -ExecutionPolicy Bypass -File .\scripts\security\guard-ollama-updates.ps1 -Undo
```

改完要**完全退出并重开** Ollama 桌面应用才生效（它启动时把设置读进内存）。

> 这个脚本**不会**替你锁死任何联想软件的功能。
> 联想那 3 条它只给指引，不动手 —— 它们的开关在图形界面里，
> 脚本硬改反而容易把软件改坏。

---

## 八、证据清单

| 结论 | 证据 |
|---|---|
| 每小时查一次更新 | `app/updater/updater.go` → `UpdateCheckInterval = 60*60*time.Second` |
| 检查地址 | 同上 → `UpdateCheckURLBase = "https://ollama.com/api/update"` |
| 静默安装参数 | `app/updater/updater_windows.go` → `DoUpgrade()` → `/VERYSILENT /SUPPRESSMSGBOXES` |
| 暂存目录 | 同上 → `UpdateStageDir = %LOCALAPPDATA%\Ollama\updates_v2` |
| 开关字段与默认值 | `app/store/database.go` → `auto_update_enabled BOOLEAN NOT NULL DEFAULT 1` |
| 数据库路径 | `internal/onboarding/app_state.go` → `AppDatabasePath()` → `%LOCALAPPDATA%\Ollama\db.sqlite` |
| 开关关掉后的行为 | `app/cmd/app/app.go` → `auto-update disabled, skipping automatic upgrade at startup` |
| 界面开关名字 | `app/ui/app/src/components/Settings.tsx` → `Auto-download updates` |
| `OLLAMA_NO_AUTO_UPDATE` 不存在 | `app/updater/updater.go` 里 `Getenv`/`LookupEnv` **出现 0 次**；grep.app 全局 0 命中（对照：`OLLAMA_MODELS` 2222 命中） |
| Vantage 官方开关 | 联想官方支持文档 HT517468 |
| 电脑管家的开关路径 | 管家 设置中心 →「发现新版本时」→「提醒我，由我决定是否升级」 |
