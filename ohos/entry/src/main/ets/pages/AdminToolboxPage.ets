import { PageScaffold, LoadingState, EmptyState, FilterChips, FilterChipItem,
  SecondaryButton } from '../components';
import { TalebookApi, ApiMessageResult, ToolboxStoreIndexResponse } from '../services/TalebookApi';
import { TalebookApiToolbox } from '../services/TalebookApiToolbox';
import { TalebookService } from '../services/TalebookService';
import { ServerFeature, ServerRegistry } from '../services/ServerProfile';
import { AppRouter } from '../utils/AppRouter';
import { ErrorFormat } from '../utils/ErrorFormat';
import { logAsyncFailure } from '../utils/AsyncGuard';

@Entry
@Component
struct AdminToolboxPage {
  @State tools: Record<string, Object>[] = [];
  @State storeTools: Record<string, Object>[] = [];
  @State storeEnabled: boolean = false;
  @State loading: boolean = true;
  @State loadError: string = '';
  @State workingId: string = '';
  @State selectedTab: number = 0;
  @State storeHint: string = '';
  /** 工具箱（工具启停/安装/商店）为 mybooks 专有端点。 */
  @State supported: boolean = true;

  aboutToAppear(): void {
    this.supported = ServerRegistry.supports(ServerFeature.ADMIN_TOOLBOX);
    if (!this.supported) {
      this.loading = false;
      return;
    }
    void this.loadInstalled().catch((e: Object) => logAsyncFailure('AdminToolboxPage.loadInstalled', e));
  }

  private toast(message: string): void {
    try {
      this.getUIContext().getPromptAction().showToast({ message: message });
    } catch (_error) {
      // 提示失败不影响主流程
    }
  }

  private onTabChange(value: number): void {
    this.selectedTab = value;
    if (value === 0) {
      void this.loadInstalled().catch((e: Object) => logAsyncFailure('AdminToolboxPage.loadInstalled', e));
    } else {
      void this.loadStore(false).catch((e: Object) => logAsyncFailure('AdminToolboxPage.loadStore', e));
    }
  }

  private async loadInstalled(): Promise<void> {
    if (!this.supported) {
      this.loading = false;
      return;
    }
    this.loading = this.tools.length === 0;
    this.loadError = '';
    try {
      await TalebookService.ensureAuthenticated();
      // 管理页需要看到已禁用工具
      const rsp = await TalebookApiToolbox.getAdminToolList(true);
      if (rsp.err !== undefined && rsp.err !== 'ok') {
        this.loadError = rsp.msg !== undefined && rsp.msg.length > 0 ? rsp.msg : rsp.err;
        return;
      }
      this.tools = rsp.tools ?? [];
    } catch (e) {
      this.loadError = `加载失败：${ErrorFormat.message(e)}`;
    } finally {
      this.loading = false;
    }
  }

  private async loadStore(forceRefresh: boolean): Promise<void> {
    if (!this.supported) {
      this.loading = false;
      return;
    }
    this.loading = this.storeTools.length === 0;
    this.loadError = '';
    this.storeHint = '';
    try {
      await TalebookService.ensureAuthenticated();
      const rsp: ToolboxStoreIndexResponse = await TalebookApiToolbox.getToolboxStoreIndex(forceRefresh);
      if (rsp.err !== undefined && rsp.err !== 'ok') {
        this.loadError = rsp.msg !== undefined && rsp.msg.length > 0 ? rsp.msg : rsp.err;
        return;
      }
      this.storeEnabled = Boolean(rsp.enabled);
      this.storeTools = rsp.tools ?? [];
      if (!this.storeEnabled) {
        this.storeHint = '工具商店未开启（可在管理员设置中启用）';
      } else if (this.storeTools.length === 0) {
        this.storeHint = '暂无可安装工具';
      }
    } catch (e) {
      this.loadError = `商店加载失败：${ErrorFormat.message(e)}`;
    } finally {
      this.loading = false;
    }
  }

