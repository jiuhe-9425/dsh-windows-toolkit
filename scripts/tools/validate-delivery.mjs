#!/usr/bin/env node
/**
 * 交付脚本体检器
 *
 * 为什么需要它：
 *   tree-sitter-powershell 对【多重 BOM】不报错（它把多出来的 U+FEFF 当空白处理），
 *   但真正的 Windows PowerShell 5.1 会把它当成正文字符 ->
 *   "<#" 不在行首 -> 块注释没打开 -> 整份文档被当代码解析 ->
 *   撞上 "<-" 这种保留运算符就 ParserError。
 *
 *   这个脚本专门抓这类【tree-sitter 漏掉、但真机必炸】的问题。
 *
 * 用法：
 *   node validate-delivery.mjs            # 检查当前目录下所有 .ps1 / .js / .md
 *   node validate-delivery.mjs F:\        # 检查指定目录
 */

import fs from 'node:fs';
import path from 'node:path';

const root = process.argv[2] || '.';
const BOM = Buffer.from([0xef, 0xbb, 0xbf]);

// 行尾策略：跟着仓库的 .gitattributes 走（*.ps1 text eol=lf）。
// 没有 .gitattributes / 没写 eol=lf 就不强制，避免拿去检查别的仓库时误报。
const requiresLf = (() => {
  try {
    const ga = fs.readFileSync(path.join(root, '.gitattributes'), 'utf8');
    return /eol\s*=\s*lf/i.test(ga);
  } catch {
    return false;
  }
})();

// ---------------------------------------------------------------------------
function walk(dir, out = []) {
  let ents = [];
  try { ents = fs.readdirSync(dir, { withFileTypes: true }); } catch { return out; }
  for (const e of ents) {
    if (e.name === 'node_modules' || e.name === '.git') continue;
    if (e.name.startsWith('.')) continue;           // .plugin-cache 等
    if (e.name === 'attachments') continue;
    const p = path.join(dir, e.name);
    if (e.isDirectory()) walk(p, out);
    else if (/\.(ps1|js|mjs|md)$/i.test(e.name)) out.push(p);
  }
  return out;
}

// ---------------------------------------------------------------------------
// PowerShell 粗扫：找出块注释区间、字符串区间，用来判断「某段代码是不是在注释里」
function scanPowerShell(text) {
  const comments = [];   // [start, end) 块注释
  const lines = [];      // [start, end) 行注释
  const strings = [];    // [start, end) 字符串（含引号）
  const unterminated = [];  // 未闭合的 <# 的位置
  let i = 0;
  const n = text.length;
  while (i < n) {
    const c = text[i];
    // 块注释
    if (c === '<' && text[i + 1] === '#') {
      const end = text.indexOf('#>', i + 2);
      if (end === -1) {
        // 没有配对的 #> -> 未闭合，直接吃到文件尾
        comments.push([i, n]);
        unterminated.push(i);
        i = n;
        continue;
      }
      comments.push([i, end + 2]);
      i = end + 2;
      continue;
    }
    // 行注释
    if (c === '#') {
      let j = text.indexOf('\n', i);
      if (j === -1) j = n;
      lines.push([i, j]);
      i = j;
      continue;
    }
    // 单引号字符串（内部无转义）
    if (c === "'") {
      let j = i + 1;
      while (j < n) {
        if (text[j] === "'") {
          if (text[j + 1] === "'") { j += 2; continue; }  // '' 转义
          break;
        }
        j++;
      }
      strings.push([i, j + 1]);
      i = j + 1;
      continue;
    }
    // 双引号字符串（反引号转义 + $( ) 子表达式）
    if (c === '"') {
      let j = i + 1;
      let depth = 0;
      while (j < n) {
        const ch = text[j];
        // 注意：PowerShell 的字符串【没有反斜杠转义】！
        //   "profiles\" + $x + "\path"   是合法写法（\ 就是两个普通字符 + 收尾引号）
        //   转义字符是反引号 `，不是 \
        // 以前这里错误地按 C 风格处理 \"，导致引号配对从这里开始整体错位，
        // 后面的代码全被当成字符串吞掉 —— 所有 lint 规则一起漏报。
        if (ch === '`') { j += 2; continue; }
        if (ch === '$' && text[j + 1] === '(') { depth++; j += 2; continue; }
        if (ch === ')' && depth > 0) { depth--; j++; continue; }
        if (ch === '"' && depth === 0) break;
        j++;
      }
      strings.push([i, j + 1]);
      i = j + 1;
      continue;
    }
    i++;
  }
  return { comments, lines, strings, unterminated };
}

