import { hilog } from '@kit.PerformanceAnalysisKit';
import { FnConnect } from '../services/FnConnect';
import { TalebookCoreService } from '../services/TalebookCoreService';
import { FNCredential } from 'fnconnect';

/**
 * FN Connect 登录区（计划#254；#2124 去 ArkWeb 改造，kit v0.5.0 主链）。
 *
 * 登录态由 kit 保管（同一 FN ID 全局共享，so-novel/talebook 共用一份会话）；
 * 登录成功后立即给 talebook native 双栈同步门 cookie。
 *
 * #2124 起登录不再是 WebView 门户：#2452 门等价裁决（程序票≡浏览器票）+
 * #2120 登录链内换票之后，loginByFnId 在同一条 WS 连接上直接签发 entry-token
 * ——这里只需一个原生账号密码表单。旧的 LoginPortal「一键重收割」门户随
 * ArkWeb 主链退役：会话活钥匙死时 kit 冷启动即静默重登自愈（有库存凭据），
 * 「刷新凭据」按钮走同一条零输入 loginSaved 路径。
 *
 * 表单走全屏覆盖层（bindContentCover）：内嵌卡片放不下表单+错误行；有界容器
 * 同时满足 #2048「Scroll 键盘避让需有界容器」契约。
 *
 * 隐私纪律（沿袭）：密码不回显、错误只展示分类文案、cookie 原文绝不出 UI/日志。
 */
@Component
export struct FnLoginSection {
  /** 宿主在保存链完成后追加的动作（可选） */
  onDone?: () => void;
  /** 表单当前服务地址：开登录层前折算 FN ID 配 kit panelHost（新装机对齐修复） */
  serviceUrl: string = '';
  @State fnLogged: boolean = FnConnect.isLogged();
  @State showCover: boolean = false;
  /** 库存飞牛账号（#2075 持久化闭环），用于回显与零输入静默续登；''=未记住 */
  @State savedUser: string = '';
  @State user: string = '';
  @State pass: string = '';
  @State errText: string = '';
  /** busy=登录提交中（含静默续登），禁用输入与按钮防连打（面板风控 #1989） */
  @State busy: boolean = false;
  // kit v0.7.0 后登录态可能在页面挂载后才翻转（T5 面板 cookie 迟到合并 +
  // isLogged 走 hasLiveSession 判据：链内拿到门钥匙即活）。静态快照会滞留
  // 「未登录」假象——订阅门钥匙广播实时刷新。
  private accessCb: () => void = (): void => {
    this.refresh();
  };

  aboutToAppear(): void {
    this.refresh();
    FnConnect.addAccessWatcher(this.accessCb);
  }

  aboutToDisappear(): void {
    FnConnect.removeAccessWatcher(this.accessCb);
  }

  /** 重读登录态与库存凭据（异步，失败静默按未记住处理） */
  private refresh(): void {
    this.fnLogged = FnConnect.isLogged();
    FnConnect.savedCredential().then((cred: FNCredential | null): void => {
      if (cred !== null) {
        this.savedUser = cred.user;
        if (this.user.length === 0) {
          this.user = cred.user;
        }
      } else {
        this.savedUser = '';
      }
    }).catch((): void => {});
  }

  private closeCover(): void {
    this.showCover = false;
    this.refresh();
  }

