import { http } from '@kit.NetworkKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { CloudConnData, ConnectionPreference, FNConnectConfig, RouteCandidate,
  ServiceSpec, ViaKind, FN_CLOUD_ROOTS, lanFromCloud, rankVia, peerBoostAllowed } from './Types';
import { NetWatch } from './NetWatch';

/**
 * 路径调度器（对齐官方 APP 连接偏好语义）：
 *  - 速度优先：全候选并发探测（GET 根路径），按实测延迟排序取最快，结果缓存 TTL；
 *  - 公网连接优先：云 API publicIpv4/ipv4 直连在前，LAN/P2P 次之，中继兜底；
 *  - 中继转发优先：中继在前，直连兜底（默认，最稳）。
 * P2P 开关控制 EasyTier mesh 候选是否参与（p2pHost 为空自动跳过）。
 * 面板根路径匿名可达（实测 /、/assets/*、/websocket 全通），是理想探测点。
 */
const TAG: string = 'FNConnectKit';
const DOMAIN: number = 0x464E;

interface ProbeResult {
  cand: RouteCandidate;
  ms: number;
}

/** race 句柄：first=首个成功候选（全失败时 null），all=完整排序（后台补全） */
interface RaceHandle {
  first: Promise<RouteCandidate | null>;
  all: Promise<RouteCandidate[]>;
}

/** 单键排序缓存条目（#1963 per-device 化：cacheKey 已含 panelHost/svc，设备间天然隔离） */
interface WinnerEntry {
  order: string[];
  at: number;
}

export class PathPlanner {
  private static cache: Map<string, WinnerEntry> = new Map<string, WinnerEntry>();
  /** reset 代际号：后台完整排序回写前比对，防止偏好变更后旧结果复活 */
  private static generation: number = 0;
  private static readonly MAX_KEYS: number = 16;

  /** 生成全部候选（LAN/P2P/PUBLIC/RELAY），svc=null 时为面板层 */
  static candidates(config: FNConnectConfig, cloud: CloudConnData | null,
    svc: ServiceSpec | null): RouteCandidate[] {
    const out: RouteCandidate[] = [];
    const panelHttp: number = cloud !== null ? cloud.port.httpPort : 5666;
    const panelHttps: number = cloud !== null ? cloud.port.httpsPort : 5667;
    // LAN 直连（svc.lanPort<=0 = 域名直调推断出的未注册服务，端口未知不猜）。
    // #1992：宿主没配 lanHost 时吃云 API ipv4[]（实测即 NAS 当前 LAN IP）自动补——
    // 手机与 NAS 同网段是家用场景常态，此前 DIRECT 候选只能靠手输，形同虚设
    const lanHost: string = PathPlanner.effectiveLan(config, cloud);
    if (config.preferDirect && lanHost.length > 0 && (svc === null || svc.lanPort > 0)) {
      const host: string = lanHost;
      const port: number = svc !== null ? svc.lanPort : panelHttp;
      const wsPort: number = svc !== null ? panelHttp : panelHttp;
      out.push(PathPlanner.mk(ViaKind.DIRECT, `http://${host}:${port}`,
        `ws://${host}:${wsPort}/websocket?type=main`, config.directTimeoutMs, 0));
    }
    // P2P（EasyTier mesh，同样要求端口已知）
    if (config.p2pEnabled && config.p2pHost.length > 0 && (svc === null || svc.lanPort > 0)) {
      const host: string = config.p2pHost;
      const port: number = svc !== null ? svc.lanPort : panelHttp;
      out.push(PathPlanner.mk(ViaKind.P2P, `http://${host}:${port}`,
        `ws://${host}:${panelHttp}/websocket?type=main`, config.directTimeoutMs, 0));
    }
    // 公网直连（云 API；NAT 后 publicIpv4 为空则无此候选）
    if (cloud !== null && cloud.publicIpv4.length > 0) {
      const host: string = cloud.publicIpv4[0];
      out.push(PathPlanner.mk(ViaKind.PUBLIC,
        `https://${host}:${panelHttps}`,
        `wss://${host}:${panelHttps}/websocket?type=main`,
        config.directTimeoutMs + 1500, 0));
    }
    // FN Connect 中继：主根 + 备用根（FN_CLOUD_ROOTS 同 FN ID 换根域名，主根中继故障自动续用）
    if (config.panelHost.length > 0) {
      const hosts: string[] = [config.panelHost];
      if (config.fnId.length > 0) {
        for (let r = 0; r < FN_CLOUD_ROOTS.length; r++) {
          const alt: string = `${config.fnId}.${FN_CLOUD_ROOTS[r]}`;
          if (alt !== config.panelHost && hosts.indexOf(alt) < 0) {
            hosts.push(alt);
          }
        }
      }
      for (let h = 0; h < hosts.length; h++) {
        const host: string = hosts[h];
        const base: string = svc !== null
          ? `https://${svc.subPrefix}.${host}`
          : `https://${host}`;
        out.push(PathPlanner.mk(ViaKind.RELAY, base,
          `wss://${host}/websocket?type=main`,
          config.relayTimeoutMs, 0));
      }
    }
    return out;
  }

