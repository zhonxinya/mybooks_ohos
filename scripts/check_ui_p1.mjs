#!/usr/bin/env node
/**
 * mybooks UI P1 六项整改门禁（W884 / 账本 #652）。
 *
 * 静态：⑤字号阶梯 15/21 + 12/14；⑥书架 3/4/5/6 宽度断点（列模板/跨列/预加载同源）；
 *       ⑦阅读器面板字号层级；⑧三处 TopBarIconButton 读屏 label；
 *       ⑨管理分组三段（每段 ≤5 项）；⑩文案单一来源（UI 真调 BatchDeleteService）。
 * 动态：抽取真实 columnCount() 按 px→vp 执行四档断点；按源码真实分组统计每段 SettingCell 数。
 *
 * 用法：node scripts/check_ui_p1.mjs --gate
 *       node scripts/check_ui_p1.mjs --selftest
 */
import { readFileSync } from 'node:fs';
import { join } from 'node:path';

const args = process.argv.slice(2);
const GATE = args.includes('--gate');
const SELFTEST = args.includes('--selftest');
const ROOT = new URL('..', import.meta.url).pathname;
const E = 'ohos/entry/src/main/ets';
const P = (p) => join(ROOT, p);
const read = (p) => readFileSync(P(p), 'utf8');

const FILES = {
  tabs: `${E}/pages/MainTabs.ets`,
  settings: `${E}/pages/SettingsPage.ets`,
  cell: `${E}/components/SettingCell.ets`,
  empty: `${E}/components/EmptyState.ets`,
  chip: `${E}/components/ChipButton.ets`,
  chrome: 'ohos/feature/reader/src/main/ets/ui/ReaderChrome.ets',
  panel: 'ohos/feature/reader/src/main/ets/ui/ReaderPanelWidgets.ets',
  catalog: `${E}/components/BookCatalogView.ets`,
  shelf: `${E}/pages/BookshelfPage.ets`,
  books: `${E}/pages/BooksTabPage.ets`,
  svc: `${E}/services/BatchDeleteService.ets`,
  comp: `${E}/components/BatchSelectView.ets`,
};