  /** 打开覆盖层：先把表单 URL 折算进 kit panelHost（新装机出厂为空的兜底） */
  private openCover(): void {
    FnConnect.configureFromServiceUrl(this.serviceUrl);
    this.errText = '';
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

  private fail(e: Object, fallback: string): void {
    this.busy = false;
    this.pass = '';
    this.errText = FnConnect.describeFailure(e, fallback);
    // 只进分类文案（describeFailure 不含任何凭据原文）
    hilog.warn(0x0000, 'FnConnect', 'fn login ui failure: %{public}s', this.errText);
  }

  /** 原生表单提交：WS 直登 + 链内换票（kit v0.5.0），全程零 WebView */
  private submit(): void {
    const u: string = this.user.trim();
    if (u.length === 0 || this.pass.length === 0 || this.busy) {
      return;
    }
    this.busy = true;
    this.errText = '';
    const fnId: string = FnConnect.fnIdOf(this.serviceUrl);
    FnConnect.login(fnId, u, this.pass).then((): void => {
      this.busy = false;
      this.pass = '';
      this.finishSuccess('飞牛账号已登录');
    }).catch((e: Object): void => {
      this.fail(e, '登录失败');
    });
  }

  /** 零输入静默续登（库存凭据 → loginSaved，kit 幂等短路/链内换票全自带） */
  private silentRelogin(): void {
    if (this.busy) {
      return;
    }
    this.busy = true;
    this.errText = '';
    FnConnect.silentRelogin().then((): void => {
      this.busy = false;
      this.finishSuccess('飞牛访问凭据已续期');
    }).catch((e: Object): void => {
      // 静默路径失败退回表单现场；kit 降级文案（含「未刷新」#2057）原样透传
      this.fail(e, '续登失败');
    });
  }

  private statusBarInset(): number {
    return AppStorage.get<number>('statusBarHeight') ?? 36;
  }

  @Builder
  coverBody() {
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
          .onClick(() => this.closeCover());
      }
      .width('100%')
      .height(48)
      .padding({ left: $r('app.float.page_padding'), right: $r('app.float.page_padding') });

      Scroll() {
        Column({ space: 12 }) {
          Text(FnConnect.panelCaption(this.serviceUrl))
            .fontSize(12)
            .fontColor($r('app.color.text_tertiary'))
          Text('登录即获取应用访问凭据（entry-token），全程无需浏览器。')
            .fontSize(12)
            .fontColor($r('app.color.text_tertiary'))
          Column({ space: 6 }) {
            Text('飞牛账号')
              .fontSize(13)
              .fontColor($r('app.color.text_secondary'))
              .alignSelf(ItemAlign.Start)
            TextInput({ text: this.user, placeholder: '飞牛账号' })
              .type(InputType.Normal)
              .enabled(!this.busy)
              .onChange((v: string): void => {
                this.user = v;
              })
          }
          .alignItems(HorizontalAlign.Start)
          Column({ space: 6 }) {
            Text('密码')
              .fontSize(13)
              .fontColor($r('app.color.text_secondary'))
              .alignSelf(ItemAlign.Start)
            TextInput({ text: this.pass, placeholder: '密码' })
              .type(InputType.Password)
              .enabled(!this.busy)
              .onChange((v: string): void => {
                this.pass = v;
              })
              .onSubmit((): void => {
                this.submit();
              })
          }
          .alignItems(HorizontalAlign.Start)
          if (this.errText.length > 0) {
            Text(this.errText)
              .fontSize(13)
              .fontColor($r('app.color.error'))
          }
          Button(this.busy ? '登录中…' : '登录')
            .enabled(!this.busy && this.user.trim().length > 0 && this.pass.length > 0)
            .width('100%')
            .onClick((): void => {
              this.submit();
            })
          if (this.savedUser.length > 0) {
            // 库存凭据零输入续登：kit loginSaved 幂等，命中即槽内有活票
            Button('使用已记住的账号静默续登')
              .buttonStyle(ButtonStyleMode.NORMAL)
              .enabled(!this.busy)
              .width('100%')
              .onClick((): void => {
                this.silentRelogin();
              })
          }
        }
        .width('100%')
        .alignItems(HorizontalAlign.Start)
        .padding({
          left: $r('app.float.page_padding'),
          right: $r('app.float.page_padding'),
          top: $r('app.float.page_padding'),
          bottom: $r('app.float.page_padding'),
        })
      }
      .layoutWeight(1)
      .scrollBar(BarState.Off)
      .align(Alignment.Top)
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
          // 板上实测修复：状态文本原为不定宽，长账号名把右侧按钮挤出屏幕
          // （「重新登录」仅剩 98px 贴边不可点）；占满余量+省略号，按钮恒完整
          .layoutWeight(1)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
        if (this.fnLogged) {
          // v0.5.0：会话活钥匙死已由 kit 冷启动静默重登自愈；此按钮=同一路径手动触发
          Text('刷新凭据')
            .fontSize(14)
            .fontColor($r('app.color.brand_primary'))
            .onClick(() => this.silentRelogin())
          Text('重新登录')
            .fontSize(14)
            .fontColor($r('app.color.text_tertiary'))
            .margin({ left: 16 })
            .onClick(() => this.openCover())
        } else {
          Text('登录')
            .fontSize(14)
            .fontColor($r('app.color.brand_primary'))
            .onClick(() => this.openCover())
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
