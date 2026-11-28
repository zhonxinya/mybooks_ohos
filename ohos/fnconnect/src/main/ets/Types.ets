/**
 * FNConnectKit 公共类型定义。
 * 通道背景（doc:fnos/fnconnect-harmonyos-component-design.md）：
 * FN Connect 中继只放行各服务「入口文档」，任意子路径由 NAS 侧闭源
 * trim-connect 二进制按安全策略返回 403（错误页标题「FN Connect 访问提示」）。
 * 因此中继调用统一走根路径 + ?api=<encodeURIComponent(路径)> 传输层，
 * 服务侧需具备根路径门户适配（参考 easytier-server store.js 三层自适应）。
 */

/** 判定 403 是否为 FN Connect 门策略拦截（而非业务 403） */
export const FN_CONNECT_PAGE_MARKER: string = 'FN Connect 访问提示';

/** FN 云根域名（前端 domain-config 实测三根，主根 fnos.net；FN ID 派生面板域用） */
export const FN_CLOUD_ROOTS: string[] = ['fnos.net', '5ddd.com', 'trzznas.com'];

/** FN ID → 面板域（如 myfnid → myfnid.fnos.net） */
export function fnIdToPanelHost(fnId: string): string {
  return `${fnId}.${FN_CLOUD_ROOTS[0]}`;
}

/** parseFnServiceUrl 的解析结果（域名即路由事实，宿主无需再维护服务表） */
export interface ParsedFnServiceUrl {
  /** 域名中推断出的 FN 设备 id（如 myfnid） */
  fnId: string;
  /** 服务子域段（如 democow-tachidesk；可含多级前缀） */
  subPrefix: string;
  /** 该 URL 实际使用的面板域 <fnId>.<root> */
  panelHost: string;
  /** URL 路径部分，作为服务原生 apiPath */
  apiPath: string;
  /** URL query 原文（不含 '?'） */
  query: string;
}

/**
 * 解析标准 FN Connect 服务域名 URL：https://<app>.<fnId>.<cloudRoot>/path?x=1
 * cloudRoot 为 FN_CLOUD_ROOTS 之一；也优先匹配宿主已有的 panelHost（自定义根场景）。
 * 端口段忽略（中继统一 443，直连候选由偏好调度自己拼）。非 FN 域名返回 null。
 */
export function parseFnServiceUrl(rawUrl: string, panelHost?: string): ParsedFnServiceUrl | null {
  // 归一化只允许作用于 host（标识部分）；path/query 是载荷，大小写必须原样保留
  // （#1962 修正：旧版整体 lower() 把 ?token=AbC123 洗成 abc123、/Manga 洗成 /manga）
  const u: string = rawUrl.trim();
  if (u.length === 0) {
    return null;
  }
  const schemeIdx: number = u.indexOf('://');
  const rest: string = schemeIdx >= 0 ? u.substring(schemeIdx + 3) : u;
  const pathIdx: number = rest.indexOf('/');
  const hostPart: string = pathIdx >= 0 ? rest.substring(0, pathIdx) : rest;
  const tail: string = pathIdx >= 0 ? rest.substring(pathIdx) : '/';
  const host: string = hostPart.toLowerCase().split(':')[0];
  if (host.length === 0) {
    return null;
  }
  let subPrefix: string = '';
  let fnId: string = '';
  let rootHost: string = '';
  const ph: string = panelHost !== undefined ? panelHost.toLowerCase() : '';
  if (ph.length > 0 && host.length > ph.length + 1 && host.endsWith(`.${ph}`)) {
    // 自定义/已配置面板域：host = <sub>.<panelHost>
    subPrefix = host.substring(0, host.length - ph.length - 1);
    const dot: number = ph.indexOf('.');
    fnId = dot > 0 ? ph.substring(0, dot) : ph;
    rootHost = dot > 0 ? ph.substring(dot + 1) : '';
  } else {
    // 三云根后缀匹配：segs = [sub..., fnId, ...rootSegs]
    const segs: string[] = host.split('.');
    for (let r = 0; r < FN_CLOUD_ROOTS.length; r++) {
      const rootSegs: string[] = FN_CLOUD_ROOTS[r].split('.');
      const n: number = rootSegs.length;
      if (segs.length < n + 2) {
        continue;
      }
      let match: boolean = true;
      for (let i = 0; i < n; i++) {
        if (segs[segs.length - n + i] !== rootSegs[i]) {
          match = false;
          break;
        }
      }
      if (match) {
        fnId = segs[segs.length - n - 1];
        subPrefix = segs.slice(0, segs.length - n - 1).join('.');
        rootHost = FN_CLOUD_ROOTS[r];
        break;
      }
    }
  }
  if (subPrefix.length === 0 || fnId.length === 0) {
    return null;
  }
  const qIdx: number = tail.indexOf('?');
  const apiPath: string = qIdx >= 0 ? tail.substring(0, qIdx) : tail;
  const query: string = qIdx >= 0 ? tail.substring(qIdx + 1) : '';
  const out: ParsedFnServiceUrl = {
    fnId: fnId,
    subPrefix: subPrefix,
    panelHost: `${fnId}.${rootHost}`,
    apiPath: apiPath.length > 0 ? apiPath : '/',
    query: query
  };
  return out;
}

