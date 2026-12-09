#!/usr/bin/env node
/**
 * 漫画门凭据门禁（W704）
 *
 * 背景：用户报「Newya 漫画已登录但请求未发出门凭据」。漫画两条通道都走 native
 * （manifest → mybooks_core，页图 → libentry），门凭据（FN entry-token）没同步到
 * 这两套栈时，页面只会空白/403，看不出是凭据问题。
 *
 * 本门禁钉四件事（跑真实源码原文，不复刻实现）：
 *  1) `fnCookieDecision` 的决策边界——FN+有票才写；无票/地址读不到一律 keep，
 *     绝不用空值清掉门票（负样本：clear-on-unknown 必须被抓出来）。
 *  2) 凭据同步被纳入请求门：`ensureAuthenticated` 两条返回路径都 await syncFnCookie，
 *     页面（含漫画）await 完就能确定凭据已落到两套 native 栈。
 *  3) 顺序：kit「当前设备」必须先对齐，再下发 base 触发同步。
 *  4) 图片通道补门撞自愈：403 → 删掉落盘门页 → 续票 → 重发一次；漫画页对
 *     「凭据缺失」给可执行提示，而不是把裸请求当成功。
 *
 * 用法：node scripts/check_comic_credentials.mjs --gate
 *       node scripts/check_comic_credentials.mjs --selftest
 */
import fs from 'node:fs';
import os from 'node:os';
import { execFileSync } from 'node:child_process';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = join(dirname(fileURLToPath(import.meta.url)), '..');
const CORE = join(ROOT, 'ohos/entry/src/main/ets/services/TalebookCoreService.ets');
const SVC = join(ROOT, 'ohos/entry/src/main/ets/services/TalebookService.ets');
const STORE = join(ROOT, 'ohos/entry/src/main/ets/services/TalebookServiceStore.ets');
const ACCOUNT = join(ROOT, 'ohos/entry/src/main/ets/services/AccountManager.ets');
const PAGE = join(ROOT, 'ohos/entry/src/main/ets/pages/ComicReaderPage.ets');
const COMIC = join(ROOT, 'ohos/entry/src/main/ets/services/ComicApi.ets');

const FN_URL = 'https://localcow-talebook.zxpc.fnos.net';

/** 按大括号配平抽出函数原文（含签名）。 */
function extractFunction(src, name) {
  const pattern = new RegExp(`(?:export\\s+)?function\\s+${name}\\s*\\(`);
  const match = pattern.exec(src);
  if (match === null) {
    throw new Error(`未找到函数 ${name}`);
  }
  const start = match.index;
  let depth = 0;
  let seenBrace = false;
  for (let i = start; i < src.length; i++) {
    const ch = src[i];
    if (ch === '{') {
      depth++;
      seenBrace = true;
    } else if (ch === '}') {
      depth--;
      if (seenBrace && depth === 0) {
        return src.slice(start, i + 1);
      }
    }
  }
  throw new Error(`函数 ${name} 大括号不配平`);
}

/** 剥掉 ArkTS 类型标注，只留可被 new Function 执行的 JS。 */
function toPlainJs(source) {
  return source
    .replace(/^export\s+/gm, '')
    .replace(/\s+as\s+[A-Za-z_$][\w$.]*(?:<[^>]*>)?(?:\[\])?/g, '')
    .replace(/\)\s*:\s*[A-Za-z_$][\w$<>\[\]| ]*\s*=>/g, ') =>')
    .replace(/\)\s*:\s*[A-Za-z_$][\w$<>\[\]| ]*\s*\{/g, ') {')
    .replace(/([(,]\s*[A-Za-z_$][\w$]*)\s*:\s*[A-Za-z_$][\w$<>\[\]| ]*(?=[,)])/g, '$1')
    .replace(/\b(const|let|var)\s+([A-Za-z_$][\w$]*)\s*:\s*[^=;\n]+=/g, '$1 $2 =');
}

function compileDecision(coreSrc) {
  const body = toPlainJs(extractFunction(coreSrc, 'fnCookieDecision'));
  return new Function(`${body}\nreturn fnCookieDecision;`)();
}

