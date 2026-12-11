#!/usr/bin/env node
/**
 * 下载与上架分离门禁（#476 + #477，W918 差异化修订）。
 *
 * 结论口径：sonovel 下载只在云端入库、只加下载任务，不拉回本地、不进本地书架；
 * Talebook 书籍详情页下载仍把文件落到本地 booksDir，完成后必须补登记本地书架记录
 * （W918/账本 #680：#477 的「不自动加书架」仅约束 sonovel 路径）。
 *
 * 验收点：
 *   1. runTalebookTask 文件校验后调用 TalebookService.upsertDownloadRecord，字段齐全且顺序正确
 *   2. sonovel 分支零 upsert / 零 fetchLocalBookBytes / writeBytes / pullSonovelToLocal
 *   3. sonovel 完成态提示仍在（"云端书库已入库" + "未自动加入本地书架" 日志）
 *   4. BookshelfPage 仍读 getDownloads()，空态区分文案仍在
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
const UPSERT = 'TalebookService.upsertDownloadRecord({';
const EMPTY_HINT = 'SoNovel 下载只在「下载管理」任务中显示，不会自动加入本地书架';
const FIELDS = [
  'bookId: `${payload.bookId}`', 'title: payload.bookName', 'author: payload.author',
  'coverUrl: payload.cover', 'filePath: payload.destPath', 'format: payload.format',
  'downloadTime: Date.now()',
];
const SONOVEL_FORBIDDEN = ['upsertDownloadRecord', 'fetchLocalBookBytes', 'writeBytes', 'pullSonovelToLocal'];

/** 抽取方法体：从签名第一个 { 到配平 }，避开注释里的同名文本。 */
function methodBody(src, name) {
  const m = new RegExp(`(?:private |public )?static (?:async )?${name}\\(`).exec(src);
  if (m === null) return '';
  const start = src.indexOf('{', m.index);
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

/** 返回违规描述数组；空数组＝通过。纯函数，gate 与 selftest 共用。 */
export function check(files) {
  const fails = [];
  const task = files.task ?? '';
  const talebook = methodBody(task, 'runTalebookTask');
  const sonovel = methodBody(task, 'runTask');

  if (!talebook.includes(UPSERT)) {
    fails.push(`${REL.task}: runTalebookTask 缺 ${UPSERT}（详情页下载不进本地书架）`);
  } else {
    for (const field of FIELDS) {
      if (!talebook.includes(field)) fails.push(`${REL.task}: upsert 缺字段 ${field}`);
    }
    const checkAt = talebook.indexOf('fs.accessSync(payload.destPath)');
    const upsertAt = talebook.indexOf(UPSERT);
    const taskPathAt = talebook.indexOf('tasks[index].filePath = payload.destPath');
    if (!(checkAt >= 0 && checkAt < upsertAt && upsertAt < taskPathAt)) {
      fails.push(`${REL.task}: upsert 顺序错（须在文件校验后、写 task.filePath 前）`);
    }
  }
  if (sonovel.length === 0) {
    fails.push(`${REL.task}: runTask 不可抽取`);
  } else {
    for (const symbol of SONOVEL_FORBIDDEN) {
      if (sonovel.includes(symbol)) {
        fails.push(`${REL.task}: sonovel 分支含 ${symbol}（#477 禁止拉回本地/进书架）`);
      }
    }
  }

  const required = [
    ['云端书库已入库', task, REL.task, 'sonovel 完成态提示缺失'],
    ['未自动加入本地书架', task, REL.task, '未自动上架日志缺失'],
    ['getDownloads()', files.shelfPage ?? '', REL.shelfPage, '既有本地书架记录读取入口缺失'],
    [EMPTY_HINT, files.shelfPage ?? '', REL.shelfPage, '空态 SoNovel 区分文案缺失'],
    ['/api/book/', files.shelfApi ?? '', REL.shelfApi, '显式上架 API 入口缺失'],
    ['toggleFavorite', files.detail ?? '', REL.detail, '详情页显式收藏入口缺失'],
  ];
  for (const [needle, hay, label, desc] of required) {
    if (!hay.includes(needle)) fails.push(`${label}: ${desc}（期望含 "${needle}"）`);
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
  const talebookBody = `
    if (!fs.accessSync(payload.destPath)) { throw new Error('文件未写入'); }
    ${UPSERT}
      bookId: \`\${payload.bookId}\`, title: payload.bookName, author: payload.author,
      coverUrl: payload.cover, filePath: payload.destPath, format: payload.format, downloadTime: Date.now(),
    });
    const tasks = DownloadTaskService.getTasks();
    tasks[index].filePath = payload.destPath;
  `;
  const runTaskBody = `
    if (kind === 'talebook') {
      await DownloadTaskService.runTalebookTask(taskId, task);
    } else {
      await SoNovelService.fetchBookWithProgress(task.payload, (p) => DownloadTaskService.updateProgress(taskId, p));
      hilog.info(0, TAG, '未自动加入本地书架');
    }
    succeeded = true;
    DownloadTaskService.markCompleted(taskId, kind === 'sonovel' ? '云端书库已入库' : '下载完成');
  `;
  const base = {
    task: `private static async runTalebookTask(taskId: string, task: DownloadTask): Promise<void> {${talebookBody}}
      private static async runTask(taskId: string): Promise<void> {${runTaskBody}}`,
    shelfPage: `TalebookService.getDownloads(); '${EMPTY_HINT}'`,
    shelfApi: "talebookPost(`/api/book/${bookId}/shelf`, payload)",
    detail: 'private async toggleFavorite(): Promise<void> {}',
  };
  const cases = [
    { name: '合规放行', files: base, expect: 0 },
    { name: '详情页 upsert 被删', files: { ...base, task: base.task.replace(UPSERT, '') }, expect: 1 },
    { name: 'upsert 缺 filePath', files: { ...base, task: base.task.replace('filePath: payload.destPath,', '') }, expect: 1 },
    { name: 'sonovel 分支误加 upsert', files: { ...base, task: base.task.replace('hilog.info', 'TalebookService.upsertDownloadRecord(r); hilog.info') }, expect: 1 },
    { name: 'sonovel 分支误落盘', files: { ...base, task: base.task.replace('hilog.info', 'writeBytes(p, b); hilog.info') }, expect: 1 },
    { name: '完成提示缺失', files: { ...base, task: base.task.replace('云端书库已入库', '下载完成') }, expect: 1 },
    { name: '空态区分文案缺失', files: { ...base, shelfPage: 'TalebookService.getDownloads()' }, expect: 1 },
    { name: '既有记录读取缺失', files: { ...base, shelfPage: '' }, expect: 2 },
    { name: '显式入口双缺失', files: { ...base, shelfApi: '', detail: '' }, expect: 2 },
  ];
  let fails = 0;
  for (const c of cases) {
    const got = check(c.files).length;
    if (got < c.expect) {
      fails++;
      console.log(`  [FAIL] ${c.name}：期望≥${c.expect} 项，实得 ${got}`);
    }
  }
  console.log(fails === 0
    ? `下载/上架分离门禁 selftest 通过（${cases.length}/${cases.length}）`
    : `下载/上架分离门禁 selftest 失败 ${fails} 项`);
  process.exit(fails === 0 ? 0 : 1);
}

const fails = check(readFiles());
for (const f of fails) console.log(`FAIL  ${f}`);
console.log(fails.length === 0
  ? '下载/上架分离门禁通过：详情页补书架记录 / sonovel 不落盘不进书架 / 云端入库提示 / 既有记录与显式入口保留'
  : `下载/上架分离门禁未通过：${fails.length} 项`);
process.exit(process.argv.includes('--gate') && fails.length > 0 ? 1 : 0);
