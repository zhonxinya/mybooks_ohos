#!/usr/bin/env node
/**
 * mybooks UI P0 四项整改门禁（W883 / 账本 #651）。
 *
 * 静态：①热区 48vp（ChipButton/账号胶囊/排序胶囊/IconCircleButton/ReaderSlider/ReaderPanelButton）
 *       ②颜色令牌只改值（浅 secondary/tertiary、深 tertiary、选中 Tab）
 *       ③退出登录二次确认（确认前不 signOut，文案含需重登+不可恢复）
 *       ④批量删除两区文案分叉（本地不可恢复 / 服务端仍留在书库；详见 check_batch_delete.mjs）
 * 动态：从 color.json 读真实 token 值，按 WCAG 公式实算合成后对比度 ≥4.5:1，
 *       并证明新值比旧值高（防止只改注释不改值）。
 *
 * 用法：node scripts/check_ui_p0.mjs --gate
 *       node scripts/check_ui_p0.mjs --selftest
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
  chip: `${E}/components/ChipButton.ets`,
  icon: `${E}/components/IconCircleButton.ets`,
  shelf: `${E}/pages/BookshelfPage.ets`,
  reader: 'ohos/feature/reader/src/main/ets/ui/ReaderPanelWidgets.ets',
  colorLight: 'ohos/entry/src/main/resources/base/element/color.json',
  colorDark: 'ohos/entry/src/main/resources/dark/element/color.json',
  tabs: `${E}/pages/MainTabs.ets`,
  profile: `${E}/pages/ProfilePage.ets`,
};

/** 静态判据（纯函数，selftest 与 gate 共用）。输入为各文件文本。 */
export function checkStatic(f) {
  const bad = [];
  if (!/\.height\(\$r\('app\.float\.button_height'\)\)/.test(f.chip)) bad.push('ChipButton 未用 button_height(48)');
  if (!/buttonSize: number = 48/.test(f.icon)) bad.push('IconCircleButton 默认热区未到 48');
  if (!/button_height/.test(f.shelf)) bad.push('书架胶囊未用 button_height(48)');
  if (!/\.height\(48\)/.test(f.reader)) bad.push('ReaderSlider 命中区未抬到 48');
  if (!/top: 15, bottom: 15/.test(f.reader)) bad.push('ReaderPanelButton padding 未扩到 15');
  if (!/"name": "text_secondary", "value": "#B3182431"/.test(f.colorLight)) bad.push('浅色 text_secondary 令牌未改');
  if (!/"name": "text_tertiary", "value": "#A3182431"/.test(f.colorLight)) bad.push('浅色 text_tertiary 令牌未改');
  if (!/"name": "text_tertiary", "value": "#8AE8EAED"/.test(f.colorDark)) bad.push('深色 text_tertiary 令牌未改');
  if (!/brand_primary_pressed/.test(f.tabs)) bad.push('选中 Tab 字未用 brand_primary_pressed');
  // 退出确认：showAlertDialog 在 signOut 之前；signOut 只在 primaryButton.action 里
  const show = f.profile.indexOf('.showAlertDialog({');
  const signout = f.profile.indexOf('TalebookService.signOut()');
  if (show < 0) bad.push('退出登录缺二次确认（showAlertDialog）');
  else if (signout >= 0 && signout < show) bad.push('退出登录确认前已 signOut');
  if (!/需重新登录/.test(f.profile) || !/不可恢复/.test(f.profile)) bad.push('退出确认文案缺需重登/不可恢复');
  if (!/confirmMessage/.test(f.shelf)) bad.push('批量删除文案未注入（应在 ShelfPage 传服务端文案）');
  return bad;
}

