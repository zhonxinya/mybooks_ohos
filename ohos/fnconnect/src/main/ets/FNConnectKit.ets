import { common } from '@kit.AbilityKit';
import { http } from '@kit.NetworkKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { CloudConnData, ConnectionPreference, FNConnectConfig, FNStateSnapshot,
  RouteCandidate, ServiceSpec, CallResult, FNCallError, FNErrorKind, FnCallOptions,
  FnNativeAccess, ViaKind,
  fnIdToPanelHost, parseFnServiceUrl, ParsedFnServiceUrl, FNSession, hostFromPanelUrl,
  FnAuthBridge, FNRevoked, mergeAuthSessions, mergeRevokedMaps, MergeResult, FNCredential,
  FNLoginStage, FNStageCb, normalizeHostInput, lanFromCloud, lanUrlFor,
  peerBoostAllowed, isUsableIpv4,
  FNConnectionStatus, FNConnectState, FNChannelLatency, connStateOf, connLabel,
  panelSessionAlive, cookiePair } from './Types';
import { TokenVault } from './TokenVault';
import { RelayClient } from './RelayClient';
import { DirectLogin, DirectLoginResult } from './DirectLogin';
import { CloudEndpoint } from './CloudEndpoint';
import { NetWatch } from './NetWatch';
import { PathPlanner } from './PathPlanner';

const TAG: string = 'FNConnectKit';
const DOMAIN: number = 0x464E;

/**
 * FNConnectKit 门面（单例）。
 * 生命周期：宿主 App 启动时 init(context) → 未登录则推 LoginPortal 页
 * → isLogged() 后自由 call()。403 门页会抛 SESSION_EXPIRED，宿主捕获后
 * 重新走登录即可（trim-connect 策略是私有实现，收紧时有预期，见 README 风险）。
 */
export class FNConnectKit {
  private static readonly INSTANCE: FNConnectKit = new FNConnectKit();

  static get shared(): FNConnectKit {
    return FNConnectKit.INSTANCE;
  }

  static defaultServices(): ServiceSpec[] {
    const svcs: ServiceSpec[] = [
      {
        id: 'tachidesk', displayName: 'Tachidesk',
        subPrefix: 'democow-tachidesk', lanPort: 4567
      },
      {
        id: 'easytier', displayName: 'EasyTier 面板',
        subPrefix: 'democow-easytier-server', lanPort: 18080
      },
      {
        id: 'moviepilot', displayName: 'MoviePilot',
        subPrefix: 'democow-moviepilot-v3', lanPort: 13000
      }
    ];
    return svcs;
  }

  // 出厂无默认设备：fnId/panelHost/lanHost 必须由用户/宿主填写（configureByFnId）
  config: FNConnectConfig = {
    panelHost: '',
    fnId: '',
    lanHost: '',
    p2pHost: '',
    preference: ConnectionPreference.RELAY_FIRST,
    p2pEnabled: false,
    preferDirect: true,
    autoPeerBoost: true, // 行为开关非设备标识，出厂默认开不违反"无默认设备"原则
    autoBindCredential: true,
    autoRetryTransient: true,
    directTimeoutMs: 1500,
    relayTimeoutMs: 15000,
    probeTimeoutMs: 2500,
    routeTtlMs: 300000
  };
  services: ServiceSpec[] = FNConnectKit.defaultServices();

  /** WS RPC 登录候选地址：按连接偏好排序（LAN/P2P/公网 直连 + FN Connect 中继）。
   *  中继与 LAN 均已实测：wss://<panelHost>/websocket 91ms 返回 getRSAPub。 */
  private async wsUrls(): Promise<string[]> {
    if (this.config.fnId.length === 0) {
      throw new FNCallError(FNErrorKind.NETWORK, 0, ViaKind.RELAY,
        '缺少 FN ID：请先 configureByFnId/loginByFnId（如 myfnid）');
    }
    const cloud: CloudConnData | null = await CloudEndpoint.fetch(this.config.fnId);
    const cands: RouteCandidate[] = await PathPlanner.select(this.config, cloud, null);
    const urls: string[] = [];
    for (let i = 0; i < cands.length; i++) {
      if (urls.indexOf(cands[i].wsBase) < 0) {
        urls.push(cands[i].wsBase);
      }
    }
    return urls;
  }

  /**
   * 程序化直登（免浏览器）。失败抛 FNCallError（含 .hint 可展示提示），调用方回退 LoginPortal。
   * single-flight（#1989）：同设备并发直登只跑一条 WS 链、其余复用结果——
   * 防双倍握手与两份登录响应的 cookie 互踩。
   * onStage（#1991）：本次调用的阶段反馈；复用他人航班时收不到已过去的事件，
   * 全局监听请用 addLoginStageCb。
   */
  async loginDirect(username: string, password: string, onStage?: FNStageCb): Promise<void> {
    const host: string = this.config.panelHost;
    const flight: Promise<void> | undefined = this.loginFlights.get(host);
    if (flight !== undefined) {
      if (onStage !== undefined) {
        this.loginStageCbs.push(onStage); // 加入广播，赶上进行中的航班也能看后续进度
      }
      try {
        return await flight;
      } finally {
        if (onStage !== undefined) {
          const k: number = this.loginStageCbs.indexOf(onStage);
          if (k >= 0) {
            this.loginStageCbs.splice(k, 1);
          }
        }
      }
    }
    if (onStage !== undefined) {
      this.loginStageCbs.push(onStage);
    }
    const p: Promise<void> = this.loginDirectOnce(username, password);
    this.loginFlights.set(host, p);
    try {
      await p;
    } finally {
      this.loginFlights.delete(host);
      if (onStage !== undefined) {
        const k: number = this.loginStageCbs.indexOf(onStage);
        if (k >= 0) {
          this.loginStageCbs.splice(k, 1);
        }
      }
    }
  }

  /** 全局登录阶段监听（跨调用/静默重登都广播；页面级反馈首选带参 loginDirect） */
  addLoginStageCb(cb: FNStageCb): void {
    this.loginStageCbs.push(cb);
  }

  removeLoginStageCb(cb: FNStageCb): void {
    const k: number = this.loginStageCbs.indexOf(cb);
    if (k >= 0) {
      this.loginStageCbs.splice(k, 1);
    }
  }