/**
 * 飞牛会话 cookie 关键字（#2011 上机实测修正）：网页登录从 WebView 收割到的是
 * v1 名（nginx cookie-v2-to-v1-map 落名），而 DirectLogin 的 /app/ticket 交接
 * 回传的是 v2 原生名 ost/osrt——两套都是同一份登录态，只认 v1 会让纯 WS 直登
 * 永远判不出 logged（ticket 都换到 cookie 了，isLogged 仍是 false）。
 */
export const FN_SESSION_COOKIE_KEYS: string[] = ['fnos-token', 'fnos-long-token', 'ost', 'osrt'];

/**
 * 面板会话 oracle 判据（#2013 本机取证钉死）：trim_http_cgi 对 `GET <panel>/app/`
 * 在**无有效面板会话**时恒回 200 `invalid token`；带 ost/osrt（或 v1 名）会话时
 * 变 404/`cgi path invalid` 等——关键是该校验**不依赖 entry-token**，且 LAN 与
 * FN Connect 中继两条路都通。democow 门 403 无法分辨「会话死」与「只缺应用凭据」，
 * 此判据把两者分开：误判少一次，就少一轮无谓的面板认证暴露（pxy 有 try-login-exceed 限流）。
 */
export function panelSessionAlive(status: number, body: string): boolean {
  return status < 500 && body.indexOf('invalid token') < 0;
}

/** 从 cookie 串取出指定键的完整 "name=value" 对（无则空串）；重登合并用（#2013） */
export function cookiePair(cookie: string, name: string): string {
  const segs: string[] = cookie.split(';');
  for (let i = 0; i < segs.length; i++) {
    const kv: string = segs[i].trim();
    if (kv.indexOf(`${name}=`) === 0) {
      return kv;
    }
  }
  return '';
}

/**
 * 单设备认证槽：同一 FN ID（面板域）共用一份登录态，认证一次终身复用。
 * 内部实现——宿主不需要摸它，只需知道「callUrl 指向已认证过的 FN ID 不再要登录」。
 * panelHost 为唯一键（自定义根场景下同域名即同设备）；sessionOk 只在进程内有效，
 * 冷启动后为 null（由 verifySession()/首次 call 成功重新得出，避免陈旧结论误导）。
 */
export interface FNSession {
  fnId: string;
  panelHost: string;
  cookie: string;
  sessionOk: boolean | null;
  savedAt: number;
  /**
   * 本槽 cookie 中 entry-token 的收割时刻（epoch ms；0/缺省=从未收割）。
   * cookie 整串覆盖时随写随更（#2218 过期行为观测的前置事实，snapshot().entryTokenAgeMs）。
   */
  entryTokenAt?: number;
}

/** 基础登录凭据（#1969 静默重登；仅内部模块使用，不从 HAR 导出） */
export interface FNCredential {
  user: string;
  pass: string;
}

/**
 * 跨应用共享认证通道（#1969）。本机构建用 OpenHarmony SDK——无 app group 共享目录
 * API，HAR 也无法自带 DataShare 扩展（extension 只能在宿主 module.json5 声明），
 * 所以共享通道做成宿主注入的桥：
 * - HarmonyOS NEXT 宿主：用 app group 文件 / DataShareExtensionAbility 实现本接口，
 *   init 前 setAuthBridge() 注入，即可实现「同一台手机共享一个基础登录」；
 * - 不注入：组件退化为 App 内会话槽 + 静默登录（AuthBase），行为与注入前完全一致。
 * 语义：readAll 返回其它 App 已发布的认证槽（savedAt 旧也无妨，合并按时间取新）；
 * publish 收到本机全量槽快照（fire-and-forget，失败只记日志不影响主流程）。
 */
