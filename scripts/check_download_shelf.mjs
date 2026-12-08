#!/usr/bin/env node
/**
 * 下载与上架分离门禁（#476 + #477）：离线静态自检，无需设备。
 *
 * 下载完成后客户端不得自动把书加进「本地书架」、也不得把云端成品拉回本地落盘：
 * - sonovel：/book-fetch 云端执行，成品留服务器 downloads，talebook inotify 入库；
 * - talebook：书本就在服务端书库，上架走显式入口。
 * 本地书架分区与既有记录保留，只读 getDownloads() 仍可用。
 *
 * 验收点（任一失败 exit 1）：
 *   1. 下载完成 → 本地书架不新增记录（DownloadTaskService 零 upsertDownloadRecord）
 *   2. 不写本地文件（零 fetchLocalBookBytes / writeBytes / pullSonovelToLocal）
 *   3. 任务状态与云端入库提示正常（"云端书库已入库" + "未自动加入本地书架" 日志）
 *   4. 既有本地记录仍可读（BookshelfPage 仍读 getDownloads()）
 *   5. 显式上架入口仍在（ShelfApi shelf POST + BookDetailPage toggleFavorite）
 *
 * 用法：node scripts/check_download_shelf.mjs --gate       # 违规 exit 1
 *       node scripts/check_download_shelf.mjs --selftest   # 内嵌正/负样例自证灵敏度
 *       node scripts/check_download_shelf.mjs              # 只报告
 */
import { readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = join(dirname(fileURLToPath(import.meta.url)), '..');
const REL = {
  task: 'ohos/entry/src/main/ets/services/DownloadTaskService.ets',
  shelfPage: 'ohos/entry/src/main/ets/pages/BookshelfPage.ets',
  shelfApi: 'ohos/entry/src/main/ets/services/ShelfApi.ets',
  detail: 'ohos/entry/src/main/ets/pages/BookDetailPage.ets',
};

/** 返回违规描述数组；空数组＝通过。 */
function check(files) {
  const fails = [];
  const task = files.task ?? '';
  const forbidden = ['upsertDownloadRecord', 'fetchLocalBookBytes', 'writeBytes', 'pullSonovelToLocal'];
  for (const symbol of forbidden) {
    if (task.includes(symbol)) {
      fails.push(`${REL.task}: 仍含 ${symbol}（下载完成不应自动进本地书架/落盘）`);
    }
  }
  const required = [
    ['云端书库已入库', task, REL.task, 'sonovel 完成态提示缺失'],
    ['未自动加入本地书架', task, REL.task, '未自动上架日志缺失'],
    ['getDownloads()', files.shelfPage ?? '', REL.shelfPage, '既有本地书架记录读取入口缺失'],
    ['/api/book/', files.shelfApi ?? '', REL.shelfApi, '显式上架 API 入口缺失'],
    ['toggleFavorite', files.detail ?? '', REL.detail, '详情页显式收藏入口缺失'],
  ];
  for (const [needle, hay, label, desc] of required) {
    if (!hay.includes(needle)) {
      fails.push(`${label}: ${desc}（期望含 "${needle}"）`);
    }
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
  const base = {
    task: "markCompleted(taskId, '云端书库已入库'); hilog.info(0, TAG, '未自动加入本地书架');",
    shelfPage: 'TalebookService.getDownloads()',
    shelfApi: "talebookPost(`/api/book/${bookId}/shelf`, payload)",
    detail: 'private async toggleFavorite(): Promise<void> {}',
  };
  const cases = [
    { name: '合规样例放行', files: base, want: 0 },
    { name: '自动 upsert 命中', files: { ...base, task: base.task + ' TalebookService.upsertDownloadRecord(r);' }, want: 1 },
    { name: '本地落盘命中', files: { ...base, task: base.task + ' await fetchLocalBookBytes(n); writeBytes(p,b);' }, want: 2 },
    { name: '完成提示缺失命中', files: { ...base, task: base.task.replace('云端书库已入库', '下载完成') }, want: 1 },
    { name: '未自动上架日志缺失命中', files: { ...base, task: base.task.replace('未自动加入本地书架', '') }, want: 1 },
    { name: '完成提示与上架日志双缺失命中', files: { ...base, task: base.task.replace('云端书库已入库', '下载完成').replace('未自动加入本地书架', '') }, want: 2 },
    { name: '既有记录读取缺失命中', files: { ...base, shelfPage: '' }, want: 1 },
    { name: '显式入口双缺失命中', files: { ...base, shelfApi: '', detail: '' }, want: 2 },
    // 组合反例：落盘 + 自动进书架 + 双提示丢失 + 三个入口全丢，验证 7 项同时命中不漏报
    { name: '多项违规组合命中', files: { ...base, task: 'upsertDownloadRecord(r); writeBytes(p,b); markCompleted(taskId, "下载完成")', shelfPage: '', shelfApi: '', detail: '' }, want: 7 },
  ];
  let fails = 0;
  for (const c of cases) {
    const got = check(c.files).length;
    if (got !== c.want) {
      fails++;
      console.log(`  [FAIL] ${c.name}：期望 ${c.want} 项，实得 ${got}`);
    }
  }
  console.log(fails === 0
    ? `下载/上架分离门禁 selftest 通过（${cases.length}/${cases.length}）`
    : `下载/上架分离门禁 selftest 失败 ${fails} 项`);
  process.exit(fails === 0 ? 0 : 1);
}

const fails = check(readFiles());
for (const f of fails) {
  console.log(`FAIL  ${f}`);
}
console.log(fails.length === 0
  ? '下载/上架分离门禁通过：不自动进本地书架 / 不本地落盘 / 云端入库提示 / 既有记录可读 / 显式入口保留'
  : `下载/上架分离门禁未通过：${fails.length} 项`);
process.exit(process.argv.includes('--gate') && fails.length > 0 ? 1 : 0);
