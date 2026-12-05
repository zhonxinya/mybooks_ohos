import { FNConnectionStatus } from 'fnconnect';
import { AccountManager } from '../services/AccountManager';
import { FnConnect } from '../services/FnConnect';
import { AppRouter } from '../utils/AppRouter';
import { fnViaWord } from '../utils/FnViaWord';

/**
 * 书架顶栏的「连接方式」徽标（#332，用户 12-05 拍板口径）。
 *
 * 原位替换原连接状态徽标：只报最近一次成功调用走的**实际通道**
 * （relay / direct / p2p / public）；词表在 utils/FnViaWord 单一映射表，
 * 口径切换只改那里。显隐规则（Q3-B + Q4-A）：非飞牛域账号不渲染；
 * via 为空（尚无成功调用或未登记通道）整体隐藏——不猜、不占位。
 * 点击仍跳「账号与服务器」页处置。
 * 状态源是 kit 的连接状态聚合（via/sessionOk 变化经 addConnectionStatusCb 广播）。
 */
@Component
export struct FnViaChip {
  @State st: FNConnectionStatus | null = null;
  // 稳定引用：aboutToDisappear 必须用同一函数对象才能摘掉订阅（否则泄漏在 kit 槽里）
  private statusCb: (s: FNConnectionStatus) => void = (s: FNConnectionStatus): void => {
    this.st = s;
  };

  aboutToAppear(): void {
    FnConnect.addConnectionStatusCb(this.statusCb);
    FnConnect.connectionStatus()
      .then((s: FNConnectionStatus): void => {
        this.st = s;
      })
      .catch((): void => {});
  }

  aboutToDisappear(): void {
    FnConnect.removeConnectionStatusCb(this.statusCb);
  }

  /** 显隐门控：当前账号 URL 为飞牛域；账号切换后顶栏重建时自然重估。 */
  private fnAccount(): boolean {
    const active = AccountManager.active();
    return active !== null && FnConnect.isFnUrl(active.url);
  }

  private word(): string {
    const s: FNConnectionStatus | null = this.st;
    return s === null ? '' : fnViaWord(s.via);
  }

  build() {
    // 非飞牛域账号 / 首拍未回 / 无 via 时不占位（顶栏其余元素不受影响）
    if (this.fnAccount() && this.word().length > 0) {
      Row({ space: 5 }) {
        Circle({ width: 7, height: 7 })
          .fill($r('app.color.brand_primary'));
        Text(this.word())
          .fontSize(12)
          .fontColor($r('app.color.brand_primary'))
          .maxLines(1);
      }
      .height(36)
      .padding({ left: 10, right: 10 })
      .borderRadius($r('app.float.chip_radius'))
      .backgroundColor($r('app.color.brand_primary_light'))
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