  private handleResult(rsp: ApiMessageResult, fallback: string): boolean {
    if (rsp.err === undefined || rsp.err === 'ok') {
      this.toast(rsp.msg !== undefined && rsp.msg.length > 0 ? rsp.msg : fallback);
      return true;
    }
    this.toast(rsp.msg !== undefined && rsp.msg.length > 0 ? rsp.msg : rsp.err);
    return false;
  }

  private setToolEnabled(tool: Record<string, Object>, enable: boolean): void {
    if (!ServerRegistry.supports(ServerFeature.ADMIN_TOOLBOX)) {
      return;
    }
    const toolId = String(tool['id'] ?? '');
    if (toolId.length === 0 || this.workingId.length > 0) {
      return;
    }
    this.workingId = toolId;
    const req = enable ? TalebookApiToolbox.enableToolboxTool(toolId) : TalebookApiToolbox.disableToolboxTool(toolId);
    req.then((rsp: ApiMessageResult) => {
      this.workingId = '';
      if (this.handleResult(rsp, enable ? '已启用' : '已禁用')) {
        void this.loadInstalled().catch((e: Object) => logAsyncFailure('AdminToolboxPage.loadInstalled', e));
      }
    }).catch((e: Object) => {
      this.workingId = '';
      this.toast(`操作失败：${ErrorFormat.message(e)}`);
    });
  }

  private uninstallTool(tool: Record<string, Object>): void {
    if (!ServerRegistry.supports(ServerFeature.ADMIN_TOOLBOX)) {
      return;
    }
    const toolId = String(tool['id'] ?? '');
    const name = String(tool['name'] ?? toolId);
    if (toolId.length === 0 || this.workingId.length > 0) {
      return;
    }
    this.getUIContext().showAlertDialog({
      title: '卸载工具',
      message: `确定卸载「${name}」吗？可能需要重启服务端后完全生效。`,
      primaryButton: {
        value: '卸载',
        action: () => {
          this.workingId = toolId;
          TalebookApiToolbox.uninstallToolboxTool(toolId)
            .then((rsp: ApiMessageResult) => {
              this.workingId = '';
              if (this.handleResult(rsp, '已卸载')) {
                void this.loadInstalled().catch((e: Object) => logAsyncFailure('AdminToolboxPage.loadInstalled', e));
              }
            })
            .catch((e: Object) => {
              this.workingId = '';
              this.toast(`卸载失败：${ErrorFormat.message(e)}`);
            });
        },
      },
      secondaryButton: { value: '取消', action: () => {} },
    });
  }

  private installStoreTool(tool: Record<string, Object>): void {
    if (!ServerRegistry.supports(ServerFeature.ADMIN_TOOLBOX)) {
      return;
    }
    const toolId = String(tool['tool_id'] ?? tool['id'] ?? '');
    if (toolId.length === 0 || this.workingId.length > 0) {
      return;
    }
    const installed = Boolean(tool['installed']);
    this.workingId = toolId;
    TalebookApiToolbox.installToolboxStoreTool(toolId)
      .then((rsp: ApiMessageResult) => {
        this.workingId = '';
        if (this.handleResult(rsp, installed ? '已更新' : '已安装')) {
          void this.loadStore(true).catch((e: Object) => logAsyncFailure('AdminToolboxPage.loadStore', e));
          void this.loadInstalled().catch((e: Object) => logAsyncFailure('AdminToolboxPage.loadInstalled', e));
        }
      })
      .catch((e: Object) => {
        this.workingId = '';
        this.toast(`安装失败：${ErrorFormat.message(e)}`);
      });
  }

  /**
   * 单击卡片：直接进入工具页面。
   * 已停用的工具进去也是报错，这里给一句提示，启用入口在长按菜单里。
   */
  private openInstalledTool(tool: Record<string, Object>): void {
    const toolId = String(tool['id'] ?? '');
    if (String(tool['status'] ?? '') === 'disabled') {
      this.toast('工具已停用，长按卡片可启用');
      return;
    }
    this.openToolPage(toolId);
  }

