import { common } from '@kit.AbilityKit';
import { http } from '@kit.NetworkKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { util } from '@kit.ArkTS';
import {
  fnConnect, FNCallError, FNErrorKind, FnNativeAccess, FNCredential, FnAccessEvent,
  FNConnectionStatus, isFnServiceUrl, fnIdOfServiceUrl, fnIdToPanelHost, isRetryableKind,
  ViaKind, FN_KIT_VERSION
} from 'fnconnect';
import { ErrorFormat } from '../utils/ErrorFormat';
import { logAsyncFailure } from '../utils/AsyncGuard';

const TAG: string = 'FnConnect';
const DOMAIN: number = 0x0000;
// 与 kit Types 同名常量（未导出，字面量对齐 RelayClient 门判定）
const FN_DOOR_MARKER: string = 'FN Connect 访问提示';

/** @ohos.net.http 瞬态传输码：域名解析/连接/超时/收发；仅为复用 withHeal 一次退火重试。 */
function isTransientHttpError(e: Record<string, Object>, msg: string): boolean {
  const code: number = Number(e['code']);
  if (code === 2300006 || code === 2300007 || code === 2300028
    || code === 2300055 || code === 2300056) {
    return true;
  }
  return /域名解析|ENOTFOUND|EAI_AGAIN|getaddrinfo|Could not resolve|dns\(|超时|timeout/i.test(msg);
}

/** 经 FN 通道取回的一次响应（与原生 http 出口对齐的最小三元组）。 */
export interface FnResponse {
  status: number;
  body: string;
  bytes: ArrayBuffer | null;
}

/**
 * FN Connect 中继接入层（计划#254）。
 *
 * 判定与调度分离：本文件只做「是不是 FN 域名 → 向 kit 要过门凭据、错误翻译成
 * 人话」；登录、entry-token 收割、静默重登由 fnconnect HAR 承担。数据通道
 * URL 零改写直连（任务#2081，见 requestInternal 注释），不走 kit 的 `?api=` 折算。
 * 隐私约束：真实 FN ID / 服务域名只存在于设备安全存储（sonovel_url 等配置键），
 * 本文件与 kit 内不得出现任何具体设备标识。
 */
export class FnConnect {
  /** 未登录/会话失效时的用户可读指引（settings 页补 FN 登录入口前，先指路） */
  static readonly LOGIN_HINT: string =
    '飞牛 FN Connect 未登录，请在「设置 → 服务器与账号」登录飞牛账号';
  // #2096 重启后体验：会话仍在、仅应用访问凭据（entry-token）过期时，一键续期即可。
  // #2124 起该动作 = 零输入「刷新凭据」（kit v0.5.0 loginSaved 登录链内换票，
  // 自动填库存凭据，无 WebView），无需重输账号密码。
  static readonly REHARVEST_HINT: string =
    '飞牛登录态仍在，仅应用访问凭据过期——在「设置 → 服务器与账号」点「刷新凭据」一键续期即可（无需重输账号密码）';
  /** 0.10.x 旧明文凭据迁 asset 失败 → kit init 挂、取不到票：必须显式重登后再重试。 */
  static readonly CREDENTIAL_HINT: string =
    '飞牛凭据需重新登录，请在「设置 → 服务器与账号」用同一账号密码重新登录飞牛账号';
  /** FN 门页 HTML 标记（数据通道 403 判门用）：门面与 talebook native 信封共用此事实源 */
  static readonly DOOR_MARKER: string = FN_DOOR_MARKER;

  private static initPromise: Promise<void> | null = null;
  /** kit init 失败后的明确降级标记：仅凭据迁移类失败置位，瞬态网络失败不误报 */
  private static kitInitFailed: boolean = false;

  static needsCredentialRelogin(): boolean {
    return FnConnect.kitInitFailed;
  }
  // kit 门钥匙值变更广播的宿主钩子（默认空转）；由 onAccessChanged 注入。
  // 不直接 import 消费方（TalebookCoreService→FnConnect 已单向依赖，反向即成环）。
  private static accessChangedHook: () => void = (): void => {};

  /** 注册门钥匙变更回调（须在 init 前调用才会收到启动链内首波广播） */
  static onAccessChanged(fn: () => void): void {
    FnConnect.accessChangedHook = fn;
  }

  // 门钥匙变更多订阅者（UI 消费：登录区状态行等）。与 bizWatchers 同型；
  // kit v0.7.0 T5 后面板 cookie 迟到合并也走值变更广播，isLogged 判定
  // （hasLiveSession）可能在页面挂载后才翻转，静态快照会滞留旧值。
  private static accessWatchers: Array<() => void> = [];

  static addAccessWatcher(cb: () => void): void {
    FnConnect.accessWatchers.push(cb);
  }

  static removeAccessWatcher(cb: () => void): void {
    const k: number = FnConnect.accessWatchers.indexOf(cb);
    if (k >= 0) {
      FnConnect.accessWatchers.splice(k, 1);
    }
  }

  // ── FN 数据通道连通实证（状态徽标消费）──
  // #2081 起数据通道走原生 http 零改写直连、不经 kit dispatch，kit 的
  // connectionStatus 快照对 mybooks 永远缺「过门成功」结论（lastVia 恒空、
  // verifyRun 又因服务表空而短路）。宿主收发的响应才是唯一连通实证：
  // 2xx/3xx 到达即记一笔，并唤醒订阅方（kit 侧无宿主回灌口，不动上游）。
  private static lastBizAt: number = 0;
  private static bizWatchers: Array<() => void> = [];

  /** 距最近一次 FN 数据通道成功响应（ms）；-1=本进程从未有过 */
  static bizAgeMs(): number {
    return FnConnect.lastBizAt === 0 ? -1 : Date.now() - FnConnect.lastBizAt;
  }

  static addBizWatcher(cb: () => void): void {
    FnConnect.bizWatchers.push(cb);
  }

  static removeBizWatcher(cb: () => void): void {
    const k: number = FnConnect.bizWatchers.indexOf(cb);
    if (k >= 0) {
      FnConnect.bizWatchers.splice(k, 1);
    }
  }

  /**
   * talebook 主通道（C++ libcurl，不经本文件 http 链）的证据入口：调用方带
   * 信封里的真实 HTTP status 与当前 base，2xx/3xx 且 FN 域 = 门已放行。
   */
  static noteFnEvidence(status: number, base: string): void {
    if (status >= 200 && status < 400 && isFnServiceUrl(base)) {
      FnConnect.noteBiz();
    }
  }

  /**
   * mybooks_core 通道（NativeCore.talebookGet）实证入口：HTTP status 藏在
   * core native 不外露，promise 成功 resolve=服务端回了可解析业务响应=已过门。
   * 非飞牛域账号不渲染徽标（FnViaChip 自门控），记录无害。
   */
  static noteCoreBiz(): void {
    FnConnect.noteBiz();
  }

  /** 数据通道过门成功收口：记证据 + 唤醒订阅者（看门狗异常绝不影响数据链） */
  private static noteBiz(): void {
    FnConnect.lastBizAt = Date.now();
    for (let i = 0; i < FnConnect.bizWatchers.length; i++) {
      try {
        FnConnect.bizWatchers[i]();
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'biz watcher failed');
      }
    }
  }

  /**
   * 是否 FN Connect 服务域名。0.2.0 起直接委托 kit 的 isFnServiceUrl（#2036）：
   * 与 callUrl/nativeAccess 同一事实源，宿主判定与 kit 判定不可能再分裂（#1952）。
   * 供各服务在「原生直连」与「FN 改道」之间分流。
   */
  static isFnUrl(url: string): boolean {
    return isFnServiceUrl(url);
  }

  /** App 启动时由 EntryAbility 调一次；重复调用无副作用（kit 内部也有幂等 ready） */
  static init(context: common.Context): Promise<void> {
    if (FnConnect.initPromise === null) {
      // 主链启动序（#2073 定调，kit v0.5.0 去 ArkWeb 口径）：init 后尽力 loginSaved
      // 静默续登——登录链自带同连接换票（#2120），成功即槽内有活票，全程零 WebView；
      // 凭据持久化 kit 内部已自动（#2075），填过一次就不再问。
      // 无凭据/失败一律吞掉不上抛、绝不连打（面板风控 #1989），未登录维持现状，
      // 显式登录入口（原生表单）不变。跨 App 共享已降级 legacy，本宿主不接 consumer。
      const firstInit: Promise<void> = (async (): Promise<void> => {
        await fnConnect.init(context);
        // kit v0.5.1 #2130：门钥匙（entry-token cookie）值被替换即广播——登录/链内换票/
        // 桥接/登出四写入点全覆盖。本宿主把 native 双栈（mybooks_core + entry）的 cookie
        // 缓存挂在 TalebookCoreService.syncFnCookie，同步时机仅启动/登录/base 变更；
        // kit dispatch 链内静默换票后 native 缓存仍是旧死票 → 业务 403（suwayomi #2127
        // 定罪同款）。订阅按值比对，同值写不发，事件零 secret 可安全入日志。
        fnConnect.addAccessChangedCb((e: FnAccessEvent): void => {
          hilog.info(DOMAIN, TAG, 'fn access changed hasEntry=%{public}d reason=%{public}s',
            e.hasEntryToken ? 1 : 0, e.reason);
          FnConnect.accessChangedHook();
          // UI 多订阅者（状态行等）：逐个 try，任一消费方异常绝不断广播链
          for (let i = 0; i < FnConnect.accessWatchers.length; i++) {
            try {
              FnConnect.accessWatchers[i]();
            } catch (w) {
              hilog.warn(DOMAIN, TAG, 'access watcher failed');
            }
          }
        });
        try {
          await fnConnect.loginSaved();
        } catch (e) {
          // 吞掉 = 未登录维持现状。kit@v0.5.0 起冷启动「会话活+门钥匙死」在有库存
          // 凭据时走静默重登自愈（#2120 反转），抛到这里的只剩无凭据现场——仍不连打
          // （面板风控），首个业务 call 由下方 #2096 分流给出 REHARVEST_HINT，
          // 用户在登录区填表单或「刷新凭据」即可。
          const err: FNCallError = e as FNCallError;
          hilog.info(DOMAIN, TAG, 'fn kit startup loginSaved kind=%{public}s reharvest=%{public}d',
            err.kind, err.reharvest ? 1 : 0);
        }
      })();
      FnConnect.initPromise = firstInit.then((): void => {
        // 0.10.0 起 kit 导出 FN_KIT_VERSION：启动日志直接记录实际版本，
        // 便于核对「声明 = 实物 = 依赖解析」三处升级是否真的生效。
        FnConnect.kitInitFailed = false;
        hilog.info(DOMAIN, TAG, 'fnconnect kit ready version=%{public}s', FN_KIT_VERSION);
      }).catch((e: Object): void => {
        // 失败不缓存（「失败后长时间无法自动恢复」根因）：启动瞬间网络未就绪等瞬态
        // 会让 firstInit 一抛，若 initPromise 停在 rejected 态，此后所有入口
        // await 到的都是同一旧 rejection，kit init 永不重试，FN 通道整体瘫痪到
        // 重启应用为止。清槽让下一个入口重新走 init；kit init 自身幂等。
        // 本 promise 以 resolve 收尾：当前请求继续走 requestInternal 自行失败，
        // 由 withHeal 分类兜底。
        FnConnect.initPromise = null;
        const err: Error = e instanceof Error ? e : new Error(String(e));
        // HAR 0.10.x fail-closed：旧明文 cookie 迁 asset 失败会抛「安全存储不可用」。
        // kit 的 ready 停在 false（宿主改不了私有位），nativeAccess 一律抛「未 init」，
        // 后续 syncFnCookie 会把空票灌进 native → 网关 403。这里明确降级，
        // 由 authHint/403 兜底给出「重登后再重试」的可见路径。
        if (ErrorFormat.message(err).includes('安全存储不可用')) {
          FnConnect.kitInitFailed = true;
          hilog.warn(DOMAIN, TAG, 'fn credential migration failed, relogin required');
        }
        hilog.warn(DOMAIN, TAG, 'fn kit init failed, retry on next entry: %{public}s',
          ErrorFormat.message(err));
      });
    }
    return FnConnect.initPromise;
  }

  /** 文本/JSON 通道：GET 或带 body 的写调用。非 2xx 不抛错，返回 status 由调用方走既有文案。 */
  static request(url: string, method: http.RequestMethod = http.RequestMethod.GET,
    body?: string, timeoutMs?: number): Promise<FnResponse> {
    return FnConnect.withHeal(url, method, body, false, timeoutMs);
  }

  /** 二进制通道（EPUB 成品下载等）：bytes 原样返回，utf-8 解码污染不存在 */
  static requestBytes(url: string, timeoutMs: number): Promise<FnResponse> {
    return FnConnect.withHeal(url, http.RequestMethod.GET, undefined, true, timeoutMs);
  }

  /**
   * 连接成功率自愈（公开通道统一包裹，调用方零改动）：首拍失败分两类——
   * ① 门撞/钥匙死（LOGIN/REHARVEST hint）→ silentRelogin 链内换票重签
   *   （#2452 门等价裁决后程序票可过门；并发换票由 kit #2174 单飞合并防风暴），
   *   续票失败（会话真死）保留原「请登录」语义不硬试；
   * ② 瞬时错误（NETWORK/408/429/5xx，kit isRetryableKind 口径）→ 退火 400ms。
   * 两类都只补发一次；业务 4xx 拒绝不在名单（连打错误凭据触发面板风控 #1989）。
   * kit 0.8.0 注：#2233 entry-key 空闲超时已在 kit 内先换票再用，「长闲置首呼必死
   * 403」不再进 REHARVEST_HINT——此分支收窄为面板侧真撤票的兜底，语义只减不删。
   */
  private static async withHeal(url: string, method: http.RequestMethod,
    body: string | undefined, expectBytes: boolean, timeoutMs?: number): Promise<FnResponse> {
    let firstErr: Error = new Error('fn request failed');
    try {
      return await FnConnect.requestInternal(url, method, body, expectBytes, timeoutMs);
    } catch (e) {
      // arkts-limited-throw：上抛物必须是 Error（非 Object）
      firstErr = e instanceof Error ? e as Error : new Error(String(e));
      const msg: string = ErrorFormat.message(firstErr);
      if (msg === FnConnect.CREDENTIAL_HINT) {
        // kit 未就绪，静默续登同样不可用；提示交给 UI，用户显式重登后由上层重试。
        throw firstErr;
      }
      const healable: boolean = msg === FnConnect.LOGIN_HINT || msg === FnConnect.REHARVEST_HINT;
      if (healable) {
        try {
          await FnConnect.silentRelogin();
        } catch (r) {
          // 会话真死：换票不可能，原样上抛「请登录」，不放大失败
          throw firstErr;
        }
      } else {
        const err: FNCallError | undefined = firstErr instanceof FNCallError ? firstErr as FNCallError : undefined;
        if (err === undefined || !isRetryableKind(err.kind, err.statusCode)) {
          throw firstErr;
        }
        await FnConnect.sleepMs(400);
      }
    }
    hilog.info(DOMAIN, TAG, 'fn channel heal-retry once');
    return await FnConnect.requestInternal(url, method, body, expectBytes, timeoutMs);
  }

  /** 退火计时（Promise 定时一次，无周期句柄） */
  private static sleepMs(ms: number): Promise<void> {
    return new Promise<void>((resolve: () => void): void => {
      // ponytail: 一次性 sleep(resolve) 随 Promise 自然收敛，无组件/服务生命周期可清理；取消需引入 AbortSignal
      setTimeout((): void => {
        resolve();
      }, ms);
    });
  }

  /**
   * 数据通道形态（任务#2081，suwayomi_flutter docs/20 §2 host 矩阵实证）：
   * 应用子域的 `/?api=<折算路径>` 中继形态**不通**——门放行后上游收到的是
   * `/?api=...` 本身，返回应用入口 HTML（客户端表现为「所有 API 解析报错」）。
   * 正确协议 = URL 零改写直连原生路径，凭据为整套 cookie
   * （含门钥匙 entry-token，域=.<FN ID>.<云根>，应用子域天然覆盖）。
   * #2120 起 entry-token 由登录链内程序化换票签发（#2452 门等价：程序票≡浏览器票，
   * 无需 WebView 收割）。kit 继续负责选路凭据出口（nativeAccess）与登录/换票；
   * 数据请求走本地 http。
   */
  private static async requestInternal(url: string, method: http.RequestMethod,
    body: string | undefined, expectBytes: boolean, timeoutMs: number | undefined): Promise<FnResponse> {
    let req: http.HttpRequest | null = null;
    try {
      if (FnConnect.initPromise !== null) {
        await FnConnect.initPromise;
      }
      // 未登录在这里抛 NOT_LOGGED，统一翻成 LOGIN_HINT
      const acc: FnNativeAccess = await fnConnect.nativeAccess(url);
      if (!acc.hasEntryToken) {
        // 旧「仅浏览器流程才拿得到门钥匙」定罪已被 #2452/#2120 推翻（登录链内换票）。
        // 走到这里只剩早期版本存下的无票会话：nativeAccess 未抛 NOT_LOGGED 说明
        // 会话在 → authHint 翻成「刷新凭据」一键续期。
        hilog.warn(DOMAIN, TAG, 'fn access missing entry-token, silent relogin required');
        throw new Error(FnConnect.authHint());
      }
      const header: Record<string, string> = {
        'Accept': 'application/json',
        'Cookie': acc.cookie,
      };
      if (method !== http.RequestMethod.GET && method !== http.RequestMethod.DELETE
        && method !== http.RequestMethod.HEAD) {
        header['Content-Type'] = 'application/json';
      }
      const opts: http.HttpRequestOptions = {
        method: method,
        header: header,
        expectDataType: expectBytes ? http.HttpDataType.ARRAY_BUFFER : http.HttpDataType.STRING,
        connectTimeout: 5000,
        readTimeout: timeoutMs !== undefined ? timeoutMs : 30000,
      };
      if (body !== undefined && body.length > 0) {
        opts.extraData = body;
      }
      req = http.createHttp();
      const resp: http.HttpResponse = await req.request(url, opts);
      const code: number = resp.responseCode;
      let text: string = '';
      let bytes: ArrayBuffer | null = null;
      if (expectBytes) {
        bytes = resp.result instanceof ArrayBuffer ? resp.result as ArrayBuffer : new ArrayBuffer(0);
        // 二进制 403 也可能是 FN 门页：解码头部 4KB 供门判定
        if (code === 403 && bytes.byteLength > 0) {
          const head: Uint8Array = new Uint8Array(bytes, 0,
            bytes.byteLength < 4096 ? bytes.byteLength : 4096);
          text = util.TextDecoder.create('utf-8', { ignoreBOM: true }).decodeToString(head);
        }
      } else {
        text = typeof resp.result === 'string' ? resp.result as string : '';
      }
      if (code === 403 && text.indexOf(FN_DOOR_MARKER) >= 0) {
        // 带票仍撞门 = entry-token 过期/被轮转；会话在则「重新收割」，否则「登录」
        throw new Error(FnConnect.authHint());
      }
      // 非 2xx 不抛错：status/body 原样返回，调用方走既有 httpErrorMessage 文案
      if (code >= 200 && code < 400) {
        FnConnect.noteBiz();
      }
      return { status: code, body: text, bytes: bytes };
    } catch (e) {
      if (e instanceof Error && (e.message === FnConnect.LOGIN_HINT
        || e.message === FnConnect.REHARVEST_HINT)) {
        throw e;
      }
      const rawMsg: string = ErrorFormat.message(e as Object);
      if (isTransientHttpError(e as Record<string, Object>, rawMsg)) {
        // @ohos.net.http 的 2300006（域名解析失败）等传输错不是 kit FNCallError，
        // 旧路径绕过 withHeal 直接把系统原文甩给 UI；归类 NETWORK 只复用 400ms
        // 退火重试，最终失败仍原样上抛，不吞错、不按未登录清凭据。
        throw new FNCallError(FNErrorKind.NETWORK, 0, ViaKind.RELAY, rawMsg);
      }
      const err: FNCallError | undefined = e instanceof FNCallError ? e as FNCallError : undefined;
      if (err !== undefined) {
        hilog.warn(DOMAIN, TAG, 'fn access failed: %{public}s', err.message);
        if (FnConnect.kitInitFailed) {
          // 「FNConnectKit 未 init」对业务不可读，翻成可执行的重登提示。
          throw new Error(FnConnect.CREDENTIAL_HINT);
        }
        // #2096：优先用 kit 的 reharvest 标志（#2091 权威判定「密钥失效会话存活」），
        // 其次 needsLogin 走 authHint 按 isLogged 分流，最后回退原 hint
        throw new Error(err.reharvest ? FnConnect.REHARVEST_HINT
          : (err.needsLogin ? FnConnect.authHint()
            : (err.hint.length > 0 ? err.hint : err.message)));
      }
      throw new Error(ErrorFormat.message(e as Object));
    } finally {
      if (req !== null) {
        req.destroy();
      }
    }
  }

  /** 登录态（配置页展示用；kit 恢复持久会话后为 true） */
  static isLogged(): boolean {
    return fnConnect.isLogged();
  }

  /**
   * 只读事实：kit 槽里当前是否有可用门钥匙（entry-token）。
   * 自动登录失败分类用「有没有票」，**绝不返回/输出票值本身**。
   */
  static hasEntryToken(): boolean {
    try {
      return fnConnect.snapshot().hasEntryToken;
    } catch (e) {
      return false;
    }
  }

  /**
   * 连接状态聚合（kit #2006）：语义态 + 一行标签 + 通道事实，不做分通道实测。
   * 等 init 链完成再读快照，避免启动期把「会话尚在恢复」误报成未登录。
   */
  static async connectionStatus(): Promise<FNConnectionStatus> {
    if (FnConnect.initPromise !== null) {
      await FnConnect.initPromise;
    }
    return fnConnect.connectionStatus();
  }

  /** 状态变化订阅：kit 按键（state/via/sessionOk/网络事实/登录态）去重广播 */
  static addConnectionStatusCb(cb: (s: FNConnectionStatus) => void): void {
    fnConnect.addConnectionStatusCb(cb);
  }

  static removeConnectionStatusCb(cb: (s: FNConnectionStatus) => void): void {
    fnConnect.removeConnectionStatusCb(cb);
  }

  /**
   * #2096 登录态分流提示：会话存活（kit isLogged）但过门失败 = entry-token 过期，
   * 提示「重新收割」一键续期；彻底无会话才提示「登录」。
   * 数据通道（requestInternal）的过门失败点统一走这里取文案。
   */
  static authHint(): string {
    if (FnConnect.needsCredentialRelogin()) {
      return FnConnect.CREDENTIAL_HINT;
    }
    return fnConnect.isLogged() ? FnConnect.REHARVEST_HINT : FnConnect.LOGIN_HINT;
  }

  /**
   * 板上实测修复（#2096 验证轮）：新装机 kit 出厂 panelHost=''，任何面板域
   * 调用（登录/换票）都无从寻址。开登录层前用表单里的 FN 服务 URL 折算 FN ID
   * 并 configureByFnId 同步 panelHost（kit 公开入口，同设备重复设置零副作用），
   * 首登前即可直登。非 FN URL / 解析失败返回 false，调用方不依赖返回值。
   */
  static configureFromServiceUrl(url: string): boolean {
    const id: string = fnIdOfServiceUrl(url);
    if (id.length === 0) {
      return false;
    }
    try {
      fnConnect.configureByFnId(id);
      return true;
    } catch (e) {
      return false;
    }
  }

  /**
   * #2096 库存飞牛凭据（kit getSavedCredential，#2075 持久化闭环）：
   * UI 用于回显「已记住账号」与「刷新凭据」按钮的可用性判定（loginSaved
   * 内部自取库存凭据，本口只服务展示层，pass 绝不出 UI/日志）。
   * 等 init 链完成（vault 恢复）；读失败/无凭据返回 null，绝不抛。
   */
  static async savedCredential(): Promise<FNCredential | null> {
    if (FnConnect.initPromise !== null) {
      await FnConnect.initPromise;
    }
    try {
      return await fnConnect.getSavedCredential();
    } catch (e) {
      return null;
    }
  }

  /**
   * native 桥接事实（计划#254 阶段2）：为自带请求栈的宿主（talebook libcurl）取
   * 「已过门」访问事实——纯内存读，无网络探测；等 init 链完成（kit 会话恢复）。
   */
  static async nativeAccess(url: string): Promise<FnNativeAccess> {
    if (FnConnect.initPromise !== null) {
      await FnConnect.initPromise;
    }
    return fnConnect.nativeAccess(url);
  }

  /**
   * 程序化登录飞牛账号（免浏览器）。kit v0.5.0 起登录链自带同连接换票
   * （#2120），成功即槽内有活 entry-token。凭据由用户在配置页输入、kit 的
   * TokenVault（AssetStore）保管，本层不留存；成功后 FN 域调用自动可用。
   *
   * 显式登录必须强制真实认证：loginByFnId 在 sessionOk=true 时幂等短路，
   * 既不校验也不保存新密码；改密后若短路，自动重登会一直拿旧凭据失败。
   */
  static async login(fnId: string, username: string, password: string): Promise<void> {
    if (FnConnect.initPromise !== null) {
      await FnConnect.initPromise;
    }
    try {
      fnConnect.configureByFnId(fnId);
      await fnConnect.loginDirect(username, password);
    } catch (e) {
      const err: FNCallError | undefined = e instanceof FNCallError ? e as FNCallError : undefined;
      throw new Error(err !== undefined && err.hint.length > 0 ? err.hint
        : ErrorFormat.message(e as Object));
    }
  }

  /** 服务 URL → FN ID（登录表单折算用；非 FN 域返回 ''） */
  static fnIdOf(url: string): string {
    return fnIdOfServiceUrl(url);
  }

  /** 登录层副标题：「正在向 <面板域> 登录」；解析失败给通用文案 */
  static panelCaption(url: string): string {
    const id: string = fnIdOfServiceUrl(url);
    return id.length > 0 ? `正在向 ${fnIdToPanelHost(id)} 登录` : '飞牛面板';
  }

  /** 宿主持有的续登单飞：门 403 并发时只跑一条链，避免多次换票互相轮替 */
  private static reloginFlight: Promise<void> | null = null;

  /**
   * 零输入静默续登（#2124「刷新凭据」入口）：库存凭据 → kit loginSaved，
   * 幂等短路与链内换票全自带。原样上抛错误对象，由 UI 走 describeFailure 翻译。
   *
   * ⚠️ loginSaved 在「会话活 + sessionOk=true」时是幂等短路，**不换 entry-token**；
   * 而 mybooks 数据通道走原生 http 直连、不经 kit dispatch，kit 的 #2233 空闲
   * 换票不会生效。空闲超时后撞门的自动重登因此只拿到「免重复登录」假成功，
   * 重发仍是同一张死票。这里在 loginSaved 之后强制 harvestEntryToken 重签一张
   * （库存凭据自取，零输入），access 广播再驱动 native 双栈重灌 cookie。
   * 并发调用合并为一条航班：换票会触发全局轮替，多链并发等于自家踢自家。
   */
  static async silentRelogin(): Promise<void> {
    if (FnConnect.initPromise !== null) {
      await FnConnect.initPromise;
    }
    if (FnConnect.reloginFlight !== null) {
      return FnConnect.reloginFlight;
    }
    const flight: Promise<void> = (async (): Promise<void> => {
      // 先补会话层：会话真死时 loginSaved 走完整登录链（链内自带一张票）；
      // 会话尚活时幂等短路，下面的 harvest 才是真正的续期动作。
      // 无论上一步是否新签：走到续登说明已有请求撞门/用户显式刷新，票必须
      // 强制重签一张——票龄小仍可能已被同机/他端登录轮替吊销。
      await fnConnect.loginSaved();
      await fnConnect.harvestEntryToken();
    })();
    FnConnect.reloginFlight = flight;
    try {
      await flight;
    } catch (e) { logAsyncFailure('FnConnect.silentRelogin', e as Object); } finally {
      if (FnConnect.reloginFlight === flight) {
        FnConnect.reloginFlight = null;
      }
    }
  }

  /** 主动续票阈值：比 kit #2233 的 5 分钟提前 1 分钟，留出换票 RTT */
  private static readonly ACCESS_REFRESH_MS: number = 4 * 60 * 1000;

  /**
   * 数据通道主动续票（kit #2233 的宿主侧补齐）：原生 http/core 直连不经 kit
   * dispatch，kit 的空闲换票永不触发。base 为非 FN 域直接跳过。
   * 返回 true=本次真的换了票，调用方需再同步 native cookie（广播是异步的）。
   * 失败静默返回 false：主动续票不能阻塞业务，撞门仍有被动链兜底。
   */
  static async ensureAccessFresh(base: string): Promise<boolean> {
    if (!FnConnect.isFnUrl(base)) {
      return false;
    }
    if (FnConnect.initPromise !== null) {
      await FnConnect.initPromise;
    }
    const snap = fnConnect.snapshot();
    if (!snap.logged) {
      return false;
    }
    if (snap.hasEntryToken && snap.entryTokenAgeMs >= 0) {
      if (snap.entryTokenAgeMs < FnConnect.ACCESS_REFRESH_MS) {
        return false;
      }
      const bizAge: number = FnConnect.bizAgeMs();
      if (bizAge >= 0 && bizAge < FnConnect.ACCESS_REFRESH_MS) {
        return false; // 近期有成功流量续着票，不必多烧一次认证
      }
    }
    try {
      await FnConnect.silentRelogin();
      return true;
    } catch (e) {
      hilog.info(DOMAIN, TAG, 'proactive access refresh failed');
      return false;
    }
  }

  /**
   * 失败翻译：FNCallError 只暴露 kit 的 hint（面向用户的降级说明，如「应用凭据
   * 未刷新」#2057）或错误分类 kind——原始 message 可能含现场信息，不进 UI；
   * 本层门面抛出的 Error 消息本身已是脱敏文案（login/authHint 同款约定），直展。
   */
  static describeFailure(e: Object, fallback: string): string {
    const err: FNCallError | undefined = e instanceof FNCallError ? e as FNCallError : undefined;
    if (err !== undefined) {
      return err.hint.length > 0 ? err.hint : `${fallback}（${err.kind}）`;
    }
    if (e instanceof Error && e.message.length > 0) {
      return e.message;
    }
    return fallback;
  }
}
