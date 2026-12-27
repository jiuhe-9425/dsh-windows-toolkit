# dsh-windows-toolkit

> A battle-tested script kit for deploying **DeepSeek Harness (dsh)** on Windows 11,
> wired to a **local Ollama model**, with a **zero-dependency long-term memory MCP server**,
> **background / auto-start**, and **Defender hardening**.

中文版：[README.md](README.md) · 踩坑手册：[docs/pitfalls.md](docs/pitfalls.md)

---

## ⚠ Read before running · Disclaimer

- This repo has **no affiliation with DeepSeek, Lenovo, or Ollama** — it is a personal
  consolidation of hands-on notes.
- Some scripts **modify system security settings, the registry, and installed software**:
  - `harden-defender.ps1` requires **Administrator** and applies ASR rules (7 block + 8 audit + 1 disabled)
  - `fix-smart-app-control.ps1` changes the SAC state
  - `install-ollama-cn.ps1` installs software; `fix-ollama-dual-instance.ps1` edits auto-start entries
- **Read before running.** Every script that actually changes something defaults to
  **read-only / report-only**; you must pass `-Apply` explicitly.
- Written for **Windows 11 26H2 + Windows PowerShell 5.1**; behaviour may differ elsewhere.
- **When a script misbehaves, read its own summary table at the end** (that is where the
  conclusion lives) instead of judging it from a single line in the middle.

### What this repo deliberately does **not** contain

| Not included | Why |
|---|---|
| Résumé / job-application material | Personal material stays out of a public repo |
| Any key, token, e-mail address, real user name | Fully redacted; an automated scanner (real name / e-mail / token / phone / ID / absolute path) runs before every release |
| Model weights, memory database files | Large and machine-local; excluded via `.gitignore` |
| Lenovo App Store / PC Manager private configuration | Only the **mechanism and the official switches** are documented — nobody's actual config is shipped |

## What I built

> **In one line**: a non-CS student turned their laptop into a local AI assistant that
> works offline, remembers across sessions, and is not silently stolen by infostealers —
> by reverse-engineering a new tool's internals, hitting 70 traps, and documenting
> every single one in a reproducible way.

### Results

| | |
|---|---|
| **48 PowerShell scripts + 1 from-scratch Node service + 5 Node tools** | Install, background service, auto-start, long-term memory, hardening — end to end |
| **Pitfall manual** | 70 real traps + 10 general self-check rules (measured 2026-12-28; the manual grows as it is corrected, so recount before citing), each written as symptom → root cause → fix → **how to prove the fix** |
| **48/48 automated checks green** | Real PowerShell parser + tree-sitter + a delivery self-check, backed by a **reverse test** for the checker itself |
| **Zero external services** | The memory engine is built on Node's built-in `node:sqlite` — no third-party memory SaaS |
| **Local model at 100% GPU** | Intel Arc integrated GPU, no dGPU; window capped at 32768, model-visible tools cut from **41 to 18** |
| **Defender hardening** | 16 ASR rules (7 block + 8 audit + 1 disabled), each **read back and verified** after applying |

### What was actually hard

Writing the scripts was easy. Figuring out **why something was wrong** was not:

- The upstream tool's **config semantics are a black box**. The same setting written
  twice, where one copy **never applies and never warns**. I proved it was dead with
  **controlled experiments** (change / delete / reorder) before touching it.
- **Scripts that report an error and keep going, still printing `[OK]`**. One cause was
  PowerShell language semantics, another was `$ErrorActionPreference = 'Continue'`.
  Net effect: I believed a change had landed when the file was unchanged.
  The fix added **verification both before and after writing**.
- A **"cannot read" ≠ "does not exist"** trap in the security layer: a failed read was
  treated as "this machine has no such rule", so all 16 rules were skipped — **with zero
  errors reported**.
- **Non-ASCII username + PowerShell 5.1's ANSI decoding** turned paths into `???`, and
  the same visible symptom actually had **three unrelated root causes** — so you have to
  look at the bytes before concluding anything.

### Method

1. **Controlled experiments, not guesses** — change / delete / reorder, and let the
   effective value decide
2. **Self-verifying scripts** — back up first, verify before *and* after writing, and
   `exit 1` if anything is off
3. **Keep the evidence** — per-entry diffs of the whole config tree, GUID-classified
   event logs, read-back verification
4. **Write it down** — a whole manual, so the next person does not step on the same landmines

