import { common } from '@kit.AbilityKit';
import { PageScaffold, LoadingState, EmptyState } from '../components';
import { TalebookApi } from '../services/TalebookApi';
import { TalebookApiAdmin } from '../services/TalebookApiAdmin';
import { TalebookService } from '../services/TalebookService';
import { ServerFeature, ServerRegistry } from '../services/ServerProfile';
import { ExternalLinkOpener } from '../services/ExternalLinkOpener';
import { ErrorFormat } from '../utils/ErrorFormat';
import { logAsyncFailure } from '../utils/AsyncGuard';

@Entry
@Component
struct AdminResourcesPage {
  @State resources: Record<string, Object>[] = [];
  @State loading: boolean = true;
  @State loadError: string = '';
  /** 资源导航（/api/admin/resources）为 mybooks 专有端点。 */
  @State supported: boolean = true;

  aboutToAppear(): void {
    this.supported = ServerRegistry.supports(ServerFeature.ADMIN_RESOURCES);
    if (!this.supported) {
      this.loading = false;
      return;
    }
    void this.load().catch((e: Object) => logAsyncFailure('AdminResourcesPage.load', e));
  }

  private async load(): Promise<void> {
    if (!this.supported) {
      this.loading = false;
      return;
    }
    this.loading = true;
    this.loadError = '';
    try {
      await TalebookService.ensureAuthenticated();
      const rsp = await TalebookApiAdmin.getAdminResources();
      if (rsp.err !== undefined && rsp.err !== 'ok') {
        this.loadError = rsp.msg !== undefined && rsp.msg.length > 0 ? rsp.msg : rsp.err;
        return;
      }
      this.resources = rsp.resources ?? [];
    } catch (e) {
      this.loadError = `加载失败：${ErrorFormat.message(e)}`;
    } finally {
      this.loading = false;
    }
  }

  /** @throws 内部调用可能抛出异常，由调用方处理 */
  private openLink(url: string): void {
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    ExternalLinkOpener.open(context, url).then((error: string) => {
      if (error.length > 0) {
        this.getUIContext().getPromptAction().showToast({ message: error });
      }
    });
  }

  build() {
    Column() {
      PageScaffold({
        title: '资源导航',
        showBack: true,
        content: () => {
          this.pageContent();
        },
      });
    }
    .width('100%')
    .height('100%');
  }

  @Builder
  pageContent() {
    if (!this.supported) {
      EmptyState({ message: `${ServerRegistry.profile().displayName} 服务端不支持资源导航` });
    } else if (this.loading) {
      LoadingState({});
    } else if (this.loadError.length > 0) {
      EmptyState({ message: this.loadError });
    } else if (this.resources.length === 0) {
      EmptyState({ message: '暂无资源配置' });
    } else {
      List({ space: 8 }) {
        ForEach(this.resources, (resource: Record<string, Object>) => {
          ListItem() {
            this.resourceRow(resource);
          }
        }, (resource: Record<string, Object>, index: number) => `res-${index}`);
      }
      .layoutWeight(1)
      .width('100%');
    }
  }

  @Builder
  resourceRow(resource: Record<string, Object>) {
    Row({ space: 12 }) {
      SymbolGlyph($r('sys.symbol.doc_text'))
        .fontSize(22)
        .fontColor([$r('app.color.brand_primary')]);
      Column({ space: 2 }) {
        Text(String(resource['title'] ?? ''))
          .fontSize(15)
          .fontColor($r('app.color.text_primary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis });
        Text(String(resource['link'] ?? ''))
          .fontSize(12)
          .fontColor($r('app.color.text_secondary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis });
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1);
    }
    .width('100%')
    .padding($r('app.float.page_padding'))
    .borderRadius($r('app.float.card_radius'))
    .backgroundColor($r('app.color.card_background'))
    .onClick(() => {
      const link = String(resource['link'] ?? '');
      if (link.length > 0) {
        this.openLink(link);
      }
    });
  }
}
