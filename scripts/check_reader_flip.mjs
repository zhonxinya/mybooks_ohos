#!/usr/bin/env node
/**
 * 阅读器翻页手势门禁（W851）。
 *
 * 三个真实坑，任何一个回归都只有上板试手感才看得出来：
 *  1. **阈值写死**：位移比例 / 甩动速度硬编码在 ReaderView 里，用户改不了手感，
 *     面板里也就没有可持久化的设置（`PAGE_TURN_RATIO = 0.25` 那种形态）。
 *  2. **动画期点击被丢**：抬手动画还没跑完时的点击直接 `return`，快速连翻就掉页；
 *     正确形态是排一格（只留最近一次意图），动画结束后补执行。
 *  3. **边界静默**：书首/书末只回弹，用户分不清「拖得不够」与「已经到头」，
 *     必须在结算处给节流后的明确提示。
 *
 * 判据分两层：
 *  - 静态：ReaderView 必须调用 `ReaderFlipTuning.shouldTurn`、不得再出现硬编码阈值常量、
 *    必须带补点排队与边界提示；
 *  - 动态：抽 `ReaderFlipTuning` 的真实方法体执行，验证「拖够翻 / 拖不够不翻 /
 *    反向甩不翻 / 坏值回落默认 / 边界文案」——不写复刻实现。
 *
 * 用法：node scripts/check_reader_flip.mjs --gate     // 违规 exit 1
 *       node scripts/check_reader_flip.mjs --selftest // 正负夹具证明灵敏度
 */
import { readFileSync } from 'node:fs';
import { join } from 'node:path';

const args = process.argv.slice(2);
const GATE = args.includes('--gate');
const SELFTEST = args.includes('--selftest');
const ROOT = args.find((a) => !a.startsWith('--')) ?? new URL('..', import.meta.url).pathname;
const READER = join(ROOT, 'ohos/feature/reader/src/main/ets/ui/ReaderView.ets');
const TUNING = join(ROOT, 'ohos/feature/reader/src/main/ets/model/ReaderFlipTuning.ets');

/** 抽 `{...}` 方法体（大括号配平）。 */
function extractBody(src, sig) {
  const i = src.indexOf(sig);
  if (i < 0) {
    throw new Error('未找到签名: ' + sig);
  }
  let depth = 0;
  let started = false;
  for (let j = i; j < src.length; j++) {
    if (src[j] === '{') {
      depth++;
      started = true;
    } else if (src[j] === '}') {
      depth--;
      if (started && depth === 0) {
        const m = src.slice(i, j + 1);
        return m.slice(m.indexOf('{') + 1, m.lastIndexOf('}'));
      }
    }
  }
  throw new Error('大括号不配平: ' + sig);
}

/** 去掉 ArkTS 的简单类型标注（本文件只有 number/string/boolean/void）。 */
function stripTypes(src) {
  return src.replace(/(\w+):\s*(number|string|boolean|void)\b/g, '$1');
}

/** 读 `const NAME: number = 0.25;` 这类常量。 */
function readConst(src, name) {
  const m = src.match(new RegExp(`const ${name}: number = ([-\\d.]+);`));
  if (!m) {
    throw new Error('未找到常量: ' + name);
  }
  return Number(m[1]);
}

const CONST_NAMES = ['FLIP_RATIO_MIN', 'FLIP_RATIO_MAX', 'FLIP_RATIO_DEFAULT',
  'FLING_MIN_VP', 'FLING_MAX_VP', 'FLING_DEFAULT_VP'];

