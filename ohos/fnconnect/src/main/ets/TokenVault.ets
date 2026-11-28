import { preferences } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { util } from '@kit.ArkTS';
import { asset } from '@kit.AssetStoreKit';
import { FN_SESSION_COOKIE_KEYS, FNSession, FNCredential, ServiceSpec } from './Types';

const TAG: string = 'FNConnectKit';
const DOMAIN: number = 0x464E; // 'FN'

/** 落盘形态：sessionOk 不持久化（冷启动由 verifySession 重新得出，避免陈旧结论） */
interface SessJson {
  fnId: string;
  panelHost: string;
  cookie: string;
  savedAt: number;
  entryTokenAt?: number;
}

/** 凭据落盘形态（#1969 静默重登用） */
type CredJson = FNCredential;

/**
 * 会话 cookie 持久化。
 * v1 实现：preferences（应用沙箱私有目录）。
 * TODO(加固)：迁移 @kit.UniversalKeystoreKit asset store（设备级加密、
 * 首解后不可读），fnos-token 属可续期的会话凭据，泄露面受沙箱限制，
 * 先跑通链路再收口。
 */
export class TokenVault {
  private static readonly STORE: string = 'fnconnect_vault';
  private static readonly KEY_COOKIE: string = 'fnos_cookie';
  private static readonly KEY_TIME: string = 'fnos_cookie_at';
  private static readonly KEY_PREF: string = 'fn_connect_pref';
  private static readonly KEY_P2P: string = 'fn_connect_p2p';
  private static readonly KEY_P2P_HOST: string = 'fn_p2p_host';
  private static readonly KEY_LAN_HOST: string = 'fn_lan_host';
  private static readonly KEY_PEER_BOOST: string = 'fn_peer_boost';
  private static readonly KEY_FNID: string = 'fn_connect_id';
  private store: preferences.Preferences | undefined = undefined;

