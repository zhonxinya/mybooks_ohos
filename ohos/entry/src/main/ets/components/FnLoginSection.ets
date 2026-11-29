import { FnConnect } from '../services/FnConnect';
import { TalebookCoreService } from '../services/TalebookCoreService';
import { FNLoginPage } from 'fnconnect';

/**
 * FN Connect 中继登录区（计划#254）：服务地址填 FN 云域时展示。
 * 登录态由 kit 保管（同一 FN ID 全局共享，so-novel/talebook 共用一份会话）；
 * 登录成功后立即给 talebook native 双栈同步门 cookie。
 *
 * 登录表单走全屏覆盖层（bindContentCover）而非内嵌：kit FNLoginPage 的网页兜底
 * 模式只占容器高度 60%，内嵌 420vp 时 WebView 仅 ~250vp，fnOS 登录页确认按钮
 * 落在视口外点不到（任务#2062 用户实测）；覆盖层容器=屏幕（有界，满足 #2048
 * 「Scroll 键盘避让需有界容器」契约），网页区≈屏高 60%，直登表单键盘避让同样生效。
 */
@Component
export struct FnLoginSection {
  /** 宿主在保存链完成后追加的动作（可选） */
  onDone?: () => void;
  @State fnLogged: boolean = FnConnect.isLogged();
  @State showFnLogin: boolean = false;

  private closeLogin(): void {
    this.showFnLogin = false;
    this.fnLogged = FnConnect.isLogged();
  }

  /** contentCover 铺满整屏（含状态栏区），顶栏需手动避让；实际值由 WindowAbility 启动时写入 */
  private statusBarInset(): number {
    return AppStorage.get<number>('statusBarHeight') ?? 36;
  }

  @Builder
  fnLoginCover() {
    Column() {
      Row() {
        Text('飞牛账号登录')
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.text_primary'));
        Blank();
        Text('关闭')
          .fontSize(14)
          .fontColor($r('app.color.brand_primary'))
          .onClick(() => this.closeLogin());
      }
      .width('100%')
      .height(48)
      .padding({ left: $r('app.float.page_padding'), right: $r('app.float.page_padding') });

      FNLoginPage({
        onDone: () => {
          this.closeLogin();
          TalebookCoreService.syncFnCookie().catch((): void => {});
          this.getUIContext().getPromptAction().showToast({ message: '飞牛账号已登录' });
          if (this.onDone !== undefined) {
            this.onDone();
          }
        },
      })
        .layoutWeight(1);
    }
    .width('100%')
    .height('100%')
    .padding({ top: this.statusBarInset() })
    .backgroundColor($r('app.color.page_background'));
  }

  build() {
    Column({ space: 12 }) {
      Row() {
        Text(this.fnLogged ? 'FN Connect：已登录，走中继通道' : 'FN Connect：未登录')
          .fontSize(14)
          .fontColor(this.fnLogged ? $r('app.color.text_secondary') : $r('app.color.text_tertiary'))
        Blank()
        Text(this.fnLogged ? '重新登录' : '登录')
          .fontSize(14)
          .fontColor($r('app.color.brand_primary'))
          .onClick(() => this.showFnLogin = true)
      }
      .width('100%')
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
    .padding($r('app.float.page_padding'))
    .borderRadius($r('app.float.card_radius'))
    .backgroundColor($r('app.color.page_background'))
    .bindContentCover(this.showFnLogin, this.fnLoginCover(), ModalTransition.NONE);
  }
}