  private openToolPage(toolId: string): void {
    if (toolId === 'mimo_tts') {
      AppRouter.pushUrl(this.getUIContext(), { url: 'pages/MimoTtsToolPage' }).catch(() => {});
      return;
    }
    if (toolId === 'epub_beautify') {
      AppRouter.pushUrl(this.getUIContext(), { url: 'pages/EpubBeautifyToolPage' }).catch(() => {});
      return;
    }
    if (toolId === 'chinese_converter') {
      AppRouter.pushUrl(this.getUIContext(), { url: 'pages/ChineseConverterToolPage' }).catch(() => {});
      return;
    }
    if (toolId === 'bookbarn_acceptor') {
      AppRouter.pushUrl(this.getUIContext(), { url: 'pages/BookbarnAcceptorToolPage' }).catch(() => {});
      return;
    }
    if (toolId === 'minify_pdf') {
      AppRouter.pushUrl(this.getUIContext(), { url: 'pages/MinifyPdfToolPage' }).catch(() => {});
      return;
    }
    if (toolId === 'epub_fixer') {
      AppRouter.pushUrl(this.getUIContext(), { url: 'pages/EpubFixerToolPage' }).catch(() => {});
      return;
    }
    if (toolId === 'epub_split') {
      AppRouter.pushUrl(this.getUIContext(), { url: 'pages/EpubSplitToolPage' }).catch(() => {});
      return;
    }
    if (toolId === 'text_replace') {
      AppRouter.pushUrl(this.getUIContext(), { url: 'pages/TextReplaceToolPage' }).catch(() => {});
      return;
    }
    if (toolId === 'txt_encoding_fixer') {
      AppRouter.pushUrl(this.getUIContext(), { url: 'pages/TxtEncodingFixerToolPage' }).catch(() => {});
      return;
    }
    if (toolId === 'formats_pruning') {
      AppRouter.pushUrl(this.getUIContext(), { url: 'pages/FormatsPruningToolPage' }).catch(() => {});
      return;
    }
    if (toolId === 'author_clean') {
      AppRouter.pushUrl(this.getUIContext(), { url: 'pages/AuthorCleanToolPage' }).catch(() => {});
      return;
    }
    if (toolId === 'text_processor') {
      AppRouter.pushUrl(this.getUIContext(), { url: 'pages/TextProcessorToolPage' }).catch(() => {});
      return;
    }
    if (toolId === 'merge_formats_tool' || toolId === 'merge_formats') {
      AppRouter.pushUrl(this.getUIContext(), { url: 'pages/MergeFormatsToolPage' }).catch(() => {});
      return;
    }
    if (toolId === 'rare_book_downloader') {
      AppRouter.pushUrl(this.getUIContext(), { url: 'pages/RareBookDownloaderToolPage' }).catch(() => {});
      return;
    }
    if (toolId === 'review_book_language') {
      AppRouter.pushUrl(this.getUIContext(), { url: 'pages/ReviewBookLanguageToolPage' }).catch(() => {});
      return;
    }
    try {
      this.getUIContext().getPromptAction().showToast({ message: '该工具暂无独立页面' });
    } catch (_error) {
      // 提示失败不影响主流程
    }
  }

  /**
   * 是否可启停/卸载：服务端只允许非内置工具（`type=tool`，zip 安装的），
   * 内置工具（`type=builtin`）调 enable/disable/uninstall 一律 403「内置工具不支持启用/禁用」。
   */
  private isManageable(tool: Record<string, Object>): boolean {
    return String(tool['type'] ?? '') === 'tool';
  }

  /** 长按卡片：管理菜单（启用/停用、卸载）。打开工具走单击，不再占菜单位置。 */
  private showInstalledActions(tool: Record<string, Object>): void {
    const toolId = String(tool['id'] ?? '');
    if (toolId.length === 0 || this.workingId.length > 0) {
      return;
    }
    if (!this.isManageable(tool)) {
      this.toast('内置工具随服务端版本提供，不支持启停或卸载');
      return;
    }
    const disabled = String(tool['status'] ?? '') === 'disabled';
    this.getUIContext().getPromptAction().showActionMenu({
      title: String(tool['name'] ?? ''),
      buttons: [
        { text: disabled ? '启用工具' : '停用工具', color: '#007DFF' },
        { text: '卸载工具', color: '#E84026' },
      ],
    }).then((result) => {
      if (result.index === 0) {
        this.setToolEnabled(tool, disabled);
      } else if (result.index === 1) {
        this.uninstallTool(tool);
      }
    }).catch(() => {});
  }

