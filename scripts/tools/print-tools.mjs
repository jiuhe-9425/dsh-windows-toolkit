// print-tools.mjs —— 量一下 dsh 到底往模型里塞了多少工具定义
//
// 地面真相来自 dsh 自己的会话日志：每个请求前 dsh 会把完整的请求头写进
// `request/header` 事件（字段 header.tools = 组装好的 ToolSchema[]）。
// 所以这里不需要猜，直接把 dsh 实际发出去的东西读出来。
//
// 用法：
//   node print-tools.mjs                 # 找 ~/.dsh/sessions 下最新的会话
//   node print-tools.mjs --home D:\dsh   # 指定 dsh home
//   node print-tools.mjs --file <日志路径> # 直接指定某个日志文件
//
// 只读，不改任何东西。

import fs from 'node:fs';
import path from 'node:path';
import os from 'node:os';
import zlib from 'node:zlib';

const CHARS_PER_TOKEN = 3.6;   // 与 dsh 内部预算分析的同一口径（近似值）

function arg(name, dflt) {
  const i = process.argv.indexOf(name);
  if (i >= 0 && i + 1 < process.argv.length) return process.argv[i + 1];
  return dflt;
}
const hasFlag = (name) => process.argv.includes(name);

// ---------------------------------------------------------------------------
// 找日志
// ---------------------------------------------------------------------------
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

function pickLog() {
  const explicit = arg('--file', '');
  if (explicit) return explicit;
  const home = arg('--home', '');
  const root = home || path.join(os.homedir(), '.dsh');
  const sessions = path.join(root, 'sessions');
  if (!fs.existsSync(sessions)) return '';
  const logs = [];
  walkLogs(sessions, logs);
  if (!logs.length) return '';
  logs.sort((a, b) => {
    const ta = fs.statSync(a).mtimeMs, tb = fs.statSync(b).mtimeMs;
    return tb - ta;
  });
  return logs[0];
}

// ---------------------------------------------------------------------------
// 读日志
// ---------------------------------------------------------------------------
function readLog(file) {
  const buf = fs.readFileSync(file);
  let text;
  if (file.endsWith('.zstd')) {
    if (typeof zlib.zstdDecompressSync !== 'function') {
      throw new Error('这个 Node 不支持 zstd（需要 Node 22.15+ / 23.8+）。请升级 Node，或删掉 .zstd 后缀的日志。');
    }
    text = zlib.zstdDecompressSync(buf).toString('utf8');
  } else {
    text = buf.toString('utf8');
  }
  return text.split(/\r?\n/).filter((l) => l.trim());
}

// ---------------------------------------------------------------------------
// 找工具定义
// ---------------------------------------------------------------------------
function looksLikeTools(arr) {
  if (!Array.isArray(arr) || !arr.length) return false;
  const t = arr[0];
  if (!t || typeof t !== 'object') return false;
  if (typeof t.name !== 'string') return false;
  return (t.parameters && typeof t.parameters === 'object') || (t.input_schema && typeof t.input_schema === 'object');
}

// 在任意嵌套结构里找出所有 { tools: [...] } 节点
function collectToolNodes(node, out) {
  if (!node || typeof node !== 'object') return;
  if (Array.isArray(node)) { for (const x of node) collectToolNodes(x, out); return; }
  if (looksLikeTools(node.tools)) out.push(node.tools);
  for (const k of Object.keys(node)) collectToolNodes(node[k], out);
}

// 找系统提示词正文（surface node 0 的 system/message）
function collectSystemText(node, out) {
  if (!node || typeof node !== 'object') return;
  if (Array.isArray(node)) { for (const x of node) collectSystemText(x, out); return; }
  const t = node.type;
  if (typeof t === 'string' && t.startsWith('system/')) {
    const s = JSON.stringify(node);
    if (s.length > 200) out.push(s);
  }
  for (const k of Object.keys(node)) collectSystemText(node[k], out);
}