export interface FnAuthBridge {
  readAll(): Promise<FNSession[]>;
  publish(sessions: FNSession[]): Promise<void>;
  /**
   * 可选：读远端登出墓碑（panelHost→删除时刻）。补齐「撤销传播」——
   * 锚点 App logout 后，读方 App 据此清除本地对应旧槽（savedAt<=deletedAt 才清，
   * 更新的有效登录不受影响）。不实现则登出仅本机生效（旧行为）。
   */
  readRevoked?(): Promise<FNRevoked[]>;
  /** 可选：发布一条登出墓碑（同机同步撤销；非锚点发布失败应静默） */
  publishRevoked?(revoked: FNRevoked): Promise<void>;
}

/** 登出墓碑记录（#1988：撤销传播协议） */
export interface FNRevoked {
  panelHost: string;
  deletedAt: number;
}

/**
 * 合并本地与远端登出墓碑（#1988 纯函数）：同 host 取更大 deletedAt。
 * 返回仅含「远端比本地新」的条目——调用方据此传播撤销。
 */
export function mergeRevokedMaps(local: Map<string, number>,
  remote: FNRevoked[]): FNRevoked[] {
  // 先按 host 聚合同取最大值：远端异常数据（同 host 多条）不能让旧值覆盖新值
  const best: Map<string, number> = new Map<string, number>();
  for (let i = 0; i < remote.length; i++) {
    const r: FNRevoked = remote[i];
    if (r.panelHost.length === 0) {
      continue;
    }
    const prev: number | undefined = best.get(r.panelHost);
    if (prev === undefined || r.deletedAt > prev) {
      best.set(r.panelHost, r.deletedAt);
    }
  }
  const out: FNRevoked[] = [];
  best.forEach((at: number, host: string): void => {
    const cur: number | undefined = local.get(host);
    if (cur === undefined || at > cur) {
      out.push({ panelHost: host, deletedAt: at } as FNRevoked);
    }
  });
  return out;
}

/** mergeAuthSessions 结果：merged=合并后全量池，added=来自远端需要落盘的新/更新槽 */
export interface MergeResult {
  merged: Map<string, FNSession>;
  added: FNSession[];
}

/**
 * 合并本地与远端（bridge 来源）认证槽（#1969 纯函数，可单测）：
 * - 同 panelHost 取 savedAt 新者；同新度取本地（本地含刚写入的热态）；
 * - 本地曾有但被显式 logout（deletions 带删除时间戳=墓碑）且远端 savedAt 不比
 *   删除新 → 不复活（防 A App 登出被 B App 缓存顶回来）；
 * - added 给出需要持久化的远端胜出槽。
 */
export function mergeAuthSessions(local: FNSession[], remote: FNSession[],
  deletions: Map<string, number>): MergeResult {
  const merged: Map<string, FNSession> = new Map<string, FNSession>();
  const added: FNSession[] = [];
  for (let i = 0; i < local.length; i++) {
    merged.set(local[i].panelHost, local[i]);
  }
  for (let i = 0; i < remote.length; i++) {
    const r: FNSession = remote[i];
    if (r.panelHost.length === 0 || r.cookie.length === 0) {
      continue;
    }
    const delAt: number | undefined = deletions.get(r.panelHost);
    if (delAt !== undefined && r.savedAt <= delAt) {
      continue; // 本机登出不比远端新：墓碑压过远端槽
    }
    const l: FNSession | undefined = merged.get(r.panelHost);
    if (l === undefined) {
      merged.set(r.panelHost, r);
      added.push(r);
    } else if (r.savedAt > l.savedAt) {
      merged.set(r.panelHost, r);
      added.push(r);
    }
  }
  return { merged: merged, added: added } as MergeResult;
}

/** 从面板 URL/域提取小写 host（去 scheme/路径/端口），认证槽键归一用 */
export function hostFromPanelUrl(u: string): string {
  const s: string = u.trim().toLowerCase();
  if (s.length === 0) {
    return '';
  }
  const i: number = s.indexOf('://');
  const rest: string = i >= 0 ? s.substring(i + 3) : s;
  const j: number = rest.indexOf('/');
  return (j >= 0 ? rest.substring(0, j) : rest).split(':')[0];
}

/**
 * 可用 IPv4 判定（#1992）：云 API ipv4[]/手输 LAN 地址的守门纯函数。
 * 拒绝空、非点分四段、127.0.0.0/8（回环）、169.254.0.0/16（APIPA 死链）、0.0.0.0。
 */
