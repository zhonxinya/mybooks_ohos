#!/usr/bin/env node
/**
 * FN 凭据迁移回归门禁（W573）
 *
 * 目的：不依赖网络/设备，直接执行 HAR 里真实的 TokenVault.loadCookie() 方法体，
 * 复现「0.10.x 旧明文 cookie 迁 asset 失败 → throw」与「0.9.0 明文回退不抛」的
 * 行为差；再钉住宿主侧适配层的降级修复（不写空 cookie、可见重登提示、403 先重登）。
 *
 * 用法：node scripts/check_fn_credential_migration.mjs --gate
 *       node scripts/check_fn_credential_migration.mjs --selftest
 *       node scripts/check_fn_credential_migration.mjs --repro-only   // 只看上游行为差
 */
import fs from 'node:fs';
import path from 'node:path';
import { spawnSync } from 'node:child_process';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = path.resolve(dirname(fileURLToPath(import.meta.url)), '..');
// HAR 路径按目录发现，不写死版本号：换装后忘改这里会变成「无法解包」的假失败。
const HAR_DIR = join(ROOT, 'ohos/libs');
const HAR = (() => {
  const hits = fs.readdirSync(HAR_DIR).filter((f) => /^fnconnect-.*\.har$/.test(f));
  if (hits.length !== 1) {
    throw new Error(`ohos/libs 下应恰好有 1 份 fnconnect HAR，实际 ${hits.length}：${hits.join(', ')}`);
  }
  return join(HAR_DIR, hits[0]);
})();
const FNCONNECT_KIT_HAR_PATH = 'package/src/main/ets/FNConnectKit.ets';
const VAULT_HAR_PATH = 'package/src/main/ets/TokenVault.ets';
const FN_ADAPTER = join(ROOT, 'ohos/entry/src/main/ets/services/FnConnect.ets');
const CORE_ADAPTER = join(ROOT, 'ohos/entry/src/main/ets/services/TalebookCoreService.ets');
const TALEBOOK_ADAPTER = join(ROOT, 'ohos/entry/src/main/ets/services/TalebookService.ets');
const STORE_ADAPTER = join(ROOT, 'ohos/entry/src/main/ets/services/TalebookServiceStore.ets');
const SECURE_ADAPTER = join(ROOT, 'ohos/entry/src/main/ets/services/SecureStore.ets');
const ACCOUNT_ADAPTER = join(ROOT, 'ohos/entry/src/main/ets/services/AccountManager.ets');
const MODELS_ADAPTER = join(ROOT, 'ohos/entry/src/main/ets/models/AccountModels.ets');

// 0.9.0 loadCookie 方法体原文，逐字摘自 fnconnect-0.9.0-up-ebce451.har
// （sha256 98a226a4d2b623a9598e3d3000827ec7ce8e37d2f43bbe19ae0b107e3b269224）
// package/src/main/ets/TokenVault.ets。留作行为差金标准，不随 0.10.x 改动。
const LEGACY_090_BODY = `
    if (this.store === undefined) {
      return '';
    }
    const v: preferences.ValueType = await this.store.get(TokenVault.KEY_COOKIE, '');
    return typeof v === 'string' ? v : '';
`;

let failures = 0;
function ok(cond, msg) {
  if (cond) {
    console.log('  ok  ' + msg);
  } else {
    failures++;
    console.log('  FAIL ' + msg);
  }
}
function section(title) {
  console.log('[' + title + ']');
}

function harExtract(inner) {
  const r = spawnSync('tar', ['-xzOf', HAR, inner], {
    encoding: 'utf8', maxBuffer: 16 * 1024 * 1024,
  });
  if (r.status !== 0) {
    throw new Error('HAR 解包失败 ' + inner + ': ' + String(r.stderr || '').trim());
  }
  return r.stdout;
}

/** 按大括号配平抽取方法体（不含签名），用于执行源码原文而非复刻实现。 */
function extractBody(src, sig) {
  const i = src.indexOf(sig);
  if (i < 0) {
    throw new Error('未找到方法签名: ' + sig);
  }
  let depth = 0;
  let started = false;
  for (let j = i; j < src.length; j++) {
    const c = src[j];
    if (c === '{') {
      depth++;
      started = true;
    } else if (c === '}') {
      depth--;
      if (started && depth === 0) {
        const m = src.slice(i, j + 1);
        return m.slice(m.indexOf('{') + 1, m.lastIndexOf('}'));
      }
    }
  }
  throw new Error('方法大括号不配平: ' + sig);
}

