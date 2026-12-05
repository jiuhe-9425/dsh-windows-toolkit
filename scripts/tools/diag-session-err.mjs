// diag-session-err.mjs —— 从 dsh 会话日志里把最近的报错原文抓出来
//
// dsh 每个请求前会把完整请求头写进会话日志（request/header 事件），
// 请求失败时错误也会落在同一份日志里。这里不猜格式，直接按关键字扫，
// 格式变了也还能抓到东西。
//
// 用法：
//   node diag-session-err.mjs                     # 扫 ~/.dsh/sessions 下最新的会话
//   node diag-session-err.mjs --home D:\dsh
//   node diag-session-err.mjs --file <日志路径>
//   node diag-session-err.mjs --all               # 扫所有会话（不只最新的）
//
// 只读。

import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import zlib from 'node:zlib';

function arg(name, dflt) {
  const i = process.argv.indexOf(name);
  if (i >= 0 && i + 1 < process.argv.length) return process.argv[i + 1];
  return dflt;
}

// 值得怀疑的关键词（覆盖上下文超限、压缩配置、显存、连接、MCP 断开）
const MARKERS = [
  'TargetPressureConfigError',
  'leaving no pressure budget',
  'pressure budget',
  'context limit',
  'exceed',
  'invalid_request_error',
  'context_length',
  'num_ctx',
  'out of memory',
  'OOM',
  'device lost',
  'Vulkan',
  'llama-server',
  'connection refused',
  'ECONNREFUSED',
  'server is disconnected',
  'isError',
  'toolError',
  'error',
  'Error',
  'ERROR',
  '失败',
  '错误',
  '崩溃',
  '超时',
  // --- ASR / Defender 拦截（本轮新增）---
  'Defender Exploit Guard',
  'Attack Surface',
  'attack surface',
  'ASR',
  'blocked an operation',
  'not allowed by your IT administrator',
  '已阻止',
  '阻止',
  // --- 权限 / 拒绝访问（本轮新增）---
  'Access is denied',
  'UnauthorizedAccess',
  '拒绝访问',
  '0x80070005',
  'requires elevation',
  '需要管理员',
  '以管理员身份',
  // --- 通用失败形态（本轮新增）---
  'EPERM',
  'EACCES',
  'command failed',
  'exit code',
  '非零',
];

function walkLogs(dir, out, depth = 0) {
  if (depth > 6) return;
  let entries;
  try { entries = fs.readdirSync(dir, { withFileTypes: true }); } catch { return; }
  for (const e of entries) {
    const p = path.join(dir, e.name);
    if (e.isDirectory()) { walkLogs(p, out, depth + 1); continue; }
    if (/^session\.v\d+\.jsonl(\.zstd)?$/i.test(e.name)) out.push(p);
  }
}

function readLog(file) {
  const buf = fs.readFileSync(file);
  if (file.endsWith('.zstd')) {
    if (typeof zlib.zstdDecompressSync !== 'function') {
      throw new Error('这个 Node 不支持 zstd（需要 Node 22.15+ / 23.8+）。');
    }
    return zlib.zstdDecompressSync(buf).toString('utf8').split(/\r?\n/);
  }
  return buf.toString('utf8').split(/\r?\n/);
}

function typeOf(line) {
  try {
    const o = JSON.parse(line);
    if (o && typeof o.type === 'string') return o.type;
    if (o && typeof o.event === 'string') return o.event;
  } catch { }
  return '?';
}

function snippet(line, n = 700) {
  const s = line.replace(/\s+/g, ' ').trim();
  return s.length > n ? s.slice(0, n) + ' …' : s;
}

function scan(file) {
  const lines = readLog(file).filter((l) => l.trim());
  const hits = [];
  for (let i = 0; i < lines.length; i++) {
    const l = lines[i];
    let hit = null;
    for (const m of MARKERS) {
      if (l.includes(m)) { hit = m; break; }
    }
    if (hit) hits.push({ i: i + 1, type: typeOf(l), marker: hit, text: snippet(l) });
  }
  return { total: lines.length, hits };
}

function main() {
  const explicit = arg('--file', '');
  const home = arg('--home', '');
  const root = home || path.join(os.homedir(), '.dsh');
  const sessions = path.join(root, 'sessions');

  let files = [];
  if (explicit) {
    files = [explicit];
  } else {
    if (!fs.existsSync(sessions)) {
      console.log('没找到会话目录：' + sessions);
      console.log('先跟 dsh 聊一句，再跑本脚本。');
      process.exitCode = 1;
      return;
    }
    walkLogs(sessions, files);
    files.sort((a, b) => fs.statSync(b).mtimeMs - fs.statSync(a).mtimeMs);
    if (process.argv.includes('--all')) {
      // 全部都扫
    } else {
      files = files.slice(0, 1);
    }
  }
  if (!files.length) {
    console.log('没有会话日志。');
    process.exitCode = 1;
    return;
  }

  let grandHits = 0;
  for (const f of files) {
    let r;
    try {
      r = scan(f);
    } catch (err) {
      console.log('读失败 ' + f + '：' + err.message);
      continue;
    }
    const st = fs.statSync(f);
    console.log('');
    console.log('=== ' + f);
    console.log('    修改时间 ' + st.mtime.toISOString() + '  事件行数 ' + r.total);
    if (!r.hits.length) {
      console.log('    没有命中任何报错关键词');
      continue;
    }
    grandHits += r.hits.length;
    console.log('    命中 ' + r.hits.length + ' 条（显示最后 12 条）');
    console.log('');
    for (const h of r.hits.slice(-12)) {
      console.log('    行' + h.i + '  [' + h.type + ']  命中 "' + h.marker + '"');
      console.log('      ' + h.text);
      console.log('');
    }
  }
  if (!grandHits) {
    console.log('');
    console.log('结论：会话日志里没有报错关键词。');
    console.log('      -> 错误可能发生在 UI 层（没进日志），或者模型根本没被调用。');
    console.log('      -> 接着跑 diag-context-err.ps1 看配置错配。');
  }
}

main();
