import { FnConnect } from '../services/FnConnect';
import { TalebookCoreService } from '../services/TalebookCoreService';
import { FNLoginPage } from 'fnconnect';

/**
 * FN Connect 中继登录区（计划#254）：服务地址填 FN 云域时展示。
 * 登录态由 kit 保管（同一 FN ID 全局共享，so-novel/talebook 共用一份会话）；
 * 登录成功后立即给 talebook native 双栈同步门 cookie。
 */
@Component
export struct FnLoginSection {
  /** 宿主在保存链完成后追加的动作（可选） */
  onDone?: () => void;
  @State fnLogged: boolean = FnConnect.isLogged();
  @State showFnLogin: boolean = false;

  build() {
    Column({ space: 12 }) {
      Row() {
        Text(this.fnLogged ? 'FN Connect：已登录，走中继通道' : 'FN Connect：未登录')
          .fontSize(14)
          .fontColor(this.fnLogged ? $r('app.color.text_secondary') : $r('app.color.text_tertiary'))
        Blank()
        if (!this.showFnLogin) {
          Text(this.fnLogged ? '重新登录' : '登录')
            .fontSize(14)
            .fontColor($r('app.color.brand_primary'))
            .onClick(() => this.showFnLogin = true)
        }
      }
      .width('100%')

      if (this.showFnLogin) {
        FNLoginPage({
          onDone: () => {
            this.showFnLogin = false;
            this.fnLogged = FnConnect.isLogged();
            TalebookCoreService.syncFnCookie().catch((): void => {});
            this.getUIContext().getPromptAction().showToast({ message: '飞牛账号已登录' });
            if (this.onDone !== undefined) {
              this.onDone();
            }
          },
        })
          .height(420)
      }
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
    .padding($r('app.float.page_padding'))
    .borderRadius($r('app.float.card_radius'))
    .backgroundColor($r('app.color.page_background'));
  }
}
