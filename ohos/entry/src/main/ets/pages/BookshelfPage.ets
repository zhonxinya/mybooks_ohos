import { common } from '@kit.AbilityKit';
import { SymbolGlyphModifier } from '@kit.ArkUI';
import {
  HarmonyTopBar, BookListItemData, FilterChips, FilterChipItem,
  EmptyState, LoadingState, IconCircleButton, BookCatalogView, BatchSelectView, AuthImage, AccountPicker,
  FnViaChip, TopBarIconButton,
} from '../components';
import { DownloadRecord, ReadingHistoryItem, TalebookService, ApiEnvelope } from '../services/TalebookService';
import { BatchDeleteService } from '../services/BatchDeleteService';
import { ReaderLauncher, ReaderOpenParams } from '../services/ReaderLauncher';
import { ServerFeature, ServerRegistry } from '../services/ServerProfile';
import { AccountManager } from '../services/AccountManager';
import { LocalBookService } from '../services/LocalBookService';
import { SoNovelService } from '../services/SoNovelService';
import { BookshelfRefresh } from '../utils/BookshelfRefresh';
import { DateFormat } from '../utils/DateFormat';
import { BookViewMode } from '../utils/BookViewMode';
import {
  BookSortMode, SHELF_SORT_OPTIONS, SHELF_SORT_RECENT_ADDED,
} from '../utils/BookSortMode';
import { PaginationConstants, PaginationHelper } from '../utils/PaginationHelper';
import { mapTalebookBook } from '../utils/BookMapper';
import { AppRouter } from '../utils/AppRouter';
import { AiEntryHintBanner } from '../components/AiEntryHintBanner';
import { ErrorFormat } from '../utils/ErrorFormat'; import { logAsyncFailure } from '../utils/AsyncGuard';

/** 书架页底部面板类型。 */
const SHEET_NONE: string = 'none';
const SHEET_MANAGE: string = 'manage';
const SHEET_ACCOUNT: string = 'account';

@Component
export struct BookshelfPage {
  @State records: DownloadRecord[] = [];
  @State displayRecords: DownloadRecord[] = [];
  @State catalogItems: BookListItemData[] = [];
  @State loading: boolean = true;
  @State importing: boolean = false;
  @State isListMode: boolean = false;
  /** 本地书籍排序方式，默认「最近加入」＝下载记录原有顺序。 */
  @State sortMode: number = SHELF_SORT_RECENT_ADDED;
  @State @Watch('onSelectedTabChanged') selectedTab: number = 0;
  /** 未读消息数：由 EntryAbility/NotificationService 维护的既有 AppStorage 计数（不新增统计）。 */
  @StorageProp('unreadMessageCount') unreadCount: number = 0;
  /**
   * 底部面板开关（同一节点只能挂一个 bindSheet，链式挂多个时只有第一个生效）。
   * 长按书籍 → 书籍管理；工具栏账号按钮 → 切换账号。
   */
  @State showSheet: boolean = false;
  @State sheetKind: string = SHEET_NONE;
  @State manageId: string = '';
  @State manageTitle: string = '';
  @State manageSubtitle: string = '';
  @State manageCover: string = '';
  @State manageReadLabel: string = '开始阅读';
  @State audioItems: BookListItemData[] = [];
  @State audioLoading: boolean = false;
  @State audioLoadingMore: boolean = false;
  @State audioHasMore: boolean = true;
  @State audioError: string = '';
  /** SoNovel（网络搜书）入口的可见性：没配置服务地址就不显示该按钮 */
  @State sonovelConfigured: boolean = false;
  @StorageProp('bookshelfRefreshTick') @Watch('onRefreshTick') refreshTick: number = 0;
  private baseFilters: FilterChipItem[] = [
    { label: '全部', value: 0 },
    { label: '小说', value: 1 },
  ];
  /** 「有声书」页签仅在服务端提供音频接口时显示（音频详情结构两端不同）。 */
  private filterItems: FilterChipItem[] = ServerRegistry.supports(ServerFeature.AUDIOBOOKS)
    ? this.baseFilters.concat([{ label: '有声书', value: 2 }])
    : this.baseFilters;
  private audioPage: number = 1;
  private lastAudioLoadTime: number = 0;
  private audioBooksRaw: Record<string, Object>[] = [];
  /** 上次已上屏的下载+进度指纹。Tab 切回来数据没变时不再重建列表。 */
  private shelfStamp: string = '';

