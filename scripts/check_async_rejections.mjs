#!/usr/bin/env node
/**
 * 未处理异步拒绝门禁（#W1740 / C06）：
 * 1) async 方法 try/finally 必须有 catch（38 项清零）；
 * 2) void 异步入口调用必须带 .catch（禁止 rejection 冒到 UI/致应用退出）；
 * 3) 关键入口 aboutToAppear/void bootstrap|load|pullRefresh 逐点断言。
 * 用法：node scripts/check_async_rejections.mjs --gate | --selftest
 */
import { readdirSync, readFileSync, statSync } from "fs";
import { join } from "path";

const ROOT = process.argv.slice(2).find(a => !a.startsWith("--")) ?? new URL("..", import.meta.url).pathname;
const ETS = join(ROOT, "ohos/entry/src/main/ets");
const SYNC_WHITELIST = new Set(["BooksTabPage.loadBooks"]);
const ENTRY_NAMES = new Set(["bootstrap", "loadProfile", "loadDataAsync", "pullRefresh", "loadProfileAndBooks", "loadTtsVoices", "silentRelogin", "probe"]);
const GLOBAL_ASYNC_NAMES = new Set();

function collectFiles(dir) {
  const out = [];
  const walk = d => { for (const e of readdirSync(d)) { const p = join(d, e); if (statSync(p).isDirectory()) walk(p); else if (p.endsWith(".ets")) out.push(p); } };
  for (const sub of ["pages", "components", "services", "utils", "entryability"]) {
    const p = join(dir, sub); if (statSync(p).isDirectory()) walk(p);
  }
  return out;
}

function scan(text, name) {
  const lines = text.split(/\r?\n/);
  const asyncNames = new Set();
  for (const l of lines) { const m = /\basync\s+(\w+)\s*\(/.exec(l); if (m) { asyncNames.add(m[1]); GLOBAL_ASYNC_NAMES.add(m[1]); } }
  const tf = [], voids = [];
  let curMethod = null, curHasCatch = false;
  for (let i = 0; i < lines.length; i++) {
    const l = lines[i];
    const t = l.trim();
    if (t.startsWith("//") || t.startsWith("*")) continue;
    const hm = /^\s*(?:(?:private|public|protected|static|async)\s+)*async\s+(\w+)\s*\([^)]*\)\s*:\s*Promise<([^>]+)>/.exec(l);
    if (hm) { curMethod = hm[1]; curHasCatch = false; }
    if (/\bcatch\s*\(/.test(l)) curHasCatch = true;
    if (/^\s*\}\s*finally\s*\{\s*$/.test(l) && curMethod && !curHasCatch) {
      tf.push(`${name}:${i + 1}: async ${curMethod} try/finally 无 catch`);
      curHasCatch = true;
    }
    // 汇总跨行 void 语句至分号（最多 12 行）
    if (/\bvoid\s+(?:this|[A-Z]\w*)\./.test(l)) {
      let stmt = l, end = i, depth = 0;
      for (const ch of l) { if (ch === "{") depth++; else if (ch === "}") depth--; }
      while (!(depth <= 0 && /;\s*$/.test(stmt)) && end < Math.min(lines.length - 1, i + 40)) {
        const next = lines[++end];
        stmt += " " + next;
        for (const ch of next) { if (ch === "{") depth++; else if (ch === "}") depth--; }
      }
      const m = /\bvoid\s+(?:this\.)?(?:(\w+)\.)?(\w+)\(/.exec(l);
      if (m) {
        const method = m[2];
        const key = name + "." + method;
        const isAsync = asyncNames.has(method) || GLOBAL_ASYNC_NAMES.has(method);
        if (isAsync && !SYNC_WHITELIST.has(key) && !stmt.includes(".catch(")) {
          voids.push(`${name}:${i + 1}: void ${method} 无 catch`);
        } else if (ENTRY_NAMES.has(method) && !stmt.includes(".catch(") && !stmt.includes("await ")) {
          voids.push(`${name}:${i + 1}: 关键入口 void ${method} 无 catch`);
        }
      }
    }
  }
  return { tf, voids };
}

if (process.argv.includes("--selftest")) {
  const bad = scan(["private async load(): Promise<void> {", "  try {", "    await f();", "  } finally {", "    done();", "  }", "}", "void this.load();"].join("\n"), "BadPage");
  const good = scan(["private async load(): Promise<void> {", "  try {", "    await f();", "  } catch (e) { logAsyncFailure('GoodPage.load', e); } finally {", "    done();", "  }", "}", "void this.load().catch((e: Object) => logAsyncFailure('GoodPage.load', e));"].join("\n"), "GoodPage");
  const ok = bad.tf.length === 1 && bad.voids.length === 1 && good.tf.length === 0 && good.voids.length === 0;
  console.log(ok ? "PASS selftest: 真红检出 try/finally 无 catch 与 void 无 catch，修后放行" : `FAIL selftest bad=${JSON.stringify(bad)} good=${JSON.stringify(good)}`);
  process.exit(ok ? 0 : 1);
}
let tf = 0, voids = 0;
for (const p of collectFiles(ETS)) {
  const r = scan(readFileSync(p, "utf8"), p.split("/").pop().replace(/\.ets$/, ""));
  for (const h of r.tf) console.log("  TF  " + h);
  for (const h of r.voids) console.log("  VOID " + h);
  tf += r.tf.length; voids += r.voids.length;
}
console.log(`C06 扫描: try/finally 无 catch=${tf}, void 异步无 catch=${voids}`);
process.exit(tf === 0 && voids === 0 ? 0 : 1);
