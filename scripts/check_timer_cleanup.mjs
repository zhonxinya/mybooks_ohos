#!/usr/bin/env node
/**
 * 定时器成对清理门禁（#W1740 / C08）：
 * 每个 setTimeout/setInterval 必须满足以下之一：
 * 1) 句柄赋给字段/静态/局部常量，且同文件有对应 clearTimeout/clearInterval；
 * 2) ponytail 注释标注的一次性 sleep(resolve)（随 Promise 自然收敛，无生命周期）。
 * 用法：node scripts/check_timer_cleanup.mjs --gate | --selftest
 */
import { readdirSync, readFileSync, statSync } from "fs";
import { join } from "path";

const ROOT = process.argv.slice(2).find(a => !a.startsWith("--")) ?? new URL("..", import.meta.url).pathname;
const ETS = join(ROOT, "ohos/entry/src/main/ets");

function scan(text, name) {
  const lines = text.split(/\r?\n/);
  const hits = [];
  for (let i = 0; i < lines.length; i++) {
    const l = lines[i];
    if (l.trim().startsWith("//") || l.trim().startsWith("*")) continue;
    const m = /(?:^|[^\w.])((?:setTimeout|setInterval))\s*\(/.exec(l);
    if (!m) continue;
    const prev = lines[i - 1] ?? "";
    const kind = m[1] === "setTimeout" ? "clearTimeout" : "clearInterval";
    const follow = lines.slice(i, i + 3).join(" ");
    const isSleep = /setTimeout\s*\(\s*(?:resolve|\(\s*(?::\s*void\s*)?\)\s*=>\s*\{\s*resolve\s*\(\s*\)\s*;)/.test(follow);
    const isPonytail = prev.includes("ponytail:");
    const assigned = /([\w]+(?:\.[\w]+)?)\s*(?::\s*[\w<>|\[\]]+)?\s*=\s*set(?:Timeout|Interval)\s*\(/.exec(l);
    if (assigned) {
      const handle = assigned[1];
      const short = handle.split(".").pop();
      const re = new RegExp(kind + "\\s*\\(\\s*(?:[\\w]+\\.)*" + short + "\\s*\\)");
      if (!re.test(text)) hits.push(`${name}:${i + 1}: ${handle} 未配对 ${kind}`);
      continue;
    }
    if (isPonytail) continue;
    hits.push(`${name}:${i + 1}: 裸 ${m[1]} 未持有句柄/未清理`);
  }
  return hits;
}

function collectFiles(dir) {
  const out = [];
  const walk = d => { for (const e of readdirSync(d)) { const p = join(d, e); if (statSync(p).isDirectory()) walk(p); else if (p.endsWith(".ets")) out.push(p); } };
  for (const sub of ["pages", "components", "services", "utils", "entryability"]) {
    const p = join(dir, sub); if (statSync(p).isDirectory()) walk(p);
  }
  return out;
}

if (process.argv.includes("--selftest")) {
  const bad = scan("setTimeout(() => { doStuff(); }, 0);", "Bad");
  const good = scan(["private t: number = -1;", "aboutToDisappear(): void { if (this.t >= 0) clearTimeout(this.t); }", "this.t = setTimeout(() => { doStuff(); }, 0);"].join("\n"), "Good");
  const sleep = scan(["// ponytail: 一次性 sleep 自然收敛", "setTimeout(resolve, ms);"].join("\n"), "Sleep");
  const ok = bad.length === 1 && good.length === 0 && sleep.length === 0;
  console.log(ok ? "PASS selftest: 真红检出裸定时器，配对清理与 ponytail sleep 放行" : `FAIL selftest bad=${JSON.stringify(bad)} good=${JSON.stringify(good)} sleep=${JSON.stringify(sleep)}`);
  process.exit(ok ? 0 : 1);
}
let total = 0;
for (const p of collectFiles(ETS)) {
  for (const h of scan(readFileSync(p, "utf8"), p.split("/").pop())) { console.log("  TIMER " + h); total++; }
}
console.log(`C08 扫描: 未成对清理定时器=${total}`);
process.exit(total === 0 ? 0 : 1);
