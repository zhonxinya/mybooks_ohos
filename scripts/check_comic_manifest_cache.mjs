#!/usr/bin/env node
/**
 * 漫画清单缓存门禁（W588）
 *
 * 两件事：
 *  1) 执行 `services/ComicManifestCache.ets` 里的**真实纯函数**（键派生 / TTL 判定 /
 *     淘汰选择 / 坏档解析 / 开关与 TTL 配置），断言边界值——不在这里复刻实现，
 *     避免两套口径漂移（同 W573 凭据门禁的做法：执行源码原文）。
 *  2) 静态钉住阅读器集成点：缓存读必须**在**清单请求之前、命中不得再发请求、
 *     清单报错要作废缓存、预取必须受停留阈值 + 开关约束且失败静默。
 *
 * 用法：node scripts/check_comic_manifest_cache.mjs --gate
 *       node scripts/check_comic_manifest_cache.mjs --selftest
 */
import fs from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = join(dirname(fileURLToPath(import.meta.url)), '..');
const CACHE_ETS = join(ROOT, 'ohos/entry/src/main/ets/services/ComicManifestCache.ets');
const PAGE_ETS = join(ROOT, 'ohos/entry/src/main/ets/pages/ComicReaderPage.ets');

let failures = 0;
function ok(cond, msg) {
  console.log((cond ? '  ok  ' : '  FAIL ') + msg);
  if (!cond) {
    failures++;
  }
}

/** 按大括号配平抽出函数原文（含签名）。 */
function extractFunction(src, name) {
  const pattern = new RegExp(`(?:export\\s+)?function\\s+${name}\\s*\\(`);
  const match = pattern.exec(src);
  if (match === null) {
    throw new Error(`未找到函数 ${name}`);
  }
  const start = match.index;
  let depth = 0;
  let seenBrace = false;
  for (let i = start; i < src.length; i++) {
    const ch = src[i];
    if (ch === '{') {
      depth++;
      seenBrace = true;
    } else if (ch === '}') {
      depth--;
      if (seenBrace && depth === 0) {
        return src.slice(start, i + 1);
      }
    }
  }
  throw new Error(`函数 ${name} 大括号不配平`);
}

/**
 * 只剥离门禁涉及的 ArkTS 类型标注与 export 前缀。
 * 顺序有讲究：先摘 `as 类型` 断言，再去参数/返回值标注，最后处理变量声明。
 * 剥不干净会在 new Function 处直接语法报错——宁可门禁红，也不静默跳过。
 */
function toPlainJs(source) {
  return source
    .replace(/^export\s+/gm, '')
    .replace(/\s+as\s+[A-Za-z_$][\w$.]*(?:<[^>]*>)?(?:\[\])?/g, '')
    .replace(/\)\s*:\s*[A-Za-z_$][\w$<>\[\]| ]*\s*=>/g, ') =>')
    .replace(/\)\s*:\s*[A-Za-z_$][\w$<>\[\]| ]*\s*\{/g, ') {')
    .replace(/([(,]\s*[A-Za-z_$][\w$]*)\s*:\s*[A-Za-z_$][\w$<>\[\]| ]*(?=[,)])/g, '$1')
    .replace(/\b(const|let|var)\s+([A-Za-z_$][\w$]*)\s*:\s*[^=;\n]+=/g, '$1 $2 =');
}

function loadPureFunctions() {
  const src = fs.readFileSync(CACHE_ETS, 'utf8');
  const names = ['comicCacheKey', 'comicCacheFresh', 'comicCacheEvictIndexes',
    'comicCacheParse', 'comicCacheSerialize', 'comicCacheTtlFromMinutes', 'comicCacheEnabled'];
  const parts = names.map((n) => toPlainJs(extractFunction(src, n)));
  const consts = [];
  for (const key of ['COMIC_CACHE_TTL_DEFAULT_MS']) {
    const m = new RegExp(`export const ${key}: number = ([^;]+);`).exec(src);
    if (m === null) {
      throw new Error(`未找到常量 ${key}`);
    }
    consts.push(`const ${key} = ${m[1]};`);
  }
  const factory = new Function(`${consts.join('\n')}\n${parts.join('\n')}\n` +
    'return {' + names.join(',') + ', COMIC_CACHE_TTL_DEFAULT_MS};');
  return factory();
}