  async init(ctx: common.Context): Promise<void> {
    try {
      this.store = await preferences.getPreferences(ctx, TokenVault.STORE);
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'vault init failed: %{public}s', (e as Error).message);
      this.store = undefined;
    }
  }

  static hasSessionCookie(cookie: string): boolean {
    for (let i = 0; i < FN_SESSION_COOKIE_KEYS.length; i++) {
      if (cookie.indexOf(FN_SESSION_COOKIE_KEYS[i] + '=') >= 0) {
        return true;
      }
    }
    return false;
  }

  async saveCookie(cookie: string): Promise<void> {
    if (this.store === undefined) {
      return;
    }
    await this.store.put(TokenVault.KEY_COOKIE, cookie);
    await this.store.put(TokenVault.KEY_TIME, Date.now());
    await this.store.flush();
  }

  async loadCookie(): Promise<string> {
    if (this.store === undefined) {
      return '';
    }
    const v: preferences.ValueType = await this.store.get(TokenVault.KEY_COOKIE, '');
    return typeof v === 'string' ? v : '';
  }

  async savedAt(): Promise<number> {
    if (this.store === undefined) {
      return 0;
    }
    const v: preferences.ValueType = await this.store.get(TokenVault.KEY_TIME, 0);
    return typeof v === 'number' ? v : 0;
  }

  async clear(): Promise<void> {
    if (this.store === undefined) {
      return;
    }
    await this.store.delete(TokenVault.KEY_COOKIE);
    await this.store.delete(TokenVault.KEY_TIME);
    await this.store.flush();
  }

  /** 连接偏好持久化（'speed_first'|'public_first'|'relay_first'） */
  async savePreference(pref: string): Promise<void> {
    if (this.store === undefined) {
      return;
    }
    await this.store.put(TokenVault.KEY_PREF, pref);
    await this.store.flush();
  }

  async loadPreference(def: string): Promise<string> {
    if (this.store === undefined) {
      return def;
    }
    const v: preferences.ValueType = await this.store.get(TokenVault.KEY_PREF, def);
    return typeof v === 'string' ? v : def;
  }

  /** P2P 开关持久化 */
  async saveP2p(enabled: boolean): Promise<void> {
    if (this.store === undefined) {
      return;
    }
    await this.store.put(TokenVault.KEY_P2P, enabled);
    await this.store.flush();
  }

  async loadP2p(def: boolean): Promise<boolean> {
    if (this.store === undefined) {
      return def;
    }
    const v: preferences.ValueType = await this.store.get(TokenVault.KEY_P2P, def);
    return typeof v === 'boolean' ? v : def;
  }

  /** 同网段直连优先开关持久化（#1993） */
  async savePeerBoost(enabled: boolean): Promise<void> {
    if (this.store === undefined) {
      return;
    }
    await this.store.put(TokenVault.KEY_PEER_BOOST, enabled);
    await this.store.flush();
  }

  async loadPeerBoost(def: boolean): Promise<boolean> {
    if (this.store === undefined) {
      return def;
    }
    const v: preferences.ValueType = await this.store.get(TokenVault.KEY_PEER_BOOST, def);
    return typeof v === 'boolean' ? v : def;
  }

  /** LAN/mesh 主机持久化（#1992：setLanHost/setP2pHost 门面写回，冷启动恢复） */
  async saveLanHost(host: string): Promise<void> {
    if (this.store === undefined) {
      return;
    }
    await this.store.put(TokenVault.KEY_LAN_HOST, host);
    await this.store.flush();
  }

  async loadLanHost(def: string): Promise<string> {
    if (this.store === undefined) {
      return def;
    }
    const v: preferences.ValueType = await this.store.get(TokenVault.KEY_LAN_HOST, def);
    return typeof v === 'string' ? v : def;
  }

  async saveP2pHost(host: string): Promise<void> {
    if (this.store === undefined) {
      return;
    }
    await this.store.put(TokenVault.KEY_P2P_HOST, host);
    await this.store.flush();
  }

  async loadP2pHost(def: string): Promise<string> {
    if (this.store === undefined) {
      return def;
    }
    const v: preferences.ValueType = await this.store.get(TokenVault.KEY_P2P_HOST, def);
    return typeof v === 'string' ? v : def;
  }

  /** FN ID 持久化（登录入口，如 myfnid） */
  async saveFnId(fnId: string): Promise<void> {
    if (this.store === undefined) {
      return;
    }
    await this.store.put(TokenVault.KEY_FNID, fnId);
    await this.store.flush();
  }

  async loadFnId(def: string): Promise<string> {
    if (this.store === undefined) {
      return def;
    }
    const v: preferences.ValueType = await this.store.get(TokenVault.KEY_FNID, def);
    return typeof v === 'string' ? v : def;
  }

  // ── 按 FN ID（面板域）分槽的认证持久化 ──────────────────────────
  private static readonly KEY_SESS_INDEX: string = 'fn_sess_ids';
  /**
   * 凭据优先存系统密钥库 asset store（设备级加密，#1964），不可用时降级 preferences。
   * 本 SDK 为 OpenHarmony 形态：AssetMap=Map<Tag,Value>，无 service 维度，
   * 用 ALIAS 前缀 'fn_sess:' 隔离命名空间。注意 OH 的 SECRET 上限约 1KB，
   * 超限/设备不支持时 addSync 抛错 → 自动回退明文 preferences（不丢功能）。
   */
  private static sessKey(host: string): string {
    return `fn_sess_${host}`;
  }
  private static credKey(host: string): string {
    return `fn_cred_${host}`;
  }
  private static aliasSess(host: string): string {
    return `fn_sess:${host}`;
  }
  private static aliasCred(host: string): string {
    return `fn_cred:${host}`;
  }

  private static strBytes(s: string): Uint8Array {
    return new util.TextEncoder().encodeInto(s).slice();
  }

  private assetGet(alias: string): string {
    try {
      const q: asset.AssetMap = new Map<asset.Tag, asset.Value>();
      q.set(asset.Tag.ALIAS, TokenVault.strBytes(alias));
      const rows: Array<asset.AssetMap> = asset.querySync(q);
      if (rows.length === 0) {
        return '';
      }
      const secret: asset.Value | undefined = rows[0].get(asset.Tag.SECRET);
      if (secret === undefined || typeof secret !== 'object') {
        return '';
      }
      return new util.TextDecoder().decodeToString(secret as Uint8Array);
    } catch (e) {
      return ''; // 不支持/无此条目：交给 preferences 兜底
    }
  }

  private assetPut(alias: string, json: string): boolean {
    try {
      const attrs: asset.AssetMap = new Map<asset.Tag, asset.Value>();
      attrs.set(asset.Tag.ALIAS, TokenVault.strBytes(alias));
      attrs.set(asset.Tag.SECRET, TokenVault.strBytes(json));
      attrs.set(asset.Tag.ACCESSIBILITY, asset.Accessibility.DEVICE_FIRST_UNLOCKED);
      attrs.set(asset.Tag.CONFLICT_RESOLUTION, asset.ConflictResolution.OVERWRITE);
      attrs.set(asset.Tag.IS_PERSISTENT, true);
      asset.addSync(attrs);
      return true;
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'asset store put failed (%{public}d bytes), fallback prefs',
        json.length);
      return false; // 超上限或设备不支持：回退明文 preferences
    }
  }

  private assetRemove(alias: string): void {
    try {
      const q: asset.AssetMap = new Map<asset.Tag, asset.Value>();
      q.set(asset.Tag.ALIAS, TokenVault.strBytes(alias));
      asset.removeSync(q);
    } catch (e) {
      // 无条目/不支持：忽略
    }
  }

  // ── 基础登录凭据槽（#1969：静默重登的地基；asset store 优先加密存） ──
  async saveCred(host: string, user: string, pass: string): Promise<void> {
    if (this.store === undefined || host.length === 0) {
      return;
    }
    const json: string = JSON.stringify({ user: user, pass: pass });
    if (this.assetPut(TokenVault.aliasCred(host), json)) {
      await this.store.delete(TokenVault.credKey(host));
    } else {
      await this.store.put(TokenVault.credKey(host), json);
    }
    await this.store.flush();
  }

  async loadCred(host: string): Promise<CredJson | null> {
    let v: string = this.assetGet(TokenVault.aliasCred(host));
    if (v.length === 0 && this.store !== undefined) {
      const pv: preferences.ValueType = await this.store.get(TokenVault.credKey(host), '');
      v = typeof pv === 'string' ? pv : '';
    }
    if (v.length === 0) {
      return null;
    }
    try {
      const j: CredJson = JSON.parse(v) as CredJson;
      return j.user.length > 0 && j.pass.length > 0 ? j : null;
    } catch (e) {
      return null;
    }
  }

  async delCred(host: string): Promise<void> {
    this.assetRemove(TokenVault.aliasCred(host));
    if (this.store !== undefined && host.length > 0) {
      await this.store.delete(TokenVault.credKey(host));
      await this.store.flush();
    }
  }

  // ── 登出墓碑（#1969 merge 用：本机登出不被其它 App 的远端旧槽复活） ──
  private static readonly KEY_DEL_INDEX: string = 'fn_del_ids';

  /** 墓碑上限 64（#1989）：超出按删除时间清最旧的，防长期登出/重登循环无界增长 */
  private static readonly MAX_TOMBSTONES: number = 64;

  async markDeleted(host: string, atMs?: number): Promise<void> {
    if (this.store === undefined || host.length === 0) {
      return;
    }
    await this.store.put(`fn_del_${host}`, atMs !== undefined ? atMs : Date.now());
    const v: preferences.ValueType = await this.store.get(TokenVault.KEY_DEL_INDEX, '');
    let ids: string[] = typeof v === 'string' && v.length > 0 ? v.split(',') : [];
    // ids 数组序=删除时间序（#1997）：重登再登出把 host 移到尾部即"最新"，
    // 淘汰直接砍头部——不再回读 64 个时间戳排序（N+1 读消除，值本身不变）
    const prev: number = ids.indexOf(host);
    if (prev >= 0) {
      ids.splice(prev, 1);
    }
    ids.push(host);
    if (ids.length > TokenVault.MAX_TOMBSTONES) {
      const excess: number = ids.length - TokenVault.MAX_TOMBSTONES;
      for (let i = 0; i < excess; i++) {
        await this.store.delete(`fn_del_${ids[i]}`);
      }
      ids = ids.slice(excess);
    }
    await this.store.put(TokenVault.KEY_DEL_INDEX, ids.join(','));
    await this.store.flush();
  }

  /** 重新登录=撤销墓碑（#1988：旧登出不该继续压制新会话） */
  async unmarkDeleted(host: string): Promise<void> {
    if (this.store === undefined || host.length === 0) {
      return;
    }
    await this.store.delete(`fn_del_${host}`);
    const v: preferences.ValueType = await this.store.get(TokenVault.KEY_DEL_INDEX, '');
    if (typeof v === 'string' && v.length > 0) {
      const ids: string[] = v.split(',');
      const idx: number = ids.indexOf(host);
      if (idx >= 0) {
        ids.splice(idx, 1);
        await this.store.put(TokenVault.KEY_DEL_INDEX, ids.join(','));
        await this.store.flush();
      }
    }
  }

  async getDeletions(): Promise<Map<string, number>> {
    const out: Map<string, number> = new Map<string, number>();
    if (this.store === undefined) {
      return out;
    }
    const v: preferences.ValueType = await this.store.get(TokenVault.KEY_DEL_INDEX, '');
    if (typeof v !== 'string' || v.length === 0) {
      return out;
    }
    const ids: string[] = v.split(',');
    for (let i = 0; i < ids.length; i++) {
      const tv: preferences.ValueType = await this.store.get(`fn_del_${ids[i]}`, 0);
      if (typeof tv === 'number') {
        out.set(ids[i], tv);
      }
    }
    return out;
  }

  // ── 服务表持久化（#1989：冷启动不再丢 addService，与认证槽对称） ──
  private static readonly KEY_SERVICES: string = 'fn_services';

  async saveServices(json: string): Promise<void> {
    if (this.store === undefined) {
      return;
    }
    await this.store.put(TokenVault.KEY_SERVICES, json);
    await this.store.flush();
  }

  async loadServices(): Promise<ServiceSpec[] | null> {
    if (this.store === undefined) {
      return null;
    }
    const v: preferences.ValueType = await this.store.get(TokenVault.KEY_SERVICES, '');
    if (typeof v !== 'string' || v.length === 0) {
      return null;
    }
    try {
      return JSON.parse(v) as ServiceSpec[];
    } catch (e) {
      return null;
    }
  }

  private async loadSessionIds(): Promise<string[]> {
    if (this.store === undefined) {
      return [];
    }
    const v: preferences.ValueType = await this.store.get(TokenVault.KEY_SESS_INDEX, '');
    if (typeof v !== 'string' || v.length === 0) {
      return [];
    }
    return v.split(',');
  }

  /** 写入/覆盖某面板域的认证槽，并维护索引（host 不含逗号，直接拼接安全） */
  async saveSession(s: FNSession): Promise<void> {
    if (this.store === undefined || s.panelHost.length === 0) {
      return;
    }
    const j: SessJson = { fnId: s.fnId, panelHost: s.panelHost, cookie: s.cookie,
      savedAt: s.savedAt, entryTokenAt: s.entryTokenAt };
    const json: string = JSON.stringify(j);
    if (this.assetPut(TokenVault.aliasSess(s.panelHost), json)) {
      await this.store.delete(TokenVault.sessKey(s.panelHost)); // 密文入库即删明文，防双源
    } else {
      await this.store.put(TokenVault.sessKey(s.panelHost), json);
    }
    const ids: string[] = await this.loadSessionIds();
    if (ids.indexOf(s.panelHost) < 0) {
      ids.push(s.panelHost);
      await this.store.put(TokenVault.KEY_SESS_INDEX, ids.join(','));
    }
    await this.store.flush();
  }

  /** 读回全部认证槽（sessionOk 一律 null：冷启动需重新实测，见 FNSession 注释） */
  async loadSessions(): Promise<FNSession[]> {
    const ids: string[] = await this.loadSessionIds();
    const out: FNSession[] = [];
    for (let i = 0; i < ids.length; i++) {
      let v: string = this.assetGet(TokenVault.aliasSess(ids[i])); // 优先系统密钥库
      if (v.length === 0 && this.store !== undefined) {
        const pv: preferences.ValueType = await this.store.get(TokenVault.sessKey(ids[i]), '');
        v = typeof pv === 'string' ? pv : ''; // 降级：明文 preferences（含历史数据）
      }
      if (v.length === 0) {
        continue;
      }
      try {
        const j: SessJson = JSON.parse(v) as SessJson;
        const s: FNSession =
          { fnId: j.fnId, panelHost: j.panelHost, cookie: j.cookie, sessionOk: null,
            savedAt: j.savedAt, entryTokenAt: j.entryTokenAt };
        out.push(s);
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'session slot parse failed for %{public}s', ids[i]);
      }
    }
    return out;
  }

  async deleteSession(host: string): Promise<void> {
    if (host.length === 0) {
      return;
    }
    this.assetRemove(TokenVault.aliasSess(host));
    if (this.store === undefined) {
      return;
    }
    await this.store.delete(TokenVault.sessKey(host));
    const ids: string[] = await this.loadSessionIds();
    const idx: number = ids.indexOf(host);
    if (idx >= 0) {
      ids.splice(idx, 1);
      await this.store.put(TokenVault.KEY_SESS_INDEX, ids.join(','));
    }
    await this.store.flush();
  }
}