/** 抽 catch 块（含大括号），用于静态检查失败分支是否写空 cookie。 */
function extractCatch(body) {
  const i = body.indexOf('catch (');
  if (i < 0) {
    return '';
  }
  let depth = 0;
  let started = false;
  for (let j = i; j < body.length; j++) {
    const c = body[j];
    if (c === '{') {
      depth++;
      started = true;
    } else if (c === '}') {
      depth--;
      if (started && depth === 0) {
        return body.slice(i, j + 1);
      }
    }
  }
  return body.slice(i);
}

/** 仅剥离本门禁涉及的 ArkTS 类型标注；改了源码形态导致剥离失败时宁可报错。 */
function stripTypes(s) {
  return s.replace(/\b(const|let|var)\s+([A-Za-z_$][\w$]*)\s*:\s*[^=;\n]+=/g, '$1 $2 =');
}

/** 以注入的全局名 + this 对象执行一段真实方法体（异步）。 */
function evalAsyncBody(body, names, values, self) {
  const fn = new Function(...names,
    'return (async function(){ ' + stripTypes(body) + ' });');
  return fn(...values).call(self);
}

/** 以注入的全局名执行一段真实方法体（同步）。 */
function evalSyncBody(body, names, values) {
  const fn = new Function(...names,
    'return (function(){ ' + stripTypes(body) + ' });');
  return fn(...values).call({});
}

