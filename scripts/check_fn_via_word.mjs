#!/usr/bin/env node
/**
 * 连接方式徽标词汇表门禁（#332，用户 12-05 拍板口径）
 *
 * 词表收敛成单一映射表：`utils/FnViaWord.ets` 的 FN_VIA_WORD_TABLE 恰好四行
 * （relay=中继 / direct=局域网 / p2p=组网 / public=公网），徽标组件只许调
 * fnViaWord，不得再写这些词的字面量——目验后若用户改口径（只留两词），
 * 只改这张表即可，不会漏改别处。
 *
 * `via` 为空（尚无成功调用）或未登记通道必须返回空串（Q4-A：整枚徽标隐藏）。
 *
 * 用法：node scripts/check_fn_via_word.mjs --gate      // 违规 exit 1
 *       node scripts/check_fn_via_word.mjs --selftest  // 自证判定逻辑
 */
import { readFileSync } from 'fs';
import { join } from 'path';

const ROOT = process.argv.slice(2).find((a) => !a.startsWith('--')) ??
  new URL('..', import.meta.url).pathname;
const TABLE_FILE = join(ROOT, 'ohos/entry/src/main/ets/utils/FnViaWord.ets');
const CHIP_FILE = join(ROOT, 'ohos/entry/src/main/ets/components/FnViaChip.ets');
const EXPECTED = { relay: '中继', direct: '局域网', p2p: '组网', public: '公网' };
const ROWS = Object.keys(EXPECTED);
const WORDS = Object.values(EXPECTED);
const ROW_RE = /\{ via: '([^']+)', word: '([^']+)' \}/g;

/** 从词表源码解析出 [via, word] 行（与 .ets 里的一词一行格式绑定） */
function parseRows(src) {
  const rows = [];
  let m;
  ROW_RE.lastIndex = 0;
  while ((m = ROW_RE.exec(src)) !== null) rows.push([m[1], m[2]]);
  return rows;
}

/** 与 fnViaWord 同契约：命中返回词，空/未知返回空串（空串=隐藏） */
function wordOf(rows, via) {
  for (const [v, w] of rows) if (v === via) return w;
  return '';
}

/** 词表集合是否恰好等于期望四行（无缺、无多、无串词） */
function tableOk(rows) {
  if (rows.length !== ROWS.length) return false;
  const seen = new Set();
  for (const [via, word] of rows) {
    if (!(via in EXPECTED) || EXPECTED[via] !== word || seen.has(via)) return false;
    seen.add(via);
  }
  return true;
}

if (process.argv.includes('--selftest')) {
  const goodSrc = "export const FN_VIA_WORD_TABLE: FnViaWordRow[] = [\n"
    + "  { via: 'relay', word: '中继' },\n"
    + "  { via: 'direct', word: '局域网' },\n"
    + "  { via: 'p2p', word: '组网' },\n"
    + "  { via: 'public', word: '公网' },\n"
    + "];\n";
  const missingSrc = goodSrc.replace("  { via: 'public', word: '公网' },\n", '');
  const wrongWordSrc = goodSrc.replace("word: '公网'", "word: '局域网'");
  const extraSrc = goodSrc.replace('];', "  { via: 'wifi', word: '无线' },\n];");
  const goodChip = "sf.via === '' ? '' : fnViaWord(s.via);\nif (this.word().length > 0) {";
  const badChip = "Text('中继')\nif (this.word().length > 0) {";
  const samples = [
    { name: '四行词表 + 空/未知返回空串', got: [tableOk(parseRows(goodSrc)), wordOf(parseRows(goodSrc), 'relay'),
      wordOf(parseRows(goodSrc), ''), wordOf(parseRows(goodSrc), 'wifi')],
      want: [true, '中继', '', ''] },
    { name: '缺一行必须报错', got: [tableOk(parseRows(missingSrc))], want: [false] },
    { name: '串词必须报错', got: [tableOk(parseRows(wrongWordSrc))], want: [false] },
    { name: '多余行必须报错', got: [tableOk(parseRows(extraSrc))], want: [false] },
    { name: '组件用纯函数+空值隐藏', got: [!WORDS.some((w) => goodChip.includes(w)), goodChip.includes('length > 0')],
      want: [true, true] },
    { name: '组件散落词字面量必须报错', got: [!WORDS.some((w) => badChip.includes(w))], want: [false] },
  ];
  let fails = 0;
  for (const s of samples) {
    const ok = JSON.stringify(s.got) === JSON.stringify(s.want);
    if (!ok) { fails++; console.log(`  [FAIL] ${s.name}：期望 ${JSON.stringify(s.want)}，实得 ${JSON.stringify(s.got)}`); }
  }
  console.log(fails === 0 ? `连接方式词表门禁 selftest 通过（${samples.length}/${samples.length}）`
    : `连接方式词表门禁 selftest 失败 ${fails} 项`);
  process.exit(fails === 0 ? 0 : 1);
}

let fails = 0;
const tableSrc = readFileSync(TABLE_FILE, 'utf8');
const rows = parseRows(tableSrc);
if (!tableOk(rows)) {
  fails++;
  console.log(`  [FAIL] FN_VIA_WORD_TABLE 必须恰好：${ROWS.map((v) => `${v}=${EXPECTED[v]}`).join(' / ')}；实得 ${JSON.stringify(rows)}`);
}
if (!/export function fnViaWord\(/.test(tableSrc)) {
  fails++;
  console.log('  [FAIL] 缺少 fnViaWord 纯函数（组件必须经它取词）');
}
const chipSrc = readFileSync(CHIP_FILE, 'utf8');
if (!/import\s*\{[^}]*fnViaWord[^}]*\}\s*from\s*'..\/utils\/FnViaWord'/.test(chipSrc)) {
  fails++;
  console.log('  [FAIL] FnViaChip 未从 utils/FnViaWord 导入 fnViaWord');
}
const literalHits = WORDS.filter((w) => chipSrc.includes(w));
if (literalHits.length > 0) {
  fails++;
  console.log(`  [FAIL] FnViaChip 里散落了词表字面量：${literalHits.join('、')}（应只调 fnViaWord）`);
}
if (!chipSrc.includes('length > 0')) {
  fails++;
  console.log('  [FAIL] FnViaChip 缺少「无 via 隐藏」判据（word().length > 0）');
}
console.log(fails === 0 ? `连接方式词表门禁通过（词表 ${rows.length} 行，空 via 隐藏）`
  : `连接方式词表门禁失败 ${fails} 项`);
process.exit(fails === 0 ? 0 : 1);
