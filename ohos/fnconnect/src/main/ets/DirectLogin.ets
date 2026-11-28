import { webSocket } from '@kit.NetworkKit';
import { http } from '@kit.NetworkKit';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { util } from '@kit.ArkTS';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { FNCallError, FNErrorKind, FNLoginStage, FNStageCb, ViaKind } from './Types';

/**
 * 程序化登录（面板前端 index-*.js 逆向 + test 账号端到端实测，2026-11-28 校准通过）：
 *  1. WS 连 `ws(s)://<host>/websocket?type=main`（LAN5666/LAN5667/中继 均实测 101）
 *  2. 明文 `{reqid, req:'util.crypto.getRSAPub'}` → {pub(PEM SPKI RSA2048), si}
 *  3. qJ=32 位随机 [0-9a-zA-Z]；AES-256 key = qJ 的 UTF-8 原始字节
 *     （前端 FUe→ArrayBuffer→jq._initFromUint8Array 大端打包 = 原始字节序，已比对逐字节一致）
 *  4. rsa = RSA/PKCS1-v1.5(pub, qJ) → Base64（前端 HJ=false 走 jsencrypt 分支）
 *  5. 内层帧 **平铺、无 data 嵌套**（8192 的真实原因就是多包了 data 层）：
 *     {reqid, req:'user.login', si, ver, user, password, stay, deviceType, deviceName, did}
 *     ver=2 → 响应 {uid,admin,secret,ticket,backId,machineId}（ticket-cookie 新协议）
 *     无ver → 响应 {uid,admin,token,longToken,secret,backId,machineId}（legacy）
 *  6. aes = AES-256-CBC/PKCS7(qJ, iv16, 内层JSON) → Base64
 *  7. 外层帧 {req:'encrypted', iv, rsa, aes}（无 reqid、无 v 字段）
 *  8. ver:2 时 POST <panel>/app/ticket {ticket} → Set-Cookie ost/osrt（HttpOnly）
 *  登录后 WS 会话激活帧尚未从真实浏览器流量确认（本端 tokenLogin/authToken/cookie
 *  重连诸形态均 65534），组件主用途是产出登录凭据 + ticket 交接 cookie，供
 *  RelayClient/ArkWeb 使用；失败时调用方回退 LoginPortal(ArkWeb)。
 */
const TAG: string = 'FNConnectKit';
const DOMAIN: number = 0x464E;
const CHARS: string =
  '0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ';

interface FlatLoginFrame {
  reqid: string;
  req: string;
  si: string;
  ver?: number;
  user: string;
  password: string;
  stay: number;
  deviceType: string;
  deviceName: string;
  did: string;
}

interface PlainFrame {
  reqid: string;
  req: string;
}

interface EncFrame {
  req: string;
  iv: string;
  rsa: string;
  aes: string;
}

interface RsaPubResp {
  pub?: string;
  si?: string;
  result?: string;
}

/** 连接级消息队列：'message' 只注册一次，先到先存，recvJson 按序消费 */
interface WsRx {
  msgs: string[];
  waiters: Array<(err: Error | null, value: string) => void>;
}

interface LoginResp {
  reqid?: string;
  result?: string;
  errno?: number;
  aes?: string;
  data?: Object;
  uid?: number;
  admin?: boolean;
  token?: string;
  longToken?: string;
  secret?: string;
  ticket?: string;
  backId?: string;
  machineId?: string;
}

export class DirectLoginResult {
  cookie: string = '';
  token: string = '';
  longToken: string = '';
  ticket: string = '';
  secret: string = '';
  backId: string = '';
  uid: number = 0;
  si: string = '';
}

/** 通道 host 短标（反馈文本用；ws URL 本就不含凭据，去 scheme 后仅剩 host[:port]） */
function wsHostLabel(url: string): string {
  const i: number = url.indexOf('://');
  return i >= 0 ? url.substring(i + 3) : url;
}