  aboutToAppear(): void {
    this.isListMode = BookViewMode.isListMode();
    this.sortMode = BookSortMode.load();
    this.refreshSonovelEntry();
    this.loadData(false);
  }
  private onRefreshTick(): void {
    // 切回书架时重算一次：用户可能刚在「账号与服务器」里配好/删除了 SoNovel
    this.refreshSonovelEntry();
    if (this.selectedTab === 2) {
      void this.loadAudiobooks(true).catch((e: Object) => logAsyncFailure('BookshelfPage.loadAudiobooks', e));
    } else {
      this.loadData(true);
    }
  }

  private refreshSonovelEntry(): void {
    this.sonovelConfigured = SoNovelService.isConfigured();
  }

  private onSelectedTabChanged(): void {
    if (this.selectedTab === 2) {
      void this.loadAudiobooks(true).catch((e: Object) => logAsyncFailure('BookshelfPage.loadAudiobooks', e));
      return;
    }
    this.updateDisplayRecords();
  }

  private loadData(silent: boolean = false): void {
    void this.loadDataAsync(silent).catch((e: Object) => logAsyncFailure('BookshelfPage.loadDataAsync', e));
  }

  private async loadDataAsync(silent: boolean = false): Promise<void> {
    if (!silent) {
      this.loading = true;
    }
    try {
      await TalebookService.warmLocalCaches();
      const url = TalebookService.secureGet('talebook_url');
      if (url.length > 0) {
        TalebookService.setBaseUrl('talebook', url);
      }
      const merged: DownloadRecord[] = this.mergeReadingProgress(TalebookService.getDownloads());
      const stamp: string = this.shelfStampOf(merged);
      if (stamp === this.shelfStamp) {
        return;
      }
      this.shelfStamp = stamp;
      this.records = merged;
      this.updateDisplayRecords();
    } catch (e) { logAsyncFailure('BookshelfPage.loadDataAsync', e as Object); } finally {
      this.loading = false;
    }
  }

  private mergeReadingProgress(records: DownloadRecord[]): DownloadRecord[] {
    const history = TalebookService.getReadingHistory();
    const historyMap = new Map<string, ReadingHistoryItem>();
    for (const item of history) {
      historyMap.set(item.bookId, item);
    }
    return records.map((record) => this.mergeRecordProgress(record, historyMap));
  }

  private mergeRecordProgress(record: DownloadRecord, historyMap: Map<string, ReadingHistoryItem>): DownloadRecord {
    const item = historyMap.get(record.bookId);
    if (item === undefined) {
      return record;
    }
    const progress = record.progress;
    if (progress === undefined) {
      return {
        bookId: record.bookId,
        title: record.title,
        author: record.author,
        coverUrl: record.coverUrl,
        filePath: record.filePath,
        format: record.format,
        downloadTime: record.downloadTime,
        progress: {
          lastReadTime: item.lastReadTime,
          chapterName: item.chapterName,
          currentPage: item.currentPage,
          progressPercent: item.progressPercent,
          location: item.location,
        },
      };
    }
    const recordTime = progress.lastReadTime ?? 0;
    const mergedTime = Math.max(recordTime, item.lastReadTime);
    const chapterName = (progress.chapterName !== undefined && progress.chapterName.length > 0)
      ? progress.chapterName : item.chapterName;
    const location = (progress.location !== undefined && progress.location.length > 0)
      ? progress.location : item.location;
    if (mergedTime === recordTime && chapterName === progress.chapterName && location === progress.location) {
      return record;
    }
    return {
      bookId: record.bookId,
      title: record.title,
      author: record.author,
      coverUrl: record.coverUrl,
      filePath: record.filePath,
      format: record.format,
      downloadTime: record.downloadTime,
      progress: {
        lastReadTime: mergedTime,
        chapterName: chapterName,
        currentPage: progress.currentPage ?? item.currentPage,
        progressPercent: progress.progressPercent ?? item.progressPercent,
        location: location,
      },
    };
  }