> Full list: **[`docs/pitfalls.md`](docs/pitfalls.md)** (Chinese).

---

## What this is

Getting dsh running is not the hard part. The hard part is everything after:

- Use a **local 8B model** as the engine instead of a cloud API
- Keep the **context window small enough** that the model does not fall over
  (16 GB of integrated-GPU VRAM + 32 GB of system RAM on this reference box)
- Give it **cross-session long-term memory** with no third-party memory service
- Make it **survive closing the terminal** and **start on boot**
- Harden against Silver Fox / infostealers **without locking dsh itself out**

That is dozens of traps, and most of them come from **PowerShell 5.1 language semantics**
and **Windows default behaviour** rather than from dsh itself.
This repo packages the whole thing: **48 scripts + a pitfall manual**.

> ⚠️ **These scripts modify system configuration** (Defender rules, the SAC registry
> switch, files under your user profile). Every script that writes to the system
> **backs up first, verifies afterwards**, and defaults to *print-only*; you opt in
> with an explicit switch (e.g. `-Apply`).

## Quick start

> All commands run in **Windows PowerShell 5.1**. **Do not** use PowerShell 7 —
> the scripts deliberately target 5.1 only (many target machines do not have 7).

### 0. Prepare

```powershell
cd F:\dsh-toolkit
$PSVersionTable.PSVersion   # must be 5.1
```

### 1. Install dsh

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\install\setup-dsh.ps1 -Port 3080
```

### 2. Install Ollama and pull a local model

Behind a mainland-China network, run `install-ollama-cn.ps1` first (it switches mirrors):

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\install\install-ollama-cn.ps1
powershell -ExecutionPolicy Bypass -File .\scripts\install\setup-ollama-local.ps1 -Model qwen3:8b -ContextLength 32768 -AutoStart
```

Verify it is **actually on the GPU** (mandatory on an integrated-GPU box):

```powershell
ollama ps   # PROCESSOR must say "100% GPU"
```

### 3. Long-term memory (zero-dependency, single-file MCP server)

```powershell
# 3.1 Put memory-server.js on a **pure-ASCII path** (non-ASCII paths get mangled by ANSI)
Copy-Item .\scripts\memory\memory-server.js F:\memory-server.js

# 3.2 Init the DB and register the MCP server
powershell -ExecutionPolicy Bypass -File .\scripts\memory\setup-memory.ps1 -Profile web

# 3.3 Fix the patch (this is where the path issues get corrected)
powershell -ExecutionPolicy Bypass -File .\scripts\memory\fix-mcp-memory.ps1 -Profile web -ServerJs F:\memory-server.js
```

### 4. API key (stored in Windows Credential Manager, never written as plaintext)

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\config\setup-deepseek-api-key.ps1
```

### 5. Tune: window / toolset / compaction policy

This is **the most important step**. It does three things:

1. Sets `contextWindow` / `maxTokens` to values the local model can actually hold
2. Trims the model-visible tools from **41 down to 18** (a local 8B cannot carry
   that many tool definitions)
3. Writes the **compaction policy into the preset** — dsh keeps its tools and
   compaction policy inside the preset, and a top-level patch entry cannot reach them

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\config\tune-local-profile.ps1 -ContextWindow 32768 -MaxTokens 2048 -HeadroomTokens 1024

# Ollama's num_ctx must be >= dsh's contextWindow, or the model gets cut off mid-answer
powershell -ExecutionPolicy Bypass -File .\scripts\config\set-ollama-ctx.ps1 -ContextWindow 32768
```

Afterwards: **fully quit and restart both Ollama and dsh**, and **open a new session**
(existing sessions keep the old preset version).

### 6. Background service + auto-start

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\install\start-dsh-background.ps1
# stop:
powershell -ExecutionPolicy Bypass -File .\scripts\install\start-dsh-background.ps1 --Stop
```

### 7. Defender hardening (optional but recommended)

Look first, then change:

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\security\diag-asr.ps1
powershell -ExecutionPolicy Bypass -File .\scripts\security\harden-defender.ps1
```

Then actually apply (this writes global Defender config — it backs up first):

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\security\harden-defender.ps1 -Apply
powershell -ExecutionPolicy Bypass -File .\scripts\security\check-gpu-asr.ps1
```

### 8. Verify

```powershell
# how many tools the current session actually sends to the model
node .\scripts\tools\print-tools.mjs