/** 决策边界：返回失败项列表（空数组=通过）。 */
function decisionFails(decision) {
  const out = [];
  const check = (cond, msg) => {
    if (!cond) {
      out.push(msg);
    }
  };
  // 已登录且票到手 → 写入门票（否则请求裸奔）
  const okCase = decision(FN_URL, true, true);
  check(okCase.action === 'apply' && okCase.state === 'ok',
    'FN 域且 hasEntryToken → 必须 apply/ok');
  // 负样本：已登录但票没收割到 —— 不许用空值覆盖旧票，且必须显式报 missing
  const noToken = decision(FN_URL, false, true);
  check(noToken.action === 'keep' && noToken.state === 'missing',
    'FN 域但无 entry-token → 必须 keep/missing（禁止 clear，否则确定性裸奔）');
  // 负样本：地址读不到（未知是不是门后）—— 保留旧票，不许清
  const unknown = decision('', true, false);
  check(unknown.action === 'keep' && unknown.state === 'unknown',
    '地址为空 → 必须 keep/unknown（禁止拿空票清掉可用门票）');
  // 直连不吃门：确认非 FN 才清
  const lan = decision('http://10.0.2.2:58080', true, false);
  check(lan.action === 'clear' && lan.state === 'not-fn',
    '非 FN 直连 → clear/not-fn');
  // 非空且非 FN 也走 clear（与上一条同判据，防「只在空串时清」的半套实现）
  check(decision('http://192.168.1.5:8080', false, false).action === 'clear',
    '非 FN 直连（无票）→ 仍应 clear/not-fn');
  return out;
}