  /** 顺序、书名、文件和阅读进度任一变化都会改变指纹。 */
  private shelfStampOf(records: DownloadRecord[]): string {
    const parts: string[] = [];
    for (let i = 0; i < records.length; i++) {
      const record: DownloadRecord = records[i];
      const progress = record.progress;
      parts.push(`${record.bookId}\t${record.title}\t${record.filePath ?? ''}\t${record.downloadTime ?? 0}\t` +
        `${progress?.lastReadTime ?? 0}\t${progress?.chapterName ?? ''}\t${progress?.progressPercent ?? -1}\t` +
        `${progress?.location ?? ''}`);
    }
    return parts.join('\n');
  }

  private updateDisplayRecords(): void {
    if (this.selectedTab === 0) {
      this.displayRecords = BookSortMode.sort(this.records, this.sortMode);
    } else if (this.selectedTab === 2) {
      return;
    } else {
      const books = this.records.filter((item) => {
        const format = (item.format ?? '').toLowerCase();
        return format.includes('epub') || format.includes('txt') || format.includes('mobi') ||
          format.includes('azw');
      });
      this.displayRecords = BookSortMode.sort(books, this.sortMode);
    }
    this.catalogItems = this.displayRecords.map((record: DownloadRecord) => this.toListItem(record));
  }

  /** 切换排序方式并落盘；有声书页签的数据来自服务端分页，不参与本地排序。 */
  private applySortMode(mode: number): void {
    if (this.sortMode === mode) {
      return;
    }
    this.sortMode = mode;
    BookSortMode.save(mode);
    if (this.selectedTab !== 2) {
      this.updateDisplayRecords();
    }
  }

  private async loadAudiobooks(reset: boolean): Promise<void> {
    if (reset) {
      this.audioPage = 1;
      this.audioHasMore = true;
      this.audioBooksRaw = [];
      this.audioItems = [];
      this.audioLoading = true;
      this.audioError = '';
    } else {
      this.audioLoadingMore = true;
    }
    const page = this.audioPage;
    try {
      if (!TalebookService.ensureTalebookConfigured()) {
        this.audioError = '请先配置 Talebook 服务器';
        return;
      }
      if (TalebookService.hasAuthCredentials()) {
        await TalebookService.ensureAuthenticated();
      }
      const envelope: ApiEnvelope = await TalebookService.getServerBookListAsync(
        ServerRegistry.audiobooksPath(), page, PaginationConstants.PAGE_SIZE);
      if (!TalebookService.isApiSuccess(envelope)) {
        if (reset) {
          this.audioError = envelope.error.length > 0 ? envelope.error : '加载失败';
        } else {
          this.getUIContext().getPromptAction().showToast({
            message: envelope.error.length > 0 ? envelope.error : '加载更多失败',
          });
          this.audioPage = Math.max(1, this.audioPage - 1);
        }
        return;
      }
      const body = envelope.body ?? {};
      const fetched = (body['books'] as Record<string, Object>[] | undefined) ?? [];
      if (reset) {
        this.audioBooksRaw = fetched;
      } else {
        this.audioBooksRaw = this.audioBooksRaw.concat(fetched);
      }
      this.audioItems = this.audioBooksRaw.map((book: Record<string, Object>) => mapTalebookBook(book));
      this.audioHasMore = PaginationHelper.computeHasMore(fetched.length);
    } catch (error) {
      if (reset) {
        this.audioError = ErrorFormat.message(error);
      }
    } finally {
      this.audioLoading = false;
      this.audioLoadingMore = false;
      this.lastAudioLoadTime = Date.now();
    }
  }

  private loadMoreAudiobooks(): void {
    if (!PaginationHelper.canLoadMore(this.lastAudioLoadTime, this.audioLoadingMore, this.audioHasMore)) {
      return;
    }
    this.audioPage += 1;
    void this.loadAudiobooks(false).catch((e: Object) => logAsyncFailure('BookshelfPage.loadAudiobooks', e));
  }

  /** @throws 内部调用可能抛出异常，由调用方处理 */
  private openAudioBook(item: BookListItemData): void {
    AppRouter.pushUrl(this.getUIContext(), {
      url: 'pages/BookDetailPage',
      params: { bookId: Number(item.id) },
    });
  }

