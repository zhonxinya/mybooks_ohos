import { PageScaffold, PrimaryButton, SecondaryButton } from '../components';
import { TalebookService } from '../services/TalebookService';
import { TalebookCoreService } from '../services/TalebookCoreService';
import { FnConnect } from '../services/FnConnect';
import { AppRouter } from '../utils/AppRouter';
import { FNLoginPage } from 'fnconnect';

@Entry
@Component
struct SoNovelConfigPage {
  @State url: string = '';
  @State showFnLogin: boolean = false;
  @State fnLogged: boolean = false;

  aboutToAppear(): void {
    this.url = TalebookService.secureGet('sonovel_url');
    this.fnLogged = FnConnect.isLogged();
  }

  build() {
    Column() {
      PageScaffold({
        title: 'SoNovel 配置',
        showBack: true,
        content: () => {
          this.configContent();
        },
      });
    }
    .width('100%')
    .height('100%');
  }

  @Builder
  configContent() {
    Column({ space: 16 }) {
      Column() {
        TextInput({ placeholder: 'SoNovel 服务地址', text: this.url })
          .height(44)
          .borderRadius(8)
          .backgroundColor($r('app.color.page_background'))
          .onChange((value: string) => this.url = value);
      }
      .width('100%')
      .padding($r('app.float.page_padding'))
      .borderRadius($r('app.float.card_radius'))
      .backgroundColor($r('app.color.card_background'));

      PrimaryButton({
        label: '保存',
        onTap: () => {
          TalebookService.setBaseUrl('sonovel', this.url.trim());
          TalebookService.secureSet('sonovel_url', this.url.trim());
          TalebookCoreService.syncBaseUrl('sonovel', this.url.trim());
          this.getUIContext().getPromptAction().showToast({ message: '已保存' });
        },
      });

      // FN Connect 中继接入（计划#254）：地址填 *.fnos.net 域时出现登录入口，
      // 登录态由 kit 保管；普通局域网/公网地址不显示本节
      if (FnConnect.isFnUrl(this.url)) {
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
                // 同一 FN ID 的会话全局共享：talebook native 的门 cookie 随之刷新
                TalebookCoreService.syncFnCookie().catch((): void => {});
                this.getUIContext().getPromptAction().showToast({ message: '飞牛账号已登录' });
              },
            })
          }
        }
        .width('100%')
        .padding($r('app.float.page_padding'))
        .borderRadius($r('app.float.card_radius'))
        .backgroundColor($r('app.color.card_background'));
      }

      SecondaryButton({
        label: '前往搜索',
        onTap: () => AppRouter.pushUrl(this.getUIContext(), { url: 'pages/SoNovelSearchPage' }),
      });
    }
    .padding($r('app.float.page_padding'));
  }
}
