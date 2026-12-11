#!/usr/bin/env node
/**
 * 书架批量删除门禁（W865）。
 *
 * 静态项：两区语义隔离（本地=removeDownloadRecord/getDownloads，服务端=setShelf/getShelf
 * 且绝不删库文件）、原子回滚、读回证明、二次确认不可恢复+条数、失败三分类、
 * 两页都走唯一多选组件 BatchSelectView（不叠加长按多选两套）。
 *
 * 动态项：抽取 BatchDeleteService 的纯函数（confirmText/resultText/classify）执行断言，
 * 防止只写注释不改实现也能过门禁。
 *
 * 用法：node scripts/check_batch_delete.mjs --gate
 *       node scripts/check_batch_delete.mjs --selftest
 */
import { readFileSync } from 'node:fs';
import { join } from 'node:path';

const args = process.argv.slice(2);
const GATE = args.includes('--gate');
const SELFTEST = args.includes('--selftest');
const ROOT = new URL('..', import.meta.url).pathname;
const SVC = join(ROOT, 'ohos/entry/src/main/ets/services/BatchDeleteService.ets');
const COMP = join(ROOT, 'ohos/entry/src/main/ets/components/BatchSelectView.ets');
const LOCAL = join(ROOT, 'ohos/entry/src/main/ets/pages/BookshelfPage.ets');
const REMOTE = join(ROOT, 'ohos/entry/src/main/ets/pages/ShelfPage.ets');

const read = (p) => readFileSync(p, 'utf8');