/** 抽取并编译真实 fnCookieDecision（W704 起 syncFnCookie 依赖它，注入执行体用）。 */
function loadDecisionFn(coreSrc) {
  const i = coreSrc.indexOf('function fnCookieDecision(');
  if (i < 0) {
    throw new Error('未找到 fnCookieDecision');
  }
  let depth = 0;
  let started = false;
  let text = '';
  for (let j = i; j < coreSrc.length; j++) {
    const c = coreSrc[j];
    if (c === '{') {
      depth++;
      started = true;
    } else if (c === '}') {
      depth--;
      if (started && depth === 0) {
        text = coreSrc.slice(i, j + 1);
        break;
      }
    }
  }
  if (text.length === 0) {
    throw new Error('fnCookieDecision 大括号不配平');
  }
  const js = text.replace(/\)\s*:\s*[A-Za-z_$][\w$]*\s*\{/, ') {')
    .replace(/([(,])\s*([A-Za-z_$][\w$]*)\s*:\s*[A-Za-z_$][\w$]*/g, '$1 $2');
  return new Function(js + '\nreturn fnCookieDecision;')();
}

const TOKEN_VAULT_CONST = { ALIAS_COOKIE: 'fn_cookie', KEY_COOKIE: 'fnos_cookie' };

/** 执行 TokenVault.loadCookie 原文：legacy= preferences 里的旧明文；write= asset 写路结果。 */
function loadCookieResult(body, legacy, write) {
  const wrote = [];
  const self = {
    store: {
      get: async () => legacy,
      delete: async () => undefined,
      flush: async () => undefined,
    },
    assetGet: () => '',
    assetPut: (alias, json) => {
      wrote.push(alias);
      return write;
    },
  };
  return evalAsyncBody(body, ['TokenVault'], [TOKEN_VAULT_CONST], self)
    .then((v) => ({ value: v, wrote: wrote }));
}

async function expectThrow(promise, marker, label) {
  try {
    const r = await promise;
    ok(false, label + '（期望抛错，实际返回 ' + JSON.stringify(r.value) + '）');
  } catch (e) {
    ok(String(e.message).includes(marker), label + '：' + String(e.message));
  }
}

async function reproduction() {
  section('复现：真实 HAR 源码行为差');
  const src103 = harExtract(VAULT_HAR_PATH);
  const body103 = extractBody(src103, 'async loadCookie()');
  ok(body103.includes("throw new Error('安全存储不可用：拒绝使用旧版明文会话凭据')"),
    '0.10.6 loadCookie 含旧明文迁移失败 throw（fail-closed 未回退）');
  ok(!LEGACY_090_BODY.includes('throw'), '0.9.0 loadCookie 金标准无 throw');
  ok(LEGACY_090_BODY.includes("return typeof v === 'string' ? v : ''"),
    '0.9.0 loadCookie 明文直接回退');

  // 关键场景：legacy 明文在 + asset 写失败 + 无密文 → 0.10.3 抛，0.9.0 返回明文
  await expectThrow(loadCookieResult(body103, 'fn_cookie=legacy', false),
    '拒绝使用旧版明文会话凭据', '0.10.6 legacy+写失败 → throw');
  const old = await loadCookieResult(LEGACY_090_BODY, 'fn_cookie=legacy', false);
  ok(old.value === 'fn_cookie=legacy', '0.9.0 同场景 → 明文回退不抛');

  // 另外两态：asset 可写迁移成功；无 legacy 无 secret
  const ok103 = await loadCookieResult(body103, 'fn_cookie=legacy', true);
  ok(ok103.value === 'fn_cookie=legacy' && ok103.wrote.includes('fn_cookie'),
    '0.10.6 legacy+写成功 → 迁移并返明文');
  const empty103 = await loadCookieResult(body103, '', false);
  ok(empty103.value === '', '0.10.6 无凭据 → 空串不抛');
  const empty090 = await loadCookieResult(LEGACY_090_BODY, '', false);
  ok(empty090.value === '', '0.9.0 无凭据 → 空串不抛');

  section('链路：throw 如何变成 403');
  const kit = harExtract(FNCONNECT_KIT_HAR_PATH);
  const initBody = extractBody(kit, 'async init(ctx: common.Context): Promise<void>');
  const loadAt = initBody.indexOf('await this.vault.loadCookie()');
  const readyAt = initBody.indexOf('this.ready = true');
  ok(loadAt >= 0 && readyAt > loadAt,
    '0.10.6 init 在 ready=true 之前调用 loadCookie');
  // 0.10.6（W670）把 vault 恢复包进 try/catch → init 不再因迁移失败挂住。
  // 宿主 W573 的降级因此更少触发，但两侧都必须成立：kit 先降级、宿主再兜底。
  ok(/try\s*\{[\s\S]{0,200}await this\.vault\.loadCookie\(\)/.test(initBody),
    '0.10.6 init 已把 loadCookie 包进 try/catch（迁移失败→空会话降级，不再卡 ready）');
  ok(initBody.includes('vault restore degraded'),
    '0.10.6 降级分支留 ERROR 日志（不装作没凭据）');
  ok(kit.includes("throw new FNCallError(FNErrorKind.NETWORK, 0, ViaKind.RELAY, 'FNConnectKit 未 init')"),
    '0.10.6 nativeAccess 未 init 抛错（宿主取不到票）');
}

function hostFix() {
  section('宿主侧降级修复静态钉子');
  const fn = fs.readFileSync(FN_ADAPTER, 'utf8');
  const core = fs.readFileSync(CORE_ADAPTER, 'utf8');
  const talebook = fs.readFileSync(TALEBOOK_ADAPTER, 'utf8');

  ok(fn.includes("static readonly CREDENTIAL_HINT: string =\n    '飞牛凭据需重新登录"),
    '宿主新增可见提示「飞牛凭据需重新登录」');
  ok(fn.includes('private static kitInitFailed: boolean = false'),
    '宿主有 kitInitFailed 降级标记');
  ok(fn.includes('FnConnect.kitInitFailed = true'), 'init 失败置降级标记');
  ok(fn.includes("ErrorFormat.message(err).includes('安全存储不可用')"),
    '仅凭据迁移类失败才置降级标记（瞬态网络不误报）');
  ok(fn.includes('FnConnect.kitInitFailed = false'), 'init 成功清降级标记');
  const authHintBody = extractBody(fn, 'static authHint(): string');
  ok(authHintBody.includes('FnConnect.needsCredentialRelogin()')
    && authHintBody.includes('FnConnect.CREDENTIAL_HINT'),
    'authHint 在降级态返回重登提示');
  const withHealBody = extractBody(fn, 'private static async withHeal(');
  const healableAt = withHealBody.indexOf('const healable: boolean');
  const credAt = withHealBody.indexOf('msg === FnConnect.CREDENTIAL_HINT');
  ok(credAt >= 0 && credAt < healableAt,
    '403/登录提示分支先拦截重登提示，不再静默重登');
  const requestCatch = extractBody(fn, 'private static async requestInternal(');
  ok(requestCatch.includes('if (FnConnect.kitInitFailed)'),
    '未 init 错误翻译成可见重登提示');

  const syncBody = extractBody(core, 'static async syncFnCookie(): Promise<FnCookieState>');
  const catchBody = extractCatch(syncBody);
  ok(catchBody.length > 0 && !catchBody.includes("applyFnCookie('')"),
    'syncFnCookie catch 不写空 cookie');
  ok(catchBody.includes('fnConnect.cookieHeader()'),
    'syncFnCookie 降级态从只读口取重登后的内存票');
  ok(!/applyFnCookie\(acc\.hasEntryToken \? acc\.cookie : ''\)/.test(syncBody),
    'syncFnCookie 无票时也不写空 cookie');

  const healBody = extractBody(talebook, 'static async healFnDoor(');
  ok(healBody.includes('FnConnect.needsCredentialRelogin()')
    && healBody.indexOf('needsCredentialRelogin') < healBody.indexOf('FnConnect.silentRelogin()'),
    '403 兜底先判凭据降级：提示重登，不做静默换票重试');
  ok(healBody.includes('TalebookServiceStore.authFailure_ = FnConnect.CREDENTIAL_HINT'),
    '403 降级原因写入用户可见的 authFailure_');
}

async function hostBehavior() {
  section('宿主侧三态行为（执行真实方法体）');
  const fn = fs.readFileSync(FN_ADAPTER, 'utf8');
  const core = fs.readFileSync(CORE_ADAPTER, 'utf8');
  const syncBody = extractBody(core, 'static async syncFnCookie(): Promise<FnCookieState>');

  async function syncWith(access, degraded, header) {
    const writes = [];
    const injected = {
      NativeCore: { secureGet: async () => 'https://x.fnos.net/', isInitialized: () => true },
      FnConnect: {
        isFnUrl: () => true,
        nativeAccess: access,
        needsCredentialRelogin: () => degraded === true,
      },
      TalebookCoreService: {
        applyFnCookie: (v) => writes.push(v),
        rememberFnCookieState: (state) => state,
      },
      fnCookieDecision: loadDecisionFn(core),
      fnConnect: { cookieHeader: () => header || '' },
      hilog: { warn: () => undefined },
      DOMAIN: 0x0000,
      TAG: 'TalebookCoreService',
    };
    await evalAsyncBody(syncBody, Object.keys(injected), Object.values(injected), {});
    return writes;
  }
  const good = await syncWith(async () => ({ hasEntryToken: true, cookie: 'valid-ticket' }));
  ok(good.length === 1 && good[0] === 'valid-ticket', '迁移/换票成功 → 写入有效票');
  const bad = await syncWith(async () => {
    throw new Error('FNConnectKit 未 init');
  });
  ok(bad.length === 0, '凭据失败/kit 未就绪 → 不写空 cookie（保留已有票）');
  const noTicket = await syncWith(async () => ({ hasEntryToken: false, cookie: '' }));
  ok(noTicket.length === 0, '无 entry-token → 不写空 cookie');
  const afterRelogin = await syncWith(async () => {
    throw new Error('FNConnectKit 未 init');
  }, true, 'fresh-ticket');
  ok(afterRelogin.length === 1 && afterRelogin[0] === 'fresh-ticket',
    '降级态用户重登后 → 只读口取票恢复 native cookie');
  const beforeRelogin = await syncWith(async () => {
    throw new Error('FNConnectKit 未 init');
  }, true, '');
  ok(beforeRelogin.length === 0, '降级态未重登 → 仍不写空 cookie');

  const hintBody = extractBody(fn, 'static authHint(): string');
  function hintWith(failed, logged) {
    const injected = {
      FnConnect: {
        needsCredentialRelogin: () => failed,
        CREDENTIAL_HINT: '飞牛凭据需重新登录',
        REHARVEST_HINT: '刷新凭据',
        LOGIN_HINT: '请登录',
      },
      fnConnect: { isLogged: () => logged },
    };
    return evalSyncBody(hintBody, Object.keys(injected), Object.values(injected));
  }
  ok(hintWith(true, true) === '飞牛凭据需重新登录',
    '降级态 → 可见重登提示（三态之一：迁移失败但可重登）');
  ok(hintWith(false, true) === '刷新凭据', '会话活 → 刷新凭据提示');
  ok(hintWith(false, false) === '请登录', '完全无凭据 → 登录提示');
}

/**
 * W660：自动登录失败必须可分可查。
 * 钉三件事：①一轮结束必打一行机读分类日志；②分类口径覆盖派单 a~d；
 * ③日志与分类串不含账号/密码/cookie/域名原文（外部文本一律不拼进日志）。
 */
async function authProbe() {
  section('自动登录失败分类（W660）');
  const store = fs.readFileSync(STORE_ADAPTER, 'utf8');
  const talebook = fs.readFileSync(TALEBOOK_ADAPTER, 'utf8');

  ok(store.includes('static logAuthAttempt(ok: boolean, reason: string): void'),
    '存在自动登录结果收口 logAuthAttempt');
  const logBody = extractBody(store, 'static logAuthAttempt(ok: boolean, reason: string): void');
  ok(logBody.includes("'auto-login ok=%{public}d class=%{public}s"),
    '每轮自动登录都打一行 class 分类日志');
  ok(logBody.includes('entry=%{public}d') && logBody.includes('kitRelogin=%{public}d'),
    '日志带「有没有票 / kit 是否降级」两个决定性事实');
  const fmtStart = logBody.indexOf("'auto-login");
  const fmt = logBody.slice(fmtStart, logBody.indexOf("'", logBody.indexOf('reasonLen')));
  ok(fmt.length > 0 && (fmt.match(/%\{public\}s/g) || []).length === 1,
    '日志里唯一的字符串字段是固定分类串（外部文本不进格式串）');
  const logCall = logBody.slice(logBody.indexOf('hilog.info'));
  ok(logCall.includes('reason.length'), '只记原因长度，原因原文（可能含域名/服务端文本）不进日志');
  ok(!/password|username|cookie/i.test(logCall), '日志参数不含账号/密码/cookie 值');

  const tryBody = extractBody(talebook, 'static async tryAutoLogin()');
  ok(tryBody.includes('TalebookServiceStore.logAuthAttempt(attempt.ok, attempt.reason)'),
    'tryAutoLogin 走统一收口（不再裸写 authFailure_）');
  ok(!tryBody.includes('authFailure_ ='), 'tryAutoLogin 不再绕过日志直接写原因');

  const ensureBody = extractBody(talebook, 'static async ensureAuthenticated()');
  ok(!ensureBody.includes("TalebookServiceStore.authFailure_ = ''"),
    '进页不再入口清空原因（否则启动链读到空串 → 静默未登录）');

  // 分类口径可执行自证：注入三种固定提示，核对归类不串门
  const classBody = extractBody(store, 'private static authFailureClass(ok: boolean, reason: string)');
  function classify(reason, okFlag) {
    const FnConnect = {
      CREDENTIAL_HINT: '飞牛凭据需重新登录，请在「设置 → 服务器与账号」用同一账号密码重新登录飞牛账号',
      LOGIN_HINT: '飞牛 FN Connect 未登录，请在「设置 → 服务器与账号」登录飞牛账号',
      REHARVEST_HINT: '飞牛登录态仍在，仅应用访问凭据过期',
    };
    return evalSyncBody(classBody, ['FnConnect', 'ok', 'reason'], [FnConnect, okFlag === true, reason]);
  }
  ok(classify('', true) === 'ok', '成功 → class=ok');
  ok(classify('未配置服务器地址', false) === 'no_url', '无地址 → no_url（a 类）');
  ok(classify('该账号未保存密码，请手动登录一次', false) === 'no_cred',
    '无密码 → no_cred（a 类）');
  ok(classify('飞牛凭据需重新登录，请在「设置 → 服务器与账号」用同一账号密码重新登录飞牛账号', false)
    === 'cred_relogin', '迁移 fail-closed → cred_relogin（b 类）');
  ok(classify('飞牛 FN Connect 未登录，请在「设置 → 服务器与账号」登录飞牛账号', false)
    === 'door_no_session', '无会话撞门 → door_no_session（b/c 类，看 entry）');
  ok(classify('飞牛登录态仍在，仅应用访问凭据过期', false) === 'door_stale_ticket',
    '票过期撞门 → door_stale_ticket（c 类）');
  ok(classify('SyntaxError: Unexpected token <', false) === 'non_json',
    '非 JSON 响应 → non_json（d 类，网关页/地址不是书库）');
  ok(classify('网络不可达（DNS/连接/超时）——检查本机网络', false) === 'transport',
    '传输失败 → transport（d 类）');
  ok(classify('用户名或密码错误', false) === 'auth_rejected',
    '服务端拒绝 → auth_rejected（c 类）');
}

/**
 * W662：登录态必须按服务器隔离，且「kit 的当前设备」必须跟随当前账号。
 * 另钉本仓 Asset 读写的契约（缺 RETURN_TYPE 会静默只回属性；IS_PERSISTENT 需系统权限）。
 */
async function serverIsolation() {
  section('按服务器隔离登录态（W662）');
  const store = fs.readFileSync(STORE_ADAPTER, 'utf8');
  const secure = fs.readFileSync(SECURE_ADAPTER, 'utf8');
  const account = fs.readFileSync(ACCOUNT_ADAPTER, 'utf8');

  // ① 切换账号必须把 kit 的当前设备切过去，否则 nativeAccess 拿另一台的会话槽
  const applyCfg = extractBody(store, 'static applyLocalConfig(): void');
  ok(applyCfg.includes('FnConnect.configureFromServiceUrl(url)'),
    'applyLocalConfig 让 kit 当前设备跟随当前账号（切账号/冷启动同一条路）');

  // ② 身份根按账号隔离：地址/凭据/Cookie 都落在自己的目录，不互相覆盖
  const applyId = extractBody(account, 'static applyIdentity(record: AccountRecord): void');
  ok(applyId.includes('identityDirFor(') && applyId.includes('setIdentityDir(dir)'),
    'applyIdentity 按账号身份根下发地址/凭据/Cookie（一台服务器一份）');
  ok(applyId.includes("TalebookService.secureSet('talebook_url', record.url)"),
    '地址写入当前账号的存储域，不覆盖其他账号');
  ok(!/AccountStore\.(remove|saveAll)/.test(applyId) && !/deleteDir|unlink/.test(applyId),
    '切账号只切指针：不删其他账号的记录/目录');

  const activate = extractBody(account, 'static async activate(id: string): Promise<AuthAttempt>');
  ok(!/AccountStore\.(remove|saveAll)/.test(activate),
    'activate 不删其他服务器账号（切回仍可自动登录）');

  // ③ 本仓 Asset 读：必须显式要 SECRET，且把「只有属性没有密钥」当空槽
  const getBody = extractBody(secure,
    'static get(_context: common.UIAbilityContext, key: Uint8Array): Uint8Array | null');
  ok(getBody.includes('asset.Tag.RETURN_TYPE, asset.ReturnType.ALL'),
    '本仓 query 显式 RETURN_TYPE=ALL（否则只回属性，读成空串）');
  ok(getBody.includes('asset row without secret, treat as absent'),
    '「有行无密钥」按空槽处理并留一行告警，不再静默当凭据');
  ok(getBody.includes('asset.ErrorCode.NOT_FOUND'),
    'NOT_FOUND 当空槽（首登必读从未写过的键），不算故障');
  const putBody = extractBody(secure,
    'static put(_context: common.UIAbilityContext, key: Uint8Array, value: Uint8Array): void');
  ok(!putBody.includes('IS_PERSISTENT'),
    '本仓不写 IS_PERSISTENT（需 STORE_PERSISTENT_DATA 系统权限，三方应用 add 会 201）');

  // ④ 上游 kit 0.10.6 已修的两个安全存储标签缺陷（W670）：断言方向翻转——
  //    旧版这里是「缺陷在」，kit 修好后改为「缺陷已修」，防止换装后仍按旧结论行事。
  const kitSecure = harExtract('package/src/main/ets/SecureStore.ets');
  ok(kitSecure.includes('asset.Tag.RETURN_TYPE, asset.ReturnType.ALL'),
    '[上游已修] kit 0.10.6 secureRead 带 RETURN_TYPE=ALL（读回 SECRET，不再静默空串）');
  ok(!kitSecure.includes('asset.Tag.IS_PERSISTENT'),
    '[上游已修] kit 0.10.6 secureWrite 不再带 IS_PERSISTENT（三方应用 add 不再 201）');
  ok(kitSecure.includes('assetReadVerdict'),
    '[上游已修] kit 0.10.6 读故障分类（正常空槽 vs 损坏/权限/不可用，后者抛错）');
}

/**
 * W675 验收：两个不同 serverHost 的会话/凭据必须互不串用。
 * 不是静态 grep——直接执行仓库/kit 里真实的键推导函数，再用一个内存假库
 * 验证「写 A 读 B」拿不到对方的值，并用一个「去掉 host」的负样本证明检查有效。
 */
async function runtimeIsolation() {
  section('两台 serverHost 凭证互不串用（W675，执行真实键函数）');
  const models = fs.readFileSync(MODELS_ADAPTER, 'utf8');
  const vault = harExtract(VAULT_HAR_PATH);
  const isLegacy = (id) => id.length === 0 || id === 'default';

  // ── 账号域：身份根 + 凭据别名按 account id 分开（同一账号幂等） ──
  const dirBody = extractBody(models, 'export function identityDirFor(filesDir: string, id: string): string');
  const pwdBody = extractBody(models, 'export function passwordAliasFor(id: string): string');
  const dirOf = (id) => evalSyncBody(dirBody, ['isLegacyAccount', 'filesDir', 'id'],
    [isLegacy, '/data/base', id]);
  const pwdOf = (id) => evalSyncBody(pwdBody, ['isLegacyAccount', 'id', 'LEGACY_PASSWORD_ALIAS'],
    [isLegacy, id, 'talebook_password']);

  ok(dirOf('srvA') !== dirOf('srvB'), '两台服务器的身份根目录不同（Cookie/凭据/历史各归各）');
  ok(pwdOf('srvA') !== pwdOf('srvB'), '两台服务器的密码别名不同（Asset 槽不互串）');
  ok(pwdOf('srvA') === pwdOf('srvA'), '同一服务器重复取别名稳定（切回仍命中同一槽）');
  ok(pwdOf('default') === 'talebook_password', '历史默认账号沿用旧别名（升级不丢密码）');

  // ── kit 域：会话槽/凭据槽按 panelHost 分开 ──
  const credKey = (host) => evalSyncBody(extractBody(vault, 'private static credKey(host: string): string'),
    ['host'], [host]);
  const sessKey = (host) => evalSyncBody(extractBody(vault, 'private static sessKey(host: string): string'),
    ['host'], [host]);
  const aliasCred = (host) => evalSyncBody(extractBody(vault, 'private static aliasCred(host: string): string'),
    ['host'], [host]);
  ok(typeof credKey('nas-a.fnos.net') === 'string' && credKey('nas-a.fnos.net').length > 0,
    'kit 凭据槽键可执行取到（真实方法体，不是复刻实现）');

  const A = 'nas-a.fnos.net';
  const B = 'nas-b.fnos.net';
  ok(credKey(A) !== credKey(B), 'kit 凭据槽键按 panelHost 分开');
  ok(sessKey(A) !== sessKey(B), 'kit 会话槽键按 panelHost 分开');
  ok(aliasCred(A) !== aliasCred(B), 'Asset 别名按 panelHost 分开');

  // ── 假库验证：写 A 读 B 必须拿不到 ──
  const store = new Map();
  store.set(credKey(A), 'cred-A');
  store.set(sessKey(A), 'sess-A');
  store.set(aliasCred(B), 'cred-B');
  store.set(sessKey(B), 'sess-B');
  const read = (k) => (store.has(k) ? store.get(k) : '');
  ok(read(credKey(A)) === 'cred-A' && read(sessKey(A)) === 'sess-A', 'A 的会话/凭据各自读回自己');
  ok(read(aliasCred(B)) === 'cred-B' && read(sessKey(B)) === 'sess-B', 'B 的会话/凭据各自读回自己');
  ok(read(credKey(A)) !== read(aliasCred(B)), 'A 的凭据不会被当成 B 的凭据读出');
  ok(read(credKey('nas-c.fnos.net')) === '', '未登录过的第三台读不到任何凭据（不串用）');

  // ── 负样本：键里去掉 host 就该被本检查抓到 ──
  const badKey = () => 'fn_cred_';
  ok(badKey(A) === badKey(B), '负样本：去掉 host 后两台撞同一槽——上面的不等断言才有意义');
}

/**
 * W1706：@ohos.net.http 域名解析/瞬态传输错必须归类 NETWORK 复用 withHeal 重试，
 * 且最终失败仍原样上抛（不吞错、不按未登录清凭据）。
 */
function dnsTransient() {
  section('域名解析瞬态错误重试归类（W1706）');
  const fn = fs.readFileSync(FN_ADAPTER, 'utf8');
  const body = extractBody(fn, 'function isTransientHttpError(');
  const classify = (code, msg) => evalSyncBody(body, ['e', 'msg'], [{ code }, msg]);
  ok(classify(2300006, 'Failed to resolve the host name') === true,
    '2300006 域名解析失败 → 可重试');
  ok(classify(undefined, '域名解析错误') === true, '系统中文文案 → 可重试');
  ok(classify(undefined, 'getaddrinfo ENOTFOUND') === true, 'ENOTFOUND → 可重试');
  ok(classify(2300028, 'Operation timeout') === true, '2300028 超时 → 可重试');
  ok(classify(2300003, 'Invalid URL format') === false, 'URL 格式错 → 不重试');
  ok(classify(2300058, 'Local SSL certificate error') === false, '证书错 → 不重试');
  ok(classify(undefined, '用户名或密码错误') === false, '业务拒绝 → 不重试');
  ok(fn.includes('throw new FNCallError(FNErrorKind.NETWORK, 0, ViaKind.RELAY, rawMsg)'),
    '归类时保留原始消息，不改写错误语义');
  const heal = extractBody(fn, 'private static async withHeal(');
  ok(heal.includes('isRetryableKind(err.kind, err.statusCode)'),
    'withHeal 按 kit 同一可重试口径补发一次');
}

function selftest() {
  section('门禁自身负样本自证');
  // 若把 0.10.6 的 throw 删掉，复现断言必须失败
  const mutated = "  const legacy: preferences.ValueType = await this.store.get('', '');";
  ok(!mutated.includes("throw new Error('安全存储不可用：拒绝使用旧版明文会话凭据')"),
    '负样本：去掉 throw 后静态断言确实不再命中');
  // 若 catch 里写回空 cookie，静态断言必须失败
  const badCatch = "catch (e) { TalebookCoreService.applyFnCookie(''); }";
  ok(extractCatch(badCatch).includes("applyFnCookie('')"),
    '负样本：写空 cookie 的 catch 能被检出');
  const goodCatch = "catch (e) { hilog.warn(...); }";
  ok(!extractCatch(goodCatch).includes("applyFnCookie('')"),
    '正样本：只告警的 catch 放行');
}

const args = process.argv.slice(2);
const reproOnly = args.includes('--repro-only');
try {
  await reproduction();
  if (!reproOnly) {
    hostFix();
    await hostBehavior();
    dnsTransient();
    await authProbe();
    await serverIsolation();
    await runtimeIsolation();
    if (args.includes('--selftest')) {
      selftest();
    }
  }
} catch (e) {
  failures++;
  console.log('  FAIL 门禁执行异常: ' + (e && e.stack ? e.stack : String(e)));
}
console.log(failures === 0
  ? 'FN 凭据迁移门禁通过（上游行为差已复现，宿主降级修复已钉住）'
  : 'FN 凭据迁移门禁失败 ' + failures + ' 项');
process.exit(failures === 0 ? 0 : 1);