# mine the session log for errors
node .\scripts\tools\diag-session-err.mjs

# self-check the delivered files (BOM / mojibake / PS 5.1 compat / collection safety)
node .\scripts\tools\validate-delivery.mjs .
```

### 9. Post-upgrade health check (run this after **every** Ollama upgrade)

An Ollama upgrade is a reinstall: it can move the model directory, break the
auto-start chain, drop the mirror environment variables — and it can reset
**`num_ctx`** back to the default. That last one is the nastiest: the model
gets cut off mid-answer **with no error at all**.

`check-after-upgrade.ps1` runs a **9-layer check** and prints a summary
table at the end — **a screenshot of that table is enough**:

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\diagnose\check-after-upgrade.ps1
```

> **To find out whether the update actually landed**, pass `-ExpectVersion`:
>
> ```powershell
> # the store pushed 0.40.20 — anything lower is reported as "the update never landed"
> powershell -ExecutionPolicy Bypass -File .\scripts\diagnose\check-after-upgrade.ps1 -ExpectVersion 0.40.20
> ```
>
> **Without it, the version comparison is informational only and does not affect OK/FAIL** —
> the script has no way to know whether you were expecting an upgrade.
> Reporting "version unchanged" as "upgrade succeeded" hands you a **false sense of safety**.

| Layer | What it checks |
|---|---|
| 1 | Service + version (and whether it silently downgraded) |
| 2 | Are the chat / embedding models still there |
| 3 | Model directory present, and how big |
| 4 | Mirror environment variables (the ones upgrades drop most often) |
| 5 | How many `ollama.exe` copies exist (more than one = duplicate instances) |
| 6 | Is the auto-start chain intact; how many processes listen on 11434 |
| 7 | Can extended reasoning still be disabled (measured by actual token count, not by reading config text) |
| 8 | **Does the context window (`num_ctx`) still line up** |
| 9 | **Install leftovers**: after an update is interrupted, is the installer still running |

## Script index

### `scripts/install/`

| Script | Purpose | Key parameters |
|---|---|---|
| `setup-dsh.ps1` | Install dsh (npm + web UI + workspace) | `-Port` `-Workspace` `-SkipInstall` `-NoLaunch` |
| `setup-ollama-local.ps1` | Install/configure Ollama, pull models, set num_ctx, auto-start | `-Model` `-ContextLength` `-Install` `-AutoStart` |
| `install-ollama-cn.ps1` | Mirror switch for mainland-China networks | — |
| `fix-ollama-autostart.ps1` | Fix "Windows cannot find start-ollama-gpu.cmd" (non-ASCII path read as ???) | — |
| `finish-setup.ps1` / `continue-setup.ps1` | Wrap-up / resume | — |
| `start-dsh-background.ps1` | Background service + auto-start | `--Stop` `-Port` `-Open` |

### `scripts/config/`

| Script | Purpose | Key parameters |
|---|---|---|
| `tune-local-profile.ps1` | **Window + toolset + compaction policy** (the main one) | `-ContextWindow` `-MaxTokens` `-HeadroomTokens` `-Profile` `-DshHome` `-KeepAllTools` `-WhatIf` |
| `set-context-window.ps1` | contextWindow only | — |
| `set-ollama-ctx.ps1` | Set Ollama's num_ctx | `-ContextWindow` `-Scope User/Machine/Both` |
| `set-thinking-off.ps1` | Disable extended reasoning (`reasoningEfforts.off = none`) | — |
| `setup-deepseek-api-key.ps1` | Store the API key (**masked, never printed**) | `-Key` `-SkipRestart` |

### `scripts/security/`

| Script | Purpose | Key parameters |
|---|---|---|
| `harden-defender.ps1` | Real-time protection / cloud / network protection / CFA / ASR, with **read-back verification** | `-Apply` (preview without it) |
| `diag-asr.ps1` | Health check: SKU / Defender modules / **whether ASR can be set** / current rules | — |
| `check-gpu-asr.ps1` | GPU baseline, display health, Ollama GPU usage, ASR events **classified by GUID** | `-Warmup` |
| `check-sac.ps1` | Smart App Control status and block log | — |
| `fix-smart-app-control.ps1` | SAC switch (0=off 1=on 2=evaluation) | `-State` `-ShowCmd` |
| `fix-native-addon.ps1` / `fix-native-deps.ps1` | Repair unsigned native `.node` dependencies | — |