function inRange(pos, ranges) {
  if (!Array.isArray(ranges)) return false;
  for (const r of ranges) {
    if (!Array.isArray(r)) continue;
    const [s, e] = r;
    if (pos >= s && pos < e) return true;
  }
  return false;
}

// ---------------------------------------------------------------------------
// ---------------------------------------------------------------------------
// 编码检查：文件【读】和【写】都必须显式指定编码
// 抽成独立函数，是为了能对 here-string 里嵌的代码再跑一遍
// （那里面也是会被写到临时 .ps1 再执行的真实代码）
// ---------------------------------------------------------------------------
function encodingProblems(text, lineOffset, tag) {
  const problems = [];
// 9) 【文件读写必须显式指定编码】—— 中文用户名路径下的生死线
//
//    PowerShell 5.1 的 Get-Content / Set-Content / Out-File 默认按【ANSI】
//    （中文系统 = GBK/936）读写，不是 UTF-8。
//    后果链条：
//      读 UTF-8 文件 -> 按 GBK 解码 -> 中文路径变成乱码
//      -> 写回时按 UTF-8 存 -> 文件里的中文被【永久写坏】
//      -> 脚本拿乱码路径去找文件 -> 找不到 -> 另建一个 -> "数据丢了"
//    实机踩过：fix-llama-crash.ps1 按 GBK 读 cordis.patch.yml，
//    改完按 UTF-8 写回，把 MEMORY_DB 里的中文用户名写坏了。
//
//    规则（读和写都管）：
//      Get-Content / Set-Content / Add-Content / Out-File  -> 必须带 -Encoding
//      [IO.File]::WriteAllText(p, s)                      -> 必须带第 3 个参数（编码）
//      [IO.File]::ReadAllText(p) / ReadAllLines(p)         -> 必须带第 2 个参数（编码）
{
  const { comments: c9, lines: l9, strings: s9 } = scanPowerShell(text);
  // 取命令窗口：本行剩余 + 后续顶格的行之前
  const window = (idx, endIdx) => {
    let w = text.slice(endIdx, endIdx + 300);
    // 截到"本条逻辑语句结束"为止：
    // 下一行如果缩进比当前行浅，就是新语句，窗口到此为止。
    // （否则会把后面几行的 -Encoding 误算到当前命令上 -> 漏报）
    const lineStart = text.lastIndexOf('\n', idx) + 1;
    let baseIndent = 0;
    for (let k = lineStart; k < text.length; k++) {
      if (text[k] === ' ') baseIndent++;
      else if (text[k] === '\t') baseIndent += 4;
      else break;
    }
    const re = /\n([ \t]*)\S/g;
    let mm2;
    while ((mm2 = re.exec(w)) !== null) {
      let ind = 0;
      for (const ch of mm2[1]) ind += (ch === '\t' ? 4 : 1);
      if (ind <= baseIndent) { w = w.slice(0, mm2.index); break; }
    }
    return w;
  };
  const cmdlets = [
    [/Get-Content(?![ \t]*-[ \t]*-Encoding)/g, 'Get-Content', '-Encoding'],
    [/Set-Content(?![ \t]*-[ \t]*-Encoding)/g, 'Set-Content', '-Encoding'],
    [/Add-Content(?![ \t]*-[ \t]*-Encoding)/g, 'Add-Content', '-Encoding'],
    [/Out-File(?![ \t]*-[ \t]*-Encoding)/g, 'Out-File', '-Encoding'],
  ];
  for (const [re, name, need] of cmdlets) {
    let mm;
    while ((mm = re.exec(text)) !== null) {
      if (inRange(mm.index, c9) || inRange(mm.index, l9) || inRange(mm.index, s9)) continue;
      const w = window(mm.index, mm.index + mm[0].length);
      if (new RegExp(need.replace('-', '\\-')).test(w)) continue;
      const lineNo = text.slice(0, mm.index).split('\n').length;
      problems.push(`第 ${lineNo} 行 ${name} 没有显式指定 -Encoding（PS 5.1 默认按 ANSI/GBK 读写，中文路径会被写坏）`);
    }
  }
  // [IO.File]::WriteAllText / ReadAllText / ReadAllLines 的编码参数
  const ioCalls = [
    [/\[(?:System\.)?IO\.File\]::WriteAllText\s*\(/g, 'WriteAllText', 3],
    [/\[(?:System\.)?IO\.File\]::ReadAllText\s*\(/g, 'ReadAllText', 2],
    [/\[(?:System\.)?IO\.File\]::ReadAllLines\s*\(/g, 'ReadAllLines', 2],
  ];
  for (const [re, name, minArgs] of ioCalls) {
    let mm;
    while ((mm = re.exec(text)) !== null) {
      if (inRange(mm.index, c9) || inRange(mm.index, l9) || inRange(mm.index, s9)) continue;
      // 数这一条调用里的逗号个数（在配平的括号内）
      let i = text.indexOf('(', mm.index);
      let depth = 0, commas = 0, end = text.length;
      for (; i < text.length; i++) {
        const ch = text[i];
        if (ch === '(') depth++;
        else if (ch === ')') { depth--; if (depth === 0) { end = i; break; } }
        else if (ch === ',' && depth === 1) commas++;
      }
      if (commas + 1 < minArgs) {
        const lineNo = text.slice(0, mm.index).split('\n').length;
        problems.push(`第 ${lineNo} 行 ${name} 没有显式指定编码参数（不指定就按 ANSI/GBK，中文会被写坏）`);
      }
    }
  }
}


  return problems;
}

// ---------------------------------------------------------------------------
// 【新门禁】Write-* + 字面量 + 变量 —— 参数模式下会被静默截断
// ---------------------------------------------------------------------------
// PowerShell 的【参数模式（argument mode）】：
//     Write-Info "abc" + $var
// 里的 "+ $var" 不是拼接，而是**多余的位置参数**：
//   - 单参数函数（Write-Info/Ok/Bad/Warn/Warn2/Err）-> 只拿到 "abc"，
//     后面的**被静默丢掉、不报错** -> 给用户的命令/路径/端口号全没了
//   - Write-Host（接受剩余参数）-> 打成 "abc + 32768"，多一个 "+"
//
// 真机上栽过 23 处，所以做成门禁。
// ---------------------------------------------------------------------------
function checkConcatTruncation(body) {
  const problems = [];
  const lines = body.split('\n');
  for (let i = 0; i < lines.length; i++) {
    const ln = lines[i];
    if (/^\s*#/.test(ln)) continue;                      // 注释里的不管
    const m = /Write-[A-Za-z0-9]+\s+(?:"[^"]*"|'[^']*')\s*\+/.exec(ln);
    if (!m) continue;
    if (/Write-[A-Za-z0-9]+\s*\(/.test(ln)) continue;   // 已经加了括号的没事
    problems.push(
      '第 ' + (i + 1) + ' 行 ' + m[0].trim()
      + ' —— 参数模式下 "+ 变量" 是多余的位置参数，不是拼接。'
      + '单参数函数会**静默丢掉**后面的内容（路径/端口/命令参数全丢），Write-Host 会多打一个 "+"。'
      + '修法：把拼接整体套上括号。'
    );
  }
  return problems;
}

// ---------------------------------------------------------------------------
// 10) 【Defender ASR 规则表】—— 整表替换语义
//
//     实机事故 2026-12-09 16:37:34：用单元素数组写 ASR，
//     16 条规则被一次操作全部清空，只剩目标那一条。
//     Add-MpPreference / Set-MpPreference 对 ASR 都是【整表替换】，不是"追加"：
//       传 1 个 GUID  = 把其余规则全删掉
//       传 N 个 GUID  = 表被替换成你给的 N 条
//
//     正确写法：一次调用传满 GUID 数组 + 动作数组（顺序一一对应），
//     写完回读 Get-MpPreference 逐 GUID 比对动作值。
// ---------------------------------------------------------------------------
const ASR_GUID = '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}';

function checkDefenderAsrSafety(body) {
  const problems = [];
  const { comments, lines, strings } = scanPowerShell(body);

  const shapes = [
    {
      re: new RegExp('\\b(Add|Set)-MpPreference\\b[^\\r\\n]*?-AttackSurfaceReductionRules_Ids\\s+(?:[\'"])?' + ASR_GUID + '(?:[\'"])?(?![\\w-])', 'g'),
      why: 'ASR 规则表是【整表替换】语义：传单个 GUID 会把其余规则全部清空（2026-12-09 16:37 就是这么丢的）。',
      fix: '一次调用传满 GUID 数组 + 动作数组，例如 Set-MpPreference -AttackSurfaceReductionRules_Ids ([string[]]$ids) -AttackSurfaceReductionRules_Actions ([int[]]$acts)；写完必须回读逐 GUID 比对动作值。',
    },
    {
      re: new RegExp('\\bRemove-MpPreference\\b[^\\r\\n]*?-AttackSurfaceReductionRules_Ids', 'g'),
      why: 'Remove-MpPreference 带 ASR 参数是危险形状，在本机实测会连整张表一起清掉。',
      fix: '不要用单条 Remove-MpPreference 做撤销；要改动作就把整张表一次写全（GUID 数组 + 动作数组），写完逐 GUID 比对。',
    },
  ];

  for (const sh of shapes) {
    let m;
    sh.re.lastIndex = 0;
    while ((m = sh.re.exec(body)) !== null) {
      const inComment = inRange(m.index, comments) || inRange(m.index, lines);
      const inString = inRange(m.index, strings);
      if (inComment) continue;              // 注释里提到没关系
      const lineNo = body.slice(0, m.index).split('\n').length;
      if (inString) {
        problems.push(
          `第 ${lineNo} 行的【字符串里】出现了危险命令 "$${m[0].trim().slice(0, 80)}" —— `
          + sh.why
          + (m[0].startsWith('Remove')
            ? '这条如果被用户复制执行，ASR 规则表会被清空。'
            : '这条如果被用户复制执行，ASR 规则表会被清空到只剩这一条。')
          + sh.fix
        );
      } else {
        problems.push(`第 ${lineNo} 行 ${sh.why}${sh.fix}`);
      }
    }
  }
  return problems;
}

// ---------------------------------------------------------------------------
// 11) 【Defender 枚举字段】—— 返回的是数字，不是枚举名字符串
//
//     Get-MpPreference 的 EnableNetworkProtection / EnableControlledFolderAccess
//     在本机返回 1 / 2（0=Disabled, 1=Enabled, 2=AuditMode），
//     拿 [string] 去比 'Enabled' / 'AuditMode' 永远不匹配 ->
//     把"已开"误报成 [!]（过度断言比漏报更坏）。
// ---------------------------------------------------------------------------
function checkDefenderEnumComparison(body) {
  const problems = [];
  const { comments, lines, strings } = scanPowerShell(body);
  const assignRe = /\$([A-Za-z_]\w*)\s*=\s*(?:\[string\]\s*)?\$mp\d*\.\w+/g;
  let am;
  while ((am = assignRe.exec(body)) !== null) {
    if (inRange(am.index, comments) || inRange(am.index, lines) || inRange(am.index, strings)) continue;
    const v = am[1];
    const nameRe = new RegExp('\\$' + v + '\\s*-eq\\s*[\'"](Enabled|AuditMode|Disabled|NotConfigured|BlockMode|Audit)[\'"]');
    if (!nameRe.test(body)) continue;
    const numRe = new RegExp('\\$' + v + '\\s*-eq\\s*[012]\\b');
    if (numRe.test(body)) continue;   // 同时有数值比较 -> 兼容写法，放过
    const lineNo = body.slice(0, am.index).split('\n').length;
    problems.push(
      `第 ${lineNo} 行 $${v} 是从 $mp 的枚举属性取来的，而它被拿来和枚举【名字】比较 `
      + `($${v} -eq 'Enabled' / 'AuditMode')。本机返回的是数字（0=Disabled, 1=Enabled, 2=AuditMode），`
      + `这样比永远不匹配，会把"已开"误报成 [!]。`
      + `修法：写成 ($${v} -eq 1 -or $${v} -eq 'Enabled') 这样的兼容比较。`
    );
  }
  return problems;
}

// ---------------------------------------------------------------------------
// 12) 【行尾一致性】—— 跟着 .gitattributes 走（text eol=lf）
//
//     CRLF 不只是难看：.NET 正则的多行模式 (?m)$ 匹配的是 \n 之前的位置，
//     CRLF 行尾的 \r 没被吃掉 -> 整行匹配不上 -> 静默走错分支。
//     而且 Windows 上 git 的 core.autocrlf=true 会把 clone 下来的 LF 变成 CRLF，
//     "脚本切出额外的空行或改变续行语义"。
// ---------------------------------------------------------------------------
function checkLineEndings(raw, file) {
  const problems = [];
  if (!requiresLf) return problems;
  const crlf = (raw.toString('latin1').match(/\r\n/g) || []).length;
  if (crlf > 0) {
    problems.push(
      `文件里有 ${crlf} 个 CRLF —— 本仓库 .gitattributes 规定 *.ps1/*.mjs/*.js/*.md 全部用 LF。`
      + `换行符不一致会让 (?m)$ 这类正则匹配不到行尾（静默走错分支），`
      + `Windows 上 git 的 core.autocrlf=true 也会把 clone 下来的 LF 变成 CRLF。`
      + `修法：统一存成 LF。`
    );
  }
  return problems;
}

function checkFile(file) {
  const problems = [];
  const raw = fs.readFileSync(file);

  // 1) BOM 数量
  let bomCount = 0;
  let off = 0;
  while (raw.slice(off, off + 3).equals(BOM)) { bomCount++; off += 3; }
  const hasNonAscii = raw.some((b) => b > 127);
  const isPs = /\.ps1$/i.test(file);
  const isDoc = /\.(md)$/i.test(file);

  if (isPs) {
    // 只有【含非 ASCII 字节】的 .ps1 才必须有 BOM：
    // PS 5.1 读无 BOM 文件时按 ANSI(936) 解码，ASCII 字节在 ANSI 和 UTF-8 下完全一致，
    // 纯 ASCII 脚本无 BOM 是安全的（多一个 BOM 反而是无意义的改动）。
    if (bomCount === 0) {
      if (hasNonAscii) problems.push('缺少 BOM（PS 5.1 读中文会乱码）');
    } else if (bomCount > 1) problems.push(`多重 BOM x${bomCount} —— 真机必炸`);
  } else {
    if (bomCount > 0) problems.push(`多余的 BOM x${bomCount}`);
  }

  // 2) UTF-8 解码 + U+FFFD
  let text = '';
  try {
    text = raw.toString('utf8');
  } catch {
    problems.push('不是合法 UTF-8');
    return problems;
  }
  const fffd = (text.match(/\uFFFD/g) || []).length;
  if (fffd) problems.push(`U+FFFD 替换字符 x${fffd}（内容里有坏字节）`);

  // 3) 去掉【恰好一个】BOM 后，首字符必须是 U+FEFF 之外的合法开头
  const body = bomCount > 0 ? text.slice(1) : text;
  if (body.charCodeAt(0) === 0xFEFF) {
    problems.push('BOM 之后还有游离的 U+FEFF —— 块注释/语法会被顶开');
  }

  if (isPs) {
    // 10) Defender ASR 整表替换 / 11) Defender 枚举比较 / 12) 行尾一致性
    for (const pb of checkDefenderAsrSafety(body)) problems.push(pb);
    for (const pb of checkDefenderEnumComparison(body)) problems.push(pb);
    for (const pb of checkLineEndings(raw, file)) problems.push(pb);

    // 4) 块注释必须闭合（用扫描器判断，注释/字符串里出现的 "<#" 不算）
    const scan0 = scanPowerShell(body);
    for (const pos of scan0.unterminated) {
      const ln = body.slice(0, pos).split('\n').length;
      problems.push(`第 ${ln} 行的 <# 没有配对的 #>（块注释未闭合）`);
    }

    // 5) 注释之外不能出现 "<-"（< 是 PS 5.1 保留运算符）
    const { comments, lines, strings } = scanPowerShell(body);
    const re = /<-/g;
    let m;
    while ((m = re.exec(body)) !== null) {
      // 注释里、字符串里都无所谓；只有【代码里】的 "<-" 才是保留运算符错误
      if (!inRange(m.index, comments) && !inRange(m.index, lines) && !inRange(m.index, strings)) {
        const lineNo = body.slice(0, m.index).split('\n').length;
        problems.push(`第 ${lineNo} 行出现 "<-"（< 是保留运算符，必须在注释里）`);
      }
    }

    // 7) 【PowerShell 5.1 兼容性】—— 目标机器只有 Win PS 5.1，不能用 7.0+ 的语法
    //    三元运算符 ? :   -> 7.0+
    //    空合并 ??         -> 7.0+
    //    空条件访问 ?.     -> 7.0+
    //    管道链 && ||      -> 7.0+
    //    下列 cmdlet 参数   -> 6.0+/7.0+
    const { comments: c7, lines: l7, strings: s7 } = scanPowerShell(body);
    const ps7Only = [
      [/\)\s*\?\s*[^\s:][^:\n]*\s*:/g, '三元运算符 "? :"（PowerShell 7.0+，5.1 不支持，改成 if/else）'],
      [/\?\?/g, '空合并 "??"（PowerShell 7.0+，5.1 不支持）'],
      [/\?\./g, '空条件访问 "?."（PowerShell 7.0+，5.1 不支持）'],
      [/\s&&\s|\s\|\|\s/g, '管道链运算符 "&&" / "||"（PowerShell 7.0+，5.1 不支持）'],
      [/-Parallel\b/g, '-Parallel（ForEach-Object -Parallel 是 7.0+）'],
      [/-AsByteStream\b/g, '-AsByteStream（Get-Content 是 6.0+）'],
      [/-AsHashtable\b/g, '-AsHashtable（ConvertFrom-Json 是 6.0+）'],
      [/\bJoin-String\b/g, 'Join-String（7.0+）'],
      [/\bTest-Json\b/g, 'Test-Json（6.0+）'],
      [/\$IsWindows\b|\$IsLinux\b|\$IsMacOS\b/g, '$IsWindows/$IsLinux（6.0+，5.1 里恒为空）'],
    ];
    for (const [re, msg] of ps7Only) {
      const rx = new RegExp(re.source, re.flags.includes('g') ? re.flags : re.flags + 'g');
      let mm;
      while ((mm = rx.exec(body)) !== null) {
        // 只在【代码区】报；注释、字符串、here-string 里出现不算
        if (!inRange(mm.index, c7) && !inRange(mm.index, l7) && !inRange(mm.index, s7)) {
          const lineNo = body.slice(0, mm.index).split('\n').length;
          problems.push(`第 ${lineNo} 行用了 ${msg}`);
        }
      }
    }

    // 8) 【集合展开陷阱】函数返回 List/数组时，调用点必须用 @() 包起来
    //
    //    PowerShell 函数返回集合时会在管道里【自动展开】。
    //    只返回一个元素 -> 调用方拿到的是【标量】，不是数组：
    //        $x = Get-List        # $x 是 String
    //        $x[0]                # 取到的是【第一个字符】，不是首元素！
    //    实机案例：check-after-upgrade.ps1 里 $exes[0] 变成 "C"，
    //    导致 Get-Item "C" 报错、Split-Path 链参数绑定失败、
    //    Add-Result 不执行 -> 摘要表整行消失。沙箱因为找到 2 个反而测不出来。
    {
      // 按"下一个 function 声明"切块，避免嵌套花括号把函数体截断
      const fnStarts = [];
      const fnDefRe = /^[ \t]*function[ \t]+([A-Za-z_][\w-]*)/gm;
      let fm;
      while ((fm = fnDefRe.exec(body)) !== null) {
        fnStarts.push({ name: fm[1], at: fm.index });
      }
      const riskyFns = [];
      for (let i = 0; i < fnStarts.length; i++) {
        const fnName = fnStarts[i].name;
        const from = fnStarts[i].at;
        const to = (i + 1 < fnStarts.length) ? fnStarts[i + 1].at : body.length;
        const chunk = body.slice(from, to);
        if (!/New-Object[ \t]+System\.Collections\.Generic\.List/i.test(chunk)) continue;
        // 找到"赋值成 List 的变量"，再看它有没有被 return
        const listVars = [];
        const assignRe = /\$([A-Za-z_]\w*)[ \t]*=[ \t]*New-Object[ \t]+System\.Collections\.Generic\.List/g;
        let am;
        while ((am = assignRe.exec(chunk)) !== null) listVars.push(am[1]);
        for (const v of listVars) {
          const retRe = new RegExp('return[ \\t]+\\$' + v + '(?![\\w])');
          if (retRe.test(chunk)) { riskyFns.push(fnName); break; }
        }
      }
      // 只在【代码区】判定：注释、字符串、here-string 里提到函数名不算调用
      const { comments: c8, lines: l8, strings: s8 } = scanPowerShell(body);
      for (const fnName of riskyFns) {
        // 前后都不能挨着标识符字符；注意不能要求名字后面必须有空格 ——
        // "$x = Get-Foo" 这种【后面直接换行】的调用也会漏掉
        const callRe = new RegExp('(?<![\\w-])' + fnName.replace(/[-]/g, '\\$&') + '(?![\\w-])', 'g');
        let cm;
        while ((cm = callRe.exec(body)) !== null) {
          if (inRange(cm.index, c8) || inRange(cm.index, l8) || inRange(cm.index, s8)) continue;
          const before = body.slice(Math.max(0, cm.index - 24), cm.index);
          if (/function[ \t]+$/.test(before)) continue;      // 跳过定义处
          if (/@\([ \t]*$/.test(body.slice(0, cm.index))) continue;  // 已被 @() 包住
          const lineNo = body.slice(0, cm.index).split('\n').length;
          problems.push(`第 ${lineNo} 行裸调用 ${fnName}() —— 它返回集合，必须用 @() 包起来（否则单元素时会被展开成标量，$x[0] 取到第一个字符）`);
        }
      }
    }

    // 9) 【文件读写必须显式指定编码】—— 中文用户名路径下的生死线
    for (const pb of encodingProblems(body, 0, '')) problems.push(pb);
    if (/\.ps1$/i.test(file)) {
      for (const pb of checkConcatTruncation(body)) problems.push(pb);
    }

    // 9b) here-string 里嵌的代码会被写到临时 .ps1 再执行，同样要查
    {
      const hereRe = /@'([\s\S]*?)'@|@"([\s\S]*?)"@/g;
      let hm;
      while ((hm = hereRe.exec(body)) !== null) {
        const inner = hm[1] !== undefined ? hm[1] : hm[2];
        if (!inner) continue;
        const startLine = body.slice(0, hm.index).split('\n').length;
        for (const pb of encodingProblems(inner, startLine, 'here-string 内 ')) {
          problems.push(pb);
        }
      }
    }

    // 6) 注释之外不能出现未闭合引号（简单判断：单双引号总数为奇数）
    const stripped = body
      .split('\n')
      .map((l) => l.replace(/'[^']*'|"[^"]*"/g, ''))
      .join('\n');
    const sq = (stripped.match(/'/g) || []).length;
    const dq = (stripped.match(/"/g) || []).length;
    if (sq % 2 !== 0) problems.push(`单引号数量为奇数（${sq}），可能有未闭合字符串`);
    if (dq % 2 !== 0) problems.push(`双引号数量为奇数（${dq}），可能有未闭合字符串`);

    // 7) PS 5.1 兼容性：类型名能不能解析 + 注册表路径有没有丢反斜杠
    //
    //    7a) .NET Core 才有的类型（System.Net.Http* / System.Text.Json*）在 5.1 里**解析不出来**。
    //        一旦写进 -is / -as，运行时会直接抛 InvalidOperationException —— 不是返回 false。
    //    7b) 注册表路径写成 'HKCU:Software...'，就是**反斜杠被生成器吃掉了**。
    //        Get-ItemProperty 读不到就静默走 catch 分支，看起来像「系统没有代理」，
    //        诊断结论会整个反过来 —— 比直接报错危险得多。
    if (isPs) {
      const coreOnlyTypes = [
        'System.Net.HttpRequestException',
        'System.Net.Http.HttpClient',
        'System.Net.Http.HttpRequestMessage',
        'System.Text.Json.JsonDocument',
        'System.Text.Json.JsonSerializer',
      ];
      let inBlock = false;
      const psLines = body.split('\n');
      for (let li = 0; li < psLines.length; li++) {
        const rawLine = psLines[li];
        const trimmed = rawLine.trim();
        if (inBlock) {
          if (trimmed.includes('#>')) inBlock = false;
          continue;
        }
        if (trimmed.startsWith('<#')) {
          if (!trimmed.includes('#>')) inBlock = true;
          continue;
        }
        if (trimmed.startsWith('#')) continue;

        const tm = /-\s*(?:is|as)\s*\[([A-Za-z0-9_.]+)\]/.exec(rawLine);
        if (tm && coreOnlyTypes.includes(tm[1])) {
          problems.push(
            `第 ${li + 1} 行用了 ${tm[1]} —— 这个类型在 Windows PowerShell 5.1 里**解析不出来`
            + `（对应程序集默认不加载），运行时直接抛 InvalidOperationException。`
            + `修法：改成比较类型名字符串，例如 -eq 'System.Net.HttpRequestException'。`
          );
        }

        if (/['"`]HK(?:CU|LM|CRU):[A-Za-z]/.test(rawLine)) {
          problems.push(
            `第 ${li + 1} 行的注册表路径少了反斜杠 —— `
            + `这通常是**用 JS/Python 生成脚本时反斜杠被转义规则吃掉**了。`
            + `读不到就静默走错分支，看起来像「系统没有代理」，诊断结论会整个反过来。`
            + `修法：生成时反斜杠要写两遍，写完回读校验。`
          );
        }
      }
    }
  }

  return problems;
}

// ---------------------------------------------------------------------------
const files = walk(root);
let bad = 0;
console.log(`\n交付体检：${root}   共 ${files.length} 个文件\n`);
for (const f of files.sort()) {
  const p = checkFile(f);
  if (p.length) {
    bad++;
    console.log(`  [X] ${path.relative(root, f)}`);
    for (const x of p) console.log(`        - ${x}`);
  }
}
console.log('');
if (bad === 0) {
  console.log('✅ 全部通过（BOM 唯一 / 无乱码 / 注释成对 / 无保留运算符误用 / PS 5.1 兼容 / 集合展开安全 / 文件读写显式编码 / ASR 整表安全 / Defender 枚举比较 / 行尾 LF）\n');
} else {
  console.log(`❌ ${bad} 个文件有问题\n`);
}
process.exit(bad ? 1 : 0);
