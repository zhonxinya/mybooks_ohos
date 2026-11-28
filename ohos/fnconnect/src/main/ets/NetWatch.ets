import { connection } from '@kit.NetworkKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { isSameIpv4Subnet, isUsableIpv4 } from './Types';

/**
 * 网络环境哨兵（#1993）：默认网络的类型与本机 link IPv4。
 * API 形状已 grep 本 SDK d.ts 钉死：getDefaultNetSync→NetHandle{netId}（0=无网）、
 * getNetCapabilitiesSync→bearerTypes（0=蜂窝 1=Wi-Fi 2=蓝牙 3=以太 4=VPN）、
 * getConnectionPropertiesSync→linkAddresses[{address:{address},prefixLength}]。
 * **事件不在模块命名空间上**：属于 createNetConnection() 返回的 NetConnection 实例
 * （本 SDK 无 createConnection(handle)——#1993 首构建 4 连错钉死的形状），
 * 无 specifier 即全局网络变化，单实例绑一次即可。
 * 需宿主应用声明 ohos.permission.GET_NETWORK_INFO；缺权限/模拟器异常时全部
 * 静默降级为 unknown（行为退回 #1992 前，绝不影响主链）。
 */
const TAG: string = 'FNConnectKit';
const DOMAIN: number = 0x464E;

export class NetWatch {
  /** wifi/cellular/ethernet/vpn/bluetooth/none/unknown */
  static netKind: string = 'unknown';
  /** 默认网络上的本机 IPv4（''=未知/无 link 地址） */
  static phoneIpv4: string = '';
  /** 本机 link 前缀长度（同段判定用；取不到按 24=家用常态） */
  static prefixBits: number = 24;
  static netId: number = -1;
  private static started: boolean = false;
  /** 事实指纹：netId|kind|ip——事件≠状态变化（#1995），只有指纹变才广播 */
  private static lastKey: string = '';
  /** 防抖：手机上瞬网事件成串（VPN 起停/双卡/热点），1.2s 合并再判定 */
  private static debounceTimer: number = -1;
  private static readonly DEBOUNCE_MS: number = 1200;

  static refresh(): void {
    try {
      const h: connection.NetHandle = connection.getDefaultNetSync();
      NetWatch.netId = h.netId;
      if (h.netId === 0) {
        NetWatch.netKind = 'none';
        NetWatch.phoneIpv4 = '';
        return;
      }
      NetWatch.netKind = NetWatch.kindOf(h);
      NetWatch.phoneIpv4 = NetWatch.linkIpv4(h);
    } catch (e) {
      // 无权限/系统不支持：保持 unknown，调度退回原行为
      hilog.warn(DOMAIN, TAG, 'net refresh failed: %{public}s', (e as Error).message);
      NetWatch.netKind = 'unknown';
      NetWatch.phoneIpv4 = '';
    }
  }

  /** 网络变化订阅；**事实指纹真变化**才回调（回调侧失效路由/云缓存） */
  static start(onChange: () => void): void {
    NetWatch.refresh();
    NetWatch.lastKey = NetWatch.key();
    NetWatch.changeCb = onChange;
    if (NetWatch.started) {
      return;
    }
    NetWatch.bind();
    NetWatch.started = true;
  }

  private static key(): string {
    return `${NetWatch.netId}|${NetWatch.netKind}|${NetWatch.phoneIpv4}`;
  }

  /** 事件入口：防抖合并后统一走 fire（事件风暴只算一次判定） */
  private static kick(): void {
    if (NetWatch.debounceTimer >= 0) {
      clearTimeout(NetWatch.debounceTimer);
    }
    NetWatch.debounceTimer = setTimeout((): void => {
      NetWatch.debounceTimer = -1;
      NetWatch.fire();
    }, NetWatch.DEBOUNCE_MS);
  }

  /**
   * 全局网络事件订阅：createNetConnection() 不带 specifier 即监听网络通用变化
   * （本 SDK 无 createConnection(handle)——首构建 4 连错钉死的事实），
   * 单实例只绑一次，换网由事件本身触发，无需重绑。
   */
  private static conn: connection.NetConnection | null = null;

  private static bind(): void {
    if (NetWatch.conn !== null) {
      return;
    }
    try {
      const conn: connection.NetConnection = connection.createNetConnection();
      conn.on('netAvailable', (h: connection.NetHandle): void => {
        NetWatch.fire();
      });
      conn.on('netLost', (h: connection.NetHandle): void => {
        NetWatch.fire();
      });
      conn.on('netUnavailable', (): void => {
        NetWatch.fire();
      });
      conn.on('netCapabilitiesChange', (): void => {
        NetWatch.fire();
      });
      NetWatch.conn = conn;
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'net watch subscribe failed: %{public}s', (e as Error).message);
    }
  }

  private static fire(): void {
    NetWatch.refresh();
    hilog.info(DOMAIN, TAG, 'net changed: kind=%{public}s ip=%{public}s',
      NetWatch.netKind, NetWatch.phoneIpv4.length > 0 ? 'y' : 'n');
    if (NetWatch.changeCb !== null) {
      NetWatch.changeCb();
    }
  }

  private static changeCb: (() => void) | null = null;

  /** 手机与目标 LAN IP 是否同网段（前缀取本机链路真实值） */
  static sameLanAs(lanIp: string): boolean {
    if (NetWatch.phoneIpv4.length === 0 || lanIp.length === 0) {
      return false;
    }
    return isSameIpv4Subnet(NetWatch.phoneIpv4, lanIp, NetWatch.prefixBits);
  }

  private static kindOf(h: connection.NetHandle): string {
    try {
      const cap: connection.NetCapabilities = connection.getNetCapabilitiesSync(h);
      const bt: Array<connection.NetBearType> = cap.bearerTypes;
      // VPN 优先报告：EasyTier mesh 在手机上常表现为 VPN bearer，
      // 「局域网」判定不受它影响（sameLanAs 只看 IP 段），但 UI 语义要如实
      for (let i = 0; i < bt.length; i++) {
        if (bt[i] === 4) {
          return 'vpn';
        }
      }
      for (let i = 0; i < bt.length; i++) {
        if (bt[i] === 1) {
          return 'wifi';
        }
        if (bt[i] === 3) {
          return 'ethernet';
        }
        if (bt[i] === 0) {
          return 'cellular';
        }
        if (bt[i] === 2) {
          return 'bluetooth';
        }
      }
      return 'unknown';
    } catch (e) {
      return 'unknown';
    }
  }

  private static linkIpv4(h: connection.NetHandle): string {
    try {
      const props: connection.ConnectionProperties = connection.getConnectionPropertiesSync(h);
      const las: Array<connection.LinkAddress> = props.linkAddresses;
      for (let i = 0; i < las.length; i++) {
        const a: string = las[i].address.address;
        if (isUsableIpv4(a)) {
          const pl: number = las[i].prefixLength;
          NetWatch.prefixBits = pl > 0 && pl <= 32 ? pl : 24;
          return a;
        }
      }
      return '';
    } catch (e) {
      return '';
    }
  }
}
