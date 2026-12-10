// upload-to-github.mjs —— 不装 Git、不用浏览器拖拽，把整个目录一次传到 GitHub
//
// 为什么写这个
// ------------
//   网页拖拽上传有两处不确定性：
//     1) 「拖一个文件夹进去会不会多套一层」—— 实际行为随浏览器和 GitHub 前端版本变化
//     2) 嵌套目录有时只进去顶层几个文件，剩下的悄悄丢了
//   而 GitHub 的 Git Data API 是确定的：blobs -> trees -> commits -> refs，四步，
//   目录结构按路径原样落盘，一条不多一条不少。
//
//   顺便，它还能「上传完逐个文件回读校验」，这是拖拽做不到的。
//
// 用法
// ----
//   1) 生成 Personal Access Token
//      GitHub -> Settings -> Developer settings -> Personal access tokens
//      -> Tokens (classic) -> Generate new token -> 勾 repo -> 复制（只显示一次）
//   2) 设环境变量（PowerShell）
//        $env:GITHUB_TOKEN = 'ghp_你的token'
//   3) 在仓库根目录跑
//        node scripts/tools/upload-to-github.mjs . <你的GitHub用户名> dsh-windows-toolkit
//
// 可选参数
//   --branch main           目标分支，默认 main
//   --message "..."         提交说明，默认 "Initial release"
//   --dry-run               只列出将要上传什么，不发任何请求
//   --verify                上传后逐个文件回读，比对字节是否一致
//   --create-repo           仓库不存在时先建一个（Private），不用碰浏览器
//   --api <url>             自定义 API 地址（默认 https://api.github.com）
//
// 幂等：仓库里已有同名文件时会直接覆盖并提交成新 commit，不会报 "already exists"。
//
// 安全：token 只从环境变量读，不会写进任何文件；也不会被打印到屏幕上。

import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';

const argv = process.argv.slice(2);
function arg(flag, dflt) {
  const i = argv.indexOf(flag);
  return i >= 0 && i + 1 < argv.length ? argv[i + 1] : dflt;
}
const has = (flag) => argv.includes(flag);

// ---------------------------------------------------------------------------
// 定位仓库根
// ---------------------------------------------------------------------------
// 允许用户站在 scripts/tools 里直接跑这个脚本 —— 那就把根往上找，
// 找第一个「同时有 README.md 和 scripts 目录」的层，避免嵌套仓库套层。
function guessRoot(start) {
  let dir = path.resolve(start);
  for (let i = 0; i < 6; i++) {
    if (fs.existsSync(path.join(dir, 'README.md')) && fs.existsSync(path.join(dir, 'scripts'))) return dir;
    const up = path.dirname(dir);
    if (up === dir) break;
    dir = up;
  }
  return path.resolve(start);
}

const rawRoot = argv[0] || '.';
const root = guessRoot(rawRoot);
const owner = argv[1];
const repo = argv[2];
let branch = arg('--branch', 'main');
const message = arg('--message', 'Initial release');
const dryRun = has('--dry-run');
const verify = has('--verify');

if (!owner || !repo) {
  console.error('用法: node scripts/tools/upload-to-github.mjs <仓库根目录> <GitHub用户名> <仓库名> [--create-repo] [--verify] [--branch main] [--message "..."] [--dry-run]');
  console.error('例：  node scripts/tools/upload-to-github.mjs . 你的用户名 dsh-windows-toolkit');
  process.exit(2);
}

