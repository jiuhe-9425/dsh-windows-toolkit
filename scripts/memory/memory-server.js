#!/usr/bin/env node
/**
 * dsh-local-memory —— 本地长期记忆库 MCP Server（零依赖单文件版）
 *
 * 给 DeepSeek Harness (dsh) 提供跨会话的长期记忆，工具名形如 mcp__memory__memory_search。
 *
 * 设计要点
 *  - 零外部服务：存储用 Node 内置 node:sqlite（无需编译原生模块），Windows 上开箱即跑。
 *  - 中英文混合检索：FTS5(trigram) 快速召回 + LIKE 兜底短词 + 自研加权打分，
 *    再叠加可选的向量余弦，用 RRF 融合排序。
 *  - 降级策略：Ollama 不在 / 嵌入模型没拉 / 网络不通时，自动退回纯关键词检索，功能不中断。
 *  - 只用工具不碰资源：dsh 的 MCP 客户端目前只桥接 tools，不桥接 resources/prompts，
 *    所以记忆必须以工具形式暴露给模型。
 *  - 零依赖：MCP 协议层是手写的 JSON-RPC over stdio，不需要 @modelcontextprotocol/sdk，
 *    也不需要 zod。整个服务就是一个 .js 文件，拷过去就能跑。
 *
 * 环境变量
 *  MEMORY_DB            数据库文件路径（默认 %LOCALAPPDATA%\dsh-memory\memory.db）
 *  OLLAMA_BASE_URL      Ollama 地址（默认 http://127.0.0.1:11434）
 *  OLLAMA_EMBED_MODEL   嵌入模型名（默认 nomic-embed-text）
 *  MEMORY_EMBED_TIMEOUT 嵌入超时毫秒（默认 15000）
 *
 * 命令行
 *  node memory-server.js                        # 启动 MCP 服务（stdio）
 *  node memory-server.js --search "关键词"       # 本机检索排查
 *  node memory-server.js --stats                 # 统计
 *  node memory-server.js --register --profile web --dsh-home <dir>   # 注册进 dsh
 *  node memory-server.js --unregister --profile web --dsh-home <dir> # 卸载
 */

