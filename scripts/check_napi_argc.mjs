#!/usr/bin/env node
/**
 * NAPI 导出 argc 防回归门禁：静态检查每个导出回调在读取 args[i] 前已校验 argc，
 * 并核对 napi_property_descriptor 导出数与回调定义一致。
 * 用法：node scripts/check_napi_argc.mjs --gate | --selftest
 */
import { readFileSync } from "fs";
import { dirname, join } from "path";
import { fileURLToPath } from "url";

const ROOT = join(dirname(fileURLToPath(import.meta.url)), "..");
const FILES = [
  join(ROOT, "ohos/entry/src/main/cpp/napi_init.cpp"),
  join(ROOT, "ohos/mybooks_core/src/main/cpp/napi_init.cpp"),
];
const EXPECTED_EXPORTS = new Map([
  [FILES[0], 68],
  [FILES[1], 52],
]);

function matchBrace(lines, start) {
  let depth = 0;
  for (let i = start; i < lines.length; i++) {
    for (const ch of lines[i]) {
      if (ch === "{") depth++;
      else if (ch === "}") {
        depth--;
        if (depth === 0) return i;
      }
    }
  }
  return lines.length - 1;
}

export function scan(path) {
  const lines = readFileSync(path, "utf8").split(/\r?\n/);
  const funcs = [];
  let inDefine = false;
  for (let i = 0; i < lines.length; i++) {
    if (inDefine) {
      if (!lines[i].trimEnd().endsWith("\\")) inDefine = false;
      continue;
    }
    if (lines[i].trimStart().startsWith("#")) {
      inDefine = lines[i].trimEnd().endsWith("\\");
      continue;
    }
    const m = /napi_value\s+(\w+)\s*\(napi_env\s+\w+,\s*napi_callback_info\s+\w+\)/.exec(lines[i]);
    if (!m) continue;
    const end = matchBrace(lines, i);
    const body = lines.slice(i, end + 1);
    const decl = /napi_value\s+args\[(\d+)\]/.exec(body.join("\n"));
    const max = decl ? Number(decl[1]) - 1 : -1;
    // 顶层 argc < K 校验覆盖 args[0..K-1]；argc >= M / argc > M-1 覆盖 args[M-1]
    const low = [...body.join("\n").matchAll(/if\s*\(\s*argc\s*<\s*(\d+)\s*\)/g)].map(x => Number(x[1]));
    const ge = [...body.join("\n").matchAll(/argc\s*>=\s*(\d+)/g)].map(x => Number(x[1]) - 1);
    const gt = [...body.join("\n").matchAll(/argc\s*>\s*(\d+)/g)].map(x => Number(x[1]));
    const inputArg = /inputArgIndex/.test(body.join("\n")) ? max : -1;
    const covered = new Set();
    for (const k of low) for (let j = 0; j < k; j++) covered.add(j);
    for (const k of ge.concat(gt, inputArg >= 0 ? [inputArg] : [])) covered.add(k);
    const missing = [];
    for (let j = 0; j <= max; j++) {
      const idx = new RegExp("args\\[" + j + "\\]");
      let used = false;
      for (let k = 0; k < body.length; k++) {
        if (decl && body[k].includes("napi_value args[")) continue;
        if (idx.test(body[k])) used = true;
      }
      if (used && !covered.has(j)) missing.push(j);
    }
    funcs.push({ name: m[1], line: i + 1, max, missing });
    i = end;
  }
  const descs = [...readFileSync(path, "utf8").matchAll(/\{\s*"[^"]+",\s*nullptr,\s*(\w+),\s*nullptr/g)].map(x => x[1]);
  const defined = new Set(funcs.map(f => f.name));
  const text = readFileSync(path, "utf8");
  const macro = [...text.matchAll(/^\s*ASYNC_API\((\w+),/gm)].map(x => x[1]);
  const known = new Set(defined);
  for (const n of macro) known.add(n);
  const missingFuncs = descs.filter(n => !known.has(n));
  const orphanFuncs = funcs.filter(f => !descs.includes(f.name)).map(f => f.name);
  return { path, funcs, descs, expected: EXPECTED_EXPORTS.get(path), missingFuncs: missingFuncs.concat(orphanFuncs) };
}

function report(roots, selected = FILES) {
  let bad = 0;
  for (const p of selected) {
    const r = scan(p);
    const unguarded = r.funcs.filter(f => f.missing.length > 0);
    const exportOk = r.expected === undefined || r.descs.length === r.expected;
    console.log(`${p.split("/").pop()}: exports=${r.descs.length}/${r.expected ?? "?"} unguarded=${unguarded.length} missingFuncs=${r.missingFuncs.length}`);
    for (const f of unguarded) console.log(`  MISSING ${f.name}:${f.line} args=${f.missing.join(",")}`);
    for (const n of r.missingFuncs) console.log(`  UNDEFINED_EXPORT ${n}`);
    if (!exportOk) console.log(`  EXPORT_COUNT_MISMATCH expected=${r.expected} actual=${r.descs.length}`);
    bad += unguarded.length + r.missingFuncs.length + (exportOk ? 0 : 1);
  }
  return bad;
}

const isMain = process.argv[1] && process.argv[1].endsWith("check_napi_argc.mjs");
if (isMain && process.argv.includes("--selftest")) {
  const tmp = join(ROOT, "scripts/.napi_argc_selftest.cpp");
  const { writeFileSync, unlinkSync } = await import("fs");
  writeFileSync(tmp, [
    "napi_value Bad(napi_env env, napi_callback_info info) {",
    "  size_t argc = 2; napi_value args[2];",
    "  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);",
    "  return GetString(env, args[1]);",
    "}",
    "napi_value Good(napi_env env, napi_callback_info info) {",
    "  size_t argc = 2; napi_value args[2];",
    "  napi_get_cb_info(env, info, &argc, args, nullptr, nullptr);",
    "  if (argc < 2) { napi_throw_error(env, nullptr, \"bad\"); return nullptr; }",
    "  return GetString(env, args[1]);",
    "}",
    "napi_property_descriptor desc[] = {",
    "  {\"bad\", nullptr, Bad, nullptr, nullptr, nullptr, napi_default, nullptr},",
    "  {\"good\", nullptr, Good, nullptr, nullptr, nullptr, napi_default, nullptr},",
    "};",
  ].join("\n"));
  const r = scan(tmp);
  unlinkSync(tmp);
  const ok = r.funcs.find(f => f.name === "Bad")?.missing.length > 0 &&
    r.funcs.find(f => f.name === "Good")?.missing.length === 0 && r.descs.length === 2;
  console.log(ok ? "PASS selftest: 检出漏检 argc 且放行已校验导出" : "FAIL selftest");
  process.exit(ok ? 0 : 1);
}
if (isMain) {
  const bad = report(FILES);
  console.log(bad === 0 ? "PASS NAPI argc 全部覆盖" : `FAIL NAPI argc 缺口=${bad}`);
  process.exit(bad === 0 ? 0 : 1);
}
