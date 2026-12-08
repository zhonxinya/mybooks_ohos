#!/usr/bin/env node
/**
 * 书架两区不混淆门禁（历史故障：用户看到「0 本」以为书架空了）——
 * W337 定性：本仓「书架」有两套且**刻意不合并**（用户已否决并页）：
 *   A. pages/BookshelfPage.ets「书架」= 本地下载/导入 + 本地阅读历史，计数口径
 *      displayRecords.length（有声书页签用 audioItems.length），从不请求 /api/shelf；
 *   B. pages/ShelfPage.ets「我的书架」= 服务端 /api/shelf，计数口径 total，
 *      首屏整架拉回后本地分页。
 * 两页口径一旦互相串（本地页接了服务端架、服务端页改读本地下载表），用户看到的
 * 本数就会与实际书架不符——这类串源在设备上只表现为「数字不对」，没有异常日志。
 * 空态还必须指路另一页（「书库」字样），否则 0 本时的歧义原样回归。
 *
 * 用法：node scripts/check_shelf_zones.mjs --gate    // 违规 exit 1
 *       node scripts/check_shelf_zones.mjs --selftest // 反向夹具证明灵敏度
 */
import { readFileSync } from 'node:fs';
import { join } from 'node:path';

const args = process.argv.slice(2);
const GATE = args.includes('--gate');
const SELFTEST = args.includes('--selftest');
const ROOT = args.find((a) => !a.startsWith('--')) ?? new URL('..', import.meta.url).pathname;
const PAGES = join(ROOT, 'ohos/entry/src/main/ets/pages');

/** 口径校验（纯函数，selftest 用同一份判据喂反向夹具）。返回违规文案数组。 */
export function checkZones(bookshelf, shelf) {
  const bad = [];
  // A 本地书架：计数取本地记录，且不得自己接服务端架
  if (!/displayRecords\.length\}\s*本/.test(bookshelf)) {
    bad.push('BookshelfPage 计数未取 displayRecords.length（本地下载记录口径丢失）');
  }
  if (bookshelf.includes('/api/shelf')) {
    bad.push('BookshelfPage 直接请求 /api/shelf：本地书架与服务端书架混源');
  }
  if (!bookshelf.includes('书库')) {
    bad.push('BookshelfPage 空态未指路服务端书库（「0 本」歧义回归）');
  }
  // B 服务端书架：计数取 total，且不得读本地下载表
  if (!/共 \$\{this\.total\} 本/.test(shelf)) {
    bad.push('ShelfPage 计数未取 this.total（服务端口径丢失）');
  }
  if (shelf.includes('getDownloads(')) {
    bad.push('ShelfPage 读取本地下载表：服务端书架与本地书架混源');
  }
  // C 文案消歧：两页计数不得都是裸「N 本」，至少一页带限定词
  if (!/共/.test(shelf) && !/本地/.test(bookshelf)) {
    bad.push('两页本数文案均无「共/本地」限定词：用户无法分辨本地书架与服务端书架');
  }
  return bad;
}

if (SELFTEST) {
  const bookshelfOk = "Text(`${this.displayRecords.length} 本`)\n" +
    "detail: '上传图书到服务器书库，或导入本地文件'";
  const shelfOk = "Text(this.total > 0 ? `共 ${this.total} 本` : '长按书籍可移出书架')";
  const fixtures = [
    { name: '合规双页放行', bookshelf: bookshelfOk, shelf: shelfOk, expect: 0 },
    { name: '本地页接服务端架', bookshelf: "fetch('/api/shelf')\nText(`${n} 本`)\n书库",
      shelf: shelfOk, expect: 2 },
    { name: '服务端页改读本地下载表', bookshelf: bookshelfOk,
      shelf: "getDownloads()\nText(`${this.total} 本`)", expect: 2 },
    { name: '两页裸「N 本」无消歧', bookshelf: "Text(`${this.displayRecords.length} 本`)\n书库",
      shelf: "Text(`${this.total} 本`)", expect: 2 },
    { name: '空态丢指路', bookshelf: "Text(`${this.displayRecords.length} 本`)",
      shelf: shelfOk, expect: 1 },
  ];
  let fails = 0;
  for (const f of fixtures) {
    const got = checkZones(f.bookshelf, f.shelf).length;
    const ok = got === f.expect;
    if (!ok) fails++;
    console.log(`${ok ? 'PASS' : 'FAIL'}  ${f.name}（命中 ${got}，期望 ${f.expect}）`);
  }
  console.log(fails === 0 ? `书架两区门禁 selftest 通过（${fixtures.length}/${fixtures.length}）`
    : `书架两区门禁 selftest 失败 ${fails} 个`);
  process.exit(fails === 0 ? 0 : 1);
}

const read = (name) => readFileSync(join(PAGES, `${name}.ets`), 'utf8');
const bad = checkZones(read('BookshelfPage'), read('ShelfPage'));
console.log(`书架两区不混淆门禁：命中 ${bad.length} 处`);
for (const b of bad) console.log(`  ${b}`);
if (bad.length > 0 && GATE) {
  console.error('错误：本地书架（BookshelfPage）与服务端书架（ShelfPage）口径必须各归各，' +
    '见 W337 定性——两页刻意不合并，靠文案与来源区分。');
  process.exit(1);
}