export function isUsableIpv4(s: string): boolean {
  const t: string = s.trim();
  const parts: string[] = t.split('.');
  if (parts.length !== 4) {
    return false;
  }
  let oct: number[] = [];
  for (let i = 0; i < 4; i++) {
    if (parts[i].length === 0 || parts[i].length > 3) {
      return false;
    }
    let v: number = 0;
    for (let j = 0; j < parts[i].length; j++) {
      const c: number = parts[i].charCodeAt(j);
      if (c < 48 || c > 57) {
        return false; // 非纯数字（含空格/字母）
      }
      v = v * 10 + (c - 48);
    }
    if (v > 255) {
      return false;
    }
    oct.push(v);
  }
  if (oct[0] === 127 || oct[0] === 0) {
    return false;
  }
  if (oct[0] === 169 && oct[1] === 254) {
    return false;
  }
  return true;
}

/**
 * entry-token 收割探测地址的零配置推导（#1998 纯函数）：宿主没传 appProbeUrl 时，
 * LoginPortal 自动拿服务表里第一个已注册应用作为触发面板前端签发 entry-token 的入口。
 * 显式传入永远优先；无服务表/无面板域则不推导（宁缺勿猜，行为回到旧版"需手传"）。
 */
export function defaultProbeUrl(services: ServiceSpec[], panelHost: string,
  appProbeUrl: string): string {
  if (appProbeUrl.trim().length > 0) {
    return appProbeUrl.trim();
  }
  if (panelHost.trim().length === 0) {
    return '';
  }
  for (let i = 0; i < services.length; i++) {
    const sp: string = services[i].subPrefix.trim();
    if (sp.length > 0) {
      return `https://${sp}.${panelHost.trim()}/`;
    }
  }
  return '';
}

/**
 * peerBoost 的 bearer 门禁（#1997 纯函数）：只有**物理链路**（Wi-Fi/以太）
 * 才允许「同网段=局域网直连」论断。蜂窝下手机 IP 是运营商 NAT 地址（常为
 * 10.x），与家庭内网段可能**偶然同段**——放行会把公网调用误判成直连；
 * vpn 的 link IP 属隧道段，同段与否应由 P2P（mesh）候选表达，不参与 boost。
 */
export function peerBoostAllowed(netKind: string): boolean {
  return netKind === 'wifi' || netKind === 'ethernet';
}

/**
 * 同网段判定（#1993 纯函数）：两 IPv4 的前 prefixBits 位一致即同段。
 * 缺省 /24（家用常态）；mesh/定制网段可传实际 prefixLength。
 * 复用 isUsableIpv4 守门：回环/APIPA 段不参与"同网段"论断（链路本来就断了）。
 * 用除法不用位运算：IPv4 无符号值可超 int32，避开 ArkTS number 位运算符号坑。
 */
export function isSameIpv4Subnet(a: string, b: string, prefixBits?: number): boolean {
  const bits: number = prefixBits !== undefined ? prefixBits : 24;
  if (bits <= 0 || bits > 32 || !isUsableIpv4(a) || !isUsableIpv4(b)) {
    return false;
  }
  const toInt = (s: string): number => {
    const p: string[] = s.trim().split('.');
    let v: number = 0;
    for (let i = 0; i < 4; i++) {
      let o: number = 0;
      for (let j = 0; j < p[i].length; j++) {
        o = o * 10 + (p[i].charCodeAt(j) - 48); // 显式数字累加：number+string 会静默变拼接（#1993 断言抓中）
      }
      v = v * 256 + o;
    }
    return v;
  };
  const div: number = Math.pow(2, 32 - bits);
  return Math.floor(toInt(a) / div) === Math.floor(toInt(b) / div);
}

/** 从云 API 候选里挑首个可用 LAN IPv4（无则 ''）。注意云 API fn[] 是中继域名，非 mesh IP */
export function lanFromCloud(cloud: CloudConnData | null): string {
  if (cloud === null) {
    return '';
  }
  for (let i = 0; i < cloud.ipv4.length; i++) {
    if (isUsableIpv4(cloud.ipv4[i])) {
      return cloud.ipv4[i].trim();
    }
  }
  return '';
}

/**
 * LAN/P2P 主机输入归一（#1992 门面 setter 用）：容忍 scheme/路径/端口/空白，
 * 只留 host 段——'ws://10.124.0.2:5666/websocket?type=main' → '10.124.0.2'。
 * 带端口的输入端口被丢弃：LAN 直连端口由 ServiceSpec.lanPort 提供，避免两处真相。
 */
export function normalizeHostInput(input: string): string {
  const s: string = input.trim().toLowerCase();
  if (s.length === 0) {
    return '';
  }
  const i: number = s.indexOf('://');
  const rest: string = i >= 0 ? s.substring(i + 3) : s;
  const j: number = rest.indexOf('/');
  const hp: string = j >= 0 ? rest.substring(0, j) : rest;
  return hp.split(':')[0];
}