/** 静态判据（纯函数，selftest 与 gate 共用）。 */
export function checkStatic(f) {
  const bad = [];
  const paired = (src, size, leading) =>
    new RegExp(`fontSize\\(${size}\\)\\s*\\n\\s*\\.lineHeight\\(${leading}\\)`).test(src);

  if (!paired(f.tabs, 12, 14)) bad.push('Tab 字未用 12/14');
  if (!paired(f.settings, 15, 21) || !paired(f.settings, 12, 14)) bad.push('设置分区标题/副文未用 15/21 + 12/14');
  if (!paired(f.cell, 15, 21) || !paired(f.cell, 12, 14)) bad.push('SettingCell 未用 15/21 + 12/14');
  if (!paired(f.empty, 15, 21) || !paired(f.empty, 12, 14)) bad.push('EmptyState 未用 15/21 + 12/14');
  if (!paired(f.chip, 12, 14)) bad.push('ChipButton 未用 12/14');
  if (!paired(f.chrome, 15, 21) || !paired(f.chrome, 12, 14)) bad.push('阅读器顶栏未用 15/21 + 12/14');
  if (!paired(f.panel, 15, 21) || !paired(f.panel, 12, 14)) bad.push('阅读器面板未用 15/21 + 12/14');

  for (const [key, vp] of [['MEDIUM', 600], ['WIDE', 840], ['XL', 1280]]) {
    if (!new RegExp(`GRID_BREAKPOINT_${key}_VP: number = ${vp}`).test(f.catalog)) {
      bad.push(`书架栅格缺 ${vp}vp 断点`);
    }
  }
  if (!/@StorageLink\('windowWidth'\)/.test(f.catalog) || !/private columnCount\(\)/.test(f.catalog)) {
    bad.push('书架栅格未订阅窗口宽度或没有统一列数推导');
  }
  if (!/\.columnsTemplate\(buildColumnsTemplate\(this\.columnCount\(\)\)\)/.test(f.catalog) ||
      !/\.columnEnd\(this\.columnCount\(\) - 1\)/.test(f.catalog) ||
      /GRID_COLUMNS_TEMPLATE|const GRID_COLUMNS: number = 3/.test(f.catalog)) {
    bad.push('列模板/跨列未随断点同源推导');
  }
  if (!/GRID_COLUMN_GAP: number = 12/.test(f.catalog) || !/\.columnsGap\(GRID_COLUMN_GAP\)/.test(f.catalog)) {
    bad.push('列距未统一到 12');
  }

  for (const [key, label] of [['settings', '个人中心'], ['books', '下载管理'], ['shelf', '通知']]) {
    if (!f[key].includes(`label: '${label}'`)) bad.push(`${key} 图标按钮缺读屏 label：${label}`);
  }

  for (const title of ['用户与内容', '维护与扫描', '系统与配置']) {
    if (!f.settings.includes(`SectionTitle({ title: '${title}' })`)) bad.push(`管理分组缺「${title}」`);
  }
  if (!/BatchDeleteService\.CONFIRM_TEMPLATE/.test(f.shelf)) bad.push('本地区确认文案未引用服务单一来源');
  if (!/BatchDeleteService\.confirmText\(/.test(f.comp) ||
      !/BatchDeleteService\.resultText\(result\)/.test(f.comp)) {
    bad.push('批量删除文案未走单一来源');
  }
  return bad;
}

function stripTypes(src) {
  return src.replace(/: string\[\]/g, '').replace(/: string/g, '').replace(/: number/g, '')
    .replace(/: boolean/g, '').replace(/ as Object/g, '');
}

/** 抽取方法体（从签名起第一个 { 到配平 }）。 */
function extractBody(src, signature) {
  const start = src.indexOf(signature);
  if (start < 0) return null;
  const bodyStart = src.indexOf('{', start);
  if (bodyStart < 0) return null;
  let depth = 0;
  for (let i = bodyStart; i < src.length; i++) {
    if (src[i] === '{') depth++;
    if (src[i] === '}') {
      depth--;
      if (depth === 0) return src.slice(bodyStart + 1, i);
    }
  }
  return null;
}

/** 动态判据：真实列数函数 + 真实分组项数。 */
export function checkDynamic(f) {
  const bad = [];
  const body = extractBody(f.catalog, 'private columnCount()');
  if (!body) return ['columnCount() 不可抽取'];
  const breakpoint = (name) => Number((f.catalog.match(new RegExp(`${name}: number = (\\d+)`)) ?? [])[1]);
  const medium = breakpoint('GRID_BREAKPOINT_MEDIUM_VP');
  const wide = breakpoint('GRID_BREAKPOINT_WIDE_VP');
  const xl = breakpoint('GRID_BREAKPOINT_XL_VP');
  if (![medium, wide, xl].every(Number.isFinite)) return ['断点常量不可抽取', ...bad];
  const fn = new Function('self', 'display', 'GRID_BREAKPOINT_MEDIUM_VP',
    'GRID_BREAKPOINT_WIDE_VP', 'GRID_BREAKPOINT_XL_VP', stripTypes(body).replace(/this\./g, 'self.'));
  const display = { getDefaultDisplaySync: () => ({ scaledDensity: 3.35 }) };
  const columns = (widthPx) => fn({ windowWidth: widthPx }, display, medium, wide, xl);
  const cases = [[0, 3], [1260, 3], [600 * 3.35, 4], [840 * 3.35, 5], [1280 * 3.35, 6]];
  for (const [px, want] of cases) {
    const got = columns(px);
    if (got !== want) bad.push(`columnCount(${px}px) = ${got}，应为 ${want}`);
  }

  const adminStart = f.settings.indexOf("title: '管理'");
  const adminEnd = f.settings.indexOf("title: '关于'", adminStart);
  if (adminStart < 0 || adminEnd < 0) return ['管理分区定位失败', ...bad];
  const admin = f.settings.slice(adminStart, adminEnd);
  const markers = ['用户与内容', '维护与扫描', '系统与配置'];
  let total = 0;
  for (let i = 0; i < markers.length; i++) {
    const from = admin.indexOf(`SectionTitle({ title: '${markers[i]}' })`);
    const to = i + 1 < markers.length
      ? admin.indexOf(`SectionTitle({ title: '${markers[i + 1]}' })`)
      : admin.length;
    if (from < 0 || to < 0) { bad.push(`分组「${markers[i]}」定位失败`); continue; }
    const count = (admin.slice(from, to).match(/SettingCell\(\{/g) ?? []).length;
    total += count;
    if (count > 5) bad.push(`分组「${markers[i]}」仍有 ${count} 项（要求 ≤5）`);
  }
  if (total < 13) bad.push(`管理功能项只剩 ${total} 个（要求保留 ≥13 项）`);
  return bad;
}

if (SELFTEST) {
  const f = Object.fromEntries(Object.entries(FILES).map(([k, p]) => [k, read(p)]));
  let fails = 0;
  const fixtures = [
    { name: '合规放行', f, expect: 0 },
    { name: '断点回退固定 3 列', f: { ...f, catalog: f.catalog.replace('GRID_BREAKPOINT_MEDIUM_VP: number = 600', 'GRID_BREAKPOINT_MEDIUM_VP: number = 500') }, expect: 1 },
    { name: '读屏 label 丢失', f: { ...f, books: f.books.replace("label: '下载管理',", '') }, expect: 1 },
    { name: '管理分组标题丢失', f: { ...f, settings: f.settings.replace("SectionTitle({ title: '维护与扫描' });", '') }, expect: 1 },
    { name: '文案退回私有副本', f: { ...f, comp: f.comp.replace('BatchDeleteService.resultText(result)', 'BatchSelectView.formatResult(result)') }, expect: 1 },
  ];
  for (const x of fixtures) {
    const got = checkStatic(x.f).length;
    const ok = got >= x.expect;
    if (!ok) fails++;
    console.log(`${ok ? 'PASS' : 'FAIL'}  ${x.name}（命中 ${got}，期望≥${x.expect}）`);
  }
  const dyn = checkDynamic(f);
  const dynOld = checkDynamic({ ...f, catalog: f.catalog.replace('return 6;', 'return 3;') });
  if (dyn.length > 0) { fails++; console.log(`FAIL  动态：${dyn.join('；')}`); }
  else console.log('PASS  动态：四档断点 + 管理分组每段 ≤5 项');
  if (dynOld.length === 0) { fails++; console.log('FAIL  负样本：断点被改坏竟通过'); }
  else console.log(`PASS  负样本：断点被改坏被抓（命中 ${dynOld.length}）`);
  console.log(fails === 0 ? `UI P1 门禁 selftest 通过（静态 ${fixtures.length} 项 + 动态）`
    : `UI P1 门禁 selftest 失败 ${fails} 个`);
  process.exit(fails === 0 ? 0 : 1);
}

const f = Object.fromEntries(Object.entries(FILES).map(([k, p]) => [k, read(p)]));
const bad = [...checkStatic(f), ...checkDynamic(f)];
console.log(`UI P1 门禁：违规 ${bad.length} 处`);
for (const b of bad) console.log(`  ${b}`);
if (bad.length > 0 && GATE) process.exit(1);