### `scripts/memory/`

| Script | Purpose | Key parameters |
|---|---|---|
| `memory-server.js` | **Zero-dependency single-file** MCP memory server (node:sqlite + FTS5 trigram + optional vector RRF) | — |
| `setup-memory.ps1` | Init DB, register MCP, pull the embedding model | `-Profile` `-EmbedModel` `-Unregister` |
| `fix-mcp-memory.ps1` | Fix non-ASCII paths / wrong DB path in the patch | `-Profile` `-ServerJs` |
| `verify-memory.ps1` | Authoritative check: **query the DB directly, bypassing the model** | — |
| `check-memory-tools.ps1` / `check-memory-bank.ps1` | Tool visibility / legacy DB migration | `-Path` |
| `diag-memory.ps1` / `diag-mcp-memory.ps1` | Diagnostics | `-Dir` |

### `scripts/diagnose/`

`diagnose-stall` · `check-after-upgrade` · `check-provider` · `check-scripts` ·
`check-balance` · `check-toolset` · `check-ollama-mirror` · `test-network` ·
`test-local-model` · `identify-local-models` · `bench-download` ·
`diag-context-err` · `diag-llama-crash` · `diag-ollama-model` · `fix-llama-crash` ·
`check-github-access` (**can you even reach GitHub?** — tells "the site is down" apart from "your form is wrong")

### `scripts/tools/`

| Script | Purpose |
|---|---|
| `print-tools.mjs` | Count the tools the **current session actually sends** to the model |
| `diag-session-err.mjs` | Mine the session log for errors by keyword |
| `clear-store-pending.ps1` | Clean up a pending installer left in the Lenovo App Store (read-only by default; `-Delete` to actually delete) |
| `validate-delivery.mjs` | Delivery self-check (BOM / mojibake / PS 5.1 compat / collection safety / **argument-mode truncation** / **ASR whole-table writes** / **Defender enum comparisons** / **LF line endings**) |
| `validate-delivery.reverse-test.mjs` | A **reverse test** for the checker itself: builds deliberately broken files and asserts the gate really catches them (and does not cry wolf) |
| `upload-to-github.mjs` | **No Git, no drag-and-drop**: publish the whole repo over the GitHub API (`blobs → trees → commits → refs`), then read every file back and compare bytes |
| `github-oneclick.ps1` | **One-click publish**: asks for your username -> opens the token page -> reads the token **from your clipboard** (no typing 40 chars) -> creates a private repo -> uploads -> verifies byte by byte |

## Known constraints

| Constraint | Why |
|---|---|
| **Windows PowerShell 5.1 only** | PS 7+ syntax is deliberately banned. 5.1 and 7 differ on encoding and `Set-Content` behaviour |
| **Do not open the window too wide on an iGPU** | 32768 is this repo's default; 16 GB VRAM + 32 GB RAM is the ceiling |
| **SAC structurally conflicts with dsh** | dsh needs unsigned `.node` files; SAC blocks them, **writes no protection history**, and **Defender exclusions do not help**. See pitfalls D7 |
| **Use `dsh.cmd`, not `dsh.ps1`** | Execution policy blocks the `.ps1` shim |
| **Open a new session after changing the preset** | Old sessions keep the old preset version |
| **Always expand paths via environment variables** | A non-ASCII username turns literal paths into `???` |

## Documentation

| File | Contents |
|---|---|
| **[docs/pitfalls.md](docs/pitfalls.md)** | **The pitfall manual** (70 traps + 10 self-check rules: symptom → root cause → fix → how to prove it) — the most valuable part of this repo (Chinese) |
| **[docs/reference-environment.md](docs/reference-environment.md)** | Reference environment (hardware/software/paths/final parameters) + a checklist for changing machines |
| **[CONTRIBUTING.md](CONTRIBUTING.md)** | What a good pitfall / script contribution looks like |

## Disclaimer

- These scripts **modify system configuration** (Defender rules, registry, user profile).
  Each one that writes backs up first — but **read them yourself** before running.
- Drive letters (`D:\`, `F:\`) and the port (3080) are **examples**; adapt them.
- No secrets are included. API keys go through environment variables or the
  Windows Credential Manager.
- Not affiliated with DeepSeek, Ollama, or Microsoft.

## License

MIT — see [LICENSE](LICENSE).
