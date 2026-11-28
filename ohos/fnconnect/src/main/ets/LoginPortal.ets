import { webview } from '@kit.ArkWeb';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { fnConnect } from './FNConnectKit';
import { TokenVault } from './TokenVault';
import { defaultProbeUrl } from './Types';

const TAG: string = 'FNConnectKit';
const DOMAIN: number = 0x464E;

/**
 * 官方面板登录页的 ArkWeb 承载组件。
 * 设计要点（doc:fnos/fnconnect-harmonyos-component-design.md §2）：
 * - 不逆向登录接口（面板前端实证含滑块验证码），交给真浏览器流程；
 * - 每秒从 WebView 网络层 cookie store 轮询 fnos-token（HttpOnly 亦包含），
 *   命中后交给 FNConnectKit 持久化并回调 onFinish。
 * - **entry-token 收割（2026-11-28 实测）**：democow 应用子域的 403 门只认
 *   entry-token（域=.<panelHost>，由面板前端 exchangeEntryToken 签发），
 *   面板登录 cookie（ost/osrt/fnos-token）过不了它。传入 appProbeUrl（任一
 *   democow 应用入口）时，登录成功后自动跳转触发签发并把全套 cookie 收齐。
 * 宿主 App 用法：router 推入一个全屏放本组件的页面即可。
 */
@Component
export struct LoginPortal {
  /** 面板地址；可省略（#1999）——缺省自动取 fnConnect.panelBaseUrl() 跟随当前配置 */
  @Prop panelUrl: string = '';
  /** 实际面板基址：显式传入优先，缺省跟随 kit 配置（组件自足） */
  private base(): string {
    return this.panelUrl.trim().length > 0 ? this.panelUrl.trim() : fnConnect.panelBaseUrl();
  }
  /**
   * 可选：登录后自动访问的应用入口（如 https://democow-easytier-server.<fnId>.fnos.net/）。
   * **不传也能收割 entry-token**（#1998）：自动取服务表第一个已注册应用推导。
   */
  @Prop appProbeUrl: string = '';
  /** 实际探测地址：显式传入优先，缺省零配置推导（默认子域即父域 cookie 覆盖，见 doc） */
  private probe(): string {
    return defaultProbeUrl(fnConnect.serviceList(), fnConnect.config.panelHost, this.appProbeUrl);
  }
  onFinish: (success: boolean, message: string) => void = () => {
  };
  private controller: webview.WebviewController = new webview.WebviewController();
  private pollTimer: number = -1;
  private finished: boolean = false;
  private probed: boolean = false;
  private probeAt: number = 0;
  private startAt: number = Date.now();
  @State hint: string = '请使用飞牛账号登录';

  aboutToAppear(): void {
    this.pollTimer = setInterval(() => {
      this.tryCapture();
    }, 1000);
  }

  aboutToDisappear(): void {
    if (this.pollTimer >= 0) {
      clearInterval(this.pollTimer);
      this.pollTimer = -1;
    }
  }

  private readCookies(): string {
    const merged: string[] = [];
    const urls: string[] = [this.base()];
    const probe: string = this.probe();
    if (probe.length > 0) {
      urls.push(probe);
    }
    for (let i = 0; i < urls.length; i++) {
      try {
        const c: string = webview.WebCookieManager.fetchCookieSync(urls[i]);
        const pairs: string[] = c.split(';');
        for (let j = 0; j < pairs.length; j++) {
          const kv: string = pairs[j].trim();
          const name: string = kv.split('=')[0];
          let dup: boolean = false;
          for (let k = 0; k < merged.length; k++) {
            if (merged[k].split('=')[0] === name) {
              dup = true;
              break;
            }
          }
          if (!dup && name.length > 0) {
            merged.push(kv);
          }
        }
      } catch (e) {
        // 单个 URL 读取失败不影响其余来源
      }
    }
    return merged.join('; ');
  }

  private tryCapture(): void {
    if (this.finished || this.base().length === 0) {
      return;
    }
    let cookie: string = this.readCookies();
    if (!TokenVault.hasSessionCookie(cookie)) {
      // 等待反馈（#1991）：10s 后显示已等待时长，缓解"页面是不是挂了"的错觉
      const sec: number = Math.floor((Date.now() - this.startAt) / 1000);
      if (sec >= 10) {
        this.hint = `等待登录完成… 已 ${sec}s`;
      }
      return;
    }
    // entry-token 收割阶段：登录已过 → 自动访问应用入口触发面板前端签发（15s 窗口）
    // （#1998 零配置：显式 appProbeUrl 优先，缺省从服务表推导第一个应用入口）
    const probeUrl: string = this.probe();
    if (probeUrl.length > 0 && cookie.indexOf('entry-token=') < 0) {
      if (!this.probed) {
        this.probed = true;
        this.probeAt = Date.now();
        this.hint = '已登录，正在获取应用访问凭据…';
        try {
          this.controller.loadUrl(probeUrl);
        } catch (e) {
          hilog.warn(DOMAIN, TAG, 'app probe load failed');
        }
      }
      if (Date.now() - this.probeAt < 15000) {
        // 收割窗口倒计时反馈（#1991）：每秒轮询顺带刷新剩余时间
        const left: number = Math.ceil((15000 - (Date.now() - this.probeAt)) / 1000);
        this.hint = `已登录，正在获取应用访问凭据… 约 ${left}s`;
        return; // 等前端 exchangeEntryToken 写入 cookie
      }
      // 超时降级：只存登录 cookie（callUrl 对未注册服务仍可能 403→needsLogin）
      this.hint = '已登录（应用凭据未取到，首次访问时会自动重试）';
    }
    const hasEntry: boolean = cookie.indexOf('entry-token=') >= 0;
    this.finished = true;
    // 显式传 panelUrl：登录态归属到该面板域的认证槽（同一 FN ID 复用，免重复认证）
    fnConnect.onLoginCookie(cookie, this.base()).then(() => {
      hilog.info(DOMAIN, TAG, 'login cookie captured, entry=%{public}d', hasEntry ? 1 : 0);
      this.onFinish(true, hasEntry ? '登录态+应用访问凭据已保存' : '登录态已保存');
    }).catch((err: Error) => {
      this.onFinish(false, `保存登录态失败: ${err.message}`);
    });
  }

  build() {
    Column() {
      Text(this.hint)
        .fontSize(13)
        .fontColor('#8496AE')
        .width('100%')
        .textAlign(TextAlign.Center)
        .padding({ top: 6, bottom: 6 })
      Web({ src: this.base(), controller: this.controller })
        .javaScriptAccess(true)
        .domStorageAccess(true)
        .fileAccess(false)
        .width('100%')
        .layoutWeight(1)
        .onErrorReceive((event) => {
          if (event !== undefined && !this.finished) {
            this.hint = `页面加载失败：${event.error.getErrorInfo()}`;
          }
        })
    }
    .width('100%')
    .height('100%')
  }
}