import { DatabaseSync } from 'node:sqlite';
import { mkdirSync, readFileSync, writeFileSync, copyFileSync, existsSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { homedir, platform } from 'node:os';
import { fileURLToPath } from 'node:url';



const __dirname = dirname(fileURLToPath(import.meta.url));

// ---------------------------------------------------------------- 配置
const defaultDb = platform() === 'win32'
  ? join(process.env.LOCALAPPDATA || join(homedir(), 'AppData', 'Local'), 'dsh-memory', 'memory.db')
  : join(homedir(), '.dsh-memory', 'memory.db');

const DB_PATH = process.env.MEMORY_DB || defaultDb;
const OLLAMA_BASE = (process.env.OLLAMA_BASE_URL || 'http://127.0.0.1:11434').replace(/\/+$/, '');
const EMBED_MODEL = process.env.OLLAMA_EMBED_MODEL || 'nomic-embed-text';
const EMBED_TIMEOUT = Number(process.env.MEMORY_EMBED_TIMEOUT || 15000);

const KINDS = ['fact', 'decision', 'preference', 'instruction', 'note'];

const log = (...a) => process.stderr.write('[memory] ' + a.join(' ') + '\n');

// ---------------------------------------------------------------- 数据库
let db;
let FTS_TOKENIZER = 'trigram';

function detectTokenizer() {
  try {
    db.exec("CREATE VIRTUAL TABLE IF NOT EXISTS temp.__probe USING fts5(x, tokenize='trigram')");
    db.exec('DROP TABLE IF EXISTS temp.__probe');
    return 'trigram';
  } catch {
    return 'unicode61';
  }
}

// 安全建目录：
// Windows 上对已存在的盘符根目录（如 F:\）调用 mkdirSync 会抛 EPERM，
// Linux 上却是 no-op —— 所以不能直接 mkdir，必须先判断存在性。
function ensureDir(dir) {
  if (!dir) return;
  try {
    if (existsSync(dir)) return;
    mkdirSync(dir, { recursive: true });
  } catch (e) {
    if (!existsSync(dir)) throw e;
  }
}

let dbReady = false;

function ensureSchema() {
  if (dbReady) return;
  ensureDir(dirname(DB_PATH));
  db = new DatabaseSync(DB_PATH);
  db.exec('PRAGMA journal_mode = WAL');
  db.exec('PRAGMA foreign_keys = ON');
  db.exec(`
    CREATE TABLE IF NOT EXISTS memories (
      id         INTEGER PRIMARY KEY AUTOINCREMENT,
      kind       TEXT    NOT NULL DEFAULT 'note',
      title      TEXT    NOT NULL DEFAULT '',
      content    TEXT    NOT NULL,
      tags       TEXT    NOT NULL DEFAULT '',
      source     TEXT    NOT NULL DEFAULT '',
      importance INTEGER NOT NULL DEFAULT 5,
      created_at TEXT    NOT NULL,
      updated_at TEXT    NOT NULL,
      embedding  BLOB
    )`);
  db.exec('CREATE INDEX IF NOT EXISTS idx_memories_kind ON memories(kind)');
  db.exec('CREATE INDEX IF NOT EXISTS idx_memories_updated ON memories(updated_at DESC)');
  db.exec('CREATE TABLE IF NOT EXISTS meta (k TEXT PRIMARY KEY, v TEXT NOT NULL)');

  const want = detectTokenizer();
  const row = db.prepare('SELECT v FROM meta WHERE k = ?').get('fts_tokenizer');
  let rebuild = false;
  if (!row) {
    db.prepare('INSERT INTO meta (k, v) VALUES (?, ?)').run('fts_tokenizer', want);
    FTS_TOKENIZER = want;
  } else if (row.v !== want) {
    FTS_TOKENIZER = want;
    db.prepare('UPDATE meta SET v = ? WHERE k = ?').run(want, 'fts_tokenizer');
    rebuild = true;
  } else {
    FTS_TOKENIZER = row.v;
  }

  if (rebuild) db.exec('DROP TABLE IF EXISTS memories_fts');
  db.exec(`
    CREATE VIRTUAL TABLE IF NOT EXISTS memories_fts USING fts5(
      id UNINDEXED, title, content, tags,
      tokenize = '${FTS_TOKENIZER}'
    )`);
  if (rebuild) {
    const rows = db.prepare('SELECT id, title, content, tags FROM memories').all();
    const ins = db.prepare('INSERT INTO memories_fts (id, title, content, tags) VALUES (?, ?, ?, ?)');
    for (const r of rows) ins.run(r.id, r.title, r.content, r.tags);
    log(`分词器切换为 ${FTS_TOKENIZER}，已重建索引（${rows.length} 条）`);
  }
  dbReady = true;
}

// 数据库懒加载：注册模式根本不需要碰 DB。
// 之前在模块顶层就建库，既多余，又会在盘符根目录上炸掉（Windows EPERM）。
function initDb() {
  if (!dbReady) ensureSchema();
}

// ---------------------------------------------------------------- 向量化（可选）
let embedState = 'unknown'; // unknown | ok | unavailable

async function embed(text) {
  if (!text || !text.trim()) return null;
  const input = text.slice(0, 8000);
  const ctrl = new AbortController();
  const timer = setTimeout(() => ctrl.abort(), EMBED_TIMEOUT);
  try {
    let res = await fetch(`${OLLAMA_BASE}/api/embed`, {
      method: 'POST',
      headers: { 'content-type': 'application/json' },
      body: JSON.stringify({ model: EMBED_MODEL, input }),
      signal: ctrl.signal,
    });
    if (!res.ok) {
      res = await fetch(`${OLLAMA_BASE}/v1/embeddings`, {
        method: 'POST',
        headers: { 'content-type': 'application/json' },
        body: JSON.stringify({ model: EMBED_MODEL, input }),
        signal: ctrl.signal,
      });
    }
    if (!res.ok) throw new Error('HTTP ' + res.status);
    const json = await res.json();
    let vec = null;
    if (Array.isArray(json.embeddings) && json.embeddings.length) vec = json.embeddings[0];
    else if (Array.isArray(json.embedding)) vec = json.embedding;
    else if (json.data && json.data[0] && json.data[0].embedding) vec = json.data[0].embedding;
    if (!Array.isArray(vec) || !vec.length) throw new Error('返回体里没有 embedding');
    embedState = 'ok';
    return Float32Array.from(vec);
  } catch (e) {
    if (embedState !== 'unavailable') {
      embedState = 'unavailable';
      log('向量检索不可用（已降级为关键词检索）：', e.message);
    }
    return null;
  } finally {
    clearTimeout(timer);
  }
}

const toBlob = (v) => new Uint8Array(v.buffer, v.byteOffset, v.byteLength);
const fromBlob = (b) => (b ? new Float32Array(b.buffer, b.byteOffset, b.byteLength / 4) : null);

function cosine(a, b) {
  if (!a || !b || a.length !== b.length) return 0;
  let dot = 0, na = 0, nb = 0;
  for (let i = 0; i < a.length; i++) { dot += a[i] * b[i]; na += a[i] * a[i]; nb += b[i] * b[i]; }
  if (na === 0 || nb === 0) return 0;
  return dot / (Math.sqrt(na) * Math.sqrt(nb));
}

// ---------------------------------------------------------------- 分词 / 检索
const CJK = /[\u4e00-\u9fff\u3400-\u4dbf\uf900-\ufaff]/;

function tokenize(raw) {
  return String(raw || '')
    .split(/[\s,，.。;；:：!！?？"'“”‘’()（）\[\]{}/\\|、]+/)
    .map((t) => t.trim())
    .filter((t) => t.length > 0)
    .slice(0, 24);
}

function escFts(t) { return '"' + String(t).replace(/"/g, '""') + '"'; }

// 检索：FTS 召回 + LIKE 兜底 + 自研打分 (+ 可选向量) -> RRF 融合
async function searchMemories(query, opts = {}) {
  const q = String(query || '').trim();
  if (!q) return { results: [], mode: 'empty' };

  const tokens = tokenize(q);
  if (!tokens.length) return { results: [], mode: 'empty' };

  const limit = opts.limit || 8;
  const longTokens = tokens.filter((t) => t.length >= 3);
  const shortTokens = tokens.filter((t) => t.length < 3);

  const candidates = new Map();
  const addRows = (rows) => { for (const r of rows) candidates.set(r.id, r); };

  // 1) FTS 召回（trigram 对中文友好）
  if (longTokens.length) {
    const match = longTokens.map(escFts).join(' OR ');
    try {
      addRows(db.prepare(
        `SELECT m.* FROM memories_fts f JOIN memories m ON m.id = f.id
          WHERE memories_fts MATCH ? LIMIT 300`).all(match));
    } catch (e) {
      log('FTS 查询失败：', e.message);
    }
  }

  // 2) LIKE 兜底：短词必查；候选不足时用全部词补充
  const likeTokens = shortTokens.length
    ? [...new Set([...shortTokens, ...tokens])]
    : (candidates.size < limit * 3 ? tokens : []);
  for (const t of likeTokens) {
    const like = '%' + t.replace(/[%_]/g, '') + '%';
    try {
      addRows(db.prepare(
        `SELECT * FROM memories
          WHERE content LIKE ? OR title LIKE ? OR tags LIKE ?
          LIMIT 300`).all(like, like, like));
    } catch { /* 忽略 */ }
  }

  // 3) 关键词打分
  const scored = [];
  for (const row of candidates.values()) {
    const title = (row.title || '').toLowerCase();
    const hay = (row.title + '\n' + row.content + '\n' + row.tags).toLowerCase();
    let hits = 0, weight = 0;
    for (const t of tokens) {
      const lt = t.toLowerCase();
      if (!hay.includes(lt)) continue;
      hits++;
      weight += Math.min(lt.length, 10);
      if (title.includes(lt)) weight += 3;      // 标题命中加权
      if (CJK.test(t)) weight += 2;              // 中文短词区分度低，加权
    }
    if (!hits) continue;
    const freshness = Date.parse(row.updated_at) || 0;
    scored.push({ row, hits, weight, rank: weight * 2 + (row.importance || 0) * 0.5 + freshness / 1e13 });
  }
  scored.sort((a, b) => b.rank - a.rank);

  const ranked = new Map();
  const bump = (id, key, val) => {
    let e = ranked.get(id);
    if (!e) { e = { id, ftsRank: null, vecRank: null, rrf: 0 }; ranked.set(id, e); }
    if (e[key] === null || e[key] > val) e[key] = val;
  };
  scored.forEach((s, i) => bump(s.row.id, 'ftsRank', i + 1));

  // 4) 向量召回
  let mode = 'keyword';
  const hasVector = db.prepare('SELECT COUNT(*) c FROM memories WHERE embedding IS NOT NULL').get().c > 0;
  if (hasVector) {
    const qv = await embed(q);
    if (qv) {
      mode = 'hybrid';
      const rows = db.prepare('SELECT * FROM memories WHERE embedding IS NOT NULL').all();
      rows
        .map((r) => ({ id: r.id, s: cosine(qv, fromBlob(r.embedding)) }))
        .filter((x) => x.s > 0.2)
        .sort((a, b) => b.s - a.s)
        .slice(0, 50)
        .forEach((x, i) => bump(x.id, 'vecRank', i + 1));
    }
  }

  // 5) RRF 融合
  const K = 60;
  for (const e of ranked.values()) {
    e.rrf = (e.ftsRank ? 1 / (K + e.ftsRank) : 0) + (e.vecRank ? 1 / (K + e.vecRank) : 0);
  }

  const out = [];
  for (const e of [...ranked.values()].sort((a, b) => b.rrf - a.rrf)) {
    const row = db.prepare('SELECT * FROM memories WHERE id = ?').get(e.id);
    if (!row) continue;
    if (opts.kind && row.kind !== opts.kind) continue;
    if (opts.tags && opts.tags.length) {
      const rowTags = (row.tags || '').split(',').filter(Boolean);
      if (!opts.tags.every((t) => rowTags.includes(t))) continue;
    }
    out.push({
      id: row.id, kind: row.kind, title: row.title, content: row.content,
      tags: (row.tags || '').split(',').filter(Boolean), source: row.source,
      importance: row.importance, created_at: row.created_at, updated_at: row.updated_at,
      score: Number(e.rrf.toFixed(6)),
    });
    if (out.length >= limit) break;
  }
  return { results: out, mode };
}

// ---------------------------------------------------------------- 增删改查
function insertMemory({ kind, title, content, tags, source, importance, embedding }) {
  const now = new Date().toISOString();
  const tagStr = Array.isArray(tags) ? tags.join(',') : String(tags || '');
  const info = db.prepare(
    `INSERT INTO memories (kind, title, content, tags, source, importance, created_at, updated_at, embedding)
     VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)`)
    .run(kind || 'note', title || '', content, tagStr, source || '', importance ?? 5, now, now,
      embedding ? toBlob(embedding) : null);
  const id = Number(info.lastInsertRowid);
  db.prepare('INSERT INTO memories_fts (id, title, content, tags) VALUES (?, ?, ?, ?)')
    .run(id, title || '', content, tagStr);
  return id;
}

function updateMemory(id, patch) {
  const row = db.prepare('SELECT * FROM memories WHERE id = ?').get(id);
  if (!row) return false;
  const next = {
    kind: patch.kind ?? row.kind,
    title: patch.title ?? row.title,
    content: patch.content ?? row.content,
    tags: Array.isArray(patch.tags) ? patch.tags.join(',') : (patch.tags ?? row.tags),
    source: patch.source ?? row.source,
    importance: patch.importance ?? row.importance,
  };
  db.prepare(
    `UPDATE memories SET kind = ?, title = ?, content = ?, tags = ?, source = ?, importance = ?, updated_at = ?
      WHERE id = ?`).run(next.kind, next.title, next.content, next.tags, next.source,
    next.importance, new Date().toISOString(), id);
  db.prepare('DELETE FROM memories_fts WHERE id = ?').run(id);
  db.prepare('INSERT INTO memories_fts (id, title, content, tags) VALUES (?, ?, ?, ?)')
    .run(id, next.title, next.content, next.tags);
  return true;
}

function deleteMemory(id) {
  const row = db.prepare('SELECT id FROM memories WHERE id = ?').get(id);
  if (!row) return false;
  db.prepare('DELETE FROM memories_fts WHERE id = ?').run(id);
  db.prepare('DELETE FROM memories WHERE id = ?').run(id);
  return true;
}

// embedState 是进程内状态：--stats 起的是新进程，从没嵌入过就永远是 unknown。
// 所以这里现场探一次活，向量通路到底通不通当场就有结论。
async function stats() {
  const total = db.prepare('SELECT COUNT(*) c FROM memories').get().c;
  const byKind = db.prepare('SELECT kind, COUNT(*) c FROM memories GROUP BY kind').all();
  const withVec = db.prepare('SELECT COUNT(*) c FROM memories WHERE embedding IS NOT NULL').get().c;
  if (embedState === 'unknown') {
    await embed('probe'); // 成功则 embedState='ok'，失败则 'unavailable'
  }
  return { total, byKind, withVector: withVec, dbPath: DB_PATH, embedModel: EMBED_MODEL, embedState };
}

// ---------------------------------------------------------------- 注册进 dsh（零依赖 YAML）
// 手写 YAML 输出，格式与 js-yaml dump 完全一致（键序：id / name / config）。
// 同时用「按顶层序列块切分」的文本合并法改 cordis.patch.yml，
// 不需要把整个文件反序列化回来 —— 这样即使文件里有我们不认识的插件条目也不会被破坏。

const toSlash = (p) => String(p).replace(/\\/g, '/');

function yamlScalar(v) {
  if (v === null || v === undefined) return 'null';
  if (typeof v === 'boolean') return v ? 'true' : 'false';
  if (typeof v === 'number') return String(v);
  const s = String(v);
  if (s === '') return "''";
  const needsQuote =
    /^[-?:,[\]{}#&*!|>'"%@`]/.test(s) ||
    /:\s/.test(s) || /\s#/.test(s) ||
    /^\s|\s$/.test(s) ||
    /^(true|false|null|yes|no|on|off|~)$/i.test(s) ||
    // 含非 ASCII 一律加引号：中文路径写成裸标量虽然合法，
    // 但某些工具链（含 Windows 上的 YAML 读取器）会按 ANSI 码页解码而变乱码。
    // 加引号能明确它的边界，避免被当成裸文本误读。
    /[^\x00-\x7F]/.test(s);
  if (!needsQuote) return s;
  return "'" + s.replace(/'/g, "''") + "'";
}

function buildEntry({ dbPath, embedModel, ollamaBase, serverName, serverFile, cwd }) {
  return {
    id: 'mcp-memory',
    name: '@deepseek-ai/dsh-mcp-client',
    config: {
      serverName,
      transport: 'stdio',
      command: toSlash(process.execPath),
      args: [toSlash(serverFile)],
      env: {
        MEMORY_DB: toSlash(dbPath),
        OLLAMA_BASE_URL: ollamaBase,
        OLLAMA_EMBED_MODEL: embedModel,
      },
      cwd: toSlash(cwd || '.'),
      toolCallTimeoutMs: 60000,
      failOnStartupError: false,
    },
  };
}

// 【重要】dsh 的 patch 语义（来自 @deepseek-ai/dsh-app-boot 的 applyPatches）：
//   - insert: [...]  -> 往根条目列表【追加】新条目
//   - id: X + config -> 替换【已存在】的 id 为 X 的条目；不存在就 warn 并【跳过】
// 之前写成裸 "- id: mcp-memory"，属于后者，目标不存在 -> 被静默跳过 -> 插件从没生效。
// 官方参考（docs/user/guide/mcp-memory.zh.md）也是 - insert: 形态。
function entryToYaml(entry) {
  const c = entry.config;
  const L = [];
  L.push('- insert:');
  L.push('    - id: ' + yamlScalar(entry.id));
  L.push('      name: ' + yamlScalar(entry.name));
  L.push('      config:');
  L.push('        serverName: ' + yamlScalar(c.serverName));
  L.push('        transport: ' + yamlScalar(c.transport));
  L.push('        command: ' + yamlScalar(c.command));
  L.push('        args:');
  for (const a of c.args) L.push('          - ' + yamlScalar(a));
  L.push('        env:');
  for (const [k, v] of Object.entries(c.env)) L.push('          ' + k + ': ' + yamlScalar(v));
  L.push('        cwd: ' + yamlScalar(c.cwd));
  L.push('        toolCallTimeoutMs: ' + c.toolCallTimeoutMs);
  L.push('        failOnStartupError: ' + (c.failOnStartupError ? 'true' : 'false'));
  return L.join('\n') + '\n';
}

// 判定序列项的缩进：
//   - 文件第一行就是 `- xxx`  -> 顶层数组，缩进 0
//   - 文件是 `plugins:` 映射  -> 序列项缩进 = plugins: 缩进 + 2
// 只按这个【精确缩进】切块 —— 早先用 /^\s*- / 会把嵌套的 args 列表项误判成块起点，
// 结果新条目被插进别的插件的块中间，产出非法 YAML。
// 判定序列项缩进：
//   - 顶格 "- " 开头的行 -> 顶层数组，缩进 0（dsh 的标准形态）
//   - "plugins:" 映射 -> 序列项缩进 = plugins: 缩进 + 2
function detectSeqIndent(lines) {
  for (const l of lines) {
    if (/^- /.test(l)) return 0;
  }
  let best = null;
  for (const l of lines) {
    const m = l.match(/^(\s*)plugins:\s*$/);
    if (m) {
      const ind = m[1].length + 2;
      if (best === null || ind < best) best = ind;
    }
  }
  return best;
}

// 文本合并：
//   1. 保留开头的注释行（dsh 默认会写一段说明）
//   2. 丢掉根部的空数组标记 "[]" —— 它和后面追加的条目并存就是非法 YAML
//   3. 按【精确缩进】切出序列项，丢掉 id 为 mcp-memory 的旧块，追加新块
function mergePatchText(raw, block) {
  const rawLines = String(raw || '').split(/\r?\n/);

  // 1) 头部分类：注释/空行留在 head，其余进 body；"[]" 根标记直接丢弃
  const head = [];
  const body = [];
  let inHead = true;
  for (const l of rawLines) {
    const t = l.trim();
    if (inHead && (t === '' || t.startsWith('#'))) { head.push(l); continue; }
    if (t === '[]') { inHead = false; continue; }
    inHead = false;
    body.push(l);
  }
  while (body.length && body[body.length - 1].trim() === '') body.pop();
  const headText = head.length ? head.join('\n').replace(/\s+$/, '') + '\n' : '';

  const seqIndent = detectSeqIndent(body);
  if (seqIndent === null) {
    return { text: headText + block, keptText: headText, removed: 0, total: 0 };
  }

  const pad = ' '.repeat(seqIndent);
  const starts = [];
  for (let i = 0; i < body.length; i++) {
    if (body[i].startsWith(pad + '- ')) starts.push(i);
  }
  if (starts.length === 0) {
    return { text: headText + block, keptText: headText, removed: 0, total: 0 };
  }

  const blocks = [];
  for (let k = 0; k < starts.length; k++) {
    const s = starts[k];
    const e = (k + 1 < starts.length) ? starts[k + 1] : body.length;
    blocks.push(body.slice(s, e).join('\n').replace(/\s+$/, ''));
  }
  // 旧格式（裸 "- id: mcp-memory"）和新格式（"- insert:" 里带 id）都要能替换掉
  const kept = blocks.filter((b) => !/^\s*- id:\s*mcp-memory\s*$/m.test(b));

  const keptParts = [];
  if (headText) keptParts.push(headText.replace(/\n$/, ''));
  for (const b of kept) keptParts.push(b);
  const keptText = keptParts.length ? keptParts.join('\n') + '\n' : '';

  const text = keptText + block;
  return {
    text,
    keptText,
    removed: blocks.length - kept.length,
    total: blocks.length,
  };
}

function runRegister(opts) {
  const {
    profile, dshHome, dbPath, embedModel, ollamaBase, serverName,
    serverFile, printOnly, unregister,
  } = opts;

  const patchFile = join(dshHome, 'profiles', profile, 'cordis.patch.yml');
  const overlayFile = join(opts.serverDir, 'memory.cordis.yml');
  const entry = buildEntry({
    dbPath, embedModel, ollamaBase, serverName, serverFile,
    cwd: opts.serverDir,
  });
  const block = entryToYaml(entry);

  if (printOnly) {
    process.stdout.write(block);
    return;
  }

  // 1) overlay
  ensureDir(opts.serverDir);
  writeFileSync(overlayFile, block, 'utf8');
  console.log('[register] 已生成 overlay：' + overlayFile);

  // 2) profile 补丁
  let raw = '';
  if (existsSync(patchFile)) {
    try { raw = readFileSync(patchFile, 'utf8'); } catch { raw = ''; }
  }
  const merged = mergePatchText(raw, block);

  if (unregister) {
    if (merged.removed === 0) {
      console.log('[register] profile 中本来就没有 mcp-memory，无需移除。');
    } else {
      ensureDir(dirname(patchFile));
      writeFileSync(patchFile, merged.keptText, 'utf8');
      console.log('[register] 已从 ' + patchFile + ' 移除 mcp-memory');
    }
    return;
  }

  ensureDir(dirname(patchFile));
  if (existsSync(patchFile)) {
    const bak = patchFile + '.bak-' + new Date().toISOString().replace(/[:.]/g, '-');
    try {
      copyFileSync(patchFile, bak);
      console.log('[register] 已备份原文件：' + bak);
    } catch (e) {
      console.log('[register] 备份失败（继续写入）：' + e.message);
    }
  }
  writeFileSync(patchFile, merged.text, 'utf8');
  console.log('[register] 已写入 profile 补丁：' + patchFile);
  if (merged.removed) console.log('[register] 已替换旧的 mcp-memory 条目');
  console.log('[register] 记忆库数据库：' + dbPath);
  console.log('[register] 嵌入模型：' + embedModel + '（Ollama 未启动时自动降级为纯关键词检索）');
  console.log('');
  console.log('[register] 接下来：');
  console.log('  1) 确保 Ollama 已启动并已拉取嵌入模型：');
  console.log('       ollama pull ' + embedModel);
  console.log('  2) 启动 Harness：');
  console.log('       dsh web');
  console.log('     或用 overlay 单独启动（不改动 profile）：');
  console.log('       dsh web --patch "' + toSlash(overlayFile) + '"');
  console.log('  3) 校验合并后的配置：');
  console.log('       dsh --dump-config');
  console.log('  4) 在 Web UI 里确认出现了 mcp__' + serverName + '__memory_search 等工具。');
}

// ---------------------------------------------------------------- MCP Server（零依赖）
// 手写 MCP stdio 协议：换行分隔的 JSON-RPC 2.0。
// 不依赖 @modelcontextprotocol/sdk，也不需要 zod —— 整个服务只有这一个 .js 文件。

const PROTOCOL_FALLBACK = '2024-11-05';

const SERVER_INSTRUCTIONS = [
  '本服务器是跨会话的本地长期记忆库，工具前缀为 memory_。',
  '',
  '何时检索：当请求涉及用户偏好、历史决策、项目约定、此前的踩坑经验，',
  '或任何"之前说过 / 之前做过"的信息时，先调用 memory_search，再基于结果回答。',
  '',
  '何时写入：用户明确要求"记住 / 记下来"，或出现值得长期保留的事实、决策、偏好、约定时，',
  '调用 memory_write。只写值得长期保留的内容，不要把闲聊和临时信息写进去。',
  '',
  '事实变化时：用 memory_update 修改已有条目，不要新增一条重复的。',
  '确实不该保留时用 memory_forget 删除。',
  '',
  '检索不到就明确说明没有找到，不要编造；记忆内容以工具返回的原文为准。',
].join('\n');

// ------------------------------------------------------------ 参数校验（替代 zod）
function validateArgs(schema, args) {
  const errors = [];
  const props = schema.properties || {};
  for (const key of schema.required || []) {
    if (args[key] === undefined || args[key] === null) {
      errors.push('缺少必填参数 ' + key);
    }
  }
  for (const key of Object.keys(props)) {
    const s = props[key];
    const v = args[key];
    if (v === undefined || v === null) continue;
    if (s.type === 'string' && typeof v !== 'string') errors.push(key + ' 必须是字符串');
    if (s.type === 'number' && typeof v !== 'number') errors.push(key + ' 必须是数字');
    if (s.type === 'array') {
      // 实机踩过：模型把数组参数写成逗号分隔的字符串，这里原来直接 v.some(...)
      // -> TypeError -> 整个 MCP 调用返回 JSON-RPC 错误，模型只看到"服务出错"
      if (!Array.isArray(v)) {
        errors.push(key + ' 必须是数组');
      } else if (s.items && s.items.type === 'string') {
        if (v.some((x) => typeof x !== 'string')) errors.push(key + ' 的每一项都必须是字符串');
      }
    }
    if (s.type === 'integer' && !Number.isInteger(v)) errors.push(key + ' 必须是整数');
    if (s.enum && !s.enum.includes(v)) errors.push(key + ' 取值必须是 ' + s.enum.join('/'));
    if (s.type === 'number' || s.type === 'integer') {
      if (s.minimum !== undefined && v < s.minimum) errors.push(key + ' 不能小于 ' + s.minimum);
      if (s.maximum !== undefined && v > s.maximum) errors.push(key + ' 不能大于 ' + s.maximum);
    }
  }
  return errors;
}

// ------------------------------------------------------------ 参数容错（给本地小模型用）
//
// 实机踩过：qwen3:8b 在中文语境下写记忆时，kind 传了"事实"这种中文近义值，
// 服务端直接报 "参数校验失败：kind 取值必须是 fact/decision/..."，
// 整条记忆就写不进去了 —— 跨会话记忆直接断链。
//
// 所以：先按原样校验；不过就做一次归一化再校验；还不过才报错。
// 合法的参数走老路径，行为完全不变。
const KIND_ALIASES = {
  fact: 'fact', facts: 'fact', factual: 'fact',
  '事实': 'fact', '事实型': 'fact', '客观事实': 'fact', '信息': 'fact', '资讯': 'fact',
  decision: 'decision', decisions: 'decision', decided: 'decision',
  '决定': 'decision', '决策': 'decision', '结论': 'decision', '已定': 'decision',
  preference: 'preference', preferences: 'preference', prefs: 'preference',
  '偏好': 'preference', '喜好': 'preference', '用户偏好': 'preference', '习惯': 'preference',
  instruction: 'instruction', instructions: 'instruction', instr: 'instruction',
  '指令': 'instruction', '指示': 'instruction', '规则': 'instruction', '要求': 'instruction',
  note: 'note', notes: 'note', memo: 'note',
  '笔记': 'note', '备注': 'note', '备忘': 'note', '其他': 'note', '其它': 'note',
};

/** 把模型给的 kind 归一化成 KINDS 里的标准值；认不出来返回 '' */
function normalizeKind(v) {
  if (v === undefined || v === null) return '';
  const s = String(v).trim().toLowerCase();
  if (!s) return '';
  if (KINDS.includes(s)) return s;
  if (KIND_ALIASES[s]) return KIND_ALIASES[s];
  for (const k of KINDS) { if (s.includes(k)) return k; }          // "Fact." / "fact-type"
  for (const a of Object.keys(KIND_ALIASES)) { if (s.includes(a)) return KIND_ALIASES[a]; }
  return '';
}

/**
 * 把明显写歪的参数掰回来。返回 { args, notes }。
 * 语义按工具区分：
 *   memory_write  kind 认不出来 -> 记成 note（并在结果里说明）
 *   memory_list   kind 认不出来 -> 当作没传（不按 note 过滤，否则结果会骗人）
 *   memory_update kind 认不出来 -> 当作没传（保持原类型不变）
 */
function coerceArgs(toolName, args) {
  const out = { ...args };
  const notes = [];

  if (out.kind !== undefined && out.kind !== null && out.kind !== '') {
    const n = normalizeKind(out.kind);
    if (n) {
      if (n !== String(out.kind).trim().toLowerCase()) notes.push('kind "' + out.kind + '" 已按 "' + n + '" 归类');
      out.kind = n;
    } else if (toolName === 'memory_write') {
      notes.push('kind "' + out.kind + '" 无法识别，已按 note 归类');
      out.kind = 'note';
    } else {
      notes.push('kind "' + out.kind + '" 无法识别，已忽略该条件');
      delete out.kind;
    }
  }

  if (typeof out.tags === 'string') {
    const parts = out.tags.split(/[,，;；、\s]+/).map((s) => s.trim()).filter(Boolean);
    out.tags = parts;
    notes.push('tags 已从字符串转成数组');
  }
  if (Array.isArray(out.tags)) {
    out.tags = out.tags.filter((t) => typeof t === 'string').map((t) => t.trim()).filter(Boolean);
  }

  for (const k of ['importance', 'limit', 'offset', 'id']) {
    if (typeof out[k] === 'string' && /^-?\d+$/.test(out[k].trim())) {
      out[k] = Number(out[k].trim());
      notes.push(k + ' 已从字符串转成数字');
    }
  }

  return { args: out, notes };
}

const textResult = (text, isError) => {
  const r = { content: [{ type: 'text', text }] };
  if (isError) r.isError = true;
  return r;
};

// ------------------------------------------------------------ 6 个工具
const TOOLS = [
  {
    name: 'memory_write',
    title: '写入记忆',
    description:
      '把一条值得跨会话保留的信息写入本地记忆库。适合：用户偏好、项目约定、已做决策、踩坑经验。' +
      'kind 取值：fact / decision / preference / instruction / note。tags 用数组。' +
      '只写"值得长期保留"的信息，不要把闲聊写进去。',
    schema: {
      type: 'object',
      properties: {
        content: { type: 'string', description: '记忆正文，直接写事实本身，不要写"我记住了"这类元叙述' },
        kind: { type: 'string', enum: KINDS, description: '记忆类型' },
        title: { type: 'string', description: '一句话标题，便于检索' },
        tags: { type: 'array', items: { type: 'string' }, description: '标签，如 ["项目A","数据库"]' },
        source: { type: 'string', description: '来源，如会话名或文件名' },
        importance: { type: 'integer', minimum: 1, maximum: 10, description: '重要度 1-10，默认 5' },
      },
      required: ['content'],
    },
    async handler(args) {
      const vec = await embed((args.title || '') + '\n' + args.content);
      const id = insertMemory({
        kind: args.kind, title: args.title, content: args.content,
        tags: args.tags, source: args.source, importance: args.importance, embedding: vec,
      });
      return textResult(`已写入记忆 #${id}${vec ? '（已向量化）' : '（未向量化，本次为纯关键词模式）'}`);
    },
  },
  {
    name: 'memory_search',
    title: '检索记忆',
    description:
      '按关键词/语义检索本地记忆库，返回最相关的若干条。需要历史信息、约定、偏好时先调用它，再基于结果回答；' +
      '检索不到就明确说明，不要凭空编造。kind 可选（按类型过滤），取值 fact/decision/preference/instruction/note。',
    schema: {
      type: 'object',
      properties: {
        query: { type: 'string', description: '检索词' },
        limit: { type: 'integer', minimum: 1, maximum: 30, description: '返回条数，默认 8' },
        kind: { type: 'string', enum: KINDS, description: '按类型过滤' },
        tags: { type: 'array', items: { type: 'string' }, description: '必须包含的标签' },
      },
      required: ['query'],
    },
    async handler(args) {
      const { results, mode } = await searchMemories(args.query, args);
      if (!results.length) {
        return textResult(`没有匹配的记忆（检索模式：${mode}）`);
      }
      const text = results.map((r, i) =>
        `[${i + 1}] #${r.id} (${r.kind}${r.tags.length ? '/' + r.tags.join(',') : ''}) ${r.title}\n${r.content}`
      ).join('\n\n');
      return textResult(`检索到 ${results.length} 条（模式：${mode}）：\n\n${text}`);
    },
  },
  {
    name: 'memory_list',
    title: '列出记忆',
    description: '按时间/类型列出记忆库内容，用于浏览和盘点当前记住了什么。kind 可选，取值 fact/decision/preference/instruction/note。',
    schema: {
      type: 'object',
      properties: {
        kind: { type: 'string', enum: KINDS },
        limit: { type: 'integer', minimum: 1, maximum: 100 },
        offset: { type: 'integer', minimum: 0 },
      },
      required: [],
    },
    async handler(args) {
      const limit = args.limit || 20;
      const offset = args.offset || 0;
      const rows = args.kind
        ? db.prepare('SELECT * FROM memories WHERE kind = ? ORDER BY updated_at DESC LIMIT ? OFFSET ?').all(args.kind, limit, offset)
        : db.prepare('SELECT * FROM memories ORDER BY updated_at DESC LIMIT ? OFFSET ?').all(limit, offset);
      if (!rows.length) return textResult('记忆库为空');
      const text = rows.map((r) => `#${r.id} (${r.kind}) ${r.title || r.content.slice(0, 40)}`).join('\n');
      return textResult(text);
    },
  },
  {
    name: 'memory_update',
    title: '更新记忆',
    description: '按 id 修改已有记忆的内容/标题/标签/重要度（写入后会重新向量化）。事实变了要改，不要堆新条目。kind 可选，取值 fact/decision/preference/instruction/note。',
    schema: {
      type: 'object',
      properties: {
        id: { type: 'integer', description: '记忆 id' },
        content: { type: 'string' },
        title: { type: 'string' },
        kind: { type: 'string', enum: KINDS },
        tags: { type: 'array', items: { type: 'string' } },
        importance: { type: 'integer', minimum: 1, maximum: 10 },
      },
      required: ['id'],
    },
    async handler(args) {
      const ok = updateMemory(args.id, args);
      if (!ok) return textResult(`未找到记忆 #${args.id}`, true);
      if (args.content) {
        const vec = await embed(args.content);
        if (vec) db.prepare('UPDATE memories SET embedding = ? WHERE id = ?').run(toBlob(vec), args.id);
      }
      return textResult(`已更新记忆 #${args.id}`);
    },
  },
  {
    name: 'memory_forget',
    title: '删除记忆',
    description: '按 id 删除一条记忆（真正删除，不可恢复）。只删除确实不该保留的内容。',
    schema: {
      type: 'object',
      properties: { id: { type: 'integer', description: '记忆 id' } },
      required: ['id'],
    },
    async handler(args) {
      const ok = deleteMemory(args.id);
      return textResult(ok ? `已删除记忆 #${args.id}` : `未找到记忆 #${args.id}`);
    },
  },
  {
    name: 'memory_stats',
    title: '记忆库统计',
    description: '返回记忆库路径、条数、按类型分布、向量覆盖率与使用的嵌入模型。',
    schema: { type: 'object', properties: {}, required: [] },
    async handler() {
      const s = await stats();
      const text = [
        `数据库：${s.dbPath}`,
        `总条数：${s.total}`,
        `已向量化：${s.withVector}`,
        `嵌入模型：${s.embedModel}（${s.embedState === 'ok' ? '可用' : '未连接，当前为纯关键词模式'}）`,
        '分类：' + (s.byKind.map((k) => `${k.kind}=${k.c}`).join('  ') || '（空）'),
      ].join('\n');
      return textResult(text);
    },
  },
];

// ------------------------------------------------------------ JSON-RPC over stdio
function send(msg) {
  try { process.stdout.write(JSON.stringify(msg) + '\n'); } catch { }
}

async function dispatch(method, params) {
  switch (method) {
    case 'initialize': {
      const requested = params && typeof params.protocolVersion === 'string' ? params.protocolVersion : '';
      return {
        protocolVersion: requested || PROTOCOL_FALLBACK,
        capabilities: { tools: { listChanged: false } },
        serverInfo: { name: 'local-memory', version: '1.4.0' },
        instructions: SERVER_INSTRUCTIONS,
      };
    }
    case 'ping':
      return {};
    case 'tools/list':
      return {
        tools: TOOLS.map((t) => ({
          name: t.name,
          title: t.title,
          description: t.description,
          inputSchema: t.schema,
        })),
      };
    case 'tools/call': {
      const name = params && params.name;
      const tool = TOOLS.find((t) => t.name === name);
      if (!tool) return textResult(`未知工具：${name}`, true);
      const rawArgs = (params && params.arguments) || {};
      initDb();
      let args = rawArgs;
      let errs = [];
      try {
        errs = validateArgs(tool.schema, args);
      } catch (e) {
        // 校验器本身绝不能把调用打崩 —— 那会让模型只看到"服务出错"
        errs = ['参数校验器异常：' + ((e && e.message) || String(e))];
      }
      let notes = [];
      if (errs.length) {
        // 合法参数走老路径；写歪了就先归一化一次再试
        const c = coerceArgs(tool.name, rawArgs);
        const errs2 = validateArgs(tool.schema, c.args);
        if (!errs2.length) {
          args = c.args;
          errs = [];
          notes = c.notes;
          if (notes.length) log('coerced ' + tool.name + ': ' + notes.join('; '));
        } else {
          log('tool ' + tool.name + ' rejected: ' + errs.join('; ') +
            ' | raw=' + JSON.stringify(rawArgs).slice(0, 400));
        }
      }
      if (errs.length) {
        return textResult(
          '参数校验失败：' + errs.join('；') +
          '。请按工具 schema 传参：kind 只能取 ' + KINDS.join('/') +
          '（也可以写"事实/决定/偏好/指令/笔记"），tags 必须是数组，数字不要加引号。',
          true
        );
      }
      try {
        const res = await tool.handler(args);
        if (notes.length && res && res.content && res.content[0] && typeof res.content[0].text === 'string') {
          res.content[0].text += '\n（服务端已自动修正参数：' + notes.join('；') + '）';
        }
        return res;
      } catch (e) {
        return textResult('工具执行失败：' + ((e && e.message) || String(e)), true);
      }
    }
    case 'resources/list':
      return { resources: [] };
    case 'resources/templates/list':
      return { resourceTemplates: [] };
    case 'prompts/list':
      return { prompts: [] };
    case 'logging/setLevel':
      return {};
    default:
      throw new Error('未实现的方法：' + method);
  }
}

async function handleLine(line) {
  let msg;
  try { msg = JSON.parse(line); } catch { return; }
  if (!msg || typeof msg !== 'object') return;
  const { id, method } = msg;
  if (id === undefined || id === null) return;      // 通知：不需要回包
  if (typeof method !== 'string') {
    send({ jsonrpc: '2.0', id, error: { code: -32600, message: 'Invalid Request' } });
    return;
  }
  try {
    const result = await dispatch(method, msg.params || {});
    send({ jsonrpc: '2.0', id, result });
  } catch (e) {
    send({ jsonrpc: '2.0', id, error: { code: -32603, message: ((e && e.message) || String(e)) } });
  }
}

function serveStdio() {
  let buf = '';
  process.stdin.setEncoding('utf8');
  process.stdin.on('data', (chunk) => {
    buf += chunk;
    let idx;
    while ((idx = buf.indexOf('\n')) >= 0) {
      const line = buf.slice(0, idx).trim();
      buf = buf.slice(idx + 1);
      if (line) handleLine(line);
    }
  });
  process.stdin.on('end', () => {
    const line = buf.trim();
    if (line) handleLine(line);
  });
  process.stdin.on('error', () => { });
  process.stdin.resume();
}

// ---------------------------------------------------------------- 入口
function parseArgs(argv) {
  const arg = (name, fallback) => {
    const i = argv.indexOf('--' + name);
    return i >= 0 && argv[i + 1] && !argv[i + 1].startsWith('--') ? argv[i + 1] : fallback;
  };
  return { arg, flag: (name) => argv.includes('--' + name) };
}

async function main() {
  const argv = process.argv.slice(2);
  const { arg, flag } = parseArgs(argv);

  // ---- 版本标记：确认手上的是不是最新文件 ----
  if (argv[0] === '--version' || flag('version')) {
    console.log('memory-server standalone  v1.4  build=2026-11-28T00:40  [ensureDir+lazyDB+stderr-safe+list-mode+arg-coercion]');
    console.log('modes=--version|--stats|--search|--list|--register|--unregister|--print-only');
    return;
  }

  // ---- 注册模式 ----
  if (flag('register') || flag('unregister') || flag('print-only')) {
    const profile = arg('profile', 'web');
    const dshHome = arg('dsh-home', process.env.DSH_HOME || join(homedir(), '.dsh'));
    const dbPath = arg('db', join(dshHome, 'memory', 'memory.db'));
    const embedModel = arg('embed-model', 'nomic-embed-text');
    const ollamaBase = arg('ollama', 'http://127.0.0.1:11434');
    const serverName = arg('server-name', 'memory');
    runRegister({
      profile, dshHome, dbPath, embedModel, ollamaBase, serverName,
      serverFile: fileURLToPath(import.meta.url),
      serverDir: __dirname,
      printOnly: flag('print-only'),
      unregister: flag('unregister'),
    });
    return;
  }

  // ---- 排查模式 ----
  if (argv[0] === '--stats') {
    initDb();
    console.log(JSON.stringify(await stats(), null, 2));
    return;
  }
  if (argv[0] === '--list') {
    initDb();
    const rows = db.prepare(
      'SELECT id, kind, title, content, tags, source, importance, created_at, updated_at, (embedding IS NOT NULL) AS vec FROM memories ORDER BY id'
    ).all();
    console.log(`共 ${rows.length} 条记忆`);
    for (const r of rows) {
      const vec = r.vec ? '已向量化' : '未向量化';
      console.log(`#${r.id} [${r.kind}] ${r.title || '(无标题)'}   ${vec}  重要度=${r.importance}  来源=${r.source || '-'}`);
      console.log(`    ${r.content}`);
      if (r.tags) console.log(`    tags: ${r.tags}`);
      console.log(`    创建: ${r.created_at}   更新: ${r.updated_at}`);
    }
    return;
  }
  if (argv[0] === '--search') {
    initDb();
    const q = argv.slice(1).join(' ');
    const { results, mode } = await searchMemories(q, { limit: 10 });
    console.log(`模式=${mode} 命中=${results.length}`);
    for (const r of results) console.log(`#${r.id} [${r.kind}] ${r.title}\n    ${r.content}`);
    return;
  }

  // ---- MCP 服务模式 ----
  initDb();
  log(`本地记忆库已启动 db=${DB_PATH} embed=${EMBED_MODEL} (零依赖单文件版)`);
  serveStdio();
}

main().catch((e) => {
  log('启动失败：', (e && e.stack) || String(e));
  process.exit(1);
});
