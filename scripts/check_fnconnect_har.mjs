#!/usr/bin/env node
/**
 * fnconnect HAR 一致性门禁包装（W585）
 *
 * 真判定在 scripts/check-fnconnect-har.sh（与 suwayomi_flutter 同源，本仓路径
 * `ohos/libs/` + 登记 `ohos/third_party/README.md`）。这里只做两件事：
 *   --gate     在真仓跑一遍，把它的判定结果当门禁结果（无 HAR 时 SKIP 也算通过）
 *   --selftest 用临时 fixture 证明脚本「该 PASS 会 PASS、该 FAIL 会 FAIL」
 *
 * 之所以要 selftest：这条链（实物/指纹/依赖/文档/内部版本）只有五项全对才 PASS，
 * 单独一处的改坏不容易在真仓复现——不钉住灵敏度，门禁会静默退化成永远 PASS。
 */
import fs from 'node:fs';
import os from 'node:os';
import { spawnSync } from 'node:child_process';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = join(dirname(fileURLToPath(import.meta.url)), '..');
const SCRIPT = join(ROOT, 'scripts/check-fnconnect-har.sh');

let failures = 0;
function ok(cond, msg) {
  console.log((cond ? '  ok  ' : '  FAIL ') + msg);
  if (!cond) {
    failures++;
  }
}

function run(root) {
  const r = spawnSync('bash', [SCRIPT], {
    encoding: 'utf8',
    env: { ...process.env, MYBOOKS_ROOT: root },
  });
  return { code: r.status, out: (r.stdout || '') + (r.stderr || '') };
}

const VER = '9.9.9';

/** 造一份最小可用 fixture：真 HAR（tar.gz）+ 指纹 + 依赖 + 登记文档。 */
function makeFixture() {
  const root = fs.mkdtempSync(join(os.tmpdir(), 'w585-har-'));
  const harDir = join(root, 'ohos/libs');
  const pkgDir = join(root, 'ohos/entry');
  const docDir = join(root, 'ohos/third_party');
  fs.mkdirSync(harDir, { recursive: true });
  fs.mkdirSync(pkgDir, { recursive: true });
  fs.mkdirSync(docDir, { recursive: true });

  // 真能解出 package/oh-package.json5 的 HAR（脚本用 tar xzOf 读内部版本）
  const stage = fs.mkdtempSync(join(os.tmpdir(), 'w585-stage-'));
  fs.mkdirSync(join(stage, 'package'), { recursive: true });
  fs.writeFileSync(join(stage, 'package/oh-package.json5'),
    `{"name":"fnconnect","version":"${VER}"}`);
  const harName = `fnconnect-${VER}.har`;
  const harPath = join(harDir, harName);
  const t = spawnSync('tar', ['czf', harPath, '-C', stage, 'package'], { encoding: 'utf8' });
  if (t.status !== 0) {
    throw new Error('构造 fixture HAR 失败: ' + t.stderr);
  }

  const sha = spawnSync('sha256sum', [harPath], { encoding: 'utf8' }).stdout.split(/\s+/)[0];
  fs.writeFileSync(`${harPath}.sha256`, `${sha}  ohos/libs/${harName}\n`);
  fs.writeFileSync(join(pkgDir, 'oh-package.json5'),
    `{\n  "dependencies": {\n    "fnconnect": "file:../libs/${harName}"\n  }\n}\n`);
  fs.writeFileSync(join(docDir, 'README.md'),
    `# third_party\n\n| 版本 | ${VER} |\n| sha256 | \`${sha}\` |\n`);

  return { root, harDir, harName, harPath, shaFile: `${harPath}.sha256`, sha, docPath: join(docDir, 'README.md') };
}

function selftest() {
  ok(fs.existsSync(SCRIPT), '校验脚本存在：scripts/check-fnconnect-har.sh');
  const fx = makeFixture();
  try {
    const good = run(fx.root);
    ok(good.code === 0 && good.out.includes('PASS'),
      `正向 fixture PASS（${good.out.trim().split('\n').pop()}）`);

    // 负向 1：改坏 sha 旁挂（真仓本轮也实测过同一动作）
    fs.writeFileSync(fx.shaFile, `0000${fx.sha.slice(4)}  ohos/libs/${fx.harName}\n`);
    const badSha = run(fx.root);
    ok(badSha.code !== 0 && badSha.out.includes('与实物不符'),
      '负向：sha 旁挂被改坏 → FAIL（实物不符）');
    fs.writeFileSync(fx.shaFile, `${fx.sha}  ohos/libs/${fx.harName}\n`);

    // 负向 2：文档登记没跟上指纹
    fs.writeFileSync(fx.docPath, `# third_party\n\n| 版本 | ${VER} |\n`);
    const badDoc = run(fx.root);
    ok(badDoc.code !== 0 && badDoc.out.includes('未登记 sha256'),
      '负向：换了 HAR 但文档未登记新指纹 → FAIL');
    fs.writeFileSync(fx.docPath, `# third_party\n\n| 版本 | ${VER} |\n| sha256 | \`${fx.sha}\` |\n`);

    // 负向 3：文件名版本与 HAR 内部版本不一致（同名换内容那类）
    const wrongName = join(fx.harDir, 'fnconnect-1.0.0.har');
    fs.renameSync(fx.harPath, wrongName);
    fs.renameSync(fx.shaFile, `${wrongName}.sha256`);
    const badVer = run(fx.root);
    ok(badVer.code !== 0 && badVer.out.includes('不一致'),
      '负向：文件名版本 ≠ HAR 内部版本 → FAIL');
    fs.renameSync(wrongName, fx.harPath);
    fs.renameSync(`${wrongName}.sha256`, fx.shaFile);

    // 负向 4：依赖没指向当前 HAR
    const pkg = join(fx.root, 'ohos/entry/oh-package.json5');
    const pkgOrig = fs.readFileSync(pkg, 'utf8');
    fs.writeFileSync(pkg, '{\n  "dependencies": {}\n}\n');
    const badPkg = run(fx.root);
    ok(badPkg.code !== 0 && badPkg.out.includes('未声明 fnconnect 依赖'),
      '负向：oh-package 未声明依赖 → FAIL');
    fs.writeFileSync(pkg, pkgOrig);

    // 放行：未消费该组件的仓（无 HAR）→ SKIP 且 exit 0
    const empty = fs.mkdtempSync(join(os.tmpdir(), 'w585-empty-'));
    fs.mkdirSync(join(empty, 'ohos/libs'), { recursive: true });
    const skip = run(empty);
    ok(skip.code === 0 && skip.out.includes('SKIP'), '无 HAR 的仓 → SKIP 且 exit 0');
  } finally {
    fs.rmSync(fx.root, { recursive: true, force: true });
  }
}

const args = process.argv.slice(2);
try {
  if (args.includes('--selftest')) {
    selftest();
  } else {
    const r = spawnSync('bash', [SCRIPT], { encoding: 'utf8', stdio: 'inherit' });
    if (r.status !== 0) {
      failures++;
    }
  }
} catch (e) {
  failures++;
  console.log('  FAIL 执行异常: ' + (e && e.stack ? e.stack : String(e)));
}
if (failures !== 0) {
  console.log('fnconnect HAR 门禁失败 ' + failures + ' 项');
}
process.exit(failures === 0 ? 0 : 1);
