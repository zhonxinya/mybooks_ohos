#!/usr/bin/env node
/**
 * 书架崩溃风险门禁（#1862 / W1725：C02 + C09）。
 *
 * C02：TalebookServiceStore 三 getter 裸 parse 必须兜底；ReadKitReader 两回调必须 catch；
 *      真红负例：截断 bookmarks.json 在原实现抛 SyntaxError，修后安全返回空数组且回调链不抛。
 * C09：CoverCache 淘汰集合排除在途下载路径；AuthImage 下载前登记、finally 释放。
 *
 * 用法：node scripts/check_crash_bookshelf.mjs --gate       # 违规 exit 1
 *       node scripts/check_crash_bookshelf.mjs --selftest   # 真红负例 + 正/负样本自证
 */
import { readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = join(dirname(fileURLToPath(import.meta.url)), '..');
const REL = {
  store: 'ohos/entry/src/main/ets/services/TalebookServiceStore.ets',
  reader: 'ohos/entry/src/main/ets/pages/ReadKitReader.ets',
  session: 'ohos/entry/src/main/ets/services/ReadKitSession.ets',
  cover: 'ohos/entry/src/main/ets/utils/CoverCache.ets',
  authImage: 'ohos/entry/src/main/ets/components/AuthImage.ets',
};
const TRUNCATED = '[{"bookId":"12","id":"1","title":"截断的中书名';

/** 按花括号配平抽取方法体，避开注释中的同名文本。 */
function bodyOf(src, header) {
  const idx = src.indexOf(header);
  if (idx < 0) return '';
  const start = src.indexOf('{', idx + header.length);
  if (start < 0) return '';
  let depth = 0;
  for (let i = start; i < src.length; i++) {
    if (src[i] === '{') depth++;
    if (src[i] === '}') {
      depth--;
      if (depth === 0) return src.slice(start + 1, i);
    }
  }
  return '';
}

/** 仅剥离夹具方法体里出现的 ArkTS 类型标注，保持执行逻辑原文。 */
function stripTypes(src) {
  return src
    .replace(/new Set<string>/g, 'new Set')
    .replace(/\s+as\s+(?:Record<string, Object>|DownloadRecord|ReadingHistoryItem)\[\]/g, '')
    .replace(/:\s*(?:Record<string, Object>|DownloadRecord\[\]|ReadingHistoryItem\[\]|CoverCacheEntry\[\]|CoverCacheEntry)/g, '')
    .replace(/\(a: CoverCacheEntry, b: CoverCacheEntry\)/g, '(a, b)');
}

/** 以真实方法体在内存桩上执行，warns 记录 hilog.warn（不吞错且不打印坏数据）。 */
function runGetter(body, raw, warns) {
  const entry = {
    getDownloads: () => raw,
    getReadingHistory: () => raw,
    getBookmarks: () => raw,
  };
  const store = { downloadsCache: null, historyCache: null };
  const hilog = { warn: (_domain, _tag, msg) => warns.push(String(msg)) };
  const fn = new Function('entry', 'hilog', 'TalebookServiceStore', 'TAG',
    `return (function(){${stripTypes(body)}})();`);
  return { value: fn(entry, hilog, store, 'TalebookServiceStore'), store };
}

/** 真红负例 + 修后动态夹具；失败抛错。 */
function runDynamic(files) {
  const warns = [];
  let redError = null;
  try {
    runGetter('return JSON.parse(entry.getBookmarks()) as Record<string, Object>[];', TRUNCATED, warns);
  } catch (error) {
    redError = error;
  }
  if (!(redError instanceof SyntaxError) || !/Unterminated string/.test(redError.message)) {
    throw new Error('真红负例未复现原 SyntaxError: ' + String(redError));
  }
  console.log('真红负例 REPRODUCED: ' + redError.name + ': ' + redError.message);

  const getters = [
    ['getBookmarks', 'static getBookmarks()'],
    ['getDownloads', 'static getDownloads()'],
    ['getReadingHistory', 'static getReadingHistory()'],
  ];
  for (const [name, header] of getters) {
    const body = bodyOf(files.store, header);
    const before = warns.length;
    const res = runGetter(body, TRUNCATED, warns);
    if (Array.isArray(res.value) === false || res.value.length !== 0) {
      throw new Error(name + ' 坏数据未返回空数组');
    }
    if (warns.length !== before + 1) {
      throw new Error(name + ' 未记录 hilog.warn（吞错）');
    }
    const ok = runGetter(body, '[]', warns);
    if (!Array.isArray(ok.value)) {
      throw new Error(name + ' 合法数据未正常解析');
    }
  }
  console.log('C02 动态夹具 PASS: 三 getter 截断数据→空数组 + warn，合法数据正常解析');

  const bmBody = bodyOf(files.store, 'static getBookmarks()');
  const sessionBody = bodyOf(files.session, 'static handleBookmarkAdded(');
  const saved = [];
  const TalebookService = {
    getBookmarks: () => runGetter(bmBody, TRUNCATED, warns).value,
    saveBookmarks: (records) => saved.push(records),
  };
  const hook = new Function('TalebookService', 'bookId', 'bookmark',
    `return (function(){${stripTypes(sessionBody)}})();`);
  hook(TalebookService, '12', { id: '1', title: 't', location: { resourceIndex: 0, domPos: 0 } });
  if (saved.length !== 1 || saved[0].length !== 1) {
    throw new Error('书签回调链在坏文件下未正常落盘新书签');
  }
  console.log('C02 回调链夹具 PASS: handleBookmarkAdded 在坏文件下不抛且补写新记录');

  const evictBody = bodyOf(files.cover, 'function evictCoverFiles(');
  const dir = '/cache';
  const makeFs = () => {
    const filesOnDisk = new Map([
      [`${dir}/0.img`, 100], [`${dir}/1.img`, 200], [`${dir}/2.img`, 300],
      [`${dir}/3.img`, 400], [`${dir}/4.img`, 500],
    ]);
    const fs = {
      accessSync: () => true,
      listFileSync: () => Array.from(filesOnDisk.keys()).map((k) => k.split('/').pop()),
      statSync: (p) => ({ mtime: filesOnDisk.get(p) }),
      unlinkSync: (p) => filesOnDisk.delete(p),
    };
    return { fs, filesOnDisk };
  };
  const runEvict = (body, inflight) => {
    const { fs, filesOnDisk } = makeFs();
    const fn = new Function('fs', 'dir', 'maxFiles', 'evictBatch', 'inflight',
      `return (function(){${stripTypes(body)}})();`);
    fn(fs, dir, 2, 5, inflight);
    return filesOnDisk;
  };
  const kept = runEvict(evictBody, [`${dir}/0.img`]);
  if (!kept.has(`${dir}/0.img`) || kept.size !== 1) {
    throw new Error('C09 在途文件被淘汰或淘汰失效: 剩余 ' + kept.size);
  }
  const unprotected = evictBody.replace(/if \(inflightSet\.has\([\s\S]*?\)\s*\{\s*continue;\s*\}\s*/, '');
  const red = runEvict(unprotected, [`${dir}/0.img`]);
  if (red.size !== 0) {
    throw new Error('C09 负例未复现：去掉排除逻辑后在途文件仍未被删');
  }
  console.log('C09 动态夹具 PASS: 在途文件排除淘汰；去掉排除逻辑即被删（真红）');
}

/** 纯检查函数：返回违规描述数组；空数组＝通过。 */
export function check(files) {
  const fails = [];
  for (const [name, header, cacheField] of [
    ['getBookmarks', 'static getBookmarks()', ''],
    ['getDownloads', 'static getDownloads()', 'downloadsCache'],
    ['getReadingHistory', 'static getReadingHistory()', 'historyCache'],
  ]) {
    const body = bodyOf(files.store, header);
    if (!body.includes('try') || !body.includes('catch') || !body.includes('return []') &&
        (cacheField.length === 0 || !body.includes(`${cacheField} = []`))) {
      fails.push(`${REL.store}: ${name} 缺少 try/catch 空数组兜底`);
    }
    if (!body.includes('hilog.warn')) {
      fails.push(`${REL.store}: ${name} 未记录坏 JSON 警告`);
    }
  }
  for (const [name, header, call] of [
    ['addBookmark', 'private addBookmark()', 'ReadKitSession.handleBookmarkAdded'],
    ['removeBookmark', 'private removeBookmark(', 'ReadKitSession.handleBookmarkRemoved'],
  ]) {
    const body = bodyOf(files.reader, header);
    const at = body.indexOf(call);
    if (at < 0 || !body.slice(Math.max(0, at - 200), at).includes('try') ||
        !body.slice(at, at + 300).includes('catch')) {
      fails.push(`${REL.reader}: ${name} 未对 ${call} 做 try/catch 兜底`);
    }
  }
  if (!bodyOf(files.session, 'static handleBookmarkAdded(').includes('TalebookService.getBookmarks()') ||
      !bodyOf(files.session, 'static handleBookmarkRemoved(').includes('TalebookService.getBookmarks()')) {
    fails.push(`${REL.session}: 书签链路仍应经 TalebookService.getBookmarks()`);
  }

  const cover = files.cover;
  const evict = bodyOf(cover, 'function evictCoverFiles(');
  const maybe = bodyOf(cover, 'static maybeEvict(');
  if (!cover.includes('inflightPaths: Set<string>') ||
      !cover.includes('static beginInflight(') || !cover.includes('static endInflight(') ||
      !evict.includes('inflightSet.has(') || !maybe.includes('Array.from(CoverCache.inflightPaths)')) {
    fails.push(`${REL.cover}: 淘汰集合未排除在途下载路径`);
  }
  const load = bodyOf(files.authImage, 'private async loadImage()');
  const begin = load.indexOf('CoverCache.beginInflight(destPath)');
  const fetch = load.indexOf('TalebookService.fetchImageCacheAsync(resolved, destPath)');
  const end = load.indexOf('CoverCache.endInflight(destPath)');
  if (!(begin >= 0 && begin < fetch && fetch < end) || !load.includes('finally')) {
    fails.push(`${REL.authImage}: 下载未在 try/finally 中登记/释放在途路径`);
  }
  return fails;
}

function readFiles() {
  const out = {};
  for (const [key, rel] of Object.entries(REL)) {
    out[key] = readFileSync(join(ROOT, rel), 'utf8');
  }
  return out;
}

if (process.argv.includes('--selftest')) {
  const base = readFiles();
  const oldStore = base.store
    .replace(/    try \{\n      TalebookServiceStore\.downloadsCache = JSON\.parse\([\s\S]*?\n    \}\n/,
      '    TalebookServiceStore.downloadsCache = JSON.parse(entry.getDownloads()) as DownloadRecord[];\n')
    .replace(/    try \{\n      TalebookServiceStore\.historyCache = JSON\.parse\([\s\S]*?\n    \}\n/,
      '    TalebookServiceStore.historyCache = JSON.parse(entry.getReadingHistory()) as ReadingHistoryItem[];\n')
    .replace(/    try \{\n      return JSON\.parse\(entry\.getBookmarks\(\)\)[\s\S]*?\n    \}\n/,
      '    return JSON.parse(entry.getBookmarks()) as Record<string, Object>[];\n');
  const oldReader = base.reader
    .replace(/    try \{\n      ReadKitSession\.handleBookmarkAdded[\s\S]*?\n    \} catch \(_error\) \{\n      this\.getUIContext\(\)\.getPromptAction\(\)\.showToast\(\{ message: '书签保存失败' \}\);\n    \}\n/,
      "    ReadKitSession.handleBookmarkAdded(this.bookId, bookmark);\n    this.getUIContext().getPromptAction().showToast({ message: '已添加书签' });\n")
    .replace(/    try \{\n      ReadKitSession\.handleBookmarkRemoved[\s\S]*?\n    \} catch \(_error\) \{\n      this\.getUIContext\(\)\.getPromptAction\(\)\.showToast\(\{ message: '书签删除失败' \}\);\n    \}\n/,
      '    ReadKitSession.handleBookmarkRemoved(this.bookId, bookmark.id);\n');
  const oldCover = base.cover.replace(/      \/\/ #1862 C09[\s\S]*?continue;\n      \}\n/, '');
  const oldAuth = base.authImage.replace('CoverCache.beginInflight(destPath);\n', '');
  const cases = [
    { name: '合规放行', files: base, expect: 0 },
    { name: 'C02 三 getter 回退裸 parse', files: { ...base, store: oldStore }, expect: 6 },
    { name: 'C02 addBookmark 无 catch', files: { ...base, reader: oldReader }, expect: 2 },
    { name: 'C09 淘汰不排除在途', files: { ...base, cover: oldCover }, expect: 1 },
    { name: 'C09 下载未登记在途', files: { ...base, authImage: oldAuth }, expect: 1 },
  ];
  let fails = 0;
  for (const c of cases) {
    const got = check(c.files).length;
    if (got < c.expect) {
      fails++;
      console.log(`  [FAIL] ${c.name}：期望≥${c.expect} 项，实得 ${got}`);
    }
  }
  if (fails === 0) {
    runDynamic(base);
    console.log(`书架崩溃门禁 selftest 通过（${cases.length}/${cases.length} + 动态夹具）`);
    process.exit(0);
  }
  console.log(`书架崩溃门禁 selftest 失败 ${fails} 项`);
  process.exit(1);
}

const fails = check(readFiles());
if (fails.length > 0) {
  console.error(fails.join('\n'));
  process.exit(1);
}
console.log('书架崩溃门禁通过（C02 + C09 静态断言）');
