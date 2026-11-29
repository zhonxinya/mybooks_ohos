import { common } from '@kit.AbilityKit';
import { http } from '@kit.NetworkKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import {
  fnConnect, FNCallError, FNErrorKind, CallResult, FnNativeAccess, isFnServiceUrl,
  FnDataShareBridge
} from 'fnconnect';
import { ErrorFormat } from '../utils/ErrorFormat';

const TAG: string = 'FnConnect';
const DOMAIN: number = 0x0000;

/** 经 FN 通道取回的一次响应（与原生 http 出口对齐的最小三元组）。 */
export interface FnResponse {
  status: number;
  body: string;
  bytes: ArrayBuffer | null;
}

/**
 * FN Connect 中继接入层（计划#254）。
 *
 * 判定与调度分离：本文件只做「是不是 FN 域名 → 交给 kit、错误翻译成人话」，
 * 选路（LAN/P2P/中继）、entry-token 收割、静默重登全部由 fnconnect HAR 承担。
 * 隐私约束：真实 FN ID / 服务域名只存在于设备安全存储（sonovel_url 等配置键），
 * 本文件与 kit 内不得出现任何具体设备标识。
 */
export class FnConnect {
  /** 未登录/会话失效时的用户可读指引（settings 页补 FN 登录入口前，先指路） */
  static readonly LOGIN_HINT: string =
    '飞牛 FN Connect 未登录或登录态已失效，请在「设置 → SoNovel 配置」重新登录飞牛账号';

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
      // 首次初始化：fnConnect.init 之前注入跨 App 共享登录态桥（#2066 consumer 只读态，
      // 缺省构造即纯读方：publish/publishRevoked 静默 no-op，dataChange 自动 refreshShared）
      const firstInit: Promise<void> = (async (): Promise<void> => {
        const bridge: FnDataShareBridge = new FnDataShareBridge();
        try {
          await bridge.start();
          fnConnect.setAuthBridge(bridge);
        } catch (e) {
          // 通道不可用（老系统/异常）：退回单 App 模式，只打异常名不打值
          hilog.warn(DOMAIN, TAG, 'FN share bridge unavailable (single-app mode): %{public}s',
            (e as Error).name);
        }
        await fnConnect.init(context);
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

  private static async requestInternal(url: string, method: http.RequestMethod,
    body: string | undefined, expectBytes: boolean, timeoutMs: number | undefined): Promise<FnResponse> {
    try {
      if (FnConnect.initPromise !== null) {
        await FnConnect.initPromise;
      }
      const r: CallResult = await fnConnect.callUrl(url, method, body,
        { expectBytes: expectBytes, timeoutMs: timeoutMs });
      return { status: r.status, body: r.body, bytes: r.bytes ?? null };
    } catch (e) {
      const err: FNCallError | undefined = e instanceof FNCallError ? e as FNCallError : undefined;
      if (err !== undefined) {
        // 业务 HTTP 状态（触达服务本体）：交回调用方按既有 httpErrorMessage 出文案
        if ((err.kind === FNErrorKind.HTTP_ERROR || err.kind === FNErrorKind.FORBIDDEN)
          && err.statusCode >= 400) {
          return { status: err.statusCode, body: '', bytes: null };
        }
        hilog.warn(DOMAIN, TAG, 'fn call failed: %{public}s', err.message);
        throw new Error(err.needsLogin ? FnConnect.LOGIN_HINT
          : (err.hint.length > 0 ? err.hint : err.message));
      }
      throw new Error(ErrorFormat.message(e as Object));
    }
  }

  /** 登录态（配置页展示用；kit 恢复持久会话后为 true） */
  static isLogged(): boolean {
    return fnConnect.isLogged();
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