/** 静态钉集成点：返回失败项列表。 */
function integrationFails(srcs) {
  const { core, svc, store, account, page, comic } = srcs;
  const out = [];
  const check = (cond, msg) => {
    if (!cond) {
      out.push(msg);
    }
  };

  // 1) 同步入口带状态返回，且决策函数被真正使用（不是只写不用）
  check(/static async syncFnCookie\(\)\s*:\s*Promise<FnCookieState>/.test(core),
    'syncFnCookie 必须返回 FnCookieState（调用方才能显式失败）');
  check((core.match(/fnCookieDecision\(/g) ?? []).length >= 2,
    'syncFnCookie 必须用 fnCookieDecision 判定（URL 侧 + 票侧各一次）');
  check((core.match(/TalebookCoreService\.applyFnCookie\(''\)/g) ?? []).length === 1,
    "applyFnCookie('') 只能出现在确认非 FN 的分支（未知/缺票不许清）");
  check(core.includes('fnCookieState(): FnCookieState'), '必须暴露 fnCookieState() 供页面判读');

  // 2) 凭据门 = 漫画请求门：getManifest 发请求前必须 await 同步（不是 fire-and-forget）
  const manifestBody = comic.slice(comic.indexOf('static async getManifest('),
    comic.indexOf('static pageImagePath('));
  const syncAt = manifestBody.indexOf('await TalebookCoreService.syncFnCookie()');
  const fetchAt = manifestBody.indexOf('TalebookCoreService.talebookGet(');
  check(syncAt >= 0 && fetchAt > syncAt,
    'ComicApi.getManifest 必须先 await syncFnCookie，再发清单请求');
  check(!/TalebookCoreService\.syncFnCookie\(\);\n\s*const raw/.test(manifestBody)
    || manifestBody.includes('await TalebookCoreService.syncFnCookie()'),
    'syncFnCookie 不得被裸调用（必须 await）');

  // 3) 顺序：kit 当前设备先对齐，再下发 base（下发会立刻触发凭据同步）
  const storeUrlBlock = store.slice(store.indexOf("const url = TalebookServiceStore.secureGet('talebook_url')"),
    store.indexOf('const sonovelUrl = TalebookServiceStore.secureGet(\'sonovel_url\')'));
  const storeKitAt = storeUrlBlock.indexOf('FnConnect.configureFromServiceUrl(url)');
  const storeBaseAt = storeUrlBlock.indexOf("TalebookCoreService.syncBaseUrl('talebook', url)");
  check(storeKitAt >= 0 && storeBaseAt > storeKitAt,
    'applyLocalConfig：必须先 configureFromServiceUrl，再 syncBaseUrl（否则同步拿别台槽）');
  const accKitAt = account.indexOf('FnConnect.configureFromServiceUrl(record.url)');
  const accBaseAt = account.indexOf("TalebookCoreService.syncBaseUrl('talebook', record.url)");
  check(accKitAt >= 0 && accBaseAt > accKitAt,
    'applyIdentity：kit 对齐必须早于 syncBaseUrl');

  // 4) 图片通道补门撞自愈（漫画页图同一条链，实现在 store）
  const imageBody = store.slice(store.indexOf('private static async healImageDoor('),
    store.indexOf('static resolveCoverUrl(cover: string)'));
  check(imageBody.includes('envelope.status !== 403'), '图片通道必须识别 403 门撞');
  check(imageBody.includes('fs.unlinkSync(destPath)'),
    '门页 HTML 已落盘成「图片」，重发前必须先删（否则被当缓存命中）');
  check(imageBody.includes('TalebookService.healFnDoor(envelope)'),
    '图片通道必须复用 JSON 通道的门撞自愈');
  check((imageBody.match(/TalebookServiceStore\.fetchImageOnce\(url, destPath\)/g) ?? []).length === 1,
    '续票后必须重发一次图片请求（且只重发一次，避免风暴）');
  check(store.includes('healImageDoor(envelope, url, destPath)'),
    '取图主链必须接上自愈（否则 healImageDoor 是死代码）');

  // 5) 漫画页显式失败：凭据缺失给可执行提示，而不是服务端门页原文
  const manifestFail = page.slice(page.indexOf('if (!ComicApi.isOk(manifest))'),
    page.indexOf('const pages = ComicApi.parsePages('));
  check(manifestFail.includes("fnCookieState() === 'missing'"),
    '漫画清单失败时必须看门凭据状态（区分凭据缺失与业务错误）');
  check(manifestFail.includes('FnConnect.authHint()'),
    '凭据缺失时必须给可执行的续期提示（复用既有文案源）');
  return out;
}

/**
 * 可执行探针（本地编译，不联网）：证明门凭据真的会被拼进请求 cookie 行。
 * 直接编译 `ohos/third_party/fn_relay/fn_relay.h`（与两套 native 栈同一事实源），
 * 断言：FN 中继域注入、直连不注入、空票不注入。
 */
function nativeCookieProbe() {
  const dir = fs.mkdtempSync(join(os.tmpdir(), 'fncookie-'));
  const cpp = join(dir, 'probe.cpp');
  const bin = join(dir, 'probe');
  const include = join(ROOT, 'ohos/third_party/fn_relay');
  fs.writeFileSync(cpp, `
#include "fn_relay.h"
#include <cstdio>
#include <string>
int fails = 0;
void expect(bool cond, const char *msg) {
    if (!cond) { std::printf("  FAIL %s\\n", msg); fails++; }
}
int main() {
    const std::string fn = "https://cow-talebook.zxpc.fnos.net/api/book/7/comic/pages/0?revision=r1&token=t1";
    const std::string lan = "http://10.0.2.2:58080/api/book/7/comic/pages/0";
    expect(mybooks::fnrelay::isFnRelayUrl(fn), "FN 中继域必须识别为门后（否则 cookie 不注入）");
    expect(!mybooks::fnrelay::isFnRelayUrl(lan), "局域网直连不得当作门后");
    auto lines = mybooks::fnrelay::cookieLines(fn, "entry-token=abc123; fnos-token=xyz");
    expect(lines.size() == 2, "两对 cookie 必须产出两行 Netscape cookie");
    bool hasEntry = false;
    for (const auto &line : lines) {
        if (line.find("cow-talebook.zxpc.fnos.net") == std::string::npos) {
            std::printf("  FAIL cookie 行缺少请求主机（域匹配会失败）\\n");
            fails++;
        }
        if (line.find("entry-token") != std::string::npos &&
            line.find("abc123") != std::string::npos) { hasEntry = true; }
    }
    expect(hasEntry, "门钥匙 entry-token 必须原样进 cookie 行（这是过门凭据）");
    // 注入门在 fnCookieFor（非 FN 域直接返回空串），这里钉住判定本身；
    // 行格式化函数不负责分流，别拿它的输出当方向判断。
    expect(!mybooks::fnrelay::isFnRelayUrl(lan), "直连必须被注入门挡掉");
    expect(mybooks::fnrelay::cookieLines(fn, "").empty(), "空票不得生成 cookie 行");
    if (fails == 0) { std::printf("native-probe-ok\\n"); }
    return fails == 0 ? 0 : 1;
}
`);
  try {
    execFileSync('g++', ['-std=c++17', '-I', include, cpp, '-o', bin], { stdio: 'pipe' });
    const out = execFileSync(bin, { encoding: 'utf8' });
    if (!out.includes('native-probe-ok')) {
      console.log('  FAIL native 探针未通过:' + out);
      return 1;
    }
    console.log('  ok  native 探针：门钥匙确实被拼进 FN 中继请求 cookie（直连/空票不注入）');
    return 0;
  } catch (e) {
    console.log('  FAIL native 探针编译/执行失败: ' + (e && e.message ? e.message : String(e)));
    return 1;
  } finally {
    fs.rmSync(dir, { recursive: true, force: true });
  }
}

function loadSources() {
  return {
    core: fs.readFileSync(CORE, 'utf8'),
    svc: fs.readFileSync(SVC, 'utf8'),
    store: fs.readFileSync(STORE, 'utf8'),
    account: fs.readFileSync(ACCOUNT, 'utf8'),
    page: fs.readFileSync(PAGE, 'utf8'),
    comic: fs.readFileSync(COMIC, 'utf8'),
  };
}

function report(fails) {
  for (const msg of fails) {
    console.log('  FAIL ' + msg);
  }
}

function selftest() {
  // 负样本 1：把「未知地址 → keep」改坏成 clear，决策断言必须报错
  const coreSrc = fs.readFileSync(CORE, 'utf8');
  const mutatedDecision = coreSrc.replace(
    "if (url.length === 0) {\n    return { action: 'keep', state: 'unknown' };",
    "if (url.length === 0) {\n    return { action: 'clear', state: 'unknown' };");
  const decisionBroken = mutatedDecision !== coreSrc
    && decisionFails(compileDecision(mutatedDecision)).length > 0;
  console.log(decisionBroken ? '  ok  负样本：未知地址清空门票会被抓出'
    : '  FAIL 负样本失效：改坏决策后仍全绿');
  if (!decisionBroken) {
    process.exitCode = 1;
  }

  // 负样本 2：把 getManifest 的 await 删掉（退化成 fire-and-forget），静态断言必须报错
  const srcs = loadSources();
  const brokenAuth = srcs.comic.replace(
    'await TalebookCoreService.syncFnCookie();', 'TalebookCoreService.syncFnCookie();');
  const orderBroken = (() => {
    // 把 kit 对齐行整行挪到 syncBaseUrl 之后（不依赖注释/缩进原文）
    const lines = srcs.store.split('\n');
    const kitIdx = lines.findIndex((l) => l.includes('FnConnect.configureFromServiceUrl(url);'));
    if (kitIdx < 0) {
      return false;
    }
    const kitLine = lines.splice(kitIdx, 1)[0];
    const baseIdx = lines.findIndex((l) => l.includes("TalebookCoreService.syncBaseUrl('talebook', url);"));
    if (baseIdx < 0) {
      return false;
    }
    lines.splice(baseIdx + 1, 0, kitLine);
    return integrationFails({ ...srcs, store: lines.join('\n') }).length > 0;
  })();
  const authBroken = integrationFails({ ...srcs, comic: brokenAuth }).length > 0;
  console.log(authBroken ? '  ok  负样本：清单前去掉 await 凭据同步会被抓出'
    : '  FAIL 负样本失效：去 await 后仍全绿');
  console.log(orderBroken ? '  ok  负样本：kit 对齐晚于 base 下发会被抓出'
    : '  FAIL 负样本失效：顺序改坏后仍全绿');
  if (!authBroken || !orderBroken) {
    process.exitCode = 1;
  }
}

const args = process.argv.slice(2);
let failures = 0;
try {
  const srcs = loadSources();
  const decisionFailsList = decisionFails(compileDecision(srcs.core));
  const integrationFailsList = integrationFails(srcs);
  report(decisionFailsList);
  report(integrationFailsList);
  failures += decisionFailsList.length + integrationFailsList.length;
  failures += nativeCookieProbe();
  if (args.includes('--selftest')) {
    selftest();
    failures += process.exitCode === 1 ? 1 : 0;
  }
} catch (e) {
  failures++;
  console.log('  FAIL 执行异常: ' + (e && e.stack ? e.stack : String(e)));
}
console.log(failures === 0
  ? '漫画门凭据门禁通过（决策边界 + 请求门 + 顺序 + 图片自愈均已钉住）'
  : '漫画门凭据门禁失败 ' + failures + ' 项');
process.exit(failures === 0 ? 0 : 1);