  /** 阶段广播：观察方异常绝不影响登录主链 */
  private notifyStage(stage: FNLoginStage, detail: string): void {
    for (let i = 0; i < this.loginStageCbs.length; i++) {
      try {
        this.loginStageCbs[i](stage, detail);
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'login stage cb failed: %{public}s', (e as Error).message);
      }
    }
  }

  // ─────────────── 连接状态（#2006）───────────────

  private connStatusCbs: Array<(s: FNConnectionStatus) => void> = [];
  private lastConnKey: string = '';

  /**
   * 获取当前连接状态：语义态 + 一行可直接展示的标签 + 最近成功通道/地址。
   * 传 probeServiceId 时附带**分通道实测延迟**（direct=局域网、relay=FN Connect 中继；
   * ms：-1 不可达、-2 无探测条件），供 UI 展示「哪条路可用、快多少」。
   */
  async connectionStatus(probeServiceId?: string): Promise<FNConnectionStatus> {
    const probes: FNChannelLatency[] = probeServiceId !== undefined && probeServiceId.trim().length > 0
      ? await this.probeChannels(probeServiceId.trim())
      : [];
    return this.buildStatus(probes);
  }

  /** 状态变化订阅：键变才广播（state/via/sessionOk/网络事实/登录态），防调用风暴刷屏 */
  addConnectionStatusCb(cb: (s: FNConnectionStatus) => void): void {
    this.connStatusCbs.push(cb);
  }

  removeConnectionStatusCb(cb: (s: FNConnectionStatus) => void): void {
    const k: number = this.connStatusCbs.indexOf(cb);
    if (k >= 0) {
      this.connStatusCbs.splice(k, 1);
    }
  }

  private buildStatus(probes: FNChannelLatency[]): FNConnectionStatus {
    const snap: FNStateSnapshot = this.snapshot();
    const state: FNConnectState =
      connStateOf(snap.logged, snap.sessionOk, snap.lastVia, snap.hasEntryToken);
    const st: FNConnectionStatus = {
      state: state,
      label: connLabel(state, snap.lastVia, snap.netKind, snap.sameLan, snap.hasEntryToken),
      logged: snap.logged,
      fnId: snap.fnId,
      sessionOk: snap.sessionOk,
      hasEntryToken: snap.hasEntryToken,
      via: snap.lastVia,
      url: snap.lastUrl,
      netKind: snap.netKind,
      sameLan: snap.sameLan,
      entryTokenAgeMs: snap.entryTokenAgeMs,
      probes: probes
    };
    return st;
  }

  private notifyConn(): void {
    if (this.connStatusCbs.length === 0) {
      return; // 无人订阅：不做快照也不比对，主链零开销
    }
    const st: FNConnectionStatus = this.buildStatus([]);
    const key: string = `${st.state}|${st.via}|${st.sessionOk}|${st.netKind}|${st.sameLan}|${st.logged}|${st.hasEntryToken}`;
    if (key === this.lastConnKey) {
      return;
    }
    this.lastConnKey = key;
    for (let i = 0; i < this.connStatusCbs.length; i++) {
      try {
        this.connStatusCbs[i](st);
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'conn status cb failed: %{public}s', (e as Error).message);
      }
    }
  }

  /** 分通道延迟实测：与 probeLan 同口径——有 HTTP 响应（含 4xx 门拒）即算可达 */
  private async probeChannels(serviceId: string): Promise<FNChannelLatency[]> {
    const out: FNChannelLatency[] = [];
    const svc: ServiceSpec | null = this.lookupService(serviceId);
    if (svc === null || !this.isLogged()) {
      return out;
    }
    const cloud: CloudConnData | null = this.config.fnId.length > 0
      ? await CloudEndpoint.fetch(this.config.fnId)
      : null;
    // URL 决策与请求发起拆开（#2008：串行 await 最坏墙钟 1.5s+10s 叠加）——
    // 三路探测先并发发出、再统一收割，总耗时 ≈ max(各路) 而非 sum
    const lan: string = PathPlanner.effectiveLan(this.config, cloud);
    const directUrl: string = isUsableIpv4(lan) ? `${lanUrlFor(lan, svc)}/` : '';
    const p2pUrl: string = this.config.p2pEnabled && this.config.p2pHost.length > 0
      ? `http://${this.config.p2pHost}:${svc.lanPort}/`
      : '';
    const relayUrl: string = svc.subPrefix.length > 0 && this.config.panelHost.length > 0
      ? `https://${svc.subPrefix}.${this.config.panelHost}/`
      : '';
    const pDirect: Promise<number> = directUrl.length > 0
      ? this.timedHttpGet(directUrl, this.config.directTimeoutMs) : Promise.resolve(-2);
    const pP2p: Promise<number> = p2pUrl.length > 0
      ? this.timedHttpGet(p2pUrl, this.config.directTimeoutMs) : Promise.resolve(-2);
    const pRelay: Promise<number> = relayUrl.length > 0
      ? this.timedHttpGet(relayUrl, this.config.relayTimeoutMs) : Promise.resolve(-2);
    const msDirect: number = await pDirect;
    const msP2p: number = await pP2p;
    const msRelay: number = await pRelay;
    const d: FNChannelLatency = { via: 'direct', ms: msDirect }; // 局域网（含云端 ipv4 自动发现）
    const p: FNChannelLatency = { via: 'p2p', ms: msP2p };       // EasyTier mesh（配置过才测）
    const r: FNChannelLatency = { via: 'relay', ms: msRelay };   // FN Connect 域名入口文档
    out.push(d);
    out.push(p);
    out.push(r);
    return out;
  }

  private async timedHttpGet(url: string, timeoutMs: number): Promise<number> {
    const req: http.HttpRequest = http.createHttp();
    const t0: number = Date.now();
    try {
      const opts: http.HttpRequestOptions = {
        method: http.RequestMethod.GET,
        expectDataType: http.HttpDataType.STRING,
        connectTimeout: timeoutMs,
        readTimeout: timeoutMs
      };
      await req.request(url, opts);
      return Date.now() - t0;
    } catch (e) {
      return -1;
    } finally {
      req.destroy();
    }
  }

  private async loginDirectOnce(username: string, password: string): Promise<void> {
    // #2011 上机 P0：链上回验再触发的 dispatch 自愈若重入 loginDirect，会 join
    // 本链尚未 resolve 的单飞航班——登录链在途期间静默重登必须整体禁用
    this.loginChainDepth++;
    try {
      const r: DirectLoginResult = await DirectLogin.login(
        await this.wsUrls(), username, password, 'harmonyos-fnkit', this.panelBaseUrl(),
        (s: FNLoginStage, d: string): void => {
          this.notifyStage(s, d);
        });
      this.notifyStage(FNLoginStage.SAVE, '保存登录态并实测回验…');
      // 零配置静默续命（#1998）：直登=宿主当场持有用户密码的时刻，自动入加密槽，
      // 之后会话过期由 trySilentLogin 接管——宿主不再需要显式 bindCredential。
      // （cloneForPanel 已置 autoBindCredential=false，他机域名绝无误绑）
      if (this.config.autoBindCredential) {
        await this.vault.saveCred(this.config.panelHost, username, password);
      }
      await this.onLoginCookie(r.cookie);
      // 登录成功后立即实测回验：走 verifyRun 直连（#2005——刚写入的新 cookie 不可
      // join 任何既有航班；verifyRun 不上抛，验证结果由 snapshot().sessionOk 呈现）
      await this.verifyRun();
    } finally {
      this.loginChainDepth--;
    }
  }

  /** 设置连接偏好（即时持久化并使探测缓存失效），对齐官方 APP 三档单选 */
  async setPreference(pref: ConnectionPreference): Promise<void> {
    this.config.preference = pref;
    PathPlanner.reset();
    await this.vault.savePreference(pref);
  }

  /** P2P（EasyTier mesh）开关，对齐官方 APP「P2P 连接」 */
  async setP2pEnabled(enabled: boolean): Promise<void> {
    this.config.p2pEnabled = enabled;
    PathPlanner.reset();
    await this.vault.saveP2p(enabled);
  }

  /**
   * 手配 NAS 局域网 IP（#1992）。留空=''=交回自动：云 API ipv4[] 兜底
   * （模拟器等同网段不成立的场景才需要手填）。输入容忍 scheme/端口/路径。
   */
  async setLanHost(host: string): Promise<void> {
    const h: string = normalizeHostInput(host);
    if (host.trim().length > 0 && h.length === 0) {
      throw new FNCallError(FNErrorKind.NETWORK, 0, ViaKind.DIRECT, 'LAN 地址无法解析');
    }
    this.config.lanHost = h;
    await this.vault.saveLanHost(h);
  }

  /** EasyTier mesh 虚拟 IP（#1992）：p2pEnabled 开且此项非空才有 P2P 候选 */
  async setP2pHost(host: string): Promise<void> {
    const h: string = normalizeHostInput(host);
    if (host.trim().length > 0 && h.length === 0) {
      throw new FNCallError(FNErrorKind.NETWORK, 0, ViaKind.P2P, 'mesh 地址无法解析');
    }
    this.config.p2pHost = h;
    await this.vault.saveP2pHost(h);
  }

  /**
   * 应用的局域网地址（#1992 用户诉求）：http://<LAN IP>:<svc.lanPort>。
   * id 或 subPrefix 均可（大小写不敏感回退）。LAN 来源=手配 lanHost 优先，
   * 缺省实时查云 API ipv4[]（60s 缓存）。给不出=返回 ''（端口未知/无云信息/未配置）。
   */
  async lanAddressOf(idOrSubPrefix: string): Promise<string> {
    const svc: ServiceSpec | null = this.lookupService(idOrSubPrefix);
    if (svc === null || svc.lanPort <= 0) {
      return '';
    }
    let host: string = this.config.lanHost;
    if (host.length === 0 && this.config.fnId.length > 0) {
      host = lanFromCloud(await CloudEndpoint.fetch(this.config.fnId));
    }
    if (host.length > 0) {
      this.lastEffectiveLan = host; // 顺带给 snapshot 供事实（#1997）
    }
    return lanUrlFor(host, svc);
  }

  /** 局域网地址可达性实测（#1992）：true=通（任何 HTTP 响应含 4xx）、false=不通、null=无从探（无地址/未 init） */
  async probeLan(idOrSubPrefix: string): Promise<boolean | null> {
    const url: string = await this.lanAddressOf(idOrSubPrefix);
    if (url.length === 0) {
      return null;
    }
    const req: http.HttpRequest = http.createHttp();
    try {
      const opts: http.HttpRequestOptions = {
        method: http.RequestMethod.GET,
        expectDataType: http.HttpDataType.STRING,
        connectTimeout: this.config.directTimeoutMs,
        readTimeout: this.config.directTimeoutMs
      };
      await req.request(`${url}/`, opts); // 有响应（含 4xx/5xx）即证明路由通
      return true;
    } catch (e) {
      return false;
    } finally {
      req.destroy();
    }
  }

  /** id 精确 → subPrefix 精确 → 两者小写回退（服务标识来自用户输入，大小写宽容匹配） */
  private lookupService(q: string): ServiceSpec | null {
    const k: string = q.trim();
    if (k.length === 0) {
      return null;
    }
    for (let i = 0; i < this.services.length; i++) {
      if (this.services[i].id === k || this.services[i].subPrefix === k) {
        return this.services[i];
      }
    }
    const kl: string = k.toLowerCase();
    for (let i = 0; i < this.services.length; i++) {
      if (this.services[i].id.toLowerCase() === kl ||
        this.services[i].subPrefix.toLowerCase() === kl) {
        return this.services[i];
      }
    }
    return null;
  }

  static prefFromString(s: string): ConnectionPreference {
    if (s === ConnectionPreference.SPEED_FIRST) {
      return ConnectionPreference.SPEED_FIRST;
    }
    if (s === ConnectionPreference.PUBLIC_FIRST) {
      return ConnectionPreference.PUBLIC_FIRST;
    }
    return ConnectionPreference.RELAY_FIRST;
  }

  static prefLabel(pref: ConnectionPreference): string {
    if (pref === ConnectionPreference.SPEED_FIRST) {
      return '速度优先';
    }
    if (pref === ConnectionPreference.PUBLIC_FIRST) {
      return '公网连接优先';
    }
    return '中继转发优先';
  }

  private vault: TokenVault = new TokenVault();
  private cookie: string = '';
  private sessionOk: boolean | null = null;
  private ready: boolean = false;
  /**
   * 认证槽池（键=panelHost）：同一 FN ID 共用同一份认证配置，登录一次后
   * 切设备/跨设备 callUrl 均复用各自槽位，不再重复认证。this.cookie/
   * this.sessionOk 恒为「当前 config 设备槽」的镜像（见 slot()/syncCurrent）。
   */
  private sessions: Map<string, FNSession> = new Map<string, FNSession>();
  /** 跨应用共享桥（#1969，宿主注入；null=仅 App 内） */
  private bridge: FnAuthBridge | null = null;
  /** 静默重登单飞（同设备并发调用只跑一次登录） */
  private silentFlights: Map<string, Promise<boolean>> = new Map<string, Promise<boolean>>();
  /** 直登单飞（#1989）：并发 loginDirect 复用同一条 WS 登录链 */
  private loginFlights: Map<string, Promise<void>> = new Map<string, Promise<void>>();
  /**
   * 登录链嵌套深度（#2011 上机实测 P0）：loginDirectOnce 尾部的链上回验若再触发
   * dispatch 自愈静默重登，会 join 到自己这条尚未 resolve 的航班上——永久自等待。
   * 登录链在途时 trySilentLogin 一律短路 false（链尾回验就是重登后的验证，无需再登）。
   */
  private loginChainDepth: number = 0;
  /** #2013：最近一次 verifyRun 里 oracle 是否证明面板会话活着（冷启动短路用） */
  private oracleAlive: boolean = false;
  /** 会话实测单飞（#2005）：同设备并发 verifySession 合并为一条探测链 */
  private verifyFlights: Map<string, Promise<boolean | null>> = new Map<string, Promise<boolean | null>>();
  /** 最近一次成功调用的实际通道与 URL（#1992：UI 展示"现在走的哪条路"） */
  private lastVia: string = '';
  private lastUrl: string = '';
  /** 最近一次选路算出的生效 LAN（含云自动来源，#1997：snapshot 事实源对齐） */
  private lastEffectiveLan: string = '';
  /** 登录阶段广播订阅者（#1991；loginDirect 临时入列 + 宿主全局 addLoginStageCb） */
  private loginStageCbs: FNStageCb[] = [];
  /** 登出墓碑（panelHost→删除时刻）：bridge 合并时压制远端旧槽复活 */
  private deletionsCache: Map<string, number> = new Map<string, number>();

  /**
   * 注入跨应用共享认证桥（#1969，实现见 Types.FnAuthBridge）。
   * init 前注入=init 时合并；init 后注入=立即拉取合并并回发布本机槽。
   * 合并语义：同设备取 savedAt 新者；本机 logout 墓碑压制远端旧槽复活。
   */
  setAuthBridge(bridge: FnAuthBridge | null): void {
    this.bridge = bridge;
    if (bridge !== null && this.ready) {
      void this.pullFromBridge();
    }
  }

  /**
   * 主动重新拉取并合并共享桥数据（#1969）。宿主桥实现收到系统 dataChange
   * 回调时调用本方法，同机其它 App 的登录即刻可见；未注入桥时为 no-op。
   */
  refreshShared(): void {
    void this.pullFromBridge();
  }

  /**
   * 从桥拉取槽与登出墓碑并合并（#1988：整体可 await——init 串行调用保证
   * 「await init() 后即可 isLogged()」；远端新墓碑会撤销本地对应的过期旧槽）。
   */
  private async pullFromBridge(): Promise<void> {
    const b: FnAuthBridge | null = this.bridge;
    if (b === null) {
      return;
    }
    try {
      // 1) 撤销传播：远端墓碑比本地新 → 记录并清除本地不比墓碑新的槽
      if (b.readRevoked !== undefined) {
        const remoteRevoked: FNRevoked[] = await b.readRevoked();
        const fresh: FNRevoked[] = mergeRevokedMaps(this.deletionsCache, remoteRevoked);
        for (let i = 0; i < fresh.length; i++) {
          const host: string = fresh[i].panelHost;
          this.deletionsCache.set(host, fresh[i].deletedAt);
          await this.vault.markDeleted(host, fresh[i].deletedAt);
          const s: FNSession | undefined = this.sessions.get(host);
          if (s !== undefined && s.savedAt <= fresh[i].deletedAt) {
            hilog.info(DOMAIN, TAG, 'slot revoked via bridge: %{public}s', host);
            this.sessions.delete(host);
            await this.vault.deleteSession(host);
          }
        }
        this.syncCurrent();
      }
      // 2) 槽合并
      const remote: FNSession[] = await b.readAll();
      const localArr: FNSession[] = [];
      this.sessions.forEach((s: FNSession): void => {
        localArr.push(s);
      });
      const r: MergeResult = mergeAuthSessions(localArr, remote, this.deletionsCache);
      const added: FNSession[] = r.added;
      for (let i = 0; i < added.length; i++) {
        this.sessions.set(added[i].panelHost, added[i]);
        await this.vault.saveSession(added[i]); // 等落盘，防内存/持久化漂移
        hilog.info(DOMAIN, TAG, 'bridge merged slot %{public}s', added[i].panelHost);
      }
      this.syncCurrent();
    } catch (e) {
      const err: Error = e as Error;
      hilog.warn(DOMAIN, TAG, 'auth bridge read failed: %{public}s', err.message);
    }
  }

  private publishToBridge(): void {
    const b: FnAuthBridge | null = this.bridge;
    if (b === null) {
      return;
    }
    const arr: FNSession[] = [];
    this.sessions.forEach((s: FNSession): void => {
      if (TokenVault.hasSessionCookie(s.cookie)) {
        arr.push(s);
      }
    });
    b.publish(arr).catch((err: Error): void => {
      hilog.warn(DOMAIN, TAG, 'auth bridge publish failed: %{public}s', err.message);
    });
  }

  /** 取/建某面板域的认证槽；空 host（未配置）返回 null 不建槽 */
  private slot(host: string, fnId?: string): FNSession | null {
    if (host.length === 0) {
      return null;
    }
    const exist: FNSession | undefined = this.sessions.get(host);
    if (exist !== undefined) {
      if (fnId !== undefined && fnId.length > 0 && exist.fnId.length === 0) {
        exist.fnId = fnId;
      }
      return exist;
    }
    const s: FNSession = {
      fnId: fnId !== undefined && fnId.length > 0 ? fnId : host.split('.')[0],
      panelHost: host,
      cookie: '',
      sessionOk: null,
      savedAt: 0
    };
    this.sessions.set(host, s);
    return s;
  }

  /** 把「当前设备槽」同步回门面镜像字段（切槽/恢复登录态后调用） */
  private syncCurrent(): void {
    const s: FNSession | undefined = this.sessions.get(this.config.panelHost);
    this.cookie = s !== undefined ? s.cookie : '';
    this.sessionOk = s !== undefined ? s.sessionOk : null;
  }

  async init(ctx: common.Context): Promise<void> {
    await this.vault.init(ctx);
    // 1) 载入全部认证槽（per-FN-ID 复用登录态）
    const all: FNSession[] = await this.vault.loadSessions();
    for (let i = 0; i < all.length; i++) {
      this.sessions.set(all[i].panelHost, all[i]);
    }
    // 2) 旧版单 cookie → 迁移到当前 FN ID 的槽（迁移后清旧键，防双源漂移）
    const savedId: string = await this.vault.loadFnId(this.config.fnId);
    const legacy: string = await this.vault.loadCookie();
    if (legacy.length > 0 && savedId.length > 0) {
      const host: string = fnIdToPanelHost(savedId);
      if (!this.sessions.has(host)) {
        const s: FNSession =
          { fnId: savedId, panelHost: host, cookie: legacy, sessionOk: null, savedAt: await this.vault.savedAt() };
        this.sessions.set(host, s);
        await this.vault.saveSession(s);
      }
      await this.vault.clear();
    }
    this.config.preference =
      FNConnectKit.prefFromString(await this.vault.loadPreference(this.config.preference));
    this.config.p2pEnabled = await this.vault.loadP2p(this.config.p2pEnabled);
    this.config.autoPeerBoost = await this.vault.loadPeerBoost(this.config.autoPeerBoost);
    // LAN/mesh 主机恢复（#1992）：留空即"自动"（云 API ipv4 兜底），不是丢失状态
    this.config.lanHost = await this.vault.loadLanHost(this.config.lanHost);
    this.config.p2pHost = await this.vault.loadP2pHost(this.config.p2pHost);
    if (savedId.length > 0 && savedId !== this.config.fnId) {
      this.configureByFnId(savedId); // 内部 syncCurrent 从槽恢复 cookie（已认证=免重登）
    } else if (legacy.length > 0 && savedId.length === 0) {
      this.cookie = legacy; // 无法归属（未配置 FN ID）：退回单 cookie 行为
    } else {
      this.syncCurrent();
    }
    this.deletionsCache = await this.vault.getDeletions();
    // 服务表持久化恢复（#1989）：宿主 addService/removeService 的增删跨重启保留；
    // 无持久化记录则维持 defaultServices() 出厂演示表
    const savedServices: ServiceSpec[] | null = await this.vault.loadServices();
    if (savedServices !== null && savedServices.length > 0) {
      this.services = savedServices;
    }
    this.ready = true;
    if (this.bridge !== null) {
      await this.pullFromBridge(); // 同机其它 App 已登录过的槽：冷启动即继承（免重复认证）
    }
    // 网络哨兵（#1993）：Wi-Fi↔蜂窝/断网时路由排序与云 API 结果都是"上一个网络的事实"——
    // 全部失效重算；缺 GET_NETWORK_INFO 权限时静默 unknown，行为退回无哨兵
    NetWatch.start((): void => {
      PathPlanner.reset();
      CloudEndpoint.invalidate();
      this.notifyConn(); // 网络事实变化也是连接状态变化（#2006）
    });
  }

  /** 同网段直连优先开关（#1993）：局域网时点对点直连，跨网维持三档语义 */
  async setAutoPeerBoost(enabled: boolean): Promise<void> {
    this.config.autoPeerBoost = enabled;
    PathPlanner.reset();
    await this.vault.savePeerBoost(enabled);
  }

  /**
   * 以 FN ID 为唯一入口配置设备（如 myfnid）：
   * 派生 panelHost=<fnId>.fnos.net、清掉可能过期的路由缓存并持久化。
   * 之后 LAN/公网候选仍可由云 API（fn/con 按 fnId 查询）自动补全，
   * 仅凭 FN ID 即可完成中继登录，无需手填任何域名/IP。
   */
  configureByFnId(fnId: string): void {
    const id: string = fnId.trim().toLowerCase();
    if (id.length === 0) {
      throw new FNCallError(FNErrorKind.NETWORK, 0, ViaKind.RELAY,
        'FN ID 必填（如 myfnid，即面板域名首段）');
    }
    if (id === this.config.fnId && this.config.panelHost.length > 0) {
      return; // 同设备重复设置：认证与路由缓存原样保留
    }
    this.config.fnId = id;
    this.config.panelHost = fnIdToPanelHost(id);
    // 认证槽按 FN ID 隔离：切到已认证过的设备直接复用其登录态（免重复认证）。
    // 路由/云缓存均已按设备键控（#1963），切设备不再全量失效——旧版 reset+invalidate
    // 是防「旧缓存解析到新 NAS」，键控隔离后该风险不复存在，勿加回
    this.slot(this.config.panelHost, id);
    this.syncCurrent();
    this.vault.saveFnId(id);
  }

  /**
   * FN ID 一步直登：配置 + 账号密码登录（账号为 NAS 本地用户/FN 账户均可，取决于面板）。
   * 幂等（#1963）：该设备会话已实测过门时直接返回，不重复走认证——
   * 与「同一 FN ID 认证一次」语义一致；会话失效（sessionOk=false）或未知（null）才登录。
   */
  async loginByFnId(fnId: string, username: string, password: string,
    onStage?: FNStageCb): Promise<void> {
    this.configureByFnId(fnId);
    if (onStage !== undefined) {
      this.loginStageCbs.push(onStage); // PREPARE 起就收得到（航班复用场景同理入广播）
    }
    try {
      const s: FNSession | undefined = this.sessions.get(this.config.panelHost);
      if (s !== undefined && TokenVault.hasSessionCookie(s.cookie)) {
        if (s.sessionOk === true) {
          // 免重复登录也要给反馈（#1991）：否则 UI 停在「登录中…」像卡死
          this.notifyStage(FNLoginStage.SAVE, '该设备已认证，免重复登录');
          return;
        }
        if (s.sessionOk === null) {
          // P0①（#1995）：冷启动「无结论」≠「要重登」——sessionOk 故意不落盘，
          // 但槽里有 cookie 就先探一次。探活过门=兑现「认证一次，跨进程复用」，
          // 同时少一次面板认证暴露（风控友好）；false=登录态死透、null=网络不可达，
          // 两种都继续走正常登录（登录链自带通道回退，不可达时快速失败）。
          this.notifyStage(FNLoginStage.SAVE, '冷启动：实测既有会话…');
          const v: boolean | null = await this.verifySession();
          if (v === true) {
            this.notifyStage(FNLoginStage.SAVE, '既有会话有效，免重复登录');
            return;
          }
          // #2013 分层：null 还分两种——oracle 证明面板会话活着只是缺 entry-token
          // 时，重登注定换不来门钥匙（票交只回 ost/osrt），白烧一次面板认证暴露
          // （pxy 有 try-login-exceed 限流）；宿主动作应是重跑收割而非再登录。
          if (v === null && this.oracleAlive) {
            this.notifyStage(FNLoginStage.SAVE, '面板会话存活，仅缺应用凭据：收割即可，免重登');
            return;
          }
        }
      }
      this.notifyStage(FNLoginStage.PREPARE, '登录候选通道准备中（云 API+偏好调度）…');
      await this.loginDirect(username, password);
    } finally {
      if (onStage !== undefined) {
        const k: number = this.loginStageCbs.indexOf(onStage);
        if (k >= 0) {
          this.loginStageCbs.splice(k, 1);
        }
      }
    }
  }

  isReady(): boolean {
    return this.ready;
  }

  panelBaseUrl(): string {
    return `https://${this.config.panelHost}`;
  }

  isLogged(): boolean {
    return TokenVault.hasSessionCookie(this.cookie);
  }

  cookieHeader(): string {
    return this.cookie;
  }

  /**
   * 保存一份登录态。panelUrl/域 可选：网页收割等场景显式传入归属设备，
   * 缺省归到当前 config 设备。同一 FN ID 再登录=覆盖该槽（旧会话作废），
   * 其它 FN ID 的槽互不影响。
   */
  async onLoginCookie(cookie: string, panelUrl?: string): Promise<void> {
    let host: string = this.config.panelHost;
    if (panelUrl !== undefined && panelUrl.length > 0) {
      host = hostFromPanelUrl(panelUrl);
    }
    const s: FNSession | null = this.slot(host, this.config.fnId);
    if (s === null) {
      // 设备无从归属（未配置且未传 panelUrl）：退回单 cookie 兼容行为
      this.cookie = cookie;
      this.sessionOk = null;
      await this.vault.saveCookie(cookie);
      return;
    }
    // #2013 减少认证失效：ticket 交接只回 ost/osrt，若整串覆盖，已收割的
    // entry-token 会被冲掉——用户体感即「刚重登又失效」。entry-token 由面板前端
    // 签在父域（Domain=.<panelHost>），绑定的是 uid+应用入口而非本次会话；保留旧值
    // 是纯赢面：仍有效则门无缝放行，已过期则等价于今天的行为（403→提示重收割）。
    let merged: string = cookie;
    if (merged.indexOf('entry-token=') < 0) {
      const oldEt: string = cookiePair(s.cookie, 'entry-token');
      if (oldEt.length > 0) {
        merged = `${merged}; ${oldEt}`;
      }
    }
    s.cookie = merged;
    s.sessionOk = null;
    s.savedAt = Date.now();
    // entry-token 收割时刻随 cookie 记账（#2004，#2218 过期观测的前置事实）：
    // 保留旧 entry-token 时沿用旧收割时间（年龄如实），全新收割才记 now，没有则 0
    s.entryTokenAt = merged.indexOf('entry-token=') >= 0
      ? (s.entryTokenAt !== undefined && s.entryTokenAt > 0 &&
        cookiePair(cookie, 'entry-token').length === 0 ? s.entryTokenAt : Date.now())
      : 0;
    // 新登录撤销旧墓碑（#1988：重登后不该继续压制同设备的远端会话）
    if (this.deletionsCache.delete(host)) {
      await this.vault.unmarkDeleted(host);
    }
    await this.vault.saveSession(s);
    if (host === this.config.panelHost) {
      this.cookie = merged;
      this.sessionOk = null;
      this.notifyConn(); // 登录态落地即广播 UNPROBED（#2006）
    }
    this.publishToBridge(); // 同步给同机其它 App（#1969）
  }

  /**
   * 退出登录：只清当前设备的认证槽（含静默重登凭据），其它 FN ID 的登录态保留。
   * 记录登出墓碑并同步共享桥（#1969）——同机其它 App 不会被本机的旧缓存复活。
   */
  async logout(): Promise<void> {
    const host: string = this.config.panelHost;
    this.cookie = '';
    this.sessionOk = null;
    this.notifyConn(); // 登出即刻广播 OFFLINE（#2006）
    if (host.length > 0) {
      this.sessions.delete(host);
      await this.vault.deleteSession(host);
      this.deletionsCache.set(host, Date.now());
      await this.vault.markDeleted(host);
      await this.vault.delCred(host);
      this.publishToBridge();
      // 撤销传播（#1988）：锚点 App 把墓碑发到共享通道，同机读方 App 随之清旧槽
      const b: FnAuthBridge | null = this.bridge;
      if (b !== null && b.publishRevoked !== undefined) {
        b.publishRevoked({ panelHost: host, deletedAt: this.deletionsCache.get(host) ?? 0 })
          .catch((err: Error): void => {
            hilog.warn(DOMAIN, TAG, 'publishRevoked failed: %{public}s', err.message);
          });
      }
    } else {
      await this.vault.clear();
    }
  }

  // ── 基础登录（#1969：同机共享体验的两条腿之二——凭据绑定 + 静默重登） ──

  /** 绑定凭据并立即登录一次；此后冷启动/会话过期由 trySilentLogin 自动续命 */
  async bindCredential(fnId: string, username: string, password: string): Promise<void> {
    this.configureByFnId(fnId);
    await this.vault.saveCred(this.config.panelHost, username, password);
    await this.loginDirect(username, password);
  }

  /**
   * 零参复登（#1999）：用已存凭据完成登录，宿主不再传账号密码。
   * 首登走过 loginByFnId/FNLoginPage（autoBindCredential 自动入槽）之后，
   * 日常只需 `await fnConnect.loginSaved()`——复用幂等短路+冷启动实测+#1995
   * 全套语义；无该设备凭据时抛 NOT_LOGGED（消息含下一步指引）。
   */
  async loginSaved(fnId?: string, onStage?: FNStageCb): Promise<void> {
    const id: string = fnId !== undefined && fnId.trim().length > 0 ? fnId.trim() : this.config.fnId;
    if (id.length === 0) {
      throw new FNCallError(FNErrorKind.NOT_LOGGED, 0, ViaKind.RELAY,
        '未指定 FN ID 且无默认设备：先 configureByFnId 或带参调用');
    }
    this.configureByFnId(id);
    const cred: FNCredential | null = await this.vault.loadCred(this.config.panelHost);
    if (cred === null) {
      throw new FNCallError(FNErrorKind.NOT_LOGGED, 0, ViaKind.RELAY,
        `设备 ${id} 无已存凭据：先用账号密码完成一次登录（loginByFnId 或 FNLoginPage）`);
    }
    await this.loginByFnId(id, cred.user, cred.pass, onStage);
  }

  /** 解绑当前设备凭据（保留会话；logout 会连凭据一起清） */
  async unbindCredential(): Promise<void> {
    await this.vault.delCred(this.config.panelHost);
  }

  async hasCredential(): Promise<boolean> {
    const c: FNCredential | null = await this.vault.loadCred(this.config.panelHost);
    return c !== null;
  }

  /**
   * 静默登录（single-flight）：会话可用直接 true；否则用已绑凭据走程序化直登。
   * 宿主可在 EntryAbility 启动序里 `if (!isLogged()) await trySilentLogin()`，
   * 用户全程无感——配合 bridge 即「同一台手机共享一个基础登录」。
   */
  async trySilentLogin(): Promise<boolean> {
    const host: string = this.config.panelHost;
    if (host.length === 0) {
      return false;
    }
    if (this.loginChainDepth > 0) {
      // #2011：登录链在途（含链尾回验）——join 单飞=await 自己，直接判不可用
      return false;
    }
    const flight: Promise<boolean> | undefined = this.silentFlights.get(host);
    if (flight !== undefined) {
      return flight;
    }
    const p: Promise<boolean> = this.silentLoginOnce(host);
    this.silentFlights.set(host, p);
    try {
      return await p;
    } finally {
      this.silentFlights.delete(host);
    }
  }

  private async silentLoginOnce(host: string): Promise<boolean> {
    const s: FNSession | undefined = this.sessions.get(host);
    if (s !== undefined && TokenVault.hasSessionCookie(s.cookie) && s.sessionOk !== false) {
      return true; // 会话尚可：免登录
    }
    if (host !== this.config.panelHost) {
      return false; // 直登通道跟随当前配置；他机槽过期交给宿主（LoginPortal/切机）
    }
    const c: FNCredential | null = await this.vault.loadCred(host);
    if (c === null) {
      return false;
    }
    try {
      await this.loginDirect(c.user, c.pass);
      return true;
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'silent login failed for %{public}s', host);
      return false;
    }
  }

  /** 已认证过的设备清单（FN ID 或面板域）：宿主 UI 可据此决定要不要拉登录 */
  loggedDevices(): string[] {
    const out: string[] = [];
    this.sessions.forEach((s: FNSession) => {
      if (TokenVault.hasSessionCookie(s.cookie)) {
        out.push(s.fnId.length > 0 ? s.fnId : s.panelHost);
      }
    });
    return out;
  }

  /**
   * 会话实测验证（登录态可靠判据，落实建议 #2205）：用当前 cookie 经
   * FN Connect 门对一个 democow 服务入口文档发 GET。面板根路径匿名可达
   * （实测），验证不了会话；只有 democow 子域才校验登录态。
   * - true  = 门放行（HTTP_ERROR/FORBIDDEN 也算：已触达服务本体=会话有效）
   * - false = 门拒绝（SESSION_EXPIRED/401；缺 entry-token 时会话对应用确实不可用）
   * - null  = 无从判定（网络不可达/服务未观测；保留上次结论）
   * 多服务轮试（#1963 防误报）：单服务不可达/被移除不再一票否决——逐个试到
   * 出结论为止。任何 call() 成功也会隐式置 true，本方法是显式检查入口，不上抛网络错误。
   */
  async verifySession(serviceId?: string): Promise<boolean | null> {
    // 单飞壳（#2005）：冷启动多路并发（UI 探活+loginByFnId 短路+宿主预热）合并为一条
    // 探测链。键含 savedAt——直登成功后 cookie 覆盖换了键，登录链内部的回验走
    // verifyRun 直连，绝不 join 到登录前 cookie 的旧航班（结果会错）。
    const host: string = this.config.panelHost;
    if (host.length === 0) {
      return this.verifyRun(serviceId); // 未配置设备：无槽可键，直接单跑
    }
    const s: FNSession | undefined = this.sessions.get(host);
    let key: string = `${host}@${s !== undefined ? s.savedAt : 0}`;
    if (serviceId !== undefined && serviceId.length > 0) {
      key = `${key}|${serviceId}`;
    }
    const flight: Promise<boolean | null> | undefined = this.verifyFlights.get(key);
    if (flight !== undefined) {
      return flight;
    }
    const p: Promise<boolean | null> = this.verifyRun(serviceId);
    this.verifyFlights.set(key, p);
    try {
      return await p;
    } finally {
      this.verifyFlights.delete(key);
    }
  }

  /**
   * 面板会话 oracle（#2013 本机取证）：GET <panel>/app/ ——trim_http_cgi 对无有效
   * 面板会话恒回 200 `invalid token`，有会话则变体；不依赖 entry-token，LAN/中继双通。
   * 用途：democow 门 403 时分辨「会话死（该重登）」vs「只缺应用凭据（重登无用）」。
   * true=活 / false=死 / null=探针不可达（不拿猜测定生死）
   */
  private async panelSessionProbe(): Promise<boolean | null> {
    if (this.config.panelHost.length === 0) {
      return null;
    }
    const req: http.HttpRequest = http.createHttp();
    try {
      const h: Record<string, string> = { 'Cookie': this.cookie };
      const opts: http.HttpRequestOptions = {
        method: http.RequestMethod.GET, header: h,
        expectDataType: http.HttpDataType.STRING,
        connectTimeout: 5000, readTimeout: 8000
      };
      const resp: http.HttpResponse =
        await req.request(`https://${this.config.panelHost}/app/`, opts);
      const body: string = typeof resp.result === 'string' ? resp.result as string : '';
      return panelSessionAlive(resp.responseCode, body);
    } catch (e) {
      return null;
    } finally {
      req.destroy();
    }
  }

  private async verifyRun(serviceId?: string): Promise<boolean | null> {
    this.oracleAlive = false;
    if (!this.isLogged()) {
      this.sessionOk = false;
      return false;
    }
    let targets: ServiceSpec[] = [];
    if (serviceId !== undefined && serviceId.length > 0) {
      const svc: ServiceSpec | null = this.findService(serviceId);
      if (svc === null) {
        throw new FNCallError(FNErrorKind.NETWORK, 0, ViaKind.RELAY,
          `未知服务 id '${serviceId}'，无法用其验证会话`);
      }
      targets = [svc];
    } else {
      targets = this.services.slice();
    }
    if (targets.length === 0) {
      return this.sessionOk;
    }
    let rejected: boolean = false;
    for (let i = 0; i < targets.length; i++) {
      try {
        await this.call(targets[i], http.RequestMethod.GET, '/');
        return true;
      } catch (e) {
        const err: Error = e as Error;
        if (!(err instanceof FNCallError)) {
          throw err;
        }
        if (err.kind === FNErrorKind.NETWORK) {
          continue; // 该服务不可达：换下一个，不以此定生死
        }
        if (err.needsLogin) {
          // democow 子域是通配门：没有 entry-token 时所有子域同被拦，不必轮试。
          // 但拦因是「缺应用凭据」还是「会话死」门本身不可分辨——用 oracle 裁决
          // （#2013）：会话活着 → sessionOk 维持 null（待收割态），绝不误写 false
          // 骗过短路/自愈去白烧一轮注定无效的重登。
          if (this.cookie.indexOf('entry-token=') < 0) {
            if (await this.panelSessionProbe() === true) {
              this.oracleAlive = true;
              this.sessionOk = null;
              this.notifyConn();
              return null;
            }
            rejected = true;
            break;
          }
          rejected = true;
          continue; // 有应用凭据仍被拒=可能是单服务侧问题，换下一个确认
        }
        this.sessionOk = true; // HTTP_ERROR/FORBIDDEN=已触达服务本体=门已放行
        return true;
      }
    }
    if (rejected) {
      this.sessionOk = false;
      return false;
    }
    return this.sessionOk; // 全部不可达：不推翻上次结论
  }

  /**
   * 调用一个 NAS 服务的 JSON API。
   * apiPath 为服务自身的完整路径（如 '/api/v1/books'），
   * 直连模式原样拼接；中继模式折算进根路径 ?api= 参数。
   */
  async call(svc: ServiceSpec, method: http.RequestMethod, apiPath: string,
    body?: string, query?: string): Promise<CallResult> {
    if (!this.ready) {
      throw new FNCallError(FNErrorKind.NETWORK, 0, ViaKind.RELAY, 'FNConnectKit 未 init');
    }
    if (!this.isLogged()) {
      throw new FNCallError(FNErrorKind.NOT_LOGGED, 0, ViaKind.RELAY, '未登录飞牛账号');
    }
    const cloud: CloudConnData | null = this.config.fnId.length > 0
      ? await CloudEndpoint.fetch(this.config.fnId) : null;
    this.noteLan(cloud);
    return this.dispatch(this.config, cloud, svc, method, apiPath, body, query);
  }

  /** 缓存本次选路的生效 LAN（#1997：snapshot.sameLan 与 PathPlanner 同一事实源） */
  private noteLan(cloud: CloudConnData | null): void {
    this.lastEffectiveLan = PathPlanner.effectiveLan(this.config, cloud);
  }

  /**
   * 统一派发（call 与 callUrl 共用）：RelayClient 执行 + 按槽位隐式更新 sessionOk。
   * cookie 显式传参：跨设备调用用目标槽的 cookie，绝不拿 A 设备会话撞 B 设备门。
   */
  private async dispatch(cfg: FNConnectConfig, cloud: CloudConnData | null,
    svc: ServiceSpec, method: http.RequestMethod, apiPath: string,
    body?: string, query?: string, cookie?: string, reloginTried: boolean = false,
    transientRetried: boolean = false, opts?: FnCallOptions): Promise<CallResult> {
    const ck: string = cookie !== undefined ? cookie : this.cookie;
    const host: string = cfg.panelHost;
    const client: RelayClient = new RelayClient(cfg, (): string => ck);
    const mark = (ok: boolean): void => {
      const s: FNSession | null = this.slot(host, cfg.fnId);
      if (s !== null) {
        s.sessionOk = ok;
      }
      if (host === this.config.panelHost) {
        this.sessionOk = ok;
      }
    };
    try {
      const r: CallResult = await client.call(svc, method, apiPath, body, query, cloud, opts);
      mark(true); // 实测过门成功，即隐式验证
      this.lastVia = r.via; // #1992：实际命中的通道与地址进快照（LAN 生效的运行时证据）
      this.lastUrl = r.url;
      this.notifyConn(); // #2006：通道/结论可能变化，键变才广播
      return r;
    } catch (e) {
      const err: Error = e as Error;
      if (err instanceof FNCallError && err.kind === FNErrorKind.SESSION_EXPIRED) {
        // #2013 分层：门 403 且 cookie 无 entry-token 时，拦因（会话死 vs 缺应用
        // 凭据）门侧不可分辨——先由 oracle 裁决：会话没死透（true 或探针不可达）
        // 就重登纯属白烧认证暴露（票交只回 ost/osrt，换不来门钥匙，落实建议 #2290）。
        if (err.statusCode === 403 && ck.indexOf('entry-token=') < 0 &&
          await this.panelSessionProbe() !== false) {
          const s2: FNSession | null = this.slot(host, cfg.fnId);
          if (s2 !== null) {
            s2.sessionOk = null; // 待收割态：不写通过结论，也不误判死
          }
          if (host === this.config.panelHost) {
            this.sessionOk = null;
          }
          this.notifyConn();
          throw err; // needsLogin 原样上抛，宿主动作=重跑收割，非重登
        }
        mark(false); // 门拒绝：快照如实反映，宿主据 needsLogin 重登该设备
        this.notifyConn(); // 连接失效即时可见（#2006）
        // 自愈（#1969）：当前设备绑过凭据 → 静默重登后重试一次（reloginTried 防循环）；
        // 他机槽不自动修——直登通道跟随当前配置，隐式切机是用户明确禁止的行为
        if (!reloginTried && host === this.config.panelHost) {
          const c: FNCredential | null = await this.vault.loadCred(host);
          if (c !== null && await this.trySilentLogin()) {
            hilog.info(DOMAIN, TAG, 'session auto-healed via silent relogin for %{public}s', host);
            return this.dispatch(cfg, cloud, svc, method, apiPath, body, query, undefined,
              true, transientRetried, opts);
          }
        }
      } else if (err instanceof FNCallError && err.isTransient &&
        method === http.RequestMethod.GET && cfg.autoRetryTransient && !transientRetried) {
        // 瞬态网络错误（#2004）：GET 幂等可安全重发——DNS 间歇抖动是实测常态
        // （本机对 fnos.net 反复 ENOTFOUND），跨候选补一轮短退避比宿主写重试循环可靠
        hilog.info(DOMAIN, TAG, 'transient GET failure, one backoff retry');
        await new Promise<void>((resolve: () => void): void => {
          setTimeout((): void => {
            resolve();
          }, 400);
        });
        return this.dispatch(cfg, cloud, svc, method, apiPath, body, query, cookie,
          reloginTried, true, opts);
      }
      throw err;
    }
  }

  /** 便捷登录（需先 configureByFnId 或 init 已恢复 FN ID） */
  async login(username: string, password: string): Promise<void> {
    await this.loginDirect(username, password);
  }

  /**
   * 服务域名直调（宿主零改造入口）：直接吃标准 FN Connect 域名 URL——
   *   await fnConnect.callUrl('https://democow-tachidesk.myfnid.fnos.net/api/v1/about')
   * 不要求宿主先配置任何东西：命中当前已配置设备（含备用云根同 FN ID）→
   * 完整偏好调度；其它设备域名 → 复用该 FN ID 的认证槽就地走中继
   * （认证一次终身使用，不改当前配置；从未认证过则抛 needsLogin，
   * 消息指引宿主对该设备做一次登录）。
   * 服务表按 subPrefix/id 命中则复用其 lanPort；未注册服务只走中继。
   * query 照 URL 原样透传；非 FN 域名抛 NETWORK 类错误（消息含期望格式）。
   * 宿主不需要理解 FN ID/服务表/选路——现有代码里发给
   * `https://democow-xxx.<fnId>.fnos.net/...` 的请求原样传入即可。
   */
  async callUrl(url: string, method: http.RequestMethod = http.RequestMethod.GET,
    body?: string, opts?: FnCallOptions): Promise<CallResult> {
    const p: ParsedFnServiceUrl | null = parseFnServiceUrl(url, this.config.panelHost);
    if (p === null) {
      throw new FNCallError(FNErrorKind.NETWORK, 0, ViaKind.RELAY,
        '不是可识别的 FN Connect 服务域名，期望 https://<应用>.<FN ID>.<云根>/路径' +
        '（云根：fnos.net / 5ddd.com / trzznas.com）；自定义地址请用 addService+callById');
    }
    if (!this.ready) {
      throw new FNCallError(FNErrorKind.NETWORK, 0, ViaKind.RELAY, 'FNConnectKit 未 init');
    }
    let svc: ServiceSpec | null = null;
    for (let i = 0; i < this.services.length; i++) {
      if (this.services[i].subPrefix === p.subPrefix || this.services[i].id === p.subPrefix) {
        svc = this.services[i];
        break;
      }
    }
    if (svc === null) {
      svc = { id: p.subPrefix, displayName: p.subPrefix, subPrefix: p.subPrefix, lanPort: 0 };
    }
    // 同设备判定：FN ID 相同即同一台 NAS（含备用云根域名 x.<fnId>.5ddd.com 等，
    // 中继候选本就覆盖三根），或面板域完全一致（自定义根场景）——这正是
    // 「同一 fn id 用同一认证配置」的落点
    const sameId: boolean = this.config.fnId.length > 0 && p.fnId === this.config.fnId;
    const sameHost: boolean = this.config.panelHost.length > 0 && p.panelHost === this.config.panelHost;
    if (sameId || sameHost) {
      // 本机已配置设备：完整偏好调度（LAN/P2P/公网候选 + 三根中继）
      if (!this.isLogged()) {
        throw new FNCallError(FNErrorKind.NOT_LOGGED, 0, ViaKind.RELAY, '未登录飞牛账号');
      }
      const cloud: CloudConnData | null = this.config.fnId.length > 0
        ? await CloudEndpoint.fetch(this.config.fnId) : null;
      this.noteLan(cloud);
      return this.dispatch(this.config, cloud, svc, method, p.apiPath, body, p.query,
        undefined, false, false, opts);
    }
    // 其它设备的域名：命中它的认证槽复用登录态（同一 FN ID 认证一次即可，
    // 不重复认证、不改当前配置）。默认直达中继；#1995 补同网段直连红利：
    // 查那台设备自己的云信息，手机与它同段时给它 LAN 候选（在家访问他机
    // 域名不再白绕中继；cookie 仍用目标槽，绝不混认证）
    const s: FNSession | undefined = this.sessions.get(p.panelHost);
    if (s === undefined || !TokenVault.hasSessionCookie(s.cookie)) {
      throw new FNCallError(FNErrorKind.NOT_LOGGED, 0, ViaKind.RELAY,
        `设备 ${p.fnId}（${p.panelHost}）尚未认证：对它执行一次 loginByFnId 或 ` +
        'LoginPortal 登录即可，之后同一 FN ID 的所有域名自动复用该登录态');
    }
    const cfg: FNConnectConfig = FNConnectKit.cloneForPanel(this.config, p.panelHost);
    let peerCloud: CloudConnData | null = null;
    if (this.config.autoPeerBoost && peerBoostAllowed(NetWatch.netKind) && p.fnId.length > 0) {
      try {
        peerCloud = await CloudEndpoint.fetch(p.fnId);
        const lan: string = lanFromCloud(peerCloud);
        if (lan.length > 0 && NetWatch.sameLanAs(lan)) {
          cfg.lanHost = lan;
          cfg.preferDirect = true;
          cfg.autoPeerBoost = true; // rankVia boost 生效：DIRECT 置顶、RELAY 兜底
        }
      } catch (e) {
        peerCloud = null; // 云查询失败不影响调用：回纯中继
      }
    }
    return this.dispatch(cfg, peerCloud, svc, method, p.apiPath, body, p.query, s.cookie,
      false, false, opts);
  }

  /**
   * mybooks 接入扩展（计划#254 阶段2）：native 桥接出口——为 libcurl 等
   * 自带请求栈的宿主给出「已过门」的中继访问事实（纯内存读，无网络探测）。
   * 语义取纯中继候选：路径改写 `?api=` 形态 + 附会话 cookie 即可直达；
   * LAN/P2P 优化留给后续（中继语义恒可用）。未认证抛 NOT_LOGGED（needsLogin）；
   * 已认证但缺 entry-token 不抛错——hasEntryToken=false 让宿主指路收割。
   */
  async nativeAccess(url: string): Promise<FnNativeAccess> {
    const p: ParsedFnServiceUrl | null = parseFnServiceUrl(url, this.config.panelHost);
    if (p === null) {
      throw new FNCallError(FNErrorKind.NETWORK, 0, ViaKind.RELAY,
        '不是可识别的 FN Connect 服务域名，期望 https://<应用>.<FN ID>.<云根>/路径');
    }
    if (!this.ready) {
      throw new FNCallError(FNErrorKind.NETWORK, 0, ViaKind.RELAY, 'FNConnectKit 未 init');
    }
    const sameId: boolean = this.config.fnId.length > 0 && p.fnId === this.config.fnId;
    const sameHost: boolean = this.config.panelHost.length > 0 &&
      p.panelHost === this.config.panelHost;
    let cookie: string = '';
    if (sameId || sameHost) {
      if (!this.isLogged()) {
        throw new FNCallError(FNErrorKind.NOT_LOGGED, 0, ViaKind.RELAY, '未登录飞牛账号');
      }
      cookie = this.cookie;
    } else {
      const s: FNSession | undefined = this.sessions.get(p.panelHost);
      if (s === undefined || !TokenVault.hasSessionCookie(s.cookie)) {
        throw new FNCallError(FNErrorKind.NOT_LOGGED, 0, ViaKind.RELAY,
          `设备 ${p.fnId}（${p.panelHost}）尚未认证：先对其完成一次 FN 登录`);
      }
      cookie = s.cookie;
    }
    const hasEt: boolean = cookie.indexOf('entry-token=') >= 0;
    const relayHost: string = `${p.subPrefix}.${p.panelHost}`;
    const acc: FnNativeAccess = {
      relayBase: `https://${relayHost}`,
      relayHost: relayHost,
      cookie: hasEt ? cookie : '',
      hasEntryToken: hasEt,
    };
    return acc;
  }

  /** 复制配置、仅替换面板域，并关闭对本机信息的依赖（云查询/LAN/P2P） */
  private static cloneForPanel(src: FNConnectConfig, panelHost: string): FNConnectConfig {
    const c: FNConnectConfig = {
      panelHost: panelHost,
      fnId: '',
      lanHost: '',
      p2pHost: '',
      preference: src.preference,
      p2pEnabled: false,
      preferDirect: false,
      autoPeerBoost: false, // 他机调用：本机 link IP 对他设备无段义，禁 boost（#1993）
      autoBindCredential: false, // 绝不为他机域名写凭据（#1998）
      autoRetryTransient: true, // 跨候选重试对他机同样安全（#2004）
      directTimeoutMs: src.directTimeoutMs,
      relayTimeoutMs: src.relayTimeoutMs,
      probeTimeoutMs: src.probeTimeoutMs,
      routeTtlMs: src.routeTtlMs
    };
    return c;
  }

  /**
   * 高层调用入口（推荐宿主使用）：按服务 id 从服务表解析规格后 call()。
   * 未知 id 抛 NETWORK 类 FNCallError（isTransient=false，重试无意义）。
   */
  /** method 缺省 GET、apiPath 缺省 ''（=服务 API 根）：最简调用 callById('tachidesk') */
  async callById(serviceId: string, method: http.RequestMethod = http.RequestMethod.GET,
    apiPath: string = '', body?: string, query?: string): Promise<CallResult> {
    const svc: ServiceSpec | null = this.findService(serviceId);
    if (svc === null) {
      throw new FNCallError(FNErrorKind.NETWORK, 0, ViaKind.RELAY,
        `未知服务 id '${serviceId}'，可用 addService 注册或 serviceList() 查看`);
    }
    return this.call(svc, method, apiPath, body, query);
  }

  /** 服务表（只读副本；宿主增删请用 addService/removeService） */
  serviceList(): ServiceSpec[] {
    return this.services.slice();
  }

  findService(id: string): ServiceSpec | null {
    for (let i = 0; i < this.services.length; i++) {
      if (this.services[i].id === id) {
        return this.services[i];
      }
    }
    return null;
  }

  /** 同 id 覆盖，否则追加（变更即持久化，#1989：冷启动不再丢注册表） */
  addService(spec: ServiceSpec): void {
    const old: ServiceSpec | null = this.findService(spec.id);
    if (old !== null) {
      this.services[this.services.indexOf(old)] = spec;
    } else {
      this.services.push(spec);
    }
    this.persistServices();
  }

  removeService(id: string): boolean {
    const svc: ServiceSpec | null = this.findService(id);
    if (svc === null) {
      return false;
    }
    this.services.splice(this.services.indexOf(svc), 1);
    this.persistServices();
    return true;
  }

  private persistServices(): void {
    if (!this.ready) {
      return; // init 前不写（恢复尚未发生，写了会覆盖持久化的新表）
    }
    this.vault.saveServices(JSON.stringify(this.services)).catch((): void => {
      hilog.warn(DOMAIN, TAG, 'services persist failed');
    });
  }

  /** UI/状态栏一站式只读快照（不暴露 cookie 原文） */
  snapshot(): FNStateSnapshot {
    const s: FNStateSnapshot = {
      logged: this.isLogged(),
      sessionOk: this.sessionOk,
      fnId: this.config.fnId,
      panelHost: this.config.panelHost,
      lanHost: this.config.lanHost,
      p2pHost: this.config.p2pHost,
      preference: this.config.preference,
      p2pEnabled: this.config.p2pEnabled,
      serviceCount: this.services.length,
      hasEntryToken: this.cookie.indexOf('entry-token=') >= 0,
      lastVia: this.lastVia,
      lastUrl: this.lastUrl,
      netKind: NetWatch.netKind,
      // sameLan 只看手配 lanHost（snapshot 同步无云查询）；自动来源的段判定
      // 在 PathPlanner 选路时同样生效，这里仅是 UI 事实展示（#1993）
      // 事实源对齐（#1997）：手配 lanHost 优先，缺省用最近一次选路算出的
      // effectiveLan（云 ipv4 自动来源）——与 PathPlanner 同一事实，不再只反映手配
      sameLan: this.config.autoPeerBoost && peerBoostAllowed(NetWatch.netKind) &&
        NetWatch.sameLanAs(this.config.lanHost.length > 0 ? this.config.lanHost : this.lastEffectiveLan),
      // entry-token 年龄（-1=当前槽无）：配合 hasEntryToken 观察 #2218 过期行为
      entryTokenAgeMs: FNConnectKit.entryTokenAgeMs(this.sessions.get(this.config.panelHost))
    };
    return s;
  }

  private static entryTokenAgeMs(s: FNSession | undefined): number {
    if (s === undefined || s.entryTokenAt === undefined || s.entryTokenAt <= 0) {
      return -1;
    }
    return Date.now() - s.entryTokenAt;
  }

  /** 当前设备登录态上次保存时间（0=无） */
  async lastSavedAt(): Promise<number> {
    const s: FNSession | undefined = this.sessions.get(this.config.panelHost);
    if (s !== undefined && s.savedAt > 0) {
      return s.savedAt;
    }
    return this.vault.savedAt(); // 未迁移旧数据的兜底
  }
}

export const fnConnect: FNConnectKit = FNConnectKit.shared;