  private progressPercent(record: DownloadRecord): number {
    const percent = record.progress?.progressPercent;
    if (percent === undefined || percent < 0) {
      return -1;
    }
    return percent;
  }

  private progressSubtitle(record: DownloadRecord): string {
    const parts: string[] = [];
    const progressLine = this.progressText(record);
    if (progressLine.length > 0) {
      parts.push(progressLine);
    }
    const lastRead = DateFormat.lastReadLabel(record.progress?.lastReadTime);
    if (lastRead.length > 0) {
      parts.push(lastRead);
    }
    return parts.join(' · ');
  }

  private progressText(record: DownloadRecord): string {
    const progress = record.progress;
    if (progress === undefined) {
      return '';
    }
    if (progress.chapterName !== undefined && progress.chapterName.length > 0) {
      return `读到：${progress.chapterName}`;
    }
    if (progress.progressPercent !== undefined && progress.progressPercent >= 0) {
      return `已读 ${Math.round(progress.progressPercent)}%`;
    }
    if (progress.location !== undefined && progress.location.length > 0) {
      return '继续阅读';
    }
    return '';
  }

  private toListItem(record: DownloadRecord): BookListItemData {
    const cover = record.coverUrl !== undefined && record.coverUrl.length > 0 ?
      TalebookService.resolveCoverUrl(record.coverUrl) : '';
    return {
      id: record.bookId,
      title: record.title,
      author: record.author ?? '',
      cover: cover,
      subtitle: this.progressSubtitle(record),
      format: record.format ?? '',
    };
  }

  private resolveLocation(record: DownloadRecord): string {
    return TalebookService.resolveSavedLocation(record.bookId, record.filePath ?? '');
  }

  /** @throws 内部调用可能抛出异常，由调用方处理 */
  private openDetail(record: DownloadRecord): void {
    AppRouter.pushUrl(this.getUIContext(), {
      url: 'pages/BookDetailPage',
      params: {
        localOnly: true,
        localBookId: record.bookId,
        filePath: record.filePath ?? '',
        format: record.format ?? '',
        title: record.title ?? '',
      }
    });
  }

  /** @throws 内部调用可能抛出异常，由调用方处理 */
  private openReader(record: DownloadRecord): void {
    if (!record.filePath || record.filePath.length === 0) {
      this.openDetail(record);
      return;
    }
    // 设备缺 ReaderKit 时不能路由（会 cppcrash），改由守卫提示
    const readerParams: ReaderOpenParams = {
      filePath: record.filePath,
      bookId: record.bookId,
      bookTitle: record.title,
      format: record.format ?? '',
      location: this.resolveLocation(record),
    };
    const opened: boolean = ReaderLauncher.open(this.getUIContext(), readerParams);
    if (!opened) {
      this.getUIContext().getPromptAction().showToast({ message: ReaderLauncher.UNAVAILABLE_MESSAGE });
    }
  }

  /** @throws 内部调用可能抛出异常，由调用方处理 */
  private deleteRecord(record: DownloadRecord): void {
    TalebookService.removeDownloadRecord(record.bookId);
    this.records = this.records.filter((item) => item.bookId !== record.bookId);
    this.updateDisplayRecords();
    this.getUIContext().getPromptAction().showToast({ message: '已删除本地书籍' });
  }

  private findRecord(bookId: string): DownloadRecord | undefined {
    return this.displayRecords.find((item: DownloadRecord) => item.bookId === bookId);
  }

  private openManagePanel(item: BookListItemData): void {
    const record = this.findRecord(item.id);
    this.manageId = item.id;
    this.manageTitle = item.title;
    this.manageSubtitle = item.subtitle ?? '';
    this.manageCover = item.cover ?? '';
    this.manageReadLabel = record !== undefined && this.progressText(record).length > 0 ?
      '继续阅读' : '开始阅读';
    this.sheetKind = SHEET_MANAGE;
    this.showSheet = true;
  }

  private closeManagePanel(): void {
    this.sheetKind = SHEET_NONE;
    this.showSheet = false;
  }