/** 用真实方法体构造纯函数（注入常量与类自身）。 */
function loadTuning(src) {
  const constants = {};
  for (const name of CONST_NAMES) {
    constants[name] = readConst(src, name);
  }
  const clampBody = extractBody(src, 'function clamp(');
  const clamp = (value, min, max) => new Function('value', 'min', 'max',
    'return (function(){ ' + stripTypes(clampBody) + ' });')(value, min, max)();
  const api = {};
  const bind = (sig, paramNames) => {
    const body = extractBody(src, sig);
    return (...values) => new Function('ReaderFlipTuning', 'clamp', ...paramNames, ...CONST_NAMES,
      'return (function(){ ' + stripTypes(body) + ' });')(
      api, clamp, ...values, ...CONST_NAMES.map((n) => constants[n]))();
  };
  api.normalizeRatio = bind('static normalizeRatio(', ['value']);
  api.normalizeFling = bind('static normalizeFling(', ['value']);
  api.shouldTurn = bind('static shouldTurn(', ['dragVp', 'velocityVp', 'dir', 'widthVp', 'ratio', 'flingVp']);
  api.boundaryHint = bind('static boundaryHint(', ['dir']);
  return { api, constants };
}

/** 动态断言：返回失败文案数组。 */
function checkTuning(src, constants) {
  const { api } = loadTuning(src);
  const bad = [];
  const eq = (desc, got, want) => {
    if (got !== want) {
      bad.push(`${desc}：期望 ${want}，实得 ${got}`);
    }
  };
  // 阈值归一化：夹紧区间、坏值回落默认
  eq('normalizeRatio 下界', api.normalizeRatio(-1), constants.FLIP_RATIO_MIN);
  eq('normalizeRatio 上界', api.normalizeRatio(9), constants.FLIP_RATIO_MAX);
  eq('normalizeRatio NaN 回落默认', api.normalizeRatio(NaN), constants.FLIP_RATIO_DEFAULT);
  eq('normalizeFling 下界', api.normalizeFling(1), constants.FLING_MIN_VP);
  eq('normalizeFling 上界', api.normalizeFling(99999), constants.FLING_MAX_VP);
  eq('normalizeFling NaN 回落默认', api.normalizeFling(NaN), constants.FLING_DEFAULT_VP);
  // 结算判据：屏宽 400vp、阈值 25%（=100vp）、甩动阈值 400vp/s
  const W = 400;
  const R = constants.FLIP_RATIO_DEFAULT;
  const V = constants.FLING_DEFAULT_VP;
  eq('拖得不够不翻（40vp < 100vp）', api.shouldTurn(-40, 0, 1, W, R, V), false);
  eq('拖够就翻（120vp ≥ 100vp）', api.shouldTurn(-120, 0, 1, W, R, V), true);
  eq('位移不够但甩得快也翻', api.shouldTurn(-30, -V - 1, 1, W, R, V), true);
  eq('反向甩不翻', api.shouldTurn(-30, V + 1, 1, W, R, V), false);
  eq('上一页方向拖反了不翻', api.shouldTurn(-120, 0, -1, W, R, V), false);
  eq('上一页方向拖对了就翻', api.shouldTurn(120, 0, -1, W, R, V), true);
  eq('未拖动不翻', api.shouldTurn(0, 0, 0, W, R, V), false);
  eq('宽度为 0 不翻', api.shouldTurn(-120, 0, 1, 0, R, V), false);
  eq('严格阈值 45%：150vp 不够', api.shouldTurn(-150, 0, 1, W, 0.45, V), false);
  eq('宽松阈值 15%：70vp 就翻', api.shouldTurn(-70, 0, 1, W, 0.15, V), true);
  // 边界文案
  eq('末页文案', api.boundaryHint(1), '已经是最后一页');
  eq('首页文案', api.boundaryHint(-1), '已经是第一页');
  eq('方向不明不提示', api.boundaryHint(0), '');
  return bad;
}

