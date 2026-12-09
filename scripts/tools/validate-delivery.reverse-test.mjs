#!/usr/bin/env node
/**
 * validate-delivery.mjs 的【反向测试】
 *
 * 为什么需要它：
 *   门禁"跑一遍全绿"只能证明**没误报**，证明不了**能抓**。
 *   2026-12-09 的 ASR 整表被清空事故就是门禁没有对应规则造成的；
 *   而补规则时又差点写出一条【永远抓不到任何东西】的正则（GUID 忘了允许不带引号）——
 *   只有造出坏文件去撞，才看得出来。
 *
 *   做法（pitfalls G.8）：
 *     1) 造一批**故意写错**的文件
 *     2) 跑门禁
 *     3) 断言每个坏文件都被 [X] 拦下、每个好文件都没被误报
 *
 * 用法：node validate-delivery.reverse-test.mjs
 * 退出码：0 = 门禁行为符合预期；1 = 有规则抓不住（或误报）
 */

import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';

const here = path.dirname(fileURLToPath(import.meta.url));
const gate = path.join(here, 'validate-delivery.mjs');

// ---------------------------------------------------------------------------
// 坏文件：每一条都必须被门禁拦下
// ---------------------------------------------------------------------------
const BAD = [
  {
    name: 'bad-asr-write.ps1',
    why: '代码里用单个 GUID 写 ASR —— 2026-12-09 16:37 就是这么把 16 条规则清空的',
    body: [
      "Set-MpPreference -AttackSurfaceReductionRules_Ids '56a863a9-875e-4185-98a7-b882c64b5ce5' -AttackSurfaceReductionRules_Actions 0 -ErrorAction Stop",
    ],
  },
  {
    name: 'bad-asr-string.ps1',
    why: '字符串里打印一条让用户复制的单条 ASR 命令（引号可带可不带，两种都要抓）',
    body: [
      "Write-Info '  Add-MpPreference -AttackSurfaceReductionRules_Ids 9e6c4e1f-7d60-472f-ba1a-a39ef669e4b2 -AttackSurfaceReductionRules_Actions 2'",
    ],
  },
  {
    name: 'bad-remove.ps1',
    why: 'Remove-MpPreference 带 ASR 参数是危险形状',
    body: [
      'Remove-MpPreference -AttackSurfaceReductionRules_Ids "01443614-cd74-433a-b99e-2ecdc07bfc25"',
    ],
  },
  {
    name: 'bad-enum.ps1',
    why: '把 Defender 枚举字段（返回数字）和枚举名字符串比较 -> 永远不匹配 -> 误报 [!]',
    body: [
      '$mp = Get-MpPreference',
      '$np = [string]$mp.EnableNetworkProtection',
      "if ($np -eq 'Enabled') { Write-Ok 'on' } else { Write-Warn 'off' }",
    ],
  },
  {
    name: 'bad-crlf.ps1',
    why: 'CRLF 行尾 —— 本仓库 .gitattributes 规定 LF，且 (?m)$ 在 CRLF 下匹配不到行尾',
    body: [
      "Write-Host 'hello'",
      "Write-Host 'world'",
    ],
    crlf: true,
  },
];

// ---------------------------------------------------------------------------
// 好文件：一条都不该被误报
// ---------------------------------------------------------------------------
const GOOD = [
  {
    name: 'good-safe-asr.ps1',
    why: '一次传满 GUID 数组 + 动作数组 —— 正确的整表写法',
    body: [
      'Set-MpPreference -AttackSurfaceReductionRules_Ids ([string[]]$asrIds) -AttackSurfaceReductionRules_Actions ([int[]]$asrActs) -ErrorAction Stop',
    ],
  },
  {
    name: 'good-enum-numeric.ps1',
    why: '枚举字段同时做数值比较和名字比较 —— 兼容写法',
    body: [
      '$mp = Get-MpPreference',
      '$np = [string]$mp.EnableNetworkProtection',
      "if ($np -eq 1 -or $np -eq 'Enabled') { Write-Ok 'on' } else { Write-Warn 'off' }",
    ],
  },
  {
    name: 'good-warning-text.ps1',
    why: '注释/字符串里【提到】危险命令名不算问题（警告文案是必要的）',
    body: [
      "# 不要用 Remove-MpPreference 撤销单条",
      "Write-Info 'do NOT use Remove-MpPreference with a single GUID'",
    ],
  },
  {
    name: 'good-plain.ps1',
    why: '完全无害的文件',
    body: [
      "Write-Host 'nothing wrong here'",
    ],
  },
];

// ---------------------------------------------------------------------------
function writeFixture(dir, spec) {
  const nl = spec.crlf ? '\r\n' : '\n';
  const text = spec.body.join(nl) + nl;
  const buf = Buffer.concat([
    Buffer.from([0xef, 0xbb, 0xbf]),          // .ps1 需要恰好一个 BOM
    Buffer.from(text, 'utf8'),
  ]);
  fs.writeFileSync(path.join(dir, spec.name), buf);
}

const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'gate-rev-'));
try {
  // R12（行尾）由 .gitattributes 决定，所以测试目录里也要放一份
  fs.writeFileSync(path.join(tmp, '.gitattributes'), '*.ps1 text eol=lf\n', 'utf8');

  for (const s of [...BAD, ...GOOD]) writeFixture(tmp, s);

  const res = spawnSync(process.execPath, [gate, tmp], { encoding: 'utf8' });
  const out = (res.stdout || '') + (res.stderr || '');

  const failedFlag = (name) => {
    // 门禁的输出格式：  [X] <文件名>  后面跟缩进的问题行
    const lines = out.split('\n');
    for (let i = 0; i < lines.length; i++) {
      if (lines[i].includes('[X] ') && lines[i].includes(name)) return true;
    }
    return false;
  };

  let fail = 0;

  console.log('\n反向测试：validate-delivery.mjs\n');
  console.log(`  测试目录：${tmp}\n`);

  console.log('  —— 坏文件必须被拦下 ——');
  for (const s of BAD) {
    const caught = failedFlag(s.name);
    if (caught) {
      console.log(`    [OK]   ${s.name}  已拦下（${s.why}）`);
    } else {
      console.log(`    [FAIL] ${s.name}  没拦住！${s.why}`);
      fail++;
    }
  }

  console.log('');
  console.log('  —— 好文件不能被误报 ——');
  for (const s of GOOD) {
    const caught = failedFlag(s.name);
    if (caught) {
      console.log(`    [FAIL] ${s.name}  被误报了（${s.why}）`);
      fail++;
    } else {
      console.log(`    [OK]   ${s.name}  未误报（${s.why}）`);
    }
  }

  console.log('');
  if (fail === 0) {
    console.log('✅ 反向测试通过：门禁既抓得住坏文件，也不会冤枉好文件。\n');
    process.exit(0);
  } else {
    console.log(`❌ 反向测试失败：${fail} 项不符合预期。\n`);
    console.log('（原始门禁输出）\n');
    console.log(out);
    process.exit(1);
  }
} finally {
  try { fs.rmSync(tmp, { recursive: true, force: true }); } catch { /* ignore */ }
}
