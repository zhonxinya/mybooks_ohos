import { FNConnectState, FNConnectionStatus, FN_ENTRY_KEY_IDLE_MS } from 'fnconnect';
import { AccountManager } from '../services/AccountManager';
import { FnConnect } from '../services/FnConnect';
import { AppRouter } from '../utils/AppRouter';

/**
 * 书架顶栏的飞牛连接状态徽标：色点 + 短词，点击跳「账号与服务器」页处置。
 *
 * 状态源为 kit 的连接状态聚合（#2006）：挂载时取一次快照，此后靠
 * addConnectionStatusCb 键变广播实时刷新（state/via/sessionOk/网络事实/登录态）。
 * 仅当前账号为飞牛域时渲染（页面恒挂载、组件自门控——BookshelfPage 已顶
 * 800 有效行门禁，状态逻辑不再外溢）。短词只留处置动作信息：BLOCKED 按
 * hasEntryToken 分流「凭据过期（刷新即可）」与「需重登」，与 kit connLabel
 * 的长文案口径一致但不占顶栏宽度。
 */
/**
 * 宿主数据通道实证有效期：窗内视为「已连通」。0.8.0 起直接取 kit 的
 * entry-key 空闲阈值（#2233）——证据窗与门钥匙生命周期同源：kit 在该窗前
 * 保票、过窗自动重申请，徽标的「连通」结论与票的实际活性不会再各说各话。
 */
const BIZ_FRESH_MS: number = FN_ENTRY_KEY_IDLE_MS;

@Component
export struct FnStatusChip {
  @State st: FNConnectionStatus | null = null;
  // bizWatchers 唤醒用的计数：连通用的是宿主证据（非 @State），tick 变化强制重估文案
  @State bizTick: number = 0;
  // 稳定引用：aboutToDisappear 必须用同一函数对象才能摘掉订阅（否则泄漏在 kit 槽里）
  private statusCb: (s: FNConnectionStatus) => void = (s: FNConnectionStatus): void => {
    this.st = s;
  };
  private bizCb: () => void = (): void => {
    this.bizTick = this.bizTick + 1;
  };

  aboutToAppear(): void {
    FnConnect.addConnectionStatusCb(this.statusCb);
    FnConnect.addBizWatcher(this.bizCb);
    FnConnect.connectionStatus()
      .then((s: FNConnectionStatus): void => {
        this.st = s;
      })
      .catch((): void => {});
  }

  aboutToDisappear(): void {
    FnConnect.removeConnectionStatusCb(this.statusCb);
    FnConnect.removeBizWatcher(this.bizCb);
  }

  /** kit 快照缺连通结论时的宿主实证（#2081 数据通道不经 kit dispatch，见门面注释） */
  private bizAlive(): boolean {
    const age: number = FnConnect.bizAgeMs();
    return age >= 0 && age < BIZ_FRESH_MS;
  }

  private shortLabel(): string {
    const s: FNConnectionStatus | null = this.st;
    if (s === null) {
      return '';
    }
    if (s.state === FNConnectState.CONNECTED) {
      return '飞牛已连通';
    }
    if (s.state === FNConnectState.BLOCKED) {
      return s.hasEntryToken ? '飞牛需重登' : '飞牛凭据过期';
    }
    if (s.state === FNConnectState.UNPROBED) {
      // kit 无过门结论（mybooks 数据通道不经 kit dispatch 是常态）→ 宿主实证优先
      return this.bizAlive() ? '飞牛已连通' : '飞牛待实测';
    }
    return '飞牛未登录';
  }

  private dotColor(): ResourceColor {
    const s: FNConnectionStatus | null = this.st;
    if (s === null) {
      return $r('app.color.text_tertiary');
    }
    if (s.state === FNConnectState.CONNECTED) {
      return $r('app.color.success');
    }
    if (s.state === FNConnectState.BLOCKED) {
      return $r('app.color.error');
    }
    if (s.state === FNConnectState.UNPROBED && this.bizAlive()) {
      return $r('app.color.success');
    }
    return $r('app.color.text_tertiary');
  }

  /** 显隐门控：当前账号 URL 为飞牛域；账号切换后顶栏重建时自然重估。 */
  private fnAccount(): boolean {
    const active = AccountManager.active();
    return active !== null && FnConnect.isFnUrl(active.url);
  }

  build() {
    // 非飞牛域账号 / 首拍未回前不占位（顶栏其余元素不受影响）；
    // bizTick 恒真但必须在此读取——V1 只跟踪 build 里出现过的 @State，宿主证据靠它唤醒重估
    if (this.fnAccount() && this.st !== null && this.bizTick >= 0) {
      Row({ space: 5 }) {
        Circle({ width: 7, height: 7 })
          .fill(this.dotColor());
        Text(this.shortLabel())
          .fontSize(12)
          .fontColor($r('app.color.text_secondary'))
          .maxLines(1);
      }
      .height(36)
      .padding({ left: 10, right: 10 })
      .borderRadius($r('app.float.chip_radius'))
      .backgroundColor($r('app.color.card_background'))
      .alignItems(VerticalAlign.Center)
      .stateStyles({
        pressed: {
          .backgroundColor($r('app.color.surface_pressed'))
        },
      })
      .onClick(() => AppRouter.pushUrl(this.getUIContext(), { url: 'pages/TalebookConfigPage' }));
    }
  }
}
