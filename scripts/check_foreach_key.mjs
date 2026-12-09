#!/usr/bin/env node
/**
 * ForEach keyGenerator 静态审计门禁（批K，建议 #1502/#1504 防回归）
 *
 * 背景：「聊天无反馈」bug 根因=AiAssistantPage ForEach 两参形态（默认 index 作 key），
 * @State 数组换引用后 key 不变→ListItem 复用→UI 永不刷新。离线回归全绿测不到渲染 diff。
 *
 * 判定：ForEach( 两参形态（无第三参 keyGenerator）且第一参为 this.<字段>，
 * 且该字段在本文件带 @State/@Prop/@Link/@ObjectLink 装饰=违规（可渲染态数组无 key）。
 * 常量数组、非状态字段（普通私有属性/方法返回值）、LazyForEach（IDataSource 通知机制）不判。
 *
 * 存量豁免（文件级）：给两参 @State ForEach 补 keyGenerator 属**渲染行为改动**，
 * 按 AGENTS 必须模拟器逐页截图验收，离线不得批量改——存量入列表，门禁只拦新增；
 * 每页上板补完 key 后删除对应行（豁免只减不增，同 check_file_lines.mjs UI_ALLOWLIST 策略）。
 *
 * 用法：node scripts/check_foreach_key.mjs [--gate|--selftest|仓库根]
 */
import { readdirSync, readFileSync, statSync } from 'fs';
import { join, posix } from 'path';

const args = process.argv.slice(2);
const GATE = args.includes('--gate');
const SELFTEST = args.includes('--selftest');
const ROOT = args.find((a) => !a.startsWith('--')) ?? new URL('..', import.meta.url).pathname;
const ETS = join(ROOT, 'ohos/entry/src/main/ets');
const DIRS = ['pages', 'components'];
const STATE_DECORATOR = /@(State|Prop|Link|ObjectLink)\b/;

// 存量豁免文件（相对 pages/components 的路径）。上板补 key 后逐行删除。
// 首跑摸排：全库当前违规=0（早期 grep 的「两参」命中全因 keyGenerator 尾参在后续行造成
// 行级假象，已用括号平衡解析+临时探针文件负向验证）。空清单=只拦新增。
const ALLOWLIST = new Set();

// 从 ForEach( 的开括号位置扫描实参区：按顶层逗号切参数，跳过嵌套括号/引号。
// 返回 { params: number, args: string[] }；解析失败返回 null（宁漏报不误伤构建）。
function parseArgs(text, openParen) {
  let depth = 0;
  let start = openParen + 1;
  const args = [];
  let quote = null;
  for (let i = openParen; i < text.length; i++) {
    const ch = text[i];
    if (quote) {
      if (ch === '\\' && quote !== '`') i++;
      else if (ch === quote) quote = null;
      continue;
    }
    if (ch === "'" || ch === '"' || ch === '`') { quote = ch; continue; }
    if (ch === '(' || ch === '{' || ch === '[') {
      depth++;
      continue;
    }
    if (ch === ')' || ch === '}' || ch === ']') {
      depth--;
      if (ch === ')' && depth === 0) {
        args.push(text.slice(start, i));
        return { params: args.length, args };
      }
      continue;
    }
    if (ch === ',' && depth === 1) {
      args.push(text.slice(start, i));
      start = i + 1;
      if (args.length > 3) return null; // 异常形态，跳过
    }
    if (ch === '\n' && depth <= 1 && args.length === 0 && i - start > 800) return null;
  }
  return null; // 未闭合，解析失败
}

// 弱 key：keyGenerator 只返回条目的稳定身份字段（id/key/uuid/index），
// 但 itemBuilder 渲染了会原地变化的字段（status/progress/message）。
// 这类条目（如下载任务）是「同一个对象改字段」，换数组引用时 key 不变 →
// ListItem 复用旧节点，页面停留期间状态/进度/完成态都不刷新（W693 下载完成态不出现）。
const STABLE_ONLY_KEY = /^\(\s*([A-Za-z_]\w*)(?:\s*:\s*[^)]*)?\s*\)\s*=>\s*([A-Za-z_]\w*)\.(id|key|uuid|index)\s*$/;
const VOLATILE_FIELD = /\.(status|progress|message)\b/;