/**
 * 应用的局域网地址（#1992 用户诉求）：http://<lanHost>:<svc.lanPort>。
 * 端口未知（未注册服务合成 spec lanPort=0）或 host 空 → ''，宁缺勿猜。
 */
export function lanUrlFor(lanHost: string, svc: ServiceSpec): string {
  const h: string = lanHost.trim();
  if (h.length === 0 || svc.lanPort <= 0) {
    return '';
  }
  return `http://${h}:${svc.lanPort}`;
}

/** 连接偏好（对齐官方 APP「FN Connect 连接偏好」页三档单选） */
export enum ConnectionPreference {
  /** 速度优先：探测所有可用路径，race 取延迟最低 */
  SPEED_FIRST = 'speed_first',
  /** 公网连接优先：云 API 返回的公网/局域网地址直连优先，中继兜底 */
  PUBLIC_FIRST = 'public_first',
  /** 中继转发优先：FN Connect 中继优先，直连兜底（默认，最稳） */
  RELAY_FIRST = 'relay_first'
}

/**
 * 通道排序决策（#1995 从 PathPlanner 抽出成纯函数——boost×三档矩阵进断言，
 * 消除 #1993 排序逻辑的测试盲区）。值越小越靠前；SPEED_FIRST 不经此函数（race 定序）。
 */
export function rankVia(via: ViaKind, pref: ConnectionPreference, peerBoost: boolean): number {
  if (peerBoost) {
    // 同网段：LAN 点对点直连第一，mesh(P2P) 次之，其余靠后
    if (via === ViaKind.DIRECT) { return 0; }
    if (via === ViaKind.P2P) { return 1; }
    if (via === ViaKind.RELAY) { return 2; }
    return 3;
  }
  if (pref === ConnectionPreference.PUBLIC_FIRST) {
    if (via === ViaKind.PUBLIC) { return 0; }
    if (via === ViaKind.DIRECT) { return 1; }
    if (via === ViaKind.P2P) { return 2; }
    return 3;
  }
  // RELAY_FIRST（默认）：中继在前，直连兜底
  if (via === ViaKind.RELAY) { return 0; }
  if (via === ViaKind.DIRECT) { return 1; }
  if (via === ViaKind.P2P) { return 2; }
  return 3;
}

export interface FNConnectConfig {
  /** FN 设备域名，如 myfnid.fnos.net（登录入口与子域名后缀共用） */
  panelHost: string;
  /** FN 设备 id（云 API fn/con 查询键），缺省取 panelHost 首段 */
  fnId: string;
  /** NAS 局域网 IP，直连优先用；无 LAN 环境可留空调度自动跳过 */
  lanHost: string;
  /** EasyTier mesh 虚拟网 IP（P2P 开启且已组网时填；留空跳过 P2P 候选） */
  p2pHost: string;
  /** 连接偏好三档（官方 UI 同语义） */
  preference: ConnectionPreference;
  /** P2P 连接开关（官方 UI 同语义）：控制 EasyTier mesh 候选是否参与 */
  p2pEnabled: boolean;
  /** 是否先尝试 LAN 直连（democow 注册入口是物理网直链）；SPEED/PUBLIC 档生效 */
  preferDirect: boolean;
  /**
   * 网络环境自适应（#1993，默认开）：手机与 NAS 同网段（Wi-Fi/以太 link IP 与
   * 云 API ipv4 前缀一致）时，DIRECT 候选无条件置顶（局域网=点对点直连场景，
   * 不必绕中继）；跨网段维持三档偏好语义。
   */
  autoPeerBoost: boolean;
  /**
   * 直登成功自动绑定凭据（#1998，默认开）：宿主不必显式 bindCredential，
   * 走过一次 loginDirect/loginByFnId 即获得会话过期静默续命能力。
   * 凭据仍进 asset store 加密槽；关掉它=退回 #1969 显式绑定语义。
   */
  autoBindCredential: boolean;
  /**
   * GET 瞬态网络错误自动重试一次（#2004，默认开）：fnos.net 间歇 DNS 抖动是
   * 实测常态，dispatch 内部已逐候选尝试，但「全部候选同刻共抖」时还需一轮跨
   * 候选重试——只对幂等的 GET 做，单次、400ms 退避；POST 等非幂等方法与
   * SESSION_EXPIRED（另有静默重登自愈）/HTTP 业务错误完全不受影响。
   */
  autoRetryTransient: boolean;
  /** LAN 直连超时（毫秒），要短，保证快速回退中继 */
  directTimeoutMs: number;
  /** 中继超时（毫秒），免费中继仅 2Mbps，读取留足余量 */
  relayTimeoutMs: number;
  /** 速度优先档的单路径探测超时（毫秒） */
  probeTimeoutMs: number;
  /** 探测结果缓存有效期（毫秒），过期或调用失败自动重探 */
  routeTtlMs: number;
}