  /** 长按商店卡片：管理菜单；未安装时只有一个动作，直接安装不再弹菜单。 */
  private showStoreActions(tool: Record<string, Object>): void {
    const toolId = String(tool['tool_id'] ?? tool['id'] ?? '');
    if (toolId.length === 0) {
      return;
    }
    if (!Boolean(tool['installed'])) {
      this.installStoreTool(tool);
      return;
    }
    if (this.workingId.length > 0) {
      return;
    }
    this.getUIContext().getPromptAction().showActionMenu({
      title: String(tool['name'] ?? toolId),
      buttons: [
        { text: '更新 / 重装', color: '#007DFF' },
        { text: '打开工具', color: '#007DFF' },
      ],
    }).then((result) => {
      if (result.index === 0) {
        this.installStoreTool(tool);
      } else if (result.index === 1) {
        this.openToolPage(toolId);
      }
    }).catch(() => {});
  }

  /** 卡片底部的版本与作者行。 */
  private versionLine(tool: Record<string, Object>): string {
    return `版本 ${String(tool['revision'] ?? '')} · ${String(tool['author'] ?? '')}`;
  }

  /** 卡片右上角徽标：内置工具服务端恒为启用且不可启停，标「内置」比「已启用」更准确。 */
  private statusBadge(tool: Record<string, Object>): string {
    if (!this.isManageable(tool)) {
      return '内置';
    }
    return String(tool['status'] ?? '') === 'disabled' ? '已禁用' : '已启用';
  }

  private statusBadgeColor(tool: Record<string, Object>): ResourceColor {
    if (!this.isManageable(tool)) {
      return $r('app.color.text_tertiary');
    }
    return String(tool['status'] ?? '') === 'disabled' ?
      $r('app.color.text_tertiary') : $r('app.color.on_brand');
  }