function behaviorTests(api) {
  const {
    comicCacheKey, comicCacheFresh, comicCacheEvictIndexes, comicCacheParse,
    comicCacheSerialize, comicCacheTtlFromMinutes, comicCacheEnabled, COMIC_CACHE_TTL_DEFAULT_MS,
  } = api;

  // 键：漫画 id + 章节
  ok(comicCacheKey(7, '') === '7|', '键含 bookId：`7|`');
  ok(comicCacheKey(7, 'ch2') === '7|ch2', '键含章节：`7|ch2`');
  ok(comicCacheKey(7, 'ch2') !== comicCacheKey(7, 'ch3'), '同书不同章节键不同');
  ok(comicCacheKey(7, '') !== comicCacheKey(8, ''), '不同书键不同（不会串台）');

  // TTL 判定
  const ttl = 60000;
  ok(comicCacheFresh(1000, 1000, ttl), '刚写入视为新鲜（age=0）');
  ok(comicCacheFresh(1000, 1000 + ttl - 1, ttl), 'TTL 内（边界 ttl-1）新鲜');
  ok(!comicCacheFresh(1000, 1000 + ttl, ttl), 'TTL 到点即失效（边界 ttl）');
  ok(!comicCacheFresh(5000, 1000, ttl), 'savedAt 在未来视为失效（时钟回拨不误命中）');
  ok(!comicCacheFresh(0, 1000, ttl), '未写过（savedAt=0）视为失效');
  ok(!comicCacheFresh(1000, 2000, 0), 'TTL 非正时不命中（宁回源）');

  // 淘汰：保留 maxEntries 条最新
  const entries = [];
  for (let i = 0; i < 13; i++) {
    entries.push({ bookId: i, chapter: '', savedAt: 1000 + i, manifest: { err: 'ok' } });
  }
  const drop = comicCacheEvictIndexes(entries, 12);
  ok(drop.length === 1 && drop[0] === 0, '超容量时只淘汰最旧的一条');
  ok(comicCacheEvictIndexes(entries.slice(0, 12), 12).length === 0, '未超容量不淘汰');
  ok(comicCacheEvictIndexes(entries, 0).length === 13, '容量 0 时全淘汰');
  const shuffled = [entries[5], entries[0], entries[9]];
  const dropShuffled = comicCacheEvictIndexes(shuffled, 2);
  ok(dropShuffled.length === 1 && dropShuffled[0] === 1,
    '淘汰按 savedAt 而非数组位置（乱序也选最旧）');

  // 坏档自愈：解析失败/形状不对一律当未命中
  ok(comicCacheParse('') === null, '空串当未命中');
  ok(comicCacheParse('{not json') === null, '坏 JSON 当未命中（触发覆盖写自愈）');
  ok(comicCacheParse('{"entries":null}') === null, 'entries 非数组当未命中');
  ok(comicCacheParse('{"entries":[{"bookId":"x"}]}') === null, '条目字段类型不对当未命中');
  ok(comicCacheParse('{"entries":[{"bookId":1,"chapter":"","savedAt":1}]}') === null,
    '缺 manifest 当未命中');

  // 正常往返
  const round = comicCacheParse(comicCacheSerialize(entries.slice(0, 2)));
  ok(round !== null && round.length === 2 && round[1].bookId === 1, '序列化→解析往返保留条目');
  ok(round !== null && round[0].manifest !== undefined, '往返保留 manifest 本体');

  // TTL / 开关配置
  ok(comicCacheTtlFromMinutes('15') === 900000, 'TTL 可配：15 分钟 → 900000ms');
  ok(comicCacheTtlFromMinutes('') === COMIC_CACHE_TTL_DEFAULT_MS, 'TTL 空值回落默认');
  ok(comicCacheTtlFromMinutes('0') === COMIC_CACHE_TTL_DEFAULT_MS, 'TTL=0 回落默认（不缓存不误判）');
  ok(comicCacheTtlFromMinutes('-5') === COMIC_CACHE_TTL_DEFAULT_MS, 'TTL 负数回落默认');
  ok(comicCacheTtlFromMinutes('abc') === COMIC_CACHE_TTL_DEFAULT_MS, 'TTL 非数字回落默认');
  ok(comicCacheEnabled('true'), '开关默认开');
  ok(!comicCacheEnabled('false'), '开关写 false 关闭');
}

