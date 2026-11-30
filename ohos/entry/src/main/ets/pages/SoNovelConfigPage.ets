import { FnLoginSection, PageScaffold, PrimaryButton, SecondaryButton } from '../components';
import { TalebookService } from '../services/TalebookService';
import { TalebookCoreService } from '../services/TalebookCoreService';
import { FnConnect } from '../services/FnConnect';
import { AppRouter } from '../utils/AppRouter';

@Entry
@Component
struct SoNovelConfigPage {
  @State url: string = '';

  aboutToAppear(): void {
    this.url = TalebookService.secureGet('sonovel_url');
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
        FnLoginSection({ serviceUrl: this.url })
      }

      SecondaryButton({
        label: '前往搜索',
        onTap: () => AppRouter.pushUrl(this.getUIContext(), { url: 'pages/SoNovelSearchPage' }),
      });
    }
    .padding($r('app.float.page_padding'));
  }
}