  /** 服务端书库图书（数字 bookId）按 bookId 远程取详情；本地导入书 bookId 为 `local_<uuid>`，只能看本地信息。 */
  /** @throws 内部调用可能抛出异常，由调用方处理 */
  private openManageDetail(): void {
    const record = this.findRecord(this.manageId);
    this.closeManagePanel();
    if (record === undefined) {
      return;
    }
    const remoteId = Number(record.bookId);
    if (remoteId > 0) {
      AppRouter.pushUrl(this.getUIContext(), {
        url: 'pages/BookDetailPage',
        params: { bookId: remoteId },
      });
      return;
    }
    this.openDetail(record);
  }

  /** @throws 内部调用可能抛出异常，由调用方处理 */
  private openManageReader(): void {
    const record = this.findRecord(this.manageId);
    this.closeManagePanel();
    if (record !== undefined) {
      this.openReader(record);
    }
  }

  private deleteFromManagePanel(): void {
    const record = this.findRecord(this.manageId);
    this.closeManagePanel();
    if (record !== undefined) {
      this.confirmDeleteRecord(record);
    }
  }

  private confirmDeleteRecord(record: DownloadRecord): void {
    this.getUIContext().showAlertDialog({
      title: '删除本地书籍',
      message: `确定删除本机的「${record.title}」？服务器书库不受影响。`,
      primaryButton: {
        value: '删除',
        action: () => {
          this.deleteRecord(record);
        },
      },
      secondaryButton: {
        value: '取消',
        action: () => {
        },
      },
    });
  }

  /** @throws 内部调用可能抛出异常，由调用方处理 */
  private openByCatalogItem(item: BookListItemData): void {
    const record = this.displayRecords.find((r: DownloadRecord) => r.bookId === item.id);
    if (record !== undefined) {
      this.openReader(record);
    }
  }

