import { fnConnect } from './FNConnectKit';
import { LoginPortal } from './LoginPortal';
import { FNCallError, FNLoginStage, loginStageLabel } from './Types';

/**
 * 成品登录页组件（#1998 降接入难度）：直登（FN ID+账号密码）与网页兜底
 * 双模式 + 实时阶段反馈 + 语义化错误提示，全部内置——宿主嵌进任何容器
 * （Navigation 目的地 / 半模态 / 全屏 Stack）即可用，登录完成回调 onDone，
 * 组件不碰路由（router.back 由宿主决定）。
 *
 * 零配置点（都在组件背后发生）：
 * - 直登成功自动绑凭据 → 之后会话过期自动静默重登（autoBindCredential）
 * - 冷启动有效会话自动短路（#1995，不重复认证）
 * - 网页模式不传 appProbeUrl 也能收割 entry-token（#1998 服务表推导）
 */
@Component
export struct FNLoginPage {
  /** 登录成功（直登或网页收割完成）；宿主在此关页/跳转 */
  onDone: () => void = (): void => {};
  @State mode: string = 'direct'; // direct=账号直登, web=网页登录兜底
  @State fnId: string = fnConnect.config.fnId;
  @State username: string = '';
  @State password: string = '';
  @State busy: boolean = false;
  @State message: string = '';
  @State detail: string = '';
  @State msgColor: string = '#D9483B'; // 失败红/可重试橙/成功绿（#1991）
  @State stage: string = '';
  @State elapsed: number = 0;
  @State panelUrl: string = fnConnect.panelBaseUrl();
  private tick: number = -1;
  private doneTimer: number = -1; // 成功驻留计时（#2003：句柄化，防页面销毁后 onDone 迟到）

  aboutToDisappear(): void {
    this.stopTick();
    if (this.doneTimer >= 0) {
      clearTimeout(this.doneTimer);
      this.doneTimer = -1;
    }
  }

  private stopTick(): void {
    if (this.tick >= 0) {
      clearInterval(this.tick);
      this.tick = -1;
    }
  }

  async doDirect(): Promise<void> {
    if (this.busy) {
      return;
    }
    if (this.fnId.trim().length === 0) {
      this.message = '请输入 FN ID（如 yourdevicename）';
      this.msgColor = '#B45309';
      return;
    }
    if (this.username.length === 0 || this.password.length === 0) {
      this.message = '请输入账号与密码';
      this.msgColor = '#B45309';
      return;
    }
    this.busy = true;
    this.message = '';
    this.detail = '';
    this.stage = '登录中…';
    this.elapsed = 0;
    this.tick = setInterval((): void => {
      this.elapsed += 1;
    }, 100);
    let ok: boolean = false;
    try {
      await fnConnect.loginByFnId(this.fnId, this.username, this.password,
        (s: FNLoginStage, d: string): void => {
          this.stage = `${loginStageLabel(s)} · ${d}`;
        });
      ok = true;
      this.stage = '';
      this.message = `登录成功（${(this.elapsed / 10).toFixed(1)}s）`;
      this.msgColor = '#2B8A3E';
      this.doneTimer = setTimeout((): void => {
        this.doneTimer = -1;
        this.onDone();
      }, 600);
    } catch (e) {
      this.stage = '';
      if (e instanceof FNCallError) {
        this.message = e.hint;
        this.msgColor = e.isTransient ? '#B45309' : '#D9483B';
        this.detail = `(${e.kind}${e.statusCode !== 0 ? ` errno=${e.statusCode}` : ''}) ${e.message}`;
      } else {
        this.message = '登录出现未预期异常，可切「网页登录」兜底';
        this.msgColor = '#D9483B';
        this.detail = (e as Error).message;
      }
    }
    this.stopTick();
    if (!ok) {
      this.busy = false;
    }
  }

  build() {
    Column({ space: 14 }) {
      Row({ space: 10 }) {
        Button(this.mode === 'direct' ? '账号直登' : '直登')
          .fontSize(14)
          .backgroundColor(this.mode === 'direct' ? '#0A59F7' : '#F1F3F5')
          .fontColor(this.mode === 'direct' ? Color.White : '#181818')
          .onClick(() => {
            this.mode = 'direct';
            this.panelUrl = fnConnect.panelBaseUrl();
          })
        Button(this.mode === 'web' ? '网页登录' : '网页兜底')
          .fontSize(14)
          .backgroundColor(this.mode === 'web' ? '#0A59F7' : '#F1F3F5')
          .fontColor(this.mode === 'web' ? Color.White : '#181818')
          .onClick(() => {
            this.mode = 'web';
            this.panelUrl = fnConnect.panelBaseUrl();
          })
      }
      .width('100%')
      .justifyContent(FlexAlign.Center)

      if (this.mode === 'direct') {
        TextInput({ text: this.fnId, placeholder: 'FN ID（NAS 设置-FN Connect 页面上显示的设备名）' })
          .fontSize(14)
          .onChange((v: string) => {
            this.fnId = v;
          })
        TextInput({ text: this.username, placeholder: '飞牛账号' })
          .fontSize(14)
          .onChange((v: string) => {
            this.username = v;
          })
        TextInput({ text: this.password, placeholder: '密码' })
          .type(InputType.Password)
          .fontSize(14)
          .onChange((v: string) => {
            this.password = v;
          })
        Button(this.busy ? `登录中 ${(this.elapsed / 10).toFixed(1)}s` : '登录')
          .enabled(!this.busy)
          .width('86%')
          .onClick(() => {
            this.doDirect();
          })
        if (this.busy && this.stage.length > 0) {
          Text(this.stage)
            .fontSize(12)
            .fontColor('#0A59F7')
            .width('86%')
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        if (this.message.length > 0) {
          Text(this.message).fontSize(12).fontColor(this.msgColor).width('86%')
        }
        if (this.detail.length > 0) {
          Text(this.detail)
            .fontSize(10)
            .fontColor('#8496AE')
            .width('86%')
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
      } else {
        // 网页兜底（ArkWeb 登录 + 双源 cookie 收割；#1998 起无需 appProbeUrl）
        LoginPortal({
          panelUrl: this.panelUrl,
          onFinish: (succeed: boolean, msg: string) => {
            if (succeed) {
              this.onDone();
            } else {
              this.message = msg;
              this.msgColor = '#D9483B';
            }
          }
        })
          .height('60%')
        if (this.message.length > 0) {
          Text(this.message).fontSize(12).fontColor(this.msgColor).width('86%')
        }
      }
    }
    .width('100%')
    .padding(16)
  }
}