/** 一个可访问服务 = democow 注册的伪应用（子域名段 + 物理网端口） */
export interface ServiceSpec {
  id: string;
  displayName: string;
  /** 子域名前缀，如 democow-tachidesk（fnOS 按注册应用名生成） */
  subPrefix: string;
  /** 服务监听在 NAS 物理网口的端口，LAN 直连用 */
  lanPort: number;
}

export enum ViaKind {
  /** LAN 物理网直连 */
  DIRECT = 'direct',
  /** 云 API 指示的公网地址直连 */
  PUBLIC = 'public',
  /** EasyTier mesh 虚拟网直连（P2P 开关控制） */
  P2P = 'p2p',
  /** FN Connect 中继转发 */
  RELAY = 'relay'
}

/** 云桌面 API POST https://fnos.net/api/v1/fn/con 响应 data 结构（实测 200 样本） */
export interface CloudConnData {
  ipv4: string[];
  ipv6: string[];
  publicIpv4: string[];
  publicIpv6: string[];
  fn: string[];
  port: CloudPort;
  ddns: string[] | null;
  checkSum: string;
  ver: string;
}

export interface CloudPort {
  httpsPort: number;
  httpPort: number;
}

/** 云 API 外层信封 */
export interface CloudResp {
  code: number;
  msg: string;
  data: CloudConnData;
}

/** 一条候选路径（面板层与业务层共用） */
export interface RouteCandidate {
  via: ViaKind;
  /** 业务/面板 HTTP 基址（含 scheme://host[:port]，不带路径） */
  httpBase: string;
  /** 面板 WS 基址（ws(s)://host[:port]，不带路径） */
  wsBase: string;
  /** 该候选的读写超时（毫秒） */
  timeoutMs: number;
  /** 排序权重（越小越先试；SPEED_FIRST 时忽略，改 race） */
  order: number;
}

export enum FNErrorKind {
  /** 无登录态 */
  NOT_LOGGED = 'not_logged',
  /** 会话缺失/过期：403 且命中 FN Connect 门页 marker */
  SESSION_EXPIRED = 'session_expired',
  /** 403 但非门页特征（业务侧权限拒绝等） */
  FORBIDDEN = 'forbidden',
  /** 网络层失败（超时/连接拒绝/DNS） */
  NETWORK = 'network',
  /** 其余非 2xx */
  HTTP_ERROR = 'http_error'
}

export interface CallResult {
  ok: boolean;
  status: number;
  via: ViaKind;
  body: string;
  url: string;
  /** mybooks 接入扩展：expectBytes=true 时的响应原始字节（EPUB/封面等二进制下载） */
  bytes?: ArrayBuffer;
}

/** mybooks 接入扩展：callUrl 单次调用选项——expectBytes=按二进制取回，timeoutMs=覆盖本次读取超时 */
export interface FnCallOptions {
  expectBytes?: boolean;
  timeoutMs?: number;
}

/**
 * mybooks 接入扩展（计划#254 阶段2）：native 桥接出口事实。
 * 给无法执行 JS 请求栈的宿主组件（如 libcurl）用：宿主把自身路径改写为
 * `<relayBase>/?api=<encodeURIComponent(path)>&<query>` 形态并携带 cookie 请求即可过门。
 */
export interface FnNativeAccess {
  /** 中继根（= 原 FN 服务 URL 的 origin，形如 https://<应用>.<FN ID>.<云根>） */
  relayBase: string;
  /** 中继主机名（cookie 注入的域） */
  relayHost: string;
  /** 会话 cookie 原文 "k=v; k2=v2"（hasEntryToken=false 时为空串） */
  cookie: string;
  /** 是否已含门钥匙 entry-token（false=需先在 FNLoginPage 网页模式完成收割） */
  hasEntryToken: boolean;
}

/**
 * 登录错误 → 可行动的中文提示（#1991 纯函数，UI 直接展示给用户）。
 * 原则：说「下一步做什么」而不是复述协议细节；区分可重试（网络/握手）
 * 与不可盲重试（业务拒绝=连打会触发面板风控，见 #1989）。
 * statusCode 语义分账：SESSION_EXPIRED 下 400..599=HTTP 层交接拒绝（ticket），
 * 其余非 0=面板业务 errno，0=未到业务层（握手/通道失败）。
 */