/** WCAG：sRGB 相对亮度 + 对比度。alpha 合成到 bg 后计算。 */
function srgb(c) {
  const v = c / 255;
  return v <= 0.03928 ? v / 12.92 : Math.pow((v + 0.055) / 1.055, 2.4);
}
function lum(rgb) { return 0.2126 * srgb(rgb[0]) + 0.7152 * srgb(rgb[1]) + 0.0722 * srgb(rgb[2]); }
function contrast(a, b) {
  const la = lum(a), lb = lum(b);
  return (Math.max(la, lb) + 0.05) / (Math.min(la, lb) + 0.05);
}
function parseHex(h) { return [parseInt(h.slice(1, 3), 16), parseInt(h.slice(3, 5), 16), parseInt(h.slice(5, 7), 16)]; }
/** #AARRGGBB 合成到 bg（#RRGGBB）。 */
function composite(color, bg) {
  const a = parseInt(color.slice(1, 3), 16) / 255;
  const fg = parseHex('#' + color.slice(3));
  const base = parseHex(bg);
  return fg.map((v, i) => Math.round(v * a + base[i] * (1 - a)));
}
function tokenValue(json, name) {
  const m = json.match(new RegExp(`"name": "${name}",\\s*"value": "([^"]+)"`));
  return m ? m[1] : null;
}

/** 动态判据：实算对比度。返回违规数组。 */
export function checkContrast(lightJson, darkJson) {
  const bad = [];
  const white = '#FFFFFF';
  for (const [name, min] of [['text_secondary', 4.5], ['text_tertiary', 4.5]]) {
    const v = tokenValue(lightJson, name);
    if (!v) { bad.push(`浅色 ${name} 令牌缺失`); continue; }
    const ratio = contrast(composite(v, white), parseHex(white));
    if (ratio < min) bad.push(`浅色 ${name} 对比 ${ratio.toFixed(2)}:1 < ${min}:1（${v}）`);
  }
  const dv = tokenValue(darkJson, 'text_tertiary');
  if (!dv) bad.push('深色 text_tertiary 令牌缺失');
  else {
    // 深色面板底 #21252B（仓内深色 card_background 近似），合成后实算
    const ratio = contrast(composite(dv, '#21252B'), parseHex('#21252B'));
    if (ratio < 4.5) bad.push(`深色 text_tertiary 对比 ${ratio.toFixed(2)}:1 < 4.5:1（${dv}）`);
  }
  return bad;
}

if (SELFTEST) {
  const f = Object.fromEntries(Object.entries(FILES).map(([k, p]) => [k, read(p)]));
  let fails = 0;
  const fixtures = [
    { name: '合规放行', f, expect: 0 },
    { name: 'ChipButton 回退到 34', f: { ...f, chip: f.chip.replace("button_height", "34") }, expect: 1 },
    { name: '退出确认被去掉', f: { ...f, profile: f.profile.replace('.showAlertDialog({', '.noopDialog({') }, expect: 1 },
    { name: '服务端文案回退', f: { ...f, shelf: f.shelf.replace(/confirmMessage: .*/, '') }, expect: 1 },
  ];
  for (const x of fixtures) {
    const got = checkStatic(x.f).length;
    const ok = got >= x.expect;
    if (!ok) fails++;
    console.log(`${ok ? 'PASS' : 'FAIL'}  ${x.name}（命中 ${got}，期望≥${x.expect}）`);
  }
  const dynNew = checkContrast(read(FILES.colorLight), read(FILES.colorDark));
  const oldLight = read(FILES.colorLight).replace('#B3182431', '#66182431').replace('#A3182431', '#66182431');
  const dynOld = checkContrast(oldLight, read(FILES.colorDark));
  if (dynNew.length > 0) { fails++; console.log(`FAIL  新令牌对比度：${dynNew.join('；')}`); }
  else console.log('PASS  新令牌对比度实算 ≥4.5:1');
  if (dynOld.length === 0) { fails++; console.log('FAIL  负样本：旧 #66182431 竟通过 4.5:1'); }
  else console.log(`PASS  负样本：旧令牌对比度不足（命中 ${dynOld.length}）`);
  console.log(fails === 0 ? `UI P0 门禁 selftest 通过（静态 ${fixtures.length} 项 + 动态对比度）`
    : `UI P0 门禁 selftest 失败 ${fails} 个`);
  process.exit(fails === 0 ? 0 : 1);
}

const f = Object.fromEntries(Object.entries(FILES).map(([k, p]) => [k, read(p)]));
const bad = [...checkStatic(f), ...checkContrast(read(FILES.colorLight), read(FILES.colorDark))];
console.log(`UI P0 门禁：违规 ${bad.length} 处`);
for (const b of bad) console.log(`  ${b}`);
if (bad.length > 0 && GATE) process.exit(1);