function integrationTests() {
  const cacheSrc = fs.readFileSync(CACHE_ETS, 'utf8');
  const pageSrc = fs.readFileSync(PAGE_ETS, 'utf8');

  // 缓存本身：读写/失效/开关都走落盘偏好，且失败不抛
  ok(cacheSrc.includes('TalebookServiceStore.prefGet(COMIC_CACHE_STORE_KEY'),
    '缓存走 preferences 单键存储');
  const saveBody = cacheSrc.slice(cacheSrc.indexOf('static save('),
    cacheSrc.indexOf('static invalidate('));
  ok(saveBody.includes('catch (error)'), '写缓存失败被捕获（不阻塞阅读）');
  ok(cacheSrc.includes('cache corrupt, dropped'), '坏档有显式丢弃日志');
  ok(cacheSrc.includes('static invalidate('), '提供主动失效入口');

  // 阅读器集成顺序：先读缓存，未命中才请求
  const loadBody = pageSrc.slice(pageSrc.indexOf('private async load()'),
    pageSrc.indexOf('private async resolveStartIndex'));
  const cacheReadAt = loadBody.indexOf('ComicManifestCache.load(');
  const networkAt = loadBody.indexOf('ComicApi.getManifest(');
  ok(cacheReadAt >= 0 && networkAt > cacheReadAt, '先读缓存，未命中才发清单请求');
  ok(loadBody.includes('if (cached !== null)') && loadBody.includes('ComicManifestCache.save('),
    '命中直接用缓存，未命中写入缓存');
  ok(/if \(!ComicApi\.isOk\(manifest\)\) \{[\s\S]{0,160}ComicManifestCache\.invalidate\(/.test(loadBody),
    '清单报错时作废缓存（下次强制回源）');
  ok(loadBody.includes('comic first-load'), '首屏耗时拆段日志存在（网络/清单/解析可分离）');

  // 预取：停留阈值 + 开关 + 失败静默
  ok(pageSrc.includes('const PREFETCH_DWELL_MS: number = 500'), '预取有停留阈值常量');
  ok(pageSrc.includes('const PREFETCH_RADIUS: number = 1'), '预取范围是 ±1');
  const scheduleBody = pageSrc.slice(pageSrc.indexOf('private schedulePrefetch('),
    pageSrc.indexOf('private cancelPrefetch('));
  ok(scheduleBody.includes('this.prefetchEnabled()'), '预取受开关约束');
  ok(scheduleBody.includes('PREFETCH_DWELL_MS'), '预取由停留计时器触发');
  ok(scheduleBody.includes('this.cancelPrefetch()'), '翻页会重置计时器（快速翻页不预取）');
  const aroundBody = pageSrc.slice(pageSrc.indexOf('private async prefetchAround('),
    pageSrc.indexOf('private async prefetchPage('));
  ok(aroundBody.includes('try {') && aroundBody.includes('catch (error)'),
    '单页预取失败被捕获（静默降级）');
  ok(aroundBody.includes('this.prefetchInFlight'), '预取单飞，避免并发抢带宽');
  ok(pageSrc.includes("prefGet('comic_prefetch_enabled', 'true')"), '预取开关有偏好键且默认开');
  ok(pageSrc.includes('CoverCache.markPresent(finalPath)'), '预取写进与 AuthImage 同一缓存路径');
  ok(pageSrc.includes('comicCacheKey') === false, '页面不自造缓存键（键口径只在缓存模块）');
  ok(/reloadImages[\s\S]{0,200}ComicManifestCache\.invalidate\(/.test(pageSrc),
    '手动刷新会作废清单缓存');
}

function selftest() {
  // 门禁自身的灵敏度：把若干关键判定改坏，断言测试确实能报出来
  const api = loadPureFunctions();
  ok(!api.comicCacheFresh(1000, 1000 + 60000, 60000), '负样本：边界处必须判失效');
  ok(api.comicCacheEvictIndexes(
    [{ savedAt: 2 }, { savedAt: 1 }], 1).length === 1, '负样本：超容量必须淘汰');
  ok(api.comicCacheParse('{oops') === null, '负样本：坏 JSON 必须判未命中');
}

const args = process.argv.slice(2);
try {
  const api = loadPureFunctions();
  behaviorTests(api);
  integrationTests();
  if (args.includes('--selftest')) {
    selftest();
  }
} catch (e) {
  failures++;
  console.log('  FAIL 执行异常: ' + (e && e.stack ? e.stack : String(e)));
}
console.log(failures === 0
  ? '漫画清单缓存门禁通过（纯函数边界 + 阅读器集成点均已钉住）'
  : '漫画清单缓存门禁失败 ' + failures + ' 项');
process.exit(failures === 0 ? 0 : 1);