  /** 按偏好给出尝试顺序（SPEED_FIRST 时并发探测，失败降级为固定顺序） */
  static async select(config: FNConnectConfig, cloud: CloudConnData | null,
    svc: ServiceSpec | null): Promise<RouteCandidate[]> {
    const cands: RouteCandidate[] = PathPlanner.candidates(config, cloud, svc);
    if (cands.length === 0) {
      return cands;
    }
    // #1993 同网段点对点直连优先：手机与 NAS 同段时 DIRECT 无条件置顶——
    // 局域网场景绕中继毫无意义；跨段/无 link IP/关开关时维持三档语义。
    // SPEED_FIRST 不需要 boost（race 本身会把最低延迟的 LAN 顶到第一）
    const boost: boolean = config.autoPeerBoost && peerBoostAllowed(NetWatch.netKind) &&
      NetWatch.sameLanAs(PathPlanner.effectiveLan(config, cloud));
    if (config.preference !== ConnectionPreference.SPEED_FIRST) {
      return PathPlanner.staticOrder(cands, config.preference, boost);
    }
    const key: string = PathPlanner.cacheKey(config, cloud, svc, boost);
    const now: number = Date.now();
    const hit: WinnerEntry | undefined = PathPlanner.cache.get(key);
    if (hit !== undefined && now - hit.at < config.routeTtlMs) {
      return PathPlanner.applyOrder(cands, hit.order);
    }
    // 首个探测成功即返回（不等全部探测完成），完整排序在后台补全缓存——这才是「速度优先」
    const handle: RaceHandle = PathPlanner.race(cands, config.probeTimeoutMs);
    const winner: RouteCandidate | null = await handle.first;
    if (winner === null) {
      return PathPlanner.staticOrder(cands, ConnectionPreference.RELAY_FIRST, boost);
    }
    const tail: RouteCandidate[] = PathPlanner.staticOrder(
      cands.filter((c: RouteCandidate): boolean => c.httpBase !== winner.httpBase),
      config.preference, false);
    const ranked: RouteCandidate[] = [winner].concat(tail);
    const entry: WinnerEntry = {
      order: ranked.map((c: RouteCandidate): string => c.httpBase),
      at: now
    };
    PathPlanner.cache.set(key, entry);
    PathPlanner.evictIfNeeded();
    hilog.info(DOMAIN, TAG, 'speed-first early winner=%{public}s', winner.httpBase);
    const gen: number = PathPlanner.generation;
    handle.all.then((full: RouteCandidate[]): void => {
      // 后台完整排序到达后刷新缓存；期间偏好变更（generation 前进）则丢弃
      if (full.length > 0 && PathPlanner.generation === gen) {
        const cur: WinnerEntry | undefined = PathPlanner.cache.get(key);
        if (cur !== undefined) {
          cur.order = full.map((c: RouteCandidate): string => c.httpBase);
          cur.at = Date.now();
        }
      }
    }).catch((): void => {
      // 后台补全失败不影响已返回的 winner-first 顺序
    });
    return ranked;
  }

  /** 使全部缓存顺序失效（仅偏好/开关这类全局变更调用；切设备不再需要——键含 panelHost） */
  static reset(): void {
    PathPlanner.generation += 1;
    PathPlanner.cache.clear();
  }

  /** 容量护栏：多设备/多服务交替也不无界增长，超出丢最早写入的一个键 */
  private static evictIfNeeded(): void {
    if (PathPlanner.cache.size <= PathPlanner.MAX_KEYS) {
      return;
    }
    let victim: string = '';
    PathPlanner.cache.forEach((v: WinnerEntry, k: string): void => {
      if (victim.length === 0) {
        victim = k;
      }
    });
    if (victim.length > 0) {
      PathPlanner.cache.delete(victim);
    }
  }