/** 静态断言：ReaderView 的形态。返回失败文案数组。 */
function checkReader(src) {
  const bad = [];
  if (!src.includes('ReaderFlipTuning.shouldTurn(')) {
    bad.push('endPageDrag 未走 ReaderFlipTuning.shouldTurn：阈值可能仍是硬编码');
  }
  if (/PAGE_TURN_RATIO|FLING_VELOCITY_VP/.test(src)) {
    bad.push('ReaderView 仍有硬编码阈值常量（PAGE_TURN_RATIO / FLING_VELOCITY_VP）');
  }
  const animatedAt = src.indexOf('private turnPageAnimated(');
  const turningAt = animatedAt < 0 ? -1 : src.indexOf('if (this.turning) {', animatedAt);
  const turningBlock = turningAt < 0 ? '' : src.slice(turningAt, src.indexOf('}', turningAt));
  if (!turningBlock.includes('queuedTapDelta = delta')) {
    bad.push('turnPageAnimated 在动画期间直接丢弃点击（if (this.turning) 里没有 queuedTapDelta 补点）');
  }
  if (!/const queued: number = this\.queuedTapDelta/.test(src)) {
    bad.push('animateTurn 结束回调未消费 queuedTapDelta（补点排队没有落地）');
  }
  const hintCalls = (src.match(/this\.showBoundaryHint\(/g) ?? []).length;
  if (hintCalls < 3) {
    bad.push(`边界提示只在 ${hintCalls} 处接入（点按/拖拽/滚动到书末至少要 3 处）`);
  }
  // 打开阅读器时必须从宿传 settings 恢复两个阈值，否则重进就丢偏好（实测踩过）
  const appearAt = src.indexOf('aboutToAppear()');
  const appearBlock = appearAt < 0 ? '' : src.slice(appearAt, src.indexOf('aboutToDisappear()', appearAt));
  if (!/this\.flipTurnRatio = ReaderFlipTuning\.normalizeRatio\(/.test(appearBlock) ||
      !/this\.flingVelocity = ReaderFlipTuning\.normalizeFling\(/.test(appearBlock)) {
    bad.push('aboutToAppear 未从 settings 恢复 flipTurnRatio/flingVelocity：重进阅读器偏好会丢失');
  }
  return bad;
}

if (SELFTEST) {
  const readerSrc = readFileSync(READER, 'utf8');
  const tuningSrc = readFileSync(TUNING, 'utf8');
  const constants = {};
  for (const name of CONST_NAMES) {
    constants[name] = readConst(tuningSrc, name);
  }
  let fails = 0;
  // 负向 1：硬编码阈值 + 动画期点击直接丢
  const badReader = readerSrc
    .replace('ReaderFlipTuning.shouldTurn(', 'legacyTurn(')
    .replace(/if \(this\.turning\) \{\n      \/\/ 动画还没跑完[\s\S]*?\n    \}/,
      'if (this.turning) {\n      return;\n    }')
    + '\nconst PAGE_TURN_RATIO: number = 0.25;\n';
  if (checkReader(badReader).length < 3) {
    fails++;
    console.log('  [FAIL] 负向夹具（硬编码阈值 + 丢点击）未命中');
  }
  // 正向：真实文件
  const realBad = checkReader(readerSrc);
  if (realBad.length !== 0) {
    fails++;
    console.log('  [FAIL] 真实 ReaderView 静态检查未通过：' + realBad.join('；'));
  }
  // 负向 2：结算判据忽略甩动速度
  const badTuning = tuningSrc.replace(
    /return Math\.abs\(velocityVp\) >= ReaderFlipTuning\.normalizeFling\(flingVp\) && velocityVp \* dir < 0;/,
    'return false;');
  const tuningBad = badTuning === tuningSrc ? ['负向夹具替换失败'] : checkTuning(badTuning, constants);
  if (tuningBad.length === 0) {
    fails++;
    console.log('  [FAIL] 负向夹具（忽略甩动速度）未命中');
  }
  console.log(fails === 0 ? '翻页手势门禁 selftest 通过（静态 2 项 + 动态 17 项）'
    : `翻页手势门禁 selftest 失败 ${fails} 项`);
  process.exit(fails === 0 ? 0 : 1);
}

const readerSrc = readFileSync(READER, 'utf8');
const tuningSrc = readFileSync(TUNING, 'utf8');
const constants = {};
for (const name of CONST_NAMES) {
  constants[name] = readConst(tuningSrc, name);
}
const bad = [...checkReader(readerSrc), ...checkTuning(tuningSrc, constants)];
console.log(`翻页手势门禁：违规 ${bad.length} 处`);
for (const b of bad) {
  console.log('  ' + b);
}
if (bad.length > 0 && GATE) {
  console.error('错误：翻页阈值必须可配（ReaderFlipTuning）、动画期点击必须排队、到边界必须给明确提示。');
  process.exit(1);
}