export function loginHint(kind: FNErrorKind, statusCode: number): string {
  if (kind === FNErrorKind.NOT_LOGGED) {
    return '尚未登录：请先用飞牛账号直登，或改用「网页登录」';
  }
  if (kind === FNErrorKind.SESSION_EXPIRED) {
    if (statusCode >= 400 && statusCode <= 599) {
      return `登录成功但会话交接被面板拒绝（HTTP ${statusCode}）——请改用「网页登录」`;
    }
    if (statusCode !== 0) {
      return '账号或密码被拒绝（也可能需要 2FA/验证码）——连续重试会触发风控锁定，'
        + '请核对后再试，或改用「网页登录」';
    }
    return '面板未完成登录握手（公钥/响应缺失）——确认 NAS 与 FN Connect 在线后重试，'
      + '或改用「网页登录」';
  }
  if (kind === FNErrorKind.NETWORK) {
    return '网络不可达（DNS/连接/超时）——检查本机网络与 NAS 在线状态，稍后可重试';
  }
  if (kind === FNErrorKind.FORBIDDEN) {
    return '该账号无权访问此服务（业务权限拒绝，与登录态无关）';
  }
  return `服务返回异常（HTTP ${statusCode}）——稍后重试`;
}

/** 登录进度阶段（#1991）：宿主据此显示实时反馈，不猜内部耗时 */
export enum FNLoginStage {
  /** 候选通道准备（云 API + 偏好调度，首次可能 1~2s） */
  PREPARE = 'prepare',
  /** 正在连接某个 WS 通道 */
  CONNECT = 'connect',
  /** 拉公钥 + 提交加密认证帧，等待面板判定 */
  AUTH = 'auth',
  /** ver:2 ticket → HttpOnly cookie 交接 */
  TICKET = 'ticket',
  /** 保存登录态并实测回验（含免重复登录短路） */
  SAVE = 'save'
}

/** 阶段短标签（UI 一行展示用） */
export function loginStageLabel(stage: FNLoginStage): string {
  if (stage === FNLoginStage.PREPARE) {
    return '准备通道';
  }
  if (stage === FNLoginStage.CONNECT) {
    return '连接通道';
  }
  if (stage === FNLoginStage.AUTH) {
    return '提交认证';
  }
  if (stage === FNLoginStage.TICKET) {
    return '会话交接';
  }
  return '保存验证';
}

/** 阶段回调函数类型（详情文本不得含账号/密码/cookie 值） */
export type FNStageCb = (stage: FNLoginStage, detail: string) => void;

export class FNCallError extends Error {
  kind: FNErrorKind;
  statusCode: number;
  via: ViaKind;

  constructor(kind: FNErrorKind, statusCode: number, via: ViaKind, message: string) {
    super(message);
    this.name = 'FNCallError';
    this.kind = kind;
    this.statusCode = statusCode;
    this.via = via;
  }

  /** 宿主唯一需要关心的判定：true → 拉起登录（ArkWeb 兜底或重新直登） */
  get needsLogin(): boolean {
    return this.kind === FNErrorKind.NOT_LOGGED || this.kind === FNErrorKind.SESSION_EXPIRED;
  }

  /** 网络/超时类瞬态错误：可安全重试或换路径 */
  get isTransient(): boolean {
    return this.kind === FNErrorKind.NETWORK;
  }

  /** 可直接展示给用户的语义提示（#1991；技术细节留在 message/hilog 里） */
  get hint(): string {
    return loginHint(this.kind, this.statusCode);
  }
}

/** fnConnect.snapshot() 状态快照（宿主 UI 只读视图，避免直接摸 config/cookie） */
export interface FNStateSnapshot {
  /** 有会话 cookie（不代表能用，见 sessionOk） */
  logged: boolean;
  /** 上次实测结论：true=请求已过 FN Connect 门；false=门拒绝(需重登)；null=未验证/无法判定 */
  sessionOk: boolean | null;
  fnId: string;
  panelHost: string;
  lanHost: string;
  p2pHost: string;
  preference: ConnectionPreference;
  p2pEnabled: boolean;
  serviceCount: number;
  /** 当前设备会话是否已含 democow 门钥匙 entry-token（false+logged=true=需重跑 LoginPortal 收割） */
  hasEntryToken: boolean;
  /** 最近一次成功调用的实际通道（''=本进程尚无成功调用，#1992） */
  lastVia: string;
  /** 最近一次成功调用的实际 URL（含命中的 host:port——「给出应用的局域网地址」的运行时证据） */
  lastUrl: string;
  /** 当前默认网络类型（wifi/cellular/ethernet/vpn/none/unknown，#1993） */
  netKind: string;
  /** 手机与 NAS 是否同网段（autoPeerBoost 生效的事实基础，#1993） */
  sameLan: boolean;
  /** entry-token 已存活毫秒数（-1=当前设备无 entry-token；#2218 过期观测入口，#2004） */
  entryTokenAgeMs: number;
}