// 条目常见形态是 `this.xxxItem(item)` 代理 @Builder：真实渲染字段在 builder 定义里，
// 需要把被调用的 builder 体一起看，否则弱 key 判不出来（W693 下载行就是这种形态）。
function builderBody(text, name) {
  const m = text.match(new RegExp(`@Builder\\s*\\n\\s*${name}\\s*\\(`));
  if (!m) return '';
  const rest = text.slice(m.index + m[0].length);
  const end = rest.search(/\n\s*@Builder\b|\n\s*build\s*\(\s*\)/);
  return end === -1 ? rest.slice(0, 6000) : rest.slice(0, end);
}

function invokedBuilders(itemBuilder) {
  const names = [];
  const re = /this\.([A-Za-z_]\w*)\s*\(/g;
  let m;
  while ((m = re.exec(itemBuilder)) !== null) names.push(m[1]);
  return names;
}

function isWeakKey(keyGen, itemBuilder, text) {
  if (!STABLE_ONLY_KEY.test(keyGen.trim())) return false;
  if (VOLATILE_FIELD.test(itemBuilder)) return true;
  return invokedBuilders(itemBuilder).some((name) => VOLATILE_FIELD.test(builderBody(text, name)));
}

function scanText(text) {
  const hits = [];
  let idx = -1;
  while ((idx = text.indexOf('ForEach(', idx + 1)) !== -1) {
    const prev = text[idx - 1];
    if (prev && /[A-Za-z]/.test(prev)) continue; // LazyForEach 不管
    const parsed = parseArgs(text, idx + 'ForEach'.length);
    if (!parsed) continue;
    const lineNo = text.slice(0, idx).split('\n').length;
    if (parsed.params >= 3) {
      // 有 keyGenerator：只拦「key 太稳定、条目却渲染变化字段」的弱 key
      if (isWeakKey(parsed.args[2], parsed.args[1], text)) {
        hits.push({ line: lineNo, kind: 'weak', field: parsed.args[2].trim().slice(0, 80) });
      }
      continue;
    }
    const arr = parsed.args[0].trim();
    const m = arr.match(/^this\.([A-Za-z_][A-Za-z0-9_]*)$/);
    if (!m) continue; // 字面量/表达式不在判定范围
    const decl = text.split('\n').find(
      (line) => STATE_DECORATOR.test(line) && new RegExp(`\\b${m[1]}\\b`).test(line));
    if (decl) {
      hits.push({ line: lineNo, kind: 'nokey', field: `this.${m[1]}`, decl: decl.trim().slice(0, 80) });
    }
  }
  return hits;
}

if (SELFTEST) {
  const bad = '  @State items: Foo[] = [];\n  build() {\n    ForEach(this.items, (it: Foo) => {\n      Text(it.name)\n    })\n  }\n';
  const okKey = '  @State items: Foo[] = [];\n  build() {\n    ForEach(this.items, (it: Foo) => {\n      Text(it.name)\n    }, (it: Foo) => it.id)\n  }\n';
  const okConst = '  build() {\n    ForEach(["a", "b"], (s: string) => {\n      Text(s)\n    })\n  }\n';
  const okLazy = '  LazyForEach(this.source, (it: Foo) => {\n    Text(it.name)\n  })\n';
  const okPlain = '  private items: Foo[] = [];\n  build() {\n    ForEach(this.items, (it: Foo) => {\n      Text(it.name)\n    })\n  }\n';
  const weakKey = '  ForEach(this.tasks, (task: Task) => {\n    Text(task.status)\n    Progress({ value: task.progress })\n  }, (task: Task) => task.id)\n';
  const okVolatileKey = '  ForEach(this.tasks, (task: Task) => {\n    Text(task.status)\n  }, (task: Task) => `${task.id}|${task.status}`)\n';
  const okStableKeyImmutable = '  ForEach(this.items, (it: Foo) => {\n    Text(it.name)\n  }, (it: Foo) => it.id)\n';
  // W693 实测形态：条目是 this.xxxItem(item) 代理，渲染字段藏在 @Builder 里
  const weakKeyProxy = '  build() {\n    ForEach(this.tasks, (task: Task) => {\n      this.taskItem(task);\n    }, (task: Task) => task.id)\n  }\n\n  @Builder\n  taskItem(task: Task) {\n    Text(task.status)\n    Progress({ value: task.progress })\n  }\n';
  const okProxyVolatileKey = '  build() {\n    ForEach(this.tasks, (task: Task) => {\n      this.taskItem(task);\n    }, (task: Task) => `${task.id}|${task.status}`)\n  }\n\n  @Builder\n  taskItem(task: Task) {\n    Text(task.status)\n  }\n';
  const samples = [
    { text: bad, want: 1, desc: '两参 @State 数组命中' },
    { text: okKey, want: 0, desc: '带 keyGenerator 放行' },
    { text: okConst, want: 0, desc: '字面量数组放行' },
    { text: okLazy, want: 0, desc: 'LazyForEach 不管' },
    { text: okPlain, want: 0, desc: '非状态字段放行' },
    { text: weakKey, want: 1, desc: 'key 只取 id 但条目渲染 status/progress 命中' },
    { text: okVolatileKey, want: 0, desc: 'key 含 status 放行' },
    { text: okStableKeyImmutable, want: 0, desc: 'key 取 id 但条目无变化字段放行' },
    { text: weakKeyProxy, want: 1, desc: 'key 只取 id 且渲染字段在 @Builder 代理里命中' },
    { text: okProxyVolatileKey, want: 0, desc: '@Builder 代理 + key 含 status 放行' },
  ];
  let fails = 0;
  for (const s of samples) {
    const got = scanText(s.text).length;
    if (got !== s.want) { fails++; console.log(`  [FAIL] ${s.desc}：期望 ${s.want}，实得 ${got}`); }
  }
  console.log(fails === 0 ? `ForEach key 门禁 selftest 通过（${samples.length}/${samples.length}）`
    : `ForEach key 门禁 selftest 失败 ${fails} 项`);
  process.exit(fails === 0 ? 0 : 1);
}

function walk(dir, out) {
  for (const name of readdirSync(dir)) {
    const p = join(dir, name);
    if (statSync(p).isDirectory()) walk(p, out);
    else if (name.endsWith('.ets')) out.push(p);
  }
}

const hits = [];
for (const d of DIRS) {
  const files = [];
  walk(join(ETS, d), files);
  for (const f of files) {
    const rel = posix.relative(join(ETS, d), f);
    if (ALLOWLIST.has(rel)) continue;
    for (const h of scanText(readFileSync(f, 'utf8'))) {
      hits.push(h.kind === 'weak'
        ? `${posix.relative(ETS, f)}:${h.line}: ForEach keyGenerator 只取稳定字段（${h.field}），但条目渲染 status/progress/message → 原地改字段的条目不会重建`
        : `${posix.relative(ETS, f)}:${h.line}: ForEach(${h.field}) 两参无 keyGenerator（状态数组 ${h.decl}）`);
    }
  }
}

console.log(`ForEach keyGenerator 审计：新增违规 ${hits.length} 处（存量豁免 ${ALLOWLIST.size} 文件）`);
for (const h of hits) console.log(`  ${h}`);
if (hits.length > 0 && GATE) {
  console.error('错误：@State/@Prop/@Link 数组的 ForEach 必须带 keyGenerator，且 key 要覆盖会原地变化的渲染字段（status/progress/message）——否则换引用后 ListItem 复用不刷新（#1502 聊天无反馈、W693 下载完成态不出现同源）。存量清单见脚本 ALLOWLIST。');
  process.exit(1);
}
