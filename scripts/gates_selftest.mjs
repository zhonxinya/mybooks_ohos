#!/usr/bin/env node
/**
 * 门禁自测 runner（批H，建议 #1836）
 *
 * 依次跑七个 check_*.mjs 的 --selftest（内嵌负向/豁免样例），证明门禁正则
 * 本身仍按设计命中/放行——批G 的状态色门禁首版豁免正则太窄误报 8 处，
 * 全靠手工临时注入才暴露；固化成每次构建前自动跑。
 *
 * 用法：node scripts/gates_selftest.mjs   // 任一失败 exit 1
 *       node scripts/gates_selftest.mjs --list   // 导出门禁清单（run-gates.sh 用）
 */
import { spawnSync } from 'child_process';
import { dirname, join } from 'path';
import { fileURLToPath } from 'url';

const SCRIPTS = dirname(fileURLToPath(import.meta.url));
const GATES = [
  'check_file_lines.mjs',
  'check_error_toast.mjs',
  'check_sync_io.mjs',
  'check_hardcoded_status_color.mjs',
  'check_foreach_key.mjs',
  'check_routes.mjs',
  'check_flush_promise.mjs',
  'check_fn_via_word.mjs',
  'check_download_shelf.mjs',
  'check_fn_credential_migration.mjs',
  'check_ace_build_gate.mjs',
  'check_fnconnect_har.mjs',
  'check_comic_manifest_cache.mjs',
  'check_comic_credentials.mjs',
  'check_shelf_zones.mjs',
  'check_reader_flip.mjs',
  'check_batch_delete.mjs',
  'check_ui_p0.mjs',
  'check_ui_p1.mjs',
  'check_crash_bookshelf.mjs',
  'check_napi_argc.mjs',
  'check_async_rejections.mjs',
  'check_timer_cleanup.mjs',
];

// 批O（建议 #1854）：GATES 是门禁清单唯一来源，run-gates.sh 经 --list 消费
if (process.argv.includes('--list')) {
  console.log(GATES.join('\n'));
  process.exit(0);
}

let fails = 0;
for (const g of GATES) {
  const r = spawnSync(process.execPath, [join(SCRIPTS, g), '--selftest'], { encoding: 'utf8' });
  const out = (r.stdout || '').trim() + (r.stderr ? `\n${r.stderr.trim()}` : '');
  if (r.status === 0) {
    console.log(out.split('\n').pop());
  } else {
    fails++;
    console.log(out);
  }
}
console.log(fails === 0 ? `门禁 selftest 全部通过（${GATES.length}/${GATES.length}）`
  : `门禁 selftest 失败 ${fails} 个`);
process.exit(fails === 0 ? 0 : 1);