export class DirectLogin {
  /** 阶段反馈安全上抛（观察方异常不得影响登录主链） */
  private static stage(cb: FNStageCb | undefined, s: FNLoginStage, detail: string): void {
    if (cb === undefined) {
      return;
    }
    try {
      cb(s, detail);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'login stage cb failed: %{public}s', (e as Error).message);
    }
  }

  /** 依次尝试给定 WS 地址（LAN 在前、中继兜底），返回登录凭据 */
  static async login(urls: string[], username: string, password: string,
    deviceName: string, panelHttpBase: string, onStage?: FNStageCb): Promise<DirectLoginResult> {
    let lastErr: Error = new Error('no url');
    for (let i = 0; i < urls.length; i++) {
      DirectLogin.stage(onStage, FNLoginStage.CONNECT,
        `第 ${i + 1}/${urls.length} 通道 ${wsHostLabel(urls[i])}`);
      try {
        const out: DirectLoginResult =
          await DirectLogin.loginOnce(urls[i], username, password, deviceName, onStage);
        // ver:2 拿 ticket → 换 HttpOnly ost/osrt cookie（尽力而为，失败不影响凭据产出）
        if (out.ticket.length > 0 && panelHttpBase.length > 0) {
          DirectLogin.stage(onStage, FNLoginStage.TICKET, 'ticket 换会话 cookie…');
          try {
            out.cookie = await DirectLogin.exchangeTicket(panelHttpBase, out.ticket);
          } catch (e) {
            hilog.warn(DOMAIN, TAG, 'ticket exchange failed: %{public}s', (e as Error).message);
          }
        }
        return out;
      } catch (e) {
        const err: Error = e as Error;
        // #1989 重试语义分界：**业务拒绝**（登录被拒，errno 非 0=密码错/2FA/账号状态）
        // 说明面板认证已命中一次，换通道重打只会被同样拒绝并累积风控升级
        // （滑块锁定）——立即上抛；**通道级异常**（网络/超时/解密/无公钥=非
        // FNCallError 或 statusCode 0）才降级下一个 URL。
        if (err instanceof FNCallError && err.kind === FNErrorKind.SESSION_EXPIRED &&
          err.statusCode !== 0) {
          throw err;
        }
        lastErr = err;
        hilog.warn(DOMAIN, TAG, 'login via %{public}s failed: %{public}s', urls[i], err.message);
      }
    }
    if (lastErr instanceof FNCallError) {
      throw lastErr;
    }
    throw new FNCallError(FNErrorKind.NETWORK, 0, ViaKind.RELAY, `登录失败: ${lastErr.message}`);
  }

  private static async loginOnce(url: string, username: string, password: string,
    deviceName: string, onStage?: FNStageCb): Promise<DirectLoginResult> {
    const ws: webSocket.WebSocket = webSocket.createWebSocket();
    const enc: util.TextEncoder = new util.TextEncoder();
    const b64: util.Base64Helper = new util.Base64Helper();
    try {
      await DirectLogin.open(ws, url, 10000);
      const rx: WsRx = DirectLogin.attachRx(ws);
      // 1) 明文取公钥
      DirectLogin.stage(onStage, FNLoginStage.AUTH, '取公钥并提交加密认证帧…');
      const pubFrame: PlainFrame = { reqid: DirectLogin.reqid(), req: 'util.crypto.getRSAPub' };
      DirectLogin.send(ws, JSON.stringify(pubFrame));
      const pubResp: RsaPubResp = await DirectLogin.recvJson<RsaPubResp>(rx, 10000);
      if (pubResp.pub === undefined || pubResp.pub.length === 0) {
        throw new FNCallError(FNErrorKind.SESSION_EXPIRED, 0, ViaKind.RELAY, 'getRSAPub 无公钥');
      }
      const si: string = pubResp.si ?? '';
      // 2) qJ + iv —— 会话密钥必须 CSPRNG（Math.random 可预测，禁用）
      const rnd: cryptoFramework.Random = cryptoFramework.createRandom();
      const qj: string = await DirectLogin.cspQj(rnd);
      const qjBytes: Uint8Array = new Uint8Array(32);
      for (let i = 0; i < 32; i++) {
        qjBytes[i] = qj.charCodeAt(i);
      }
      const ivBlob: cryptoFramework.DataBlob = await rnd.generateRandom(16);
      // 3) rsa(qJ) —— PKCS1 v1.5（实测 OAEP 分支 HJ=true 未启用）
      const pubDer: Uint8Array = b64.decodeSync(DirectLogin.stripPem(pubResp.pub));
      const keyGen: cryptoFramework.AsyKeyGenerator = cryptoFramework.createAsyKeyGenerator('RSA2048');
      const kp: cryptoFramework.KeyPair = await keyGen.convertKey({ data: pubDer }, null);
      const rsaCipher: cryptoFramework.Cipher = cryptoFramework.createCipher('RSA2048|PKCS1');
      await rsaCipher.init(cryptoFramework.CryptoMode.ENCRYPT_MODE, kp.pubKey, null);
      const rsaOut: cryptoFramework.DataBlob = await rsaCipher.doFinal({ data: qjBytes });
      const rsaB64: string = b64.encodeToStringSync(rsaOut.data);
      // 4) 平铺内层帧 + AES-256-CBC
      const reqId: string = DirectLogin.reqid();
      const innerFrame: FlatLoginFrame = {
        reqid: reqId, req: 'user.login', si: si, ver: 2,
        user: username, password: password, stay: 2,
        deviceType: 'web', deviceName: deviceName, did: await DirectLogin.uuid(rnd)
      };
      const inner: string = JSON.stringify(innerFrame);
      const aesKey: cryptoFramework.SymKey =
        await cryptoFramework.createSymKeyGenerator('AES256').convertKey({ data: qjBytes });
      const aesCipher: cryptoFramework.Cipher = cryptoFramework.createCipher('AES256|CBC|PKCS7');
      const ivSpec: cryptoFramework.IvParamsSpec = {
        algName: 'IvParamsSpec',
        iv: ivBlob
      };
      await aesCipher.init(cryptoFramework.CryptoMode.ENCRYPT_MODE, aesKey, ivSpec);
      const aesOut: cryptoFramework.DataBlob =
        await aesCipher.doFinal({ data: enc.encodeInto(inner).slice() });
      const aesB64: string = b64.encodeToStringSync(aesOut.data);
      const ivB64: string = b64.encodeToStringSync(ivBlob.data);
      const encFrame: EncFrame = { req: 'encrypted', iv: ivB64, rsa: rsaB64, aes: aesB64 };
      DirectLogin.send(ws, JSON.stringify(encFrame));
      // 5) 响应（实测为明文 JSON，非密文；兼容两种形态）
      const resp: LoginResp = await DirectLogin.recvJson<LoginResp>(rx, 15000);
      let payload: LoginResp = resp;
      const cipherField: string = (resp.aes !== undefined && resp.aes.length > 0)
        ? resp.aes : '';
      if (cipherField.length > 0) {
        const dec: cryptoFramework.Cipher = cryptoFramework.createCipher('AES256|CBC|PKCS7');
        await dec.init(cryptoFramework.CryptoMode.DECRYPT_MODE, aesKey, ivSpec);
        const decOut: cryptoFramework.DataBlob = await dec.doFinal({ data: b64.decodeSync(cipherField) });
        payload = JSON.parse(new util.TextDecoder().decodeToString(decOut.data)) as LoginResp;
      }
      if (payload.result !== 'succ') {
        throw new FNCallError(FNErrorKind.SESSION_EXPIRED, payload.errno ?? 0, ViaKind.RELAY,
          `登录被拒 errno=${payload.errno ?? -1}（2FA/账号状态/参数差异，转 ArkWeb 兜底）`);
      }
      const out: DirectLoginResult = new DirectLoginResult();
      out.token = payload.token ?? '';
      out.longToken = payload.longToken ?? '';
      out.ticket = payload.ticket ?? '';
      out.secret = payload.secret ?? '';
      out.backId = payload.backId ?? '';
      out.uid = payload.uid ?? 0;
      out.si = si;
      // legacy 形态直接产 cookie；ver:2 形态由 exchangeTicket 覆盖
      const parts: string[] = [];
      if (out.token.length > 0) {
        parts.push(`fnos-token=${out.token}`);
      }
      if (out.longToken.length > 0) {
        parts.push(`fnos-long-token=${out.longToken}`);
      }
      out.cookie = parts.join('; ');
      hilog.info(DOMAIN, TAG, 'login succ uid=%{public}d ticket=%{public}s',
        out.uid, out.ticket.length > 0 ? 'y' : 'n');
      return out;
    } finally {
      try {
        await DirectLogin.close(ws);
      } catch (e) {
        // ignore
      }
    }
  }

  /** POST <base>/app/ticket {ticket} → 回读 Set-Cookie（ost/osrt）拼成 cookie 串 */
  static async exchangeTicket(panelHttpBase: string, ticket: string): Promise<string> {
    const req: http.HttpRequest = http.createHttp();
    try {
      const headers: Record<string, string> = { 'Content-Type': 'application/json' };
      const opt: http.HttpRequestOptions = {
        method: http.RequestMethod.POST,
        header: headers,
        extraData: JSON.stringify({ ticket: ticket }),
        expectDataType: http.HttpDataType.STRING,
        connectTimeout: 10000,
        readTimeout: 15000
      };
      const resp: http.HttpResponse = await req.request(`${panelHttpBase}/app/ticket`, opt);
      if (resp.responseCode !== 200) {
        throw new FNCallError(FNErrorKind.SESSION_EXPIRED, resp.responseCode, ViaKind.RELAY,
          `ticket 交接 HTTP ${resp.responseCode}`);
      }
      const headerObj: Object = resp.header;
      const rec: Record<string, Object> = headerObj as Record<string, Object>;
      const sc: Object | undefined = rec['set-cookie'] ?? rec['Set-Cookie'];
      // 属性名黑名单：Expires 值自带逗号（IMF-fixdate），逗号切分会切出 " Path=/"
      // 一类属性片段（#1964）——数组/字符串两种形态统一过此过滤（#1989）
      const ATTRS: string[] = ['path', 'domain', 'expires', 'max-age', 'secure',
        'httponly', 'samesite', 'version', 'port', 'comment'];
      const parts: string[] = [];
      const keep = (raw: string): void => {
        const kv: string = raw.split(';')[0].trim();
        const name: string = kv.split('=')[0].trim().toLowerCase();
        if (kv.indexOf('=') > 0 && ATTRS.indexOf(name) < 0 && parts.indexOf(kv) < 0) {
          parts.push(kv);
        }
      };
      if (Array.isArray(sc)) {
        const arr: string[] = sc as string[];
        for (let i = 0; i < arr.length; i++) {
          keep(arr[i]);
        }
      } else if (typeof sc === 'string') {
        const segs: string[] = sc.split(',');
        for (let i = 0; i < segs.length; i++) {
          keep(segs[i]);
        }
      }
      return parts.join('; ');
    } finally {
      req.destroy();
    }
  }

  private static stripPem(pem: string): string {
    return pem.replace(/-----[^-]+-----/g, '').replace(/\s/g, '');
  }

  /** 前端 OK() 形态：8hex 秒级时间戳 + 16hex backId + 4hex 自增（实测服务端不校验格式，保持拟真） */
  private static seq: number = 0;
  private static reqid(): string {
    DirectLogin.seq += 1;
    const ts: string = Math.floor(Date.now() / 1000).toString(16).padStart(8, '0');
    return ts + '0000000000000000' + (DirectLogin.seq % 65536).toString(16).padStart(4, '0');
  }

  private static open(ws: webSocket.WebSocket, url: string, timeoutMs: number): Promise<void> {
    return new Promise<void>((resolve, reject) => {
      const timer: number = setTimeout(() => reject(new Error('ws open timeout')), timeoutMs);
      ws.on('open', () => {
        clearTimeout(timer);
        resolve();
      });
      ws.on('error', (err: Error) => {
        clearTimeout(timer);
        reject(err);
      });
      ws.connect(url);
    });
  }

  private static send(ws: webSocket.WebSocket, text: string): void {
    ws.send(text, (err: Error) => {
      if (err) {
        hilog.warn(DOMAIN, TAG, 'ws send err: %{public}s', err.message);
      }
    });
  }

  private static close(ws: webSocket.WebSocket): Promise<void> {
    return new Promise<void>((resolve) => {
      ws.close(() => {
        resolve();
      });
    });
  }

  /** qJ：32 位 [0-9a-zA-Z]，CSPRNG 字节经拒绝采样（b<248=62×4 整除）取模，无偏 */
  private static async cspQj(rnd: cryptoFramework.Random): Promise<string> {
    const out: string[] = [];
    while (out.length < 32) {
      const blob: cryptoFramework.DataBlob = await rnd.generateRandom(64);
      for (let i = 0; i < blob.data.length && out.length < 32; i++) {
        const b: number = blob.data[i];
        if (b < 248) {
          out.push(CHARS.charAt(b % CHARS.length));
        }
      }
    }
    return out.join('');
  }

  /** did：UUIDv4 形态，同样走 CSPRNG */
  private static async uuid(rnd: cryptoFramework.Random): Promise<string> {
    const blob: cryptoFramework.DataBlob = await rnd.generateRandom(16);
    const b: Uint8Array = blob.data;
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    const h: string[] = [];
    for (let i = 0; i < 16; i++) {
      h.push(b[i].toString(16).padStart(2, '0'));
    }
    return `${h[0]}${h[1]}${h[2]}${h[3]}-${h[4]}${h[5]}-${h[6]}${h[7]}-${h[8]}${h[9]}-${h[10]}${h[11]}${h[12]}${h[13]}${h[14]}${h[15]}`;
  }

  /** open 成功后调用一次：'message' 只挂一条，消息进队列，等待者按序取 */
  private static attachRx(ws: webSocket.WebSocket): WsRx {
    const rx: WsRx = { msgs: [], waiters: [] };
    const failAll = (why: Error): void => {
      const pending: Array<(err: Error | null, value: string) => void> = rx.waiters.slice();
      rx.waiters = [];
      for (let i = 0; i < pending.length; i++) {
        pending[i](why, '');
      }
    };
    ws.on('message', (err: Error, value: string | ArrayBuffer) => {
      if (err) {
        failAll(err);
        return;
      }
      // 二进制帧不进 JSON 队列（#1964：旧版转 '' 会污染 recvJson 解析）
      if (typeof value !== 'string') {
        return;
      }
      const waiter = rx.waiters.shift();
      if (waiter !== undefined) {
        waiter(null, value);
      } else {
        rx.msgs.push(value);
      }
    });
    // 服务端断连立即唤醒全部等待者（#1963：旧版干等满 15s 超时才降级下一 URL）
    ws.on('close', (): void => {
      failAll(new Error('ws closed by peer'));
    });
    return rx;
  }

  private static recvText(rx: WsRx, timeoutMs: number): Promise<string> {
    return new Promise<string>((resolve, reject) => {
      const buffered = rx.msgs.shift();
      if (buffered !== undefined) {
        resolve(buffered);
        return;
      }
      const cb = (err: Error | null, value: string): void => {
        clearTimeout(timer);
        if (err !== null) {
          reject(err);
        } else {
          resolve(value);
        }
      };
      const timer: number = setTimeout(() => {
        const i: number = rx.waiters.indexOf(cb);
        if (i >= 0) {
          rx.waiters.splice(i, 1);
        }
        reject(new Error('ws response timeout'));
      }, timeoutMs);
      rx.waiters.push(cb);
    });
  }

  private static async recvJson<T>(rx: WsRx, timeoutMs: number): Promise<T> {
    const text: string = await DirectLogin.recvText(rx, timeoutMs);
    return JSON.parse(text) as T;
  }
}