  /** @throws 内部调用可能抛出异常，由调用方处理 */
  private async importLocalBook(): Promise<void> {
    if (this.importing) {
      return;
    }
    this.importing = true;
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const record = await LocalBookService.pickAndImport(context);
      if (record === null) {
        return;
      }
      this.getUIContext().getPromptAction().showToast({ message: '已导入到本机' });
      this.loadData();
      this.openReader(record);
    } catch (error) {
      const message = error instanceof Error ? error.message : '导入失败';
      this.getUIContext().getPromptAction().showToast({ message: message });
    } finally {
      this.importing = false;
    }
  }

  @Builder
  countBadge() {
    // #337 消歧：本页只统计本地下载/导入记录（服务端书架在「个人页 → 我的书架」），
    // 有声书页签取的是服务端音频列表，故不加「本地」前缀。
    Text(this.selectedTab === 2 ? `${this.audioItems.length} 本` : `本地 ${this.displayRecords.length} 本`)
      .fontSize(12)
      .fontColor($r('app.color.brand_primary'))
      .padding({ left: 10, right: 10, top: 4, bottom: 4 })
      .borderRadius($r('app.float.chip_radius'))
      .backgroundColor($r('app.color.brand_primary_light'));
  }

  @Builder
  iconToolButton(icon: Resource, onTap: () => void) {
    IconCircleButton({
      icon: icon,
      variant: 'surface',
      iconSize: 18,
      buttonSize: 36,
      iconColor: $r('app.color.text_secondary'),
      onTap: onTap,
    });
  }

  /** 顶栏右侧：账号切换按钮 + 连接方式徽标 + 当前本数（账号放上方，便于快速切换）。 */
  @Builder
  topBarActions() {
    Row({ space: 8 }) {
      this.accountButton();
      // 显隐与状态刷新全在徽标内部（非飞牛域账号自动不渲染），页面零状态逻辑
      FnViaChip();
      this.countBadge();
      TopBarIconButton({
        icon: $r('sys.symbol.bell'), label: '通知', badgeText: this.unreadCount > 0 ? `${this.unreadCount}` : '', onTap: () => AppRouter.pushUrl(this.getUIContext(), { url: 'pages/NotificationPage' }) });
    }
    .alignItems(VerticalAlign.Center);
  }

  /**
   * 账号按钮：显示当前账号名，点击打开切换面板；只有一个书库账号时提示而非静默无反应。
   * 位置在标题栏右侧（页面最上方），点一下即可切换。
   */
  @Builder
  accountButton() {
    Row({ space: 6 }) {
      SymbolGlyph($r('sys.symbol.person'))
        .fontSize(16)
        .fontColor([$r('app.color.text_secondary')]);
      Text(this.currentAccountLabel())
        .fontSize(12)
        .fontColor($r('app.color.text_secondary'))
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .constraintSize({ maxWidth: 120 });
    }
    .height($r('app.float.button_height'))
    .padding({ left: 12, right: 12 })
    .borderRadius($r('app.float.chip_radius'))
    .backgroundColor($r('app.color.card_background'))
    .alignItems(VerticalAlign.Center)
    .stateStyles({
      pressed: {
        .backgroundColor($r('app.color.surface_pressed'))
      },
    })
    .onClick(() => this.openAccountSwitcher());
  }

  private currentAccountLabel(): string {
    const name: string = AccountManager.activeDisplayName();
    return name.length > 0 ? name : '未配置账号';
  }

  /** 排序已偏离默认（最近加入）时高亮，让用户知道列表为什么不是原顺序。 */
  private sortIsDefault(): boolean {
    return this.sortMode === SHELF_SORT_RECENT_ADDED;
  }

  /**
   * 排序下拉：挂在顶部胶囊卡片右侧。
   *
   * 用 `@LocalBuilder` 而非 `@Builder`：本方法会作为 `@BuilderParam` 传给 FilterChips，
   * 普通 `@Builder` 传下去时 ArkUI 会把 `this` 重绑到接收方，`this.sortMode` 会取不到
   * （同 PageScaffold 的 actionWrapper 注释）。
   */
  @LocalBuilder
  sortTrailing() {
    // 有声书是服务端分页数据，不参与本地排序（Builder 里不能提前 return，只能靠条件包住）
    if (this.selectedTab !== 2) {
      Row({ space: 2 }) {
        Text(BookSortMode.label(this.sortMode))
          .fontSize(13)
          .fontColor(this.sortIsDefault() ? $r('app.color.text_secondary') : $r('app.color.brand_primary'))
          .maxLines(1);
        SymbolGlyph($r('sys.symbol.chevron_down'))
          .fontSize(12)
          .fontColor([this.sortIsDefault() ? $r('app.color.text_tertiary') : $r('app.color.brand_primary')]);
      }
      .height($r('app.float.button_height'))
      .padding({ left: 10, right: 8 })
      // 圆角必须写进 border：先 borderRadius 再 border 会把圆角重置（同 ChipButton）
      .border({
        width: 1,
        color: this.sortIsDefault() ? $r('app.color.divider') : $r('app.color.brand_primary'),
        radius: $r('app.float.chip_radius'),
      })
      .backgroundColor($r('app.color.card_background'))
      .alignItems(VerticalAlign.Center)
      .stateStyles({
        pressed: {
          .backgroundColor($r('app.color.chip_background_pressed'))
        },
      })
      .bindMenu(this.sortMenuItems());
    }
  }

  /**
   * 排序菜单项：当前项带勾。
   *
   * 用 `MenuElement[]` 而非 `Menu()` + `MenuItem` 的自定义 builder：后者作为
   * `bindMenu` 的 CustomBuilder 传入时不弹出（实测点击无任何反应），数组形式正常。
   * 数组在调用时求值，也不受 BuilderParam 传递时 `this` 重绑的影响。
   */
  private sortMenuItems(): MenuElement[] {
    const items: MenuElement[] = [];
    for (const option of SHELF_SORT_OPTIONS) {
      const item: MenuElement = {
        value: option.label,
        action: () => this.applySortMode(option.value),
      };
      // 只给当前项加勾。必须用 symbolIcon：`icon` 只认图片资源，传 sys.symbol.* 不渲染
      if (option.value === this.sortMode) {
        item.symbolIcon = new SymbolGlyphModifier($r('sys.symbol.checkmark'))
          .fontColor([$r('app.color.brand_primary')]);
      }
      items.push(item);
    }
    return items;
  }

  private openAccountSwitcher(): void {
    if (AccountManager.switchableAccounts().length <= 1) {
      this.getUIContext().getPromptAction().showToast({
        message: '只有一个书库账号，可在「设置 → 账号与服务器」新增账号',
      });
      return;
    }
    this.sheetKind = SHEET_ACCOUNT;
    this.showSheet = true;
  }

  @Builder
  toolbarRow() {
    Row({ space: 8 }) {
      Blank().layoutWeight(1);      this.iconToolButton($r('sys.symbol.wand_and_stars'), () => {
        AppRouter.pushUrl(this.getUIContext(), { url: 'pages/AiAssistantPage' });
      });
      this.iconToolButton($r('sys.symbol.magnifyingglass'), () => {
        AppRouter.pushUrl(this.getUIContext(), { url: 'pages/TalebookBookSearchPage' });
      });
      if (this.sonovelConfigured) {
        this.iconToolButton($r('sys.symbol.book'), () => {
          AppRouter.pushUrl(this.getUIContext(), { url: 'pages/SoNovelSearchPage' });
        });
      }
      this.iconToolButton($r('sys.symbol.folder'), () => {
        if (ServerRegistry.supports(ServerFeature.BOOKLISTS)) {
          AppRouter.pushUrl(this.getUIContext(), { url: 'pages/BookListsPage' });
          return;
        }
        this.getUIContext().getPromptAction().showToast({
          message: `${ServerRegistry.profile().displayName} 服务端不支持书单`,
        });
      });
      this.iconToolButton($r('sys.symbol.arrowshape_turn_up_right'), () => {
        AppRouter.pushUrl(this.getUIContext(), { url: 'pages/BookUploadPage' });
      });
      this.iconToolButton($r('sys.symbol.plus'), () => {
        this.importLocalBook();
      });
      this.iconToolButton(
        this.isListMode ? $r('sys.symbol.square_grid_2x2') : $r('sys.symbol.list_bullet'),
        () => {
          this.isListMode = !this.isListMode;
          BookViewMode.setListMode(this.isListMode);
        });
      this.iconToolButton($r('sys.symbol.clock'), () => {
        AppRouter.pushUrl(this.getUIContext(), { url: 'pages/ReadingHistoryPage' });
      });
    }
    .width('100%')
    .padding({ left: 16, right: 16, bottom: 8 });
  }

  @Builder
  managePanelHeader() {
    Row({ space: 12 }) {
      if (this.manageCover.length > 0) {
        Column() {
          AuthImage({
            url: this.manageCover,
            imageWidth: 48,
            imageHeight: 68,
          });
        }
        .borderRadius(6)
        .clip(true);
      } else {
        Column() {
          SymbolGlyph($r('sys.symbol.book'))
            .fontSize(24)
            .fontColor([$r('app.color.text_tertiary')]);
        }
        .width(48)
        .height(68)
        .borderRadius(6)
        .backgroundColor($r('app.color.page_background'))
        .justifyContent(FlexAlign.Center);
      }
      Column({ space: 4 }) {
        Text(this.manageTitle.length > 0 ? this.manageTitle : '未知书名')
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('app.color.text_primary'))
          .maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis });
        if (this.manageSubtitle.length > 0) {
          Text(this.manageSubtitle)
            .fontSize(12)
            .fontColor($r('app.color.text_secondary'))
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis });
        }
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1);
    }
    .width('100%')
    .alignItems(VerticalAlign.Top);
  }

  @Builder
  manageRow(icon: Resource, label: string, color: ResourceColor, onTap: () => void) {
    Row({ space: 12 }) {
      SymbolGlyph(icon)
        .fontSize(20)
        .fontColor([color]);
      Text(label)
        .fontSize(15)
        .fontColor(color)
        .layoutWeight(1);
      SymbolGlyph($r('sys.symbol.chevron_right'))
        .fontSize(14)
        .fontColor([$r('app.color.text_tertiary')]);
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 14, bottom: 14 })
    .alignItems(VerticalAlign.Center)
    .stateStyles({
      pressed: {
        .backgroundColor($r('app.color.surface_pressed'))
      },
    })
    .onClick(onTap);
  }

  @Builder
  manageDivider() {
    Divider()
      .color($r('app.color.divider'))
      .strokeWidth(0.5)
      .margin({ left: 48 });
  }

  @Builder
  manageSheet() {
    Column({ space: 16 }) {
      this.managePanelHeader();
      Column() {
        this.manageRow($r('sys.symbol.doc_text'), '书籍详情', $r('app.color.brand_primary'),
          () => this.openManageDetail());
        this.manageDivider();
        this.manageRow($r('sys.symbol.play_circle'), this.manageReadLabel, $r('app.color.brand_primary'),
          () => this.openManageReader());
        this.manageDivider();
        this.manageRow($r('sys.symbol.trash'), '删除本地书籍', $r('app.color.error'),
          () => this.deleteFromManagePanel());
      }
      .width('100%')
      .borderRadius($r('app.float.card_radius'))
      .backgroundColor($r('app.color.card_background'))
      .clip(true);
    }
    .width('100%')
    .padding({ left: 16, right: 16, bottom: 8 });
  }

  @Builder
  contentArea() {
    if (this.selectedTab === 2) {
      this.audiobookContent();
    } else if (this.loading) {
      LoadingState({});
    } else if (this.displayRecords.length === 0) {
      EmptyState({
        message: '暂无本地书籍',
        detail: '书架页只显示已下载/导入的书，服务端书架在「个人页 → 我的书架」；也可用放大镜搜索书库、书本图标搜索 SoNovel、文件夹图标查看书单；SoNovel 下载只在「下载管理」任务中显示，不会自动加入本地书架',
        actionLabel: '上传图书',
        onAction: () => AppRouter.pushUrl(this.getUIContext(), { url: 'pages/BookUploadPage' }),
      });
    } else {
      BatchSelectView({
        items: this.catalogItems, isListMode: this.isListMode, confirmMessage: BatchDeleteService.CONFIRM_TEMPLATE,
        onItemTap: (item: BookListItemData) => this.openByCatalogItem(item),
        onItemLongPress: (item: BookListItemData) => this.openManagePanel(item), onDelete: async (ids: string[], t: Record<string, string>) => BatchDeleteService.deleteLocal(ids, t),
      });
    }
  }

  @Builder
  audiobookContent() {
    if (this.audioLoading) {
      LoadingState({});
    } else if (this.audioError.length > 0) {
      EmptyState({
        message: this.audioError,
        actionLabel: '重试',
        onAction: () => {
          void this.loadAudiobooks(true).catch((e: Object) => logAsyncFailure('BookshelfPage.loadAudiobooks', e));
        },
      });
    } else if (this.audioItems.length === 0) {
      EmptyState({ message: '暂无有声书' });
    } else {
      BookCatalogView({
        items: this.audioItems,
        isListMode: this.isListMode,
        loadingMore: this.audioLoadingMore,
        onItemTap: (item: BookListItemData) => this.openAudioBook(item),
        onLoadMore: () => this.loadMoreAudiobooks(),
      });
    }
  }

  build() {
    Column() {
      HarmonyTopBar({
        title: '本地书架',
        action: () => {
          this.topBarActions();
        },
      });
      Column() {
        FilterChips({
          items: this.filterItems,
          selected: $selectedTab,
          trailing: this.sortTrailing,
        });
      }
      .width('100%')
      .margin({ left: 16, right: 16, bottom: 4 })
      .borderRadius($r('app.float.card_radius'))
      .backgroundColor($r('app.color.card_background'));
      this.toolbarRow();
      // #1631：AI 入口一次性提示（点「知道了」后不再出现）
      AiEntryHintBanner();
      this.contentArea();
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.page_background'))
    .bindSheet($$this.showSheet, this.sheetContent(), {
      height: this.sheetIsAccount() ? SheetSize.FIT_CONTENT : SheetSize.FIT_CONTENT,
      dragBar: true,
      showClose: true,
      title: { title: this.sheetIsAccount() ? '切换账号' : '书籍管理' },
      onDisappear: () => {
        this.sheetKind = SHEET_NONE;
      },
    });
  }

  private sheetIsAccount(): boolean {
    return this.sheetKind === SHEET_ACCOUNT;
  }

  @Builder
  sheetContent() {
    if (this.sheetIsAccount()) {
      AccountPicker({ show: $showSheet });
    } else {
      this.manageSheet();
    }
  }
}
