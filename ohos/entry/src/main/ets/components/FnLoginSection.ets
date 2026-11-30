import { FnConnect } from '../services/FnConnect';
import { TalebookCoreService } from '../services/TalebookCoreService';
import { FNLoginPage, LoginPortal, FNCredential } from 'fnconnect';

/**
 * FN Connect 中继登录区（计划#254）：服务地址填 FN 云域时展示。
 * 登录态由 kit 保管（同一 FN ID 全局共享，so-novel/talebook 共用一份会话）；
 * 登录成功后立即给 talebook native 双栈同步门 cookie。
 *
 * 登录表单走全屏覆盖层（bindContentCover）而非内嵌：kit FNLoginPage 的网页兜底
 * 模式只占容器高度 60%，内嵌 420vp 时 WebView 仅 ~250vp，fnOS 登录页确认按钮
 * 落在视口外点不到（任务#2062 用户实测）；覆盖层容器=屏幕（有界，满足 #2048
 * 「Scroll 键盘避让需有界容器」契约），网页区≈屏高 60%，直登表单键盘避让同样生效。
 *
 * #2096 重启后体验增强（基于 fnconnect 0.3.0）：
 * - 回显库存账号（getSavedCredential）：让用户知道「已记住，无需重输」。
 * - 会话存活时主按钮「重新收割」一键续期 entry-token（LoginPortal auto 模式自动填
 *   库存凭据→提交→收割，零输入），区别于「重新登录」走完整 FNLoginPage。
 *   与数据通道错误提示（FnConnect.authHint / REHARVEST_HINT）同源分流。
 */
@Component
export struct FnLoginSection {
  /** 宿主在保存链完成后追加的动作（可选） */
  onDone?: () => void;
  /** 表单当前服务地址：开登录层前折算 FN ID 配 kit panelHost（新装机白屏修复） */
  serviceUrl: string = '';
  @State fnLogged: boolean = FnConnect.isLogged();
  @State showCover: boolean = false;
  /** 覆盖层模式：login=完整登录页（直登/网页 tab），harvest=一键重收割门户 */
  @State coverMode: string = 'login';
  /** 库存飞牛账号（#2075 持久化闭环），用于回显与一键收割取凭据；null=未记住 */
  @State savedUser: string = '';
  private savedPass: string = '';

  aboutToAppear(): void {
    this.refresh();
  }

  /** 重读登录态与库存凭据（异步，失败静默按未记住处理） */
  private refresh(): void {
    this.fnLogged = FnConnect.isLogged();
    FnConnect.savedCredential().then((cred: FNCredential | null): void => {
      if (cred !== null) {
        this.savedUser = cred.user;
        this.savedPass = cred.pass;
      } else {
        this.savedUser = '';
        this.savedPass = '';
      }
    }).catch((): void => {});
  }

  private closeCover(): void {
    this.showCover = false;
    this.refresh();
  }

  /** 打开覆盖层：mode 决定渲染完整登录页还是一键收割门户 */
  private openCover(mode: string): void {
    // 新装机 panelHost 出厂为空：先用表单 URL 配好，网页 tab/收割门户才有面板域
    FnConnect.configureFromServiceUrl(this.serviceUrl);
    this.coverMode = mode;
    this.showCover = true;
  }

  /** 收割/登录成功统一收尾：关层→同步 native 门 cookie→提示→宿主回调 */
  private finishSuccess(msg: string): void {
    this.closeCover();
    TalebookCoreService.syncFnCookie().catch((): void => {});
    this.getUIContext().getPromptAction().showToast({ message: msg });
    if (this.onDone !== undefined) {
      this.onDone();
    }
  }

  private statusBarInset(): number {
    return AppStorage.get<number>('statusBarHeight') ?? 36;
  }

  @Builder
  coverBody() {
    Column() {
      Row() {
        Text(this.coverMode === 'harvest' ? '飞牛一键重新收割' : '飞牛账号登录')
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.text_primary'));
        Blank();
        Text('关闭')
          .fontSize(14)
          .fontColor($r('app.color.brand_primary'))
          .onClick(() => this.closeCover());
      }
      .width('100%')
      .height(48)
      .padding({ left: $r('app.float.page_padding'), right: $r('app.float.page_padding') });

      if (this.coverMode === 'harvest') {
        // 一键重收割：auto 模式自动填库存凭据→提交→收割 entry-token；遇验证码自动停手转手动
        LoginPortal({
          auto: true,
          account: this.savedUser,
          pass: this.savedPass,
          onFinish: (success: boolean, message: string): void => {
            if (success) {
              // kit #2057：降级保存（沿用残留旧票）文案带「未刷新」，必须透传，
              // 否则用户见「已续期」却秒 403 无从对质
              this.finishSuccess(
                message.indexOf('未刷新') >= 0 ? message : '飞牛访问凭据已续期');
            } else {
              this.getUIContext().getPromptAction().showToast({ message: message });
            }
          },
        })
          .layoutWeight(1);
      } else {
        FNLoginPage({
          onDone: (): void => this.finishSuccess('飞牛账号已登录'),
        })
          .layoutWeight(1);
      }
    }
    .width('100%')
    .height('100%')
    .padding({ top: this.statusBarInset() })
    .backgroundColor($r('app.color.page_background'));
  }

  build() {
    Column({ space: 12 }) {
      Row() {
        Text(this.fnLogged
          ? (this.savedUser.length > 0 ? `FN Connect：已登录（${this.savedUser}）` : 'FN Connect：已登录，走中继通道')
          : (this.savedUser.length > 0 ? `FN Connect：未登录（已记住账号 ${this.savedUser}）` : 'FN Connect：未登录'))
          .fontSize(14)
          .fontColor(this.fnLogged ? $r('app.color.text_secondary') : $r('app.color.text_tertiary'))
        Blank()
        if (this.fnLogged) {
          // 会话存活：优先「重新收割」一键续期（零输入），「重新登录」作兜底
          Text('重新收割')
            .fontSize(14)
            .fontColor($r('app.color.brand_primary'))
            .onClick(() => this.openCover('harvest'))
          Text('重新登录')
            .fontSize(14)
            .fontColor($r('app.color.text_tertiary'))
            .margin({ left: 16 })
            .onClick(() => this.openCover('login'))
        } else {
          Text('登录')
            .fontSize(14)
            .fontColor($r('app.color.brand_primary'))
            .onClick(() => this.openCover('login'))
        }
      }
      .width('100%')
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
    .padding($r('app.float.page_padding'))
    .borderRadius($r('app.float.card_radius'))
    .backgroundColor($r('app.color.page_background'))
    .bindContentCover(this.showCover, this.coverBody(), ModalTransition.NONE);
  }
}
