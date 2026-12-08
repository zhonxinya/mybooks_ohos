#!/usr/bin/env node
/**
 * ace 构建日志判据自检（F3，QA W579）
 *
 * 背景：ace 构建失败时**退出码仍是 0**，而 scripts/build-hap.sh / build-apk.sh 原先
 * 只 grep `COMPILE RESULT:FAIL`——ohpm 依赖解析、工具链类失败根本不打那行
 * （实测只有 `ohpm ERROR: ...` / `Run tasks failed.` / `Compile failed.`），
 * 于是构建门假绿、旧产物被当成新构建结果放行。
 *
 * 本自检不跑构建：它按 scripts/ace-build-gate.sh 的真实判断逻辑（同一份 marker 表
 * 由 shell 源出后判定）跑内置样例，证明「两类真实失败被抓、正常日志放行」。
 *
 * 用法：node scripts/check_ace_build_gate.mjs --gate
 *       node scripts/check_ace_build_gate.mjs --selftest
 */
import fs from 'node:fs';
import os from 'node:os';
import { spawnSync } from 'node:child_process';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = join(dirname(fileURLToPath(import.meta.url)), '..');
const GATE_SH = join(ROOT, 'scripts/ace-build-gate.sh');

// ArkTS 编译失败的实测尾部（截取，保留真实形态）
const SAMPLE_ARKTS_FAIL = `> hvigor ERROR: Failed :entry:default@CompileArkTS...
COMPILE RESULT:FAIL {ERROR:10 WARN:680}
> hvigor ERROR: BUILD FAILED in 18 s 693 ms
Run tasks failed.
Compile failed.
`;
// ohpm 依赖解析失败：**没有** COMPILE RESULT 行，旧判据必然漏判
const SAMPLE_OHPM_FAIL = `ohpm ERROR: Run install command failed
> hvigor ERROR: BUILD FAILED in 2 s 1 ms
Run tasks failed.
Compile failed.
`;
// 正常构建尾部：只有 SUCCESSFUL 与产物行
const SAMPLE_OK = `> hvigor Finished :entry:default@CompileArkTS... after 41 s 12 ms
> hvigor BUILD SUCCESSFUL in 34 s 14 ms
构建完成，产物目录：ohos/entry/build/default/outputs/default
entry-default-unsigned.hap
`;

let failures = 0;
function ok(cond, msg) {
  console.log((cond ? '  ok  ' : '  FAIL ') + msg);
  if (!cond) {
    failures++;
  }
}

function judge(logText) {
  const file = join(os.tmpdir(), 'ace-gate-' + process.pid + '-' + Math.random().toString(36).slice(2) + '.log');
  fs.writeFileSync(file, logText);
  // 源出判据脚本，用它的 ace_log_failure 判——不在这里复刻正则，避免两处漂移
  const r = spawnSync('bash', ['-c',
    'source "$1" && ace_log_failure "$2"', 'bash', GATE_SH, file], { encoding: 'utf8' });
  fs.unlinkSync(file);
  const hit = (r.stdout || '').trim();
  return { failed: r.status === 0, hit };
}