// 参数错位自检: 某个位置上的参数长成了 --开关，说明前面少了一个（比如空串被吞了）。
// 不拦住的话，报出来的是「404 Not Found」，跟真凶完全无关，排查方向会被带偏。
for (const [label, val] of [['用户名', owner], ['仓库名', repo]]) {
  if (val.startsWith('--')) {
    console.error('**参数错位了**: ' + label + ' 的位置上是 "' + val + '"，这明显是个开关，不是名字。');
    console.error('收到的全部参数: ' + JSON.stringify(argv));
    console.error('多半是**有个参数是空字符串，被调用方丢掉了**，后面全部左移了一位。');
    console.error('正确用法: node upload-to-github.mjs <仓库根目录> <GitHub用户名> <仓库名>');
    process.exit(2);
  }
  // 名字里出现斜杠/协议 = 用户把整条仓库网址粘进来了（2026-12-09 真实踩过：
  // 仓库名变成 "https://github.com/xxx/yyy"，建库被 422 跳过，上传 blob 时 404）
  if (val.includes('/') || val.includes('://')) {
    console.error('**' + label + ' 填的是网址，不是名字**: "' + val + '"');
    console.error('  仓库地址长这样: https://github.com/<用户名>/<仓库名>');
    console.error('  用户名只填 <用户名>，仓库名只填 <仓库名>（最后那一段，不带斜杠）。');
    console.error('  收到的全部参数: ' + JSON.stringify(argv));
    process.exit(2);
  }
}

// Node 18 才有全局 fetch（要用来调 API）。早于 18 就直接说清楚，别让人对着网络错误猜。
const nodeMajor = Number(process.versions.node.split('.')[0]);
if (nodeMajor < 18) {
  console.error('需要 Node 18 或更高版本（当前 ' + process.versions.node + '）。');
  console.error('全局 fetch 从 Node 18 才有。升级 Node，或者改走网页拖拽那条路。');
  process.exit(2);
}

const token = process.env.GITHUB_TOKEN || '';

const API = arg('--api', 'https://api.github.com');
const H = {
  'Authorization': 'Bearer ' + token,
  'Accept': 'application/vnd.github+json',
  'X-GitHub-Api-Version': '2022-11-28',
  'User-Agent': 'dsh-windows-toolkit-uploader',
};

// ---------------------------------------------------------------------------
// 1. 收集文件
// ---------------------------------------------------------------------------
const SKIP_DIRS = new Set(['.git', 'node_modules', '.vscode', '.idea']);
const files = [];
const skipped = [];