// ---------------------------------------------------------------------------
// 主流程
// ---------------------------------------------------------------------------
function main() {
  const file = pickLog();
  if (!file) {
    console.log('没找到会话日志。');
    console.log('  预期位置：%USERPROFILE%\\.dsh\\sessions\\<会话>\\session.v*.jsonl[.zstd]');
    console.log('  先跟 dsh 聊一句（哪怕只发一个字），再跑本脚本。');
    process.exitCode = 1;
    return;
  }
  console.log('日志：' + file);
  const st = fs.statSync(file);
  console.log('时间：' + st.mtime.toISOString());
  console.log('');

  let lines;
  try {
    lines = readLog(file);
  } catch (err) {
    console.log('读日志失败：' + err.message);
    process.exitCode = 1;
    return;
  }
  console.log('事件行数：' + lines.length);

  let best = null;        // 最后一次出现的工具集合
  let bestLine = -1;
  const sysParts = [];
  for (let i = 0; i < lines.length; i++) {
    let obj;
    try { obj = JSON.parse(lines[i]); } catch { continue; }
    const found = [];
    collectToolNodes(obj, found);
    if (found.length) { best = found[found.length - 1]; bestLine = i; }
    collectSystemText(obj, sysParts);
  }

  if (!best) {
    console.log('');
    console.log('这份日志里没有找到 request/header 的工具定义。');
    console.log('  原因可能是：这次会话还没向模型发过请求，或者日志格式变了。');
    console.log('  跟 dsh 聊一句之后再跑一次。');
    process.exitCode = 1;
    return;
  }

  // 去重（同名工具只算一次，按最后一次出现的位置）
  const seen = new Map();
  for (const t of best) {
    if (t && typeof t.name === 'string') seen.set(t.name, t);
  }
  const tools = [...seen.values()];

  const rows = tools.map((t) => {
    const json = JSON.stringify(t);
    const chars = json.length;
    return { name: t.name, chars, tokens: Math.round(chars / CHARS_PER_TOKEN), desc: (t.description || '').length };
  });
  rows.sort((a, b) => b.chars - a.chars);

  const totalChars = rows.reduce((s, r) => s + r.chars, 0);
  const totalTokens = Math.round(totalChars / CHARS_PER_TOKEN);

  console.log('');
  console.log('=== dsh 实际发给模型的工具定义（' + rows.length + ' 个）===');
  console.log('');
  console.log('  #   tool'.padEnd(46) + 'chars'.padStart(8) + '~tokens'.padStart(9));
  console.log('  ' + '-'.repeat(63));
  rows.forEach((r, i) => {
    console.log('  ' + String(i + 1).padStart(2) + '  ' + r.name.padEnd(42) + String(r.chars).padStart(8) + String(r.tokens).padStart(9));
  });
  console.log('  ' + '-'.repeat(63));
  console.log('  ' + '合计'.padEnd(44) + String(totalChars).padStart(8) + String(totalTokens).padStart(9));

  // 系统提示词正文（粗略）
  if (sysParts.length) {
    const sysChars = sysParts.reduce((s, x) => s + x.length, 0);
    console.log('');
    console.log('系统提示词相关事件合计约 ' + sysChars + ' 字符（~' + Math.round(sysChars / CHARS_PER_TOKEN) + ' token，JSON 原文口径，偏大）');
  }

  console.log('');
  console.log('提示：这份日志是【改配置之前】还是【之后】的？');
  console.log('  改完 dsh 要完全重启 + 新开会话，然后重跑本脚本对比工具个数。');
  console.log('  参考：本地 8B 建议 16 个左右（pwsh / read / write / edit / read_image /');
  console.log('        glob / grep / skill / todo_write / web_search / web_fetch /');
  console.log('        working_directory / memory_* 等）。');

  if (hasFlag('--json')) {
    console.log('');
    console.log(JSON.stringify({ tools: rows, totalChars, totalTokens }, null, 2));
  }
}

main();
