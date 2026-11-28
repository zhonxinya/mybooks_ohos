import { http } from '@kit.NetworkKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { util } from '@kit.ArkTS';
import { CloudConnData, FNConnectConfig, RouteCandidate, ServiceSpec, CallResult,
  FNCallError, FNErrorKind, FnCallOptions, ViaKind, FN_CONNECT_PAGE_MARKER } from './Types';
import { PathPlanner } from './PathPlanner';

/**
 * 多路传输层：按连接偏好（PathPlanner）依次尝试
 *   LAN 直连 / P2P（EasyTier mesh）/ 公网直连（云 API）/ FN Connect 中继。
 * 中继侧所有调用走
 *   https://<subPrefix>.<panelHost>/?api=<encodeURIComponent(apiPath)>
 * 根路径形态（中继只放行入口文档，根路径 + 查询参数已证可达）；
 * 其余直连候选走服务原生路径。会话以 Cookie 头显式携带。
 */
export class RelayClient {
  private config: FNConnectConfig;
  private cookieProvider: () => string;

  constructor(config: FNConnectConfig, cookieProvider: () => string) {
    this.config = config;
    this.cookieProvider = cookieProvider;
  }

  urlFor(cand: RouteCandidate, svc: ServiceSpec, apiPath: string, query?: string): string {
    let url: string;
    if (cand.via === ViaKind.RELAY) {
      url = `${cand.httpBase}/?api=${encodeURIComponent(apiPath)}`;
      if (query !== undefined && query.length > 0) {
        url = `${url}&${query}`;
      }
    } else {
      url = `${cand.httpBase}${apiPath}`;
      if (query !== undefined && query.length > 0) {
        url = `${url}${url.indexOf('?') >= 0 ? '&' : '?'}${query}`;
      }
    }
    return url;
  }

  /** 兼容旧调用点：中继入口 */
  relayEntry(svc: ServiceSpec): string {
    return `https://${svc.subPrefix}.${this.config.panelHost}/`;
  }

  async call(svc: ServiceSpec, method: http.RequestMethod, apiPath: string,
    body?: string, query?: string, cloud?: CloudConnData | null,
    opts?: FnCallOptions): Promise<CallResult> {
    const cands: RouteCandidate[] =
      await PathPlanner.select(this.config, cloud ?? null, svc);
    let lastError: FNCallError =
      new FNCallError(FNErrorKind.NETWORK, 0, ViaKind.RELAY, '无可用路径');
    for (let i = 0; i < cands.length; i++) {
      const cand: RouteCandidate = cands[i];
      try {
        return await this.attempt(this.urlFor(cand, svc, apiPath, query), method, body,
          cand.timeoutMs, cand.via, opts);
      } catch (e) {
        if (e instanceof FNCallError) {
          if (e.kind === FNErrorKind.HTTP_ERROR || e.kind === FNErrorKind.FORBIDDEN
            || e.kind === FNErrorKind.SESSION_EXPIRED) {
            // 已触达服务本体/会话问题：换路径无意义，直接上抛
            throw e;
          }
          lastError = e;
        } else {
          lastError = new FNCallError(FNErrorKind.NETWORK, 0, cand.via, (e as Error).message);
        }
      }
    }
    throw lastError;
  }

  private async attempt(url: string, method: http.RequestMethod, body: string | undefined,
    timeoutMs: number, via: ViaKind, opts?: FnCallOptions): Promise<CallResult> {
    const req: http.HttpRequest = http.createHttp();
    const header: Record<string, string> = {
      'Accept': 'application/json'
    };
    const cookie: string = this.cookieProvider();
    if (cookie.length > 0) {
      header['Cookie'] = cookie;
    }
    if (method !== http.RequestMethod.GET && method !== http.RequestMethod.DELETE
      && method !== http.RequestMethod.HEAD) {
      header['Content-Type'] = 'application/json';
    }
    // mybooks 接入扩展：二进制通道（EPUB/成品文件下载）走 ARRAY_BUFFER 取原始字节
    const wantBytes: boolean = opts !== undefined && opts.expectBytes === true;
    try {
      const reqOpts: http.HttpRequestOptions = {
        method: method,
        header: header,
        expectDataType: wantBytes ? http.HttpDataType.ARRAY_BUFFER : http.HttpDataType.STRING,
        // 连接与读取分账（#1963）：DNS/TCP/TLS 挂起 5s 内放弃换下一候选，
        // 读满配超时——否则 relay 15s×4 候选串行卡死一分钟
        connectTimeout: timeoutMs < 5000 ? timeoutMs : 5000,
        readTimeout: opts !== undefined && opts.timeoutMs !== undefined ? opts.timeoutMs : timeoutMs
      };
      if (body !== undefined && body.length > 0) {
        reqOpts.extraData = body;
      }
      const resp: http.HttpResponse = await req.request(url, reqOpts);
      const code: number = resp.responseCode;
      let text: string = '';
      let bytes: ArrayBuffer | undefined = undefined;
      if (wantBytes) {
        bytes = resp.result instanceof ArrayBuffer ? resp.result as ArrayBuffer : new ArrayBuffer(0);
        // 二进制的 403 也可能是 FN 门页：解码头部 4KB 供下方 marker 判定
        if (code === 403 && bytes.byteLength > 0) {
          const head: Uint8Array = new Uint8Array(bytes, 0,
            bytes.byteLength < 4096 ? bytes.byteLength : 4096);
          text = util.TextDecoder.create('utf-8', { ignoreBOM: true }).decodeToString(head);
        }
      } else {
        text = typeof resp.result === 'string' ? resp.result as string : '';
      }
      // FN Connect 门策略拦截：403 + 门页 marker → 会话问题，触发重登。
      // 区分两种成因（#1963）：无 entry-token=只缺应用访问凭据（重跑 LoginPortal
      // 收割即可），有 entry-token 仍被拦=面板登录态本身失效（需重登）
      if (code === 403 && text.indexOf(FN_CONNECT_PAGE_MARKER) >= 0) {
        const ck: string = this.cookieProvider();
        throw new FNCallError(FNErrorKind.SESSION_EXPIRED, code, via,
          ck.indexOf('entry-token=') < 0
            ? 'FN Connect 门拦截：缺少应用访问凭据（entry-token），重新走一次 LoginPortal 收割即可，无需重登面板'
            : 'FN Connect 门拦截：登录态/应用凭据已失效，需重新登录');
      }
      if (code === 401) {
        throw new FNCallError(FNErrorKind.SESSION_EXPIRED, code, via, '会话未认证(401)');
      }
      if (code < 200 || code >= 300) {
        throw new FNCallError(code === 403 ? FNErrorKind.FORBIDDEN : FNErrorKind.HTTP_ERROR,
          code, via, `HTTP ${code}`);
      }
      const result: CallResult = {
        ok: true, status: code, via: via, body: text, url: url, bytes: bytes
      };
      return result;
    } catch (err) {
      if (err instanceof FNCallError) {
        throw err;
      }
      const be: BusinessError = err as BusinessError;
      throw new FNCallError(FNErrorKind.NETWORK, 0, via,
        `网络失败 code=${be.code ?? -1} ${be.message ?? 'unknown'}`);
    } finally {
      req.destroy();
    }
  }
}
