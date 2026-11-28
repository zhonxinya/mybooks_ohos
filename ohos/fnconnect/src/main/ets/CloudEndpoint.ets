import { http } from '@kit.NetworkKit';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { util } from '@kit.ArkTS';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { CloudConnData, CloudResp } from './Types';

/**
 * 飞牛云桌面 API（fnos.net/api/v1/fn/con）——官方 APP「公网连接优先」的数据源。
 * 双签格式从官方 fnconnect.js 原文钉死（scripts/fncon_probe.mjs 实测 200 code:0）：
 *   fn-sign = SHA256hex("trim_connect`<fnId>`<ts>`anna")
 *   authx   = "nonce=<6位随机>&timestamp=<ms>&sign=" +
 *             MD5hex("<PREFIX>_/api/v1/fn/con_<nonce>_<ts>_MD5hex(body)_<ApiKey>")
 * 响应含 ipv4（LAN）/publicIpv4（公网，NAT 后为空）/fn（中继入口 host:443）/port（5666/5667）。
 * 注意：该 API 无登录态即泄露 NAS 内网 IP 与端口（隐私面），仅按需调用并缓存。
 */
const TAG: string = 'FNConnectKit';
const DOMAIN: number = 0x464E;
const PREFIX: string = 'NDzZTVxnRKP8Z0jXg1VAMonaG8akvh';
const API_KEY: string = 'zIGtkc3dqZnJpd29qZXJqa2w7c';
const URL_PATH: string = '/api/v1/fn/con';
const FULL_URL: string = `https://fnos.net${URL_PATH}`;

async function md5Hex(s: string): Promise<string> {
  return hashHex('MD5', s);
}

async function hashHex(alg: string, s: string): Promise<string> {
  const md: cryptoFramework.Md = cryptoFramework.createMd(alg);
  const bytes: Uint8Array = new util.TextEncoder().encodeInto(s).slice();
  await md.update({ data: bytes });
  const digest: cryptoFramework.DataBlob = await md.digest();
  const hex: string[] = [];
  for (let i = 0; i < digest.data.length; i++) {
    hex.push(digest.data[i].toString(16).padStart(2, '0'));
  }
  return hex.join('');
}

/** 单设备云查询缓存条目（#1963：per-fnId 隔离，多设备交替不再互相冲掉） */
interface CloudEntry {
  data: CloudConnData;
  at: number;
}

export class CloudEndpoint {
  private static cache: Map<string, CloudEntry> = new Map<string, CloudEntry>();
  private static ttlMs: number = 60000;
  private static readonly MAX_KEYS: number = 8;

  /** 查询设备连通信息；网络/签名失败返回 null（调度按无公网信息降级） */
  static async fetch(fnId: string): Promise<CloudConnData | null> {
    const now: number = Date.now();
    const hit: CloudEntry | undefined = CloudEndpoint.cache.get(fnId);
    if (hit !== undefined && now - hit.at < CloudEndpoint.ttlMs) {
      return hit.data;
    }
    const body: string = JSON.stringify({ fnId: fnId });
    const tsSign: number = Date.now();
    const fnSign: string = await hashHex('SHA256',
      `trim_connect\`${fnId}\`${tsSign}\`anna`);
    const nonce: string =
      (Math.floor(Math.random() * 900000) + 100000).toString().padStart(6, '0');
    const tsAuth: number = Date.now();
    const bodyMd5: string = await md5Hex(body);
    const chain: string =
      `${PREFIX}_${URL_PATH}_${nonce}_${tsAuth}_${bodyMd5}_${API_KEY}`;
    const authx: string = `nonce=${nonce}&timestamp=${tsAuth}&sign=${await md5Hex(chain)}`;

    const req: http.HttpRequest = http.createHttp();
    try {
      const header: Record<string, string> = {
        'Content-Type': 'application/json',
        'fn-sign': fnSign,
        'authx': authx
      };
      const opts: http.HttpRequestOptions = {
        method: http.RequestMethod.POST,
        header: header,
        extraData: body,
        expectDataType: http.HttpDataType.STRING,
        connectTimeout: 8000,
        readTimeout: 8000
      };
      const resp: http.HttpResponse = await req.request(FULL_URL, opts);
      if (resp.responseCode !== 200) {
        hilog.warn(DOMAIN, TAG, 'cloud api http %{public}d', resp.responseCode);
        return null;
      }
      const parsed: CloudResp =
        JSON.parse(resp.result as string) as CloudResp;
      if (parsed.code !== 0 || parsed.data === undefined || parsed.data === null) {
        hilog.warn(DOMAIN, TAG, 'cloud api code=%{public}d msg=%{public}s',
          parsed.code, parsed.msg);
        return null;
      }
      const entry: CloudEntry = { data: parsed.data, at: Date.now() };
      CloudEndpoint.cache.set(fnId, entry);
      if (CloudEndpoint.cache.size > CloudEndpoint.MAX_KEYS) {
        let victim: string = '';
        CloudEndpoint.cache.forEach((v: CloudEntry, k: string): void => {
          if (victim.length === 0) {
            victim = k;
          }
        });
        if (victim.length > 0) {
          CloudEndpoint.cache.delete(victim);
        }
      }
      return parsed.data;
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'cloud api err: %{public}s', (e as Error).message);
      return null;
    } finally {
      req.destroy();
    }
  }

  /** 全量失效（兼容保留；configureByFnId 切设备已不再需要——缓存按 fnId 键控隔离） */
  static invalidate(): void {
    CloudEndpoint.cache.clear();
  }
}