  /** 并发探测：first 在首个成功时立即 resolve（全失败 resolve null），all 在全部结束后给出完整排序 */
  private static race(cands: RouteCandidate[], probeMs: number): RaceHandle {
    let resolveFirst: (c: RouteCandidate | null) => void = (): void => {};
    let resolveAll: (r: RouteCandidate[]) => void = (): void => {};
    const first: Promise<RouteCandidate | null> =
      new Promise<RouteCandidate | null>((res): void => {
        resolveFirst = res;
      });
    const all: Promise<RouteCandidate[]> =
      new Promise<RouteCandidate[]>((res): void => {
        resolveAll = res;
      });
    const results: ProbeResult[] = [];
    let settled: boolean = false;
    let pending: number = cands.length;
    const drain = (): void => {
      if (pending !== 0) {
        return;
      }
      results.sort((a: ProbeResult, b: ProbeResult): number => a.ms - b.ms);
      if (!settled) {
        settled = true;
        resolveFirst(results.length > 0 ? results[0].cand : null);
      }
      resolveAll(results.map((r: ProbeResult): RouteCandidate => r.cand));
    };
    for (let i = 0; i < cands.length; i++) {
      const c: RouteCandidate = cands[i];
      PathPlanner.probe(c, probeMs).then((ms: number): void => {
        results.push({ cand: c, ms: ms });
        if (!settled) {
          settled = true;
          resolveFirst(c);
        }
        pending--;
        drain();
      }).catch((): void => {
        // 该候选不可达，不参与排序
        pending--;
        drain();
      });
    }
    if (cands.length === 0) {
      resolveFirst(null);
      resolveAll([]);
    }
    return { first: first, all: all };
  }

  /** GET 根路径测延迟；任何 HTTP 响应（含 4xx）都算可达 */
  private static async probe(c: RouteCandidate, probeMs: number): Promise<number> {
    const req: http.HttpRequest = http.createHttp();
    const t0: number = Date.now();
    try {
      const opts: http.HttpRequestOptions = {
        method: http.RequestMethod.GET,
        expectDataType: http.HttpDataType.STRING,
        connectTimeout: probeMs,
        readTimeout: probeMs
      };
      await req.request(`${c.httpBase}/`, opts);
      return Date.now() - t0;
    } finally {
      req.destroy();
    }
  }

  private static staticOrder(cands: RouteCandidate[], pref: ConnectionPreference,
    peerBoost: boolean = false): RouteCandidate[] {
    // 决策纯函数化（#1995）：rank 语义在 Types.rankVia，断言矩阵直接钉它
    const copy: RouteCandidate[] = cands.slice();
    copy.sort((a: RouteCandidate, b: RouteCandidate): number =>
      rankVia(a.via, pref, peerBoost) - rankVia(b.via, pref, peerBoost));
    return copy;
  }

  private static applyOrder(cands: RouteCandidate[], orderBases: string[]): RouteCandidate[] {
    const copy: RouteCandidate[] = cands.slice();
    copy.sort((a: RouteCandidate, b: RouteCandidate): number => {
      const ia: number = orderBases.indexOf(a.httpBase);
      const ib: number = orderBases.indexOf(b.httpBase);
      return (ia < 0 ? 999 : ia) - (ib < 0 ? 999 : ib);
    });
    return copy;
  }

  /** 生效 LAN 主机：手配优先，缺省吃云 API ipv4[]（#1992） */
  static effectiveLan(config: FNConnectConfig, cloud: CloudConnData | null): string {
    return config.lanHost.length > 0 ? config.lanHost : lanFromCloud(cloud);
  }

  private static cacheKey(config: FNConnectConfig, cloud: CloudConnData | null,
    svc: ServiceSpec | null, peerBoost: boolean = false): string {
    // 键用 effective lanHost：自动补的 LAN IP 变化（NAS 换网段）不能让旧排序续命（#1992）；
    // peerBoost 入键：进出同网段时排序语义不同，不可共用（#1993）
    return `${config.preference}|${config.p2pEnabled}|${PathPlanner.effectiveLan(config, cloud)}|` +
      `${config.p2pHost}|${config.panelHost}|${svc !== null ? svc.id : 'panel'}|${peerBoost ? 'pb' : ''}`;
  }

  private static mk(via: ViaKind, httpBase: string, wsBase: string,
    timeoutMs: number, order: number): RouteCandidate {
    const c: RouteCandidate = {
      via: via, httpBase: httpBase, wsBase: wsBase, timeoutMs: timeoutMs, order: order
    };
    return c;
  }
}