  build() {
    Column() {
      PageScaffold({
        title: '工具箱',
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
      EmptyState({ message: `${ServerRegistry.profile().displayName} 服务端不支持工具箱` });
    } else {
      this.toolboxContent();
    }
  }

  @Builder
  toolboxContent() {
    Column() {
      FilterChips({
        items: [
          { label: '已安装', value: 0 },
          { label: '商店', value: 1 },
        ] as FilterChipItem[],
        selected: $selectedTab,
        onChange: (value: number) => this.onTabChange(value),
      });

      if (this.selectedTab === 1) {
        Row() {
          Text(this.storeEnabled ? '商店已开启' : '商店未开启')
            .fontSize(12)
            .fontColor($r('app.color.text_secondary'))
            .layoutWeight(1);
          SecondaryButton({
            label: this.workingId.length > 0 ? '处理中…' : '刷新商店',
            buttonEnabled: this.workingId.length === 0 && !this.loading,
            fullWidth: false,
            onTap: () => { void this.loadStore(true).catch((e: Object) => logAsyncFailure('AdminToolboxPage.loadStore', e)); },
          });
        }
        .width('100%')
        .padding({ left: 16, right: 16, bottom: 4 });
      }

      if (this.loading) {
        LoadingState({});
      } else if (this.loadError.length > 0) {
        EmptyState({ message: this.loadError });
      } else if (this.selectedTab === 0) {
        if (this.tools.length === 0) {
          EmptyState({ message: '尚未安装工具' });
        } else {
          List({ space: 8 }) {
            ForEach(this.tools, (tool: Record<string, Object>) => {
              ListItem() {
                this.installedRow(tool);
              }
            }, (tool: Record<string, Object>) => `tool-${String(tool['id'] ?? '')}`);
          }
          .layoutWeight(1)
          .width('100%');
        }
      } else {
        if (this.storeTools.length === 0) {
          EmptyState({ message: this.storeHint.length > 0 ? this.storeHint : '暂无可安装工具' });
        } else {
          if (this.storeHint.length > 0) {
            Text(this.storeHint)
              .fontSize(12)
              .fontColor($r('app.color.text_tertiary'))
              .padding({ left: 16, right: 16, bottom: 4 });
          }
          List({ space: 8 }) {
            ForEach(this.storeTools, (tool: Record<string, Object>) => {
              ListItem() {
                this.storeRow(tool);
              }
            }, (tool: Record<string, Object>) => `store-${String(tool['tool_id'] ?? tool['id'] ?? '')}`);
          }
          .layoutWeight(1)
          .width('100%');
        }
      }
    }
    .width('100%')
    .height('100%');
  }

  @Builder
  installedRow(tool: Record<string, Object>) {
    Column({ space: 4 }) {
      Row({ space: 8 }) {
        Text(String(tool['name'] ?? ''))
          .fontSize(15)
          .fontColor($r('app.color.text_primary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1);
        Text(this.workingId === String(tool['id'] ?? '') ? '处理中' : this.statusBadge(tool))
          .fontSize(11)
          .fontColor(this.statusBadgeColor(tool))
          .backgroundColor($r('app.color.page_background'))
          .borderRadius(4)
          .padding({ left: 6, right: 6, top: 2, bottom: 2 });
      }
      .width('100%');

      if (String(tool['description'] ?? '').length > 0) {
        Text(String(tool['description'] ?? ''))
          .fontSize(12)
          .fontColor($r('app.color.text_secondary'))
          .maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis });
      }

      Text(this.versionLine(tool) + (this.isManageable(tool) ? ' · 单击进入，长按管理' : ' · 单击进入'))
        .fontSize(12)
        .fontColor($r('app.color.text_tertiary'));
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
    .padding($r('app.float.page_padding'))
    .borderRadius($r('app.float.card_radius'))
    .backgroundColor($r('app.color.card_background'))
    .stateStyles({
      pressed: {
        .backgroundColor($r('app.color.surface_pressed'))
      },
    })
    .onClick(() => this.openInstalledTool(tool))
    .gesture(
      LongPressGesture({ repeat: false })
        .onAction(() => this.showInstalledActions(tool)),
    );
  }

  @Builder
  storeRow(tool: Record<string, Object>) {
    Column({ space: 4 }) {
      Row({ space: 8 }) {
        Text(String(tool['name'] ?? tool['tool_id'] ?? ''))
          .fontSize(15)
          .fontColor($r('app.color.text_primary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1);
        Text(Boolean(tool['installed']) ? '已安装' : '未安装')
          .fontSize(11)
          .fontColor(Boolean(tool['installed']) ? $r('app.color.on_brand') : $r('app.color.text_tertiary'))
          .backgroundColor($r('app.color.page_background'))
          .borderRadius(4)
          .padding({ left: 6, right: 6, top: 2, bottom: 2 });
      }
      .width('100%');

      if (String(tool['description'] ?? '').length > 0) {
        Text(String(tool['description'] ?? ''))
          .fontSize(12)
          .fontColor($r('app.color.text_secondary'))
          .maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis });
      }

      Text(`最新 ${String(tool['latest_revision'] ?? tool['revision'] ?? '')}`
        + (Boolean(tool['installed']) ? ` · 本地 ${String(tool['installed_revision'] ?? '')}` : '')
        + (Boolean(tool['installed']) ? ' · 单击更新，长按管理' : ' · 单击安装，长按管理'))
        .fontSize(12)
        .fontColor($r('app.color.text_tertiary'));
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
    .padding($r('app.float.page_padding'))
    .borderRadius($r('app.float.card_radius'))
    .backgroundColor($r('app.color.card_background'))
    .stateStyles({
      pressed: {
        .backgroundColor($r('app.color.surface_pressed'))
      },
    })
    .onClick(() => this.installStoreTool(tool))
    .gesture(
      LongPressGesture({ repeat: false })
        .onAction(() => this.showStoreActions(tool)),
    );
  }
}