// ---------------------------------------------------------------------------
// 1b. 读 .gitignore —— 仓库自己声明了「哪些文件不该提交」，就真的别传
// ---------------------------------------------------------------------------
// 以前这个脚本只跳过 4 个目录，**完全不看 .gitignore**。
// 结果 scripts/security/ 下那些 *.bak-20261209-* 备份会被一起传到公开仓库。
// .gitignore 写了不算数，等于没写 —— 这是个真 bug，不是洁癖。
const IGNORE_RULES = [];
try {
  const gi = fs.readFileSync(path.join(root, '.gitignore'), 'utf8');
  for (const raw of gi.split(/\r?\n/)) {
    const line = raw.trim();
    if (!line || line.startsWith('#')) continue;
    const neg = line.startsWith('!');
    const rawPat = (neg ? line.slice(1) : line).trim();
    const dirOnly = /\/$/.test(rawPat);
    // 以 / 开头 = 只匹配仓库根目录（git 的锚定模式）
    const anchored = rawPat.startsWith('/');
    const pat = rawPat.replace(/\/+$/, '').replace(/^\//, '');
    if (!pat) continue;
    IGNORE_RULES.push({
      neg,
      anchored,
      dirOnly,
      base: pat,
      rx: globToRegExp(pat),
      hasSlash: pat.includes('/'),
    });
  }
} catch { /* 没有 .gitignore 就全都传 */ }

function globToRegExp(pat) {
  let out = '';
  for (let i = 0; i < pat.length; i++) {
    const c = pat[i];
    if (c === '*') {
      if (pat[i + 1] === '*') { out += '.*'; i++; }
      else out += '[^/]*';
    } else if (c === '?') {
      out += '[^/]';
    } else {
      out += c.replace(/[.+^${}()|[\]\\]/g, '\\$&');
    }
  }
  return new RegExp('^' + out + '$');
}

// 后面的规则覆盖前面的（跟 git 一样：最后一条匹配说了算）
function isIgnored(rel) {
  let ignored = false;
  const segs = rel.split('/');
  for (const r of IGNORE_RULES) {
    let hit = false;
    if (r.dirOnly) {
      hit = segs.some((s, idx) => s === r.base && idx < segs.length - 1) || rel === r.base;
    } else if (r.anchored) {
      // /名字 = 只认仓库根目录那一份（scripts/tools/ 下的同名文件照常上传）
      hit = r.rx.test(rel);
    } else if (r.hasSlash) {
      hit = r.rx.test(rel);
    } else {
      hit = r.rx.test(segs[segs.length - 1]);
    }
    if (hit) ignored = !r.neg;
  }
  return ignored;
}

// 「正在运行的这个脚本自己」要排除掉。
// 否则你要是把它随手放在仓库根里跑，传上去的仓库里就会多出一份重复文件。
// 注意：仓库里 scripts/tools/ 下那份同名文件**照常上传**，排除的只是这一个实例。
const SELF = path.resolve(process.argv[1] || '');

function walk(dir, rel) {
  let ents = [];
  try { ents = fs.readdirSync(dir, { withFileTypes: true }); } catch { return; }
  for (const e of ents) {
    // 跳过点开头的文件，但有两个例外：它们本身就是仓库内容，必须带上
    //   .gitignore     —— 告诉 git 哪些别提交
    //   .gitattributes —— 告诉 git 换行符怎么处理（缺它，Windows clone 出来全是 CRLF）
    const DOT_ALLOW = new Set(['.gitignore', '.gitattributes']);
    if (e.name.startsWith('.') && !DOT_ALLOW.has(e.name)) continue;
    const abs = path.join(dir, e.name);
    const r = rel ? rel + '/' + e.name : e.name;
    if (e.isDirectory()) {
      if (SKIP_DIRS.has(e.name)) continue;
      if (isIgnored(r)) { skipped.push(r + '/'); continue; }
      walk(abs, r);
    } else if (e.isFile()) {
      // 只排除「仓库根目录下、恰好是这个脚本的那一份」。
      // 判据是「相对路径里没有斜杠」——
      //   随手放在根目录的  -> rel = 'upload-to-github.mjs'      -> 排除
      //   仓库里正规那份的  -> rel = 'scripts/tools/upload-to-github.mjs' -> 保留
      if (path.resolve(abs) === SELF && !r.includes('/')) continue;
      if (isIgnored(r)) { skipped.push(r); continue; }
      files.push({ abs, rel: r, buf: fs.readFileSync(abs) });
    }
  }
}
walk(root, '');

if (files.length === 0 && !dryRun) {
  console.error('**要传的目录里一个文件都没有**: ' + root);
  console.error('这个目录里既没有普通文件，也没有点开头的文件（除了 .gitignore / .gitattributes）。');
  console.error('多半是**仓库还没解压**，或者路径指错了。');
  console.error('正确用法: node upload-to-github.mjs <仓库根目录> <GitHub用户名> <仓库名>');
  console.error('要传的那个目录必须含有 README.md 和 scripts 文件夹。');
  process.exit(2);
}

console.log('仓库根目录 : ' + root);
console.log('目标仓库   : ' + owner + '/' + repo + '  (分支 ' + branch + ')');
console.log('待上传文件 : ' + files.length + ' 个');
if (skipped.length > 0) {
  console.log('按 .gitignore 排除 : ' + skipped.length + ' 个');
  for (const s of skipped) console.log('  - ' + s);
}
console.log('');

if (dryRun) {
  for (const f of files) console.log('  ' + f.rel + '  (' + f.buf.length + ' B)');
  console.log('');
  console.log('--dry-run：没有发出任何请求。');
  process.exit(0);
}

if (!token && !dryRun) {
  console.error('缺少 GITHUB_TOKEN 环境变量。');
  console.error('PowerShell 里这样设：');
  console.error('    $env:GITHUB_TOKEN = "ghp_你的token"');
  console.error('（token 不要贴到聊天窗口里，只在你自己这台机器上设）');
  process.exit(2);
}



// ---------------------------------------------------------------------------
// 通用请求（含瞬时故障重试）
//
// 2026-12-10 真实踩过：GitHub 侧偶发 504（"We couldn't respond to your request
// in time."），脚本当场 process.exit(1)，60 多个文件传到一半就断了。
//
// 5xx / 429 / 网络层抖动都是**瞬时**故障，退避几秒再打基本都能过；
// 4xx（401 权限、404 路径、422 参数）是**真错**，重试只会白白浪费时间。
// 所以只对瞬时错误重试：指数退避 + 随机抖动，最多重试 6 次。
// ---------------------------------------------------------------------------
const RETRY_STATUS = new Set([408, 429, 500, 502, 503, 504]);
const RETRY_MAX = 6;            // 最多重试 6 次（合计最多 7 次请求）
const RETRY_BASE_MS = 2000;     // 首次退避 2 秒
const RETRY_MAX_MS = 30000;     // 单次退避上限 30 秒

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

function shortUrl(u) {
  return String(u).replace(API, '');
}

async function backoff(attempt, label, maxRetry, retryAfter) {
  let wait = RETRY_BASE_MS * Math.pow(2, attempt);
  const ra = parseInt(retryAfter, 10);
  if (Number.isFinite(ra) && ra > 0) wait = Math.max(wait, ra * 1000);
  wait = Math.min(wait, RETRY_MAX_MS);
  wait += Math.floor(Math.random() * 500);   // 抖动，避免和别的客户端同一秒齐打
  console.log('  [重试] ' + label + ' —— ' + (wait / 1000).toFixed(1)
    + ' 秒后重试（第 ' + (attempt + 2) + '/' + (maxRetry + 1) + ' 次尝试）');
  await sleep(wait);
}

async function api(method, url, body, opts) {
  const o = opts || {};
  const maxRetry = o.maxRetry === undefined ? RETRY_MAX : o.maxRetry;
  const label = method + ' ' + shortUrl(url);

  for (let attempt = 0; ; attempt++) {
    let res;
    let txt;
    try {
      res = await fetch(url, {
        method,
        headers: Object.assign({}, H, body ? { 'Content-Type': 'application/json' } : {}),
        body: body ? JSON.stringify(body) : undefined,
        signal: AbortSignal.timeout(o.timeoutMs || 60000),
      });
      txt = await res.text();
    } catch (e) {
      // 网络层错误（连接被重置 / 读超时 / DNS 抖动）——同样按瞬时故障处理
      if (attempt >= maxRetry) throw e;
      const code = (e.cause && e.cause.code) || e.name || 'ERR';
      await backoff(attempt, label + ' 网络错误(' + code + ')', maxRetry, null);
      continue;
    }

    let json = null;
    try { json = txt ? JSON.parse(txt) : null; } catch { /* 非 JSON 响应 */ }

    if (!res.ok) {
      const msg = (json && (json.message || (json.errors && JSON.stringify(json.errors)))) || txt.slice(0, 300);
      // 403 也可能是二级限流（secondary rate limit），看消息体里有没有 rate limit
      const rateLimited = res.status === 429
        || (res.status === 403 && /rate limit|abuse detection/i.test(String(msg)));
      if ((RETRY_STATUS.has(res.status) || rateLimited) && attempt < maxRetry) {
        await backoff(attempt, label + ' HTTP ' + res.status + ' ' + String(msg).slice(0, 120),
          maxRetry, res.headers.get('retry-after'));
        continue;
      }
      const err = new Error(method + ' ' + url + ' -> ' + res.status + ' ' + msg);
      err.status = res.status;
      err.body = json;
      throw err;
    }
    return json;
  }
}

// git blob 的 sha：sha1("blob <字节数>\0" + 内容)
// 上传后用它和 GitHub 回传的 sha 对比，就能证明「传上去的字节和你本地的字节一致」。
function gitBlobSha(buf) {
  const h = crypto.createHash('sha1');
  h.update('blob ' + buf.length + '\0');
  h.update(buf);
  return h.digest('hex');
}

// ---------------------------------------------------------------------------
// 1.5 可选：先把仓库建出来（省得打开浏览器）
//
// 建库这一步本身也能用 API 做，不用去点网页表单。
// private: true —— 先私有，看完渲染再转公开。
// auto_init: true —— 让 GitHub 先建一个带 README 的初始提交，
//                   这样仓库一建好就有默认分支、首页也不是全空白。
//                   我们随后提交的 tree 会把这些文件覆盖掉，不冲突。
// ---------------------------------------------------------------------------
if (has('--create-repo')) {
  const description = arg('--description',
    '在 Windows 11 上部署 DeepSeek Harness 的整套脚本：本地模型 + 跨会话长期记忆 + 后台常驻 + Defender 加固，附 49 条踩坑手册。');
  try {
    const r = await api('POST', API + '/user/repos', {
      name: repo,
      description: description,
      private: true,
      auto_init: true,
    });
    branch = r.default_branch || branch;
    console.log('  仓库已创建: ' + r.html_url + '  (Private，默认分支 ' + branch + ')');
  } catch (e) {
    if (e.status === 422) {
      console.log('  （仓库 ' + owner + '/' + repo + ' 已存在，跳过建库，直接往里传）');
    } else {
      throw e;
    }
  }
  console.log('');
}

// ---------------------------------------------------------------------------
// 2. 上传 blob
// ---------------------------------------------------------------------------
const treeEntries = [];
let done = 0;
for (const f of files) {
  const b64 = f.buf.toString('base64');
  let sha = null;
  try {
    const r = await api('POST', API + '/repos/' + owner + '/' + repo + '/git/blobs',
      { content: b64, encoding: 'base64' });
    sha = r.sha;
  } catch (e) {
    if (e.body && e.body.sha) {
      sha = e.body.sha;            // 同内容 blob 已存在，GitHub 会把 sha 回给你
    } else {
      console.error('  [X] blob 上传失败: ' + f.rel + ' -> ' + e.message);
      console.error('      已自动重试 ' + RETRY_MAX + ' 次仍失败。确认网络能到 api.github.com 后再跑一次即可，'
        + '本脚本是幂等的（内容相同的 blob / tree 不会重复提交）。');
      process.exit(1);
    }
  }
  treeEntries.push({ path: f.rel, mode: '100644', type: 'blob', sha });
  done++;
  if (done % 10 === 0 || done === files.length) {
    process.stdout.write('  blob ' + done + '/' + files.length + '\r');
  }
}
console.log('  blob ' + files.length + '/' + files.length + ' 完成');
console.log('');

// ---------------------------------------------------------------------------
// 3. 建 tree
// ---------------------------------------------------------------------------
const treeRes = await api('POST', API + '/repos/' + owner + '/' + repo + '/git/trees',
  { tree: treeEntries });
console.log('  tree 已创建: ' + treeRes.sha);

// ---------------------------------------------------------------------------
// 4. 建 commit
//
// 幂等优先：每次要建提交之前，先看远端分支头的 tree。
//   - tree 已经是我们刚建的 tree  -> 说明上一次请求其实落地了（或内容没变），直接复用，**不重复建提交**
//   - 否则                        -> 才 POST
//
// 为什么不能无脑重试 POST /git/commits：
//   blob 和 tree 的 sha 是**内容算出来的**，重试多少次结果都一样，安全。
//   commit 的 sha 里含 GitHub 自己打的时间戳，同样的 tree+message 再发一次，
//   拿到的是**另一个 sha**，仓库里就会多出一个内容完全相同的提交。
//   所以提交这一步自己管重试：每轮先查 HEAD，落地了就收手。
// ---------------------------------------------------------------------------
async function headCommitSha() {
  try {
    const ref = await api('GET', API + '/repos/' + owner + '/' + repo + '/git/ref/heads/' + branch);
    return ref.object.sha;
  } catch (e) {
    if (e.status === 404) return null;      // 分支还不存在
    throw e;
  }
}

async function commitTreeSha(sha) {
  const c = await api('GET', API + '/repos/' + owner + '/' + repo + '/git/commits/' + sha);
  return (c && c.tree) ? c.tree.sha : null;
}

let commitSha = null;

for (let attempt = 0; attempt <= RETRY_MAX; attempt++) {
  const head = await headCommitSha();
  if (head) {
    let t = null;
    try { t = await commitTreeSha(head); } catch { /* 读不到就当没这回事 */ }
    if (t === treeRes.sha) {
      commitSha = head;
      console.log('  远端分支头的 tree 与本次一致，复用该提交（幂等，不新建）: ' + commitSha);
      break;
    }
  }
  try {
    const commitRes = await api('POST', API + '/repos/' + owner + '/' + repo + '/git/commits',
      { message: message, tree: treeRes.sha, parents: head ? [head] : [] },
      { maxRetry: 0 });                       // 重试由本循环管，不要 api() 里再重试
    commitSha = commitRes.sha;
    console.log('  commit 已创建: ' + commitSha);
    break;
  } catch (e) {
    if (attempt >= RETRY_MAX) throw e;
    // 下一轮开头会先查 HEAD —— 上一次如果其实落地了，这一步就会发现，然后收手
    await backoff(attempt, 'POST /git/commits ' + String(e.message).slice(0, 120), RETRY_MAX, null);
  }
}

// ---------------------------------------------------------------------------
// 5. 更新 ref
// ---------------------------------------------------------------------------
const curHead = await headCommitSha();
if (curHead === commitSha) {
  console.log('  分支 ' + branch + ' 已经指向该提交，无需更新');
} else {
  try {
    await api('PATCH', API + '/repos/' + owner + '/' + repo + '/git/refs/heads/' + branch,
      { sha: commitSha, force: false });
    console.log('  分支 ' + branch + ' 已更新');
  } catch (e) {
    if (e.status === 422) {
      // 可能是分支还不存在；也可能是刚才其实更新成功了。重试之前先问一句。
      const h2 = await headCommitSha();
      if (h2 === commitSha) {
        console.log('  分支 ' + branch + ' 已指向该提交');
      } else {
        await api('POST', API + '/repos/' + owner + '/' + repo + '/git/refs',
          { ref: 'refs/heads/' + branch, sha: commitSha });
        console.log('  分支 ' + branch + ' 已创建');
      }
    } else {
      throw e;
    }
  }
}
console.log('');

// ---------------------------------------------------------------------------
// 6.（可选）回读校验：证明传上去的字节 == 本地的字节
// ---------------------------------------------------------------------------
if (verify) {
  console.log('回读校验中（逐个文件比对字节）...');
  let bad = 0;
  for (const f of files) {
    const url = API + '/repos/' + owner + '/' + repo + '/contents/' + f.rel.split('/').map(encodeURIComponent).join('/');
    let remote = null;
    try {
      const r = await api('GET', url);
      remote = (Array.isArray(r) ? null : r.sha) || null;
    } catch (e) {
      console.error('  [X] 读回失败: ' + f.rel + ' -> ' + e.message);
      bad++;
      continue;
    }
    const local = gitBlobSha(f.buf);
    if (remote !== local) {
      console.error('  [X] 字节不一致: ' + f.rel + ' (本地 ' + local.slice(0, 10) + ' / 远端 ' + String(remote).slice(0, 10) + ')');
      bad++;
    }
  }
  if (bad === 0) {
    console.log('  ✅ ' + files.length + '/' + files.length + ' 个文件字节完全一致');
  } else {
    console.log('  ❌ ' + bad + ' 个文件对不上');
    process.exit(1);
  }
  console.log('');
}

console.log('完成 ✅  https://github.com/' + owner + '/' + repo);
console.log('自检：点开仓库里的 scripts/ ，下面应该有 6 个子目录');