// ─────────────── 连接状态（#2006）───────────────

/** 语义化连接状态：由 已登录 × 会话结论 × 最近成功通道 聚合 */
export enum FNConnectState {
  /** 未配置或无登录态 */
  OFFLINE = 'offline',
  /** 有登录态，但本进程尚无实测结论 */
  UNPROBED = 'unprobed',
  /** 已连通（会话实测过门，或本进程已有成功调用） */
  CONNECTED = 'connected',
  /** 门拒绝/会话失效：需要重新登录或重收割 */
  BLOCKED = 'blocked'
}

/** 单通道实测延迟 */
export interface FNChannelLatency {
  /** direct（局域网）/ p2p（EasyTier mesh）/ relay（FN Connect 中继）；public 待 SNI 解析 */
  via: string;
  /** 往返毫秒（任何 HTTP 响应含 4xx 均算可达——门 403 也证明路由通）；-1=不可达；-2=无探测条件 */
  ms: number;
}

/** connectionStatus() 返回值：聚合态 + 一行可绑定 UI 的标签 + 可选分通道实测 */
export interface FNConnectionStatus {
  state: FNConnectState;
  /** 一行中文状态（UI 直接展示；构成见 connLabel） */
  label: string;
  logged: boolean;
  /** 当前设备 FN ID（''=未配置）——「连着谁」也是状态的一部分（#2006） */
  fnId: string;
  sessionOk: boolean | null;
  /** 是否持有 entry-token——决定 BLOCKED 时"重收割"还是"重登"（#2008） */
  hasEntryToken: boolean;
  /** 最近一次成功调用的实际通道（''=尚无） */
  via: string;
  /** 最近一次成功调用的实际 URL */
  url: string;
  netKind: string;
  sameLan: boolean;
  entryTokenAgeMs: number;
  /** 分通道延迟实测；未传 probeServiceId 时为空数组 */
  probes: FNChannelLatency[];
}

/** 聚合纯函数（可断言）：logged/sessionOk/lastVia → 语义态 */
export function connStateOf(logged: boolean, sessionOk: boolean | null, lastVia: string,
  hasEntryToken?: boolean): FNConnectState {
  if (!logged) {
    return FNConnectState.OFFLINE;
  }
  if (sessionOk === false) {
    return FNConnectState.BLOCKED;
  }
  if (sessionOk === true || lastVia.length > 0) {
    return FNConnectState.CONNECTED;
  }
  // #2013 会话未定论（null）但应用凭据已确认缺失：中继门必不可过——处置事实
  // （重收割即可）不该伪装成 UNPROBED「待实测」。省略 hasEntryToken 参保持旧口径。
  if (sessionOk === null && hasEntryToken === false) {
    return FNConnectState.BLOCKED;
  }
  return FNConnectState.UNPROBED;
}

/** 标签纯函数（可断言）：语义态 + 通道 + 网络事实 + entry-token 持有 → 一行中文 */
export function connLabel(state: FNConnectState, via: string, netKind: string, sameLan: boolean,
  hasEntryToken?: boolean): string {
  let net: string = '';
  if (netKind.length > 0 && netKind !== 'unknown') {
    net = sameLan ? `（${netKind}·同网段）` : `（${netKind}）`;
  }
  let viaLabel: string = '';
  if (via === 'direct') {
    viaLabel = '局域网直连';
  } else if (via === 'p2p') {
    viaLabel = 'EasyTier 组网';
  } else if (via === 'public') {
    viaLabel = '公网直连';
  } else if (via === 'relay') {
    viaLabel = 'FN Connect 中继';
  }
  if (state === FNConnectState.OFFLINE) {
    return '未连接（未登录）';
  }
  if (state === FNConnectState.BLOCKED) {
    // 处置动作必须可分辨（#2008：聚合 API 不许丢旧口径信息量）：
    // 面板 cookie 有效只缺应用凭据 → 重收割即可；cookie 本身失效 → 才要重登
    if (hasEntryToken === false) {
      return '连接失效（缺应用凭据，重新收割即可，不必重登）';
    }
    return hasEntryToken === true ? '连接失效（会话过期，需重新登录）'
      : '连接失效（需重新登录或重收割凭据）';
  }
  if (state === FNConnectState.UNPROBED) {
    return `已有登录态，待实测${net}`;
  }
  return viaLabel.length > 0 ? `已连接 · ${viaLabel}${net}` : `已连接${net}`;
}
