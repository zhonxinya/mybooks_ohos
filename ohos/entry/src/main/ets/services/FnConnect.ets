import { common } from '@kit.AbilityKit';
import { http } from '@kit.NetworkKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { util } from '@kit.ArkTS';
import {
  fnConnect, FNCallError, FNErrorKind, FnNativeAccess, FNCredential,
  isFnServiceUrl, fnIdOfServiceUrl
} from 'fnconnect';
import { ErrorFormat } from '../utils/ErrorFormat';

const TAG: string = 'FnConnect';
const DOMAIN: number = 0x0000;
// 与 kit Types 同名常量（未导出，字面量对齐 RelayClient 门判定）
const FN_DOOR_MARKER: string = 'FN Connect 访问提示';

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
  // #2096 重启后体验：会话仍在、仅应用访问凭据（entry-token）过期时，走「重新收割」
  // 一键续期即可（kit FNLoginPage/LoginPortal 自动填库存凭据），无需重输账号密码。
  static readonly REHARVEST_HINT: string =
    '飞牛登录态仍在，仅应用访问凭据过期——在「设置 → 服务器与账号」点「重新收割」一键续期即可（无需重输账号密码）';

  private static initPromise: Promise<void> | null = null;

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
      // 主链启动序（#2073 定调，替换 #2066 consumer 桥）：init 后尽力 loginSaved
      // 静默续登——凭据持久化 kit 内部已自动（#2075），填过一次就不再问；
      // 无凭据/失败一律吞掉不上抛、绝不连打（面板风控 #1989），未登录维持现状，
      // 显式登录入口不变。跨 App 共享已降级 legacy，本宿主不再接 consumer。
      const firstInit: Promise<void> = (async (): Promise<void> => {
        await fnConnect.init(context);
        try {
          await fnConnect.loginSaved();
        } catch (e) {
          // 吞掉 = 未登录维持现状。kit@69a03cc 起冷启动「会话活+门钥匙死」不再谎报
          // 成功而是抛 reharvest——此处仍不连打（面板风控），首个业务 call 由下方
          // #2096 分流给出 REHARVEST_HINT，用户在登录区一键重收割即可。
          const err: FNCallError = e as FNCallError;
          hilog.info(DOMAIN, TAG, 'fn kit startup loginSaved kind=%{public}s reharvest=%{public}d',
            err.kind, err.reharvest ? 1 : 0);
        }
      })();
      FnConnect.initPromise = firstInit.then((): void => {
        hilog.info(DOMAIN, TAG, 'fnconnect kit ready');
      });
    }
    return FnConnect.initPromise;
  }

  /** 文本/JSON 通道：GET 或带 body 的写调用。非 2xx 不抛错，返回 status 由调用方走既有文案。 */
  static request(url: string, method: http.RequestMethod = http.RequestMethod.GET,
    body?: string, timeoutMs?: number): Promise<FnResponse> {
    return FnConnect.requestInternal(url, method, body, false, timeoutMs);
  }

  /** 二进制通道（EPUB 成品下载等）：bytes 原样返回，utf-8 解码污染不存在 */
  static requestBytes(url: string, timeoutMs: number): Promise<FnResponse> {
    return FnConnect.requestInternal(url, http.RequestMethod.GET, undefined, true, timeoutMs);
  }

  /**
   * 数据通道形态（任务#2081，suwayomi_flutter docs/20 §2 host 矩阵实证）：
   * 应用子域的 `/?api=<折算路径>` 中继形态**不通**——门放行后上游收到的是
   * `/?api=...` 本身，返回应用入口 HTML（客户端表现为「所有 API 解析报错」）。
   * 正确协议 = URL 零改写直连原生路径，凭据只靠 WebView 收割的整套 cookie
   * （含门钥匙 entry-token，域=.<FN ID>.<云根>，应用子域天然覆盖）。
   * kit 继续负责选路凭据出口（nativeAccess）与登录/收割；数据请求走本地 http。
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
        // 程序化直登拿不到 entry-token（面板前端签发，仅浏览器流程，参考仓 a0cbac7 证伪）；
        // nativeAccess 未抛 NOT_LOGGED 说明会话在 → authHint 翻成「重新收割」
        hilog.warn(DOMAIN, TAG, 'fn access missing entry-token, portal harvest required');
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
      return { status: code, body: text, bytes: bytes };
    } catch (e) {
      if (e instanceof Error && (e.message === FnConnect.LOGIN_HINT
        || e.message === FnConnect.REHARVEST_HINT)) {
        throw e;
      }
      const err: FNCallError | undefined = e instanceof FNCallError ? e as FNCallError : undefined;
      if (err !== undefined) {
        hilog.warn(DOMAIN, TAG, 'fn access failed: %{public}s', err.message);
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
   * #2096 登录态分流提示：会话存活（kit isLogged）但过门失败 = entry-token 过期，
   * 提示「重新收割」一键续期；彻底无会话才提示「登录」。
   * 数据通道（requestInternal）的过门失败点统一走这里取文案。
   */
  static authHint(): string {
    return fnConnect.isLogged() ? FnConnect.REHARVEST_HINT : FnConnect.LOGIN_HINT;
  }

  /**
   * 板上实测修复（#2096 验证轮）：新装机 kit 出厂 panelHost=''，网页登录 tab
   * 与收割门户拿不到面板域 → WebView 停 about:blank 白屏（无任何报错）。
   * 开登录层前用表单里的 FN 服务 URL 折算 FN ID 并 configureByFnId 同步
   * panelHost（kit 公开入口，同设备重复设置零副作用），首登前即可网页登录。
   * 非 FN URL / 解析失败返回 false，调用方不依赖返回值。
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
   * UI 用于回显「已记住账号」并把账密喂给一键收割（LoginPortal auto）。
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
   * 程序化登录飞牛账号（免浏览器）。凭据由用户在配置页输入、kit 的 TokenVault
   * （AssetStore）保管，本层不留存；成功后 FN 域调用自动可用。
   */
  static async login(fnId: string, username: string, password: string): Promise<void> {
    if (FnConnect.initPromise !== null) {
      await FnConnect.initPromise;
    }
    try {
      await fnConnect.loginByFnId(fnId, username, password);
    } catch (e) {
      const err: FNCallError | undefined = e instanceof FNCallError ? e as FNCallError : undefined;
      throw new Error(err !== undefined && err.hint.length > 0 ? err.hint
        : ErrorFormat.message(e as Object));
    }
  }
}