function main() {
  ok(fs.existsSync(GATE_SH), '判据脚本存在：scripts/ace-build-gate.sh');

  const arkts = judge(SAMPLE_ARKTS_FAIL);
  ok(arkts.failed, `ArkTS 编译失败被抓（命中 ${arkts.hit}）`);
  ok(arkts.hit === 'COMPILE RESULT:FAIL', 'ArkTS 失败优先命中原有的 COMPILE RESULT:FAIL（旧判据覆盖的那类继续生效）');

  const ohpm = judge(SAMPLE_OHPM_FAIL);
  ok(ohpm.failed, `ohpm/工具链类失败被抓（命中 ${ohpm.hit}）`);
  ok(!SAMPLE_OHPM_FAIL.includes('COMPILE RESULT:FAIL'),
    '负样本自证：该失败日志确实没有 COMPILE RESULT:FAIL（旧判据会漏）');

  const good = judge(SAMPLE_OK);
  ok(!good.failed, '正常构建日志放行（不误报）');

  // 两个构建脚本都必须真的用了这份判据，且不得残留旧写法
  for (const name of ['build-hap.sh', 'build-apk.sh']) {
    const src = fs.readFileSync(join(ROOT, 'scripts', name), 'utf8');
    ok(src.includes('source "$ROOT/scripts/ace-build-gate.sh"'), `${name} 源出共用判据`);
    ok(src.includes('ace_log_failure "$ACE_LOG"'), `${name} 用 ace_log_failure 判定`);
    ok(!src.includes("grep -q 'COMPILE RESULT:FAIL' \"$ACE_LOG\""),
      `${name} 已无「只认 COMPILE RESULT:FAIL」的旧判据`);
    // set -e 陷阱：赋值里的命令替换返回 1 会直接把脚本带走（正向构建被误判失败）
    ok(/ACE_FAIL_HIT="\$\(ace_log_failure "\$ACE_LOG"\)" \|\| true/.test(src),
      `${name} 的判据赋值带 || true（否则 set -e 下正常构建会被误杀）`);
  }

  const hap = fs.readFileSync(join(ROOT, 'scripts/build-hap.sh'), 'utf8');
  ok(hap.includes('未产出 HAP'), 'build-hap.sh 对「无产物」也判失败（日志特征变化时的兜底）');
  ok(hap.includes('[ ! -d "$OUT" ]'), 'build-hap.sh 显式判产物目录是否存在（不靠 find 静默失败）');
  ok(hap.includes('产物目录不存在'), '缺目录时打印明确错误');
  ok(hap.includes('ace build hap --$MODE') && hap.includes('ARKUI_X_SDK'),
    '错误信息含期望路径的产生方式（ace 打包 + SDK 路径提示）');
  ok(outDirGuardWorks(hap), 'OUT 缺失 → 非零退出并报路径；OUT 存在 → 放行（运行时验证）');
}

/**
 * OUT 目录守卫的运行时验证：从 build-hap.sh 抽出那段 if，分别以「目录不存在」
 * 与「目录存在」跑一遍——前者必须非零退出且打印路径，后者必须继续往下走。
 */
function outDirGuardWorks(hapSrc) {
  const m = /\n(if \[ ! -d "\$OUT" \]; then[\s\S]*?\nfi)\n/.exec(hapSrc);
  if (m === null) {
    return false;
  }
  const block = m[1];
  const run = (out) => {
    const dir = fs.mkdtempSync(join(os.tmpdir(), 'w601-guard-'));
    const script = join(dir, 'guard.sh');
    fs.writeFileSync(script,
      `set -euo pipefail\nOUT=${out}\nMODE=debug\nACE_LOG=/dev/null\n${block}\necho GUARD_PASSED\n`);
    const r = spawnSync('bash', [script], { encoding: 'utf8' });
    const text = (r.stdout || '') + (r.stderr || '');
    fs.rmSync(dir, { recursive: true, force: true });
    return { code: r.status, text };
  };
  const missing = '/tmp/w601-no-such-output-dir';
  const miss = run(missing);
  const okMissing = miss.code !== 0 && miss.text.includes('产物目录不存在')
    && miss.text.includes(missing) && !miss.text.includes('GUARD_PASSED');
  const present = fs.mkdtempSync(join(os.tmpdir(), 'w601-present-'));
  const hit = run(present);
  fs.rmSync(present, { recursive: true, force: true });
  return okMissing && hit.code === 0 && hit.text.includes('GUARD_PASSED');
}

try {
  main();
} catch (e) {
  failures++;
  console.log('  FAIL 自检异常: ' + (e && e.stack ? e.stack : String(e)));
}
console.log(failures === 0
  ? 'ace 构建判据自检通过（两类真实失败被抓、正常日志放行）'
  : 'ace 构建判据自检失败 ' + failures + ' 项');
process.exit(failures === 0 ? 0 : 1);