/** 静态判据（纯函数，selftest 与 gate 共用）。 */
export function checkStatic(svc, comp, local, remote) {
  const bad = [];
  if (!/static deleteLocal\(/.test(svc)) bad.push('缺 deleteLocal：本地区批量删除入口');
  if (!/static async deleteShelf\(/.test(svc)) bad.push('缺 deleteShelf：服务端区批量删除入口');
  if (!/removeDownloadRecord\(/.test(svc) || !/getDownloads\(\)/.test(svc)) {
    bad.push('本地区未用 removeDownloadRecord 删除或 getDownloads 读回证明');
  }
  if (!/setShelf\(Number\(id\), false\)/.test(svc) || !/ShelfApi\.getShelf\(\)/.test(svc)) {
    bad.push('服务端区未用 setShelf(false) 移出或 getShelf 读回证明');
  }
  if (/deleteBook\(/.test(svc)) {
    bad.push('批量删除误用 deleteBook 永久删库文件：服务端区只能移出书架');
  }
  if (!/setShelf\(Number\(id\), true\)/.test(svc)) {
    bad.push('服务端区缺补偿回滚（失败时 setShelf(true) 还原已成功项）');
  }
  if (!/saveDownloads\(original\)/.test(svc)) {
    bad.push('本地区缺原子回滚（失败时 saveDownloads 还原）');
  }
  // W883 P0#4：确认文案由宿主按语义注入，两区判据不再共用「不可恢复」
  if (!/confirmMessage/.test(comp)) {
    bad.push('BatchSelectView 确认文案未做成可注入 prop');
  }
  if (!/\{count\}/.test(svc) || !/\{count\}/.test(remote)) {
    bad.push('确认模板未用 {count} 占位以显示准确条数');
  }
  // W884 P1#10：文案单一来源——UI 执行的必须是服务里的那一份，组件不得再拼一份
  if (!/static readonly CONFIRM_TEMPLATE/.test(svc)) {
    bad.push('BatchDeleteService 缺默认确认模板单一来源');
  }
  if (!/BatchDeleteService\.confirmText\(/.test(comp)) {
    bad.push('BatchSelectView 确认文案未走 BatchDeleteService.confirmText');
  }
  if (!/BatchDeleteService\.resultText\(result\)/.test(comp)) {
    bad.push('BatchSelectView 结果文案未走 BatchDeleteService.resultText');
  }
  if (/private static formatResult/.test(comp)) {
    bad.push('BatchSelectView 仍有私有 formatResult 文案副本');
  }
  if (/确定删除选中的/.test(comp)) {
    bad.push('BatchSelectView 仍有本地确认文案字面量副本');
  }
  if (!/BatchDeleteService\.CONFIRM_TEMPLATE/.test(local) || !/不可恢复/.test(svc)) {
    bad.push('本地区确认文案（服务单一来源）缺「不可恢复」（删除语义）');
  }
  if (!/仍留在.{0,4}书库/.test(remote)) {
    bad.push('服务端区确认文案缺「仍留在书库」（移出语义）');
  }
  if (!/权限不足|网络异常|接口异常/.test(svc)) {
    bad.push('失败原因未分权限/网络/接口三类');
  }
  if (!/BatchDeleteService\.deleteLocal\(/.test(local)) {
    bad.push('BookshelfPage 未接本地批量删除服务');
  }
  if (!/BatchDeleteService\.deleteShelf\(|this\.batchDelete\(/.test(remote)) {
    bad.push('ShelfPage 未接服务端批量删除服务');
  }
  if (!/BatchSelectView\(/.test(local) || !/BatchSelectView\(/.test(remote)) {
    bad.push('两页未统一走唯一多选组件 BatchSelectView');
  }
  if (!/Toggle\(\{\s*type:\s*ToggleType\.Checkbox/.test(comp)) {
    bad.push('多选勾选未用仓内既有 ToggleType.Checkbox 模式');
  }
  return bad;
}

/** 剥离 ArkTS 类型注解，让纯函数体能在 JS 里执行。 */
function stripTypes(src) {
  return src
    .replace(/: string\[\]/g, '')
    .replace(/: string/g, '')
    .replace(/: number/g, '')
    .replace(/: boolean/g, '')
    .replace(/: Object/g, '')
    .replace(/ as Object/g, '');
}

/** 抽取纯函数源码并执行（不 eval 整个类，避开 import/ArkTS 语法）。 */
function extractFn(src, name) {
  const start = src.indexOf(`static ${name}(`);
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

function runDynamic(svc, remote) {
  const out = [];
  const confirmBody = extractFn(svc, 'confirmText');
  if (!confirmBody) return ['缺 confirmText 可抽取实现'];
  // confirmText 只做模板占位替换，直接执行 UI 真正调用的那份实现
  const confirm = new Function('count', 'template', stripTypes(confirmBody));
  const localTpl = (svc.match(/const DEFAULT_CONFIRM_TEMPLATE: string = '([^']+)'/) ?? [])[1] ?? '';
  const remoteTpl = (remote.match(/confirmMessage: '([^']+)'/) ?? [])[1] ?? '';
  const c3 = confirm(3, localTpl);
  if (!c3.includes('3') || !c3.includes('不可恢复')) out.push(`confirmText(3) 本地区文案不合格：${c3}`);
  const cRemote = confirm(2, remoteTpl);
  if (!cRemote.includes('2') || !cRemote.includes('仍留在') || cRemote.includes('不可恢复')) {
    out.push(`confirmText(2) 服务端文案不合格：${cRemote}`);
  }

  const resultBody = extractFn(svc, 'resultText');
  if (!resultBody) { out.push('缺 resultText 可抽取实现'); return out; }
  const result = new Function('result', stripTypes(resultBody));
  const r = result({ successCount: 2, failCount: 1, verified: true, stillPresent: [],
    failed: [{ title: '书A', reason: '网络异常' }] });
  if (!r.includes('成功 2') || !r.includes('失败 1') || !r.includes('书A') || !r.includes('网络异常')) {
    out.push(`resultText 未分成功/失败与原因：${r}`);
  }
  const rUnverified = result({ successCount: 0, failCount: 0, verified: false, stillPresent: [], failed: [] });
  if (!rUnverified.includes('读回')) out.push(`resultText 未提示读回校验未完成：${rUnverified}`);

  const classifyBody = extractFn(svc, 'classify');
  if (!classifyBody) { out.push('缺 classify 可抽取实现'); return out; }
  // classify 依赖 ErrorFormat.message，注入 stub；去掉类型注解
  const classifySrc = stripTypes(classifyBody);
  const classify = new Function('ErrorFormat', 'error', classifySrc);
  const EF = { message: (e) => (typeof e === 'string' ? e : String(e?.message ?? e)) };
  if (!classify(EF, '403 forbidden').includes('权限')) out.push('classify 未把 403 分类为权限');
  if (!classify(EF, 'network timeout').includes('网络')) out.push('classify 未把 timeout 分类为网络');
  if (!classify(EF, 'some odd error').includes('接口')) out.push('classify 未把未知错误分类为接口');
  return out;
}

if (SELFTEST) {
  const okSvc = read(SVC), okComp = read(COMP), okLocal = read(LOCAL), okRemote = read(REMOTE);
  let fails = 0;
  const fixtures = [
    { name: '合规放行', s: okSvc, c: okComp, l: okLocal, r: okRemote, expect: 0 },
    { name: '服务端误用 deleteBook 删库',
      s: okSvc.replace(/getShelf\(\)/, 'deleteBook(id)'), c: okComp, l: okLocal, r: okRemote, expect: 1 },
    { name: '缺回滚', s: okSvc.replace(/saveDownloads\(original\)/, 'void 0'),
      c: okComp, l: okLocal, r: okRemote, expect: 1 },
    { name: '本地页未接服务', s: okSvc, c: okComp,
      l: okLocal.replace(/BatchDeleteService\.deleteLocal\([^)]*\)/, 'noop()'), r: okRemote, expect: 1 },
    { name: '勾选框被换掉', s: okSvc,
      c: okComp.replace(/ToggleType\.Checkbox/, 'ToggleType.Switch'), l: okLocal, r: okRemote, expect: 1 },
    { name: 'UI 结果文案退回私有副本', s: okSvc,
      c: okComp.replace(/BatchDeleteService\.resultText\(result\)/, 'BatchSelectView.formatResult(result)'),
      l: okLocal, r: okRemote, expect: 1 },
  ];
  for (const f of fixtures) {
    const got = checkStatic(f.s, f.c, f.l, f.r).length;
    const ok = got >= f.expect;
    if (!ok) fails++;
    console.log(`${ok ? 'PASS' : 'FAIL'}  ${f.name}（命中 ${got}，期望≥${f.expect}）`);
  }
  const dyn = runDynamic(okSvc, okRemote);
  for (const d of dyn) { fails++; console.log(`FAIL  动态：${d}`); }
  if (dyn.length === 0) console.log('PASS  动态纯函数断言（确认文案/结果分类/失败三分类）');
  console.log(fails === 0 ? `批量删除门禁 selftest 通过（静态 ${fixtures.length} 项 + 动态）`
    : `批量删除门禁 selftest 失败 ${fails} 个`);
  process.exit(fails === 0 ? 0 : 1);
}

const bad = [...checkStatic(read(SVC), read(COMP), read(LOCAL), read(REMOTE)),
  ...runDynamic(read(SVC), read(REMOTE))];
console.log(`批量删除门禁：违规 ${bad.length} 处`);
for (const b of bad) console.log(`  ${b}`);
if (bad.length > 0 && GATE) process.exit(1);
