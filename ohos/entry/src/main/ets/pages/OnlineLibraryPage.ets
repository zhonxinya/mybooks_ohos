/**
 * 在线书库（Talebook `GET /api/library/online`）。
 *
 * 上游 `NetworkLibraryOnline.get` 通过 `render_book_list` 返回**标准书籍列表**
 * （`{err, title, total, books:[...]}`），支持 `start`（偏移）+ `size`（每页），
 * 每本书额外带 `serialize_status`（serial / finished / unknown），可按其筛选。
 */
import {
  PageScaffold, BookCatalogView, BookViewToggleButton, BookListItemData,
  LoadingState, EmptyState, FilterChips, FilterChipItem,
} from '../components';
import { TalebookService } from '../services/TalebookService';
import { apiErrorMessage } from '../services/TalebookApi';
import { ServerFeature, ServerRegistry } from '../services/ServerProfile';
import {
  BookListResponse, OnlineBookStatus, ShelfApi, isShelfApiOk,
} from '../services/ShelfApi';
import {
  NetworkLibraryApi, ONLINE_STATUS_SERIAL, ONLINE_STATUS_FINISHED, ONLINE_STATUS_UNKNOWN,
} from '../services/NetworkLibraryApi';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { PaginationConstants, PaginationHelper } from '../utils/PaginationHelper';
import { BookViewMode } from '../utils/BookViewMode';
import { mapTalebookBook } from '../utils/BookMapper';
import { AppRouter } from '../utils/AppRouter';
import { ErrorFormat } from '../utils/ErrorFormat';
import { logAsyncFailure } from '../utils/AsyncGuard';

@Entry
@Component
struct OnlineLibraryPage {
  @State selectedStatus: number = 0;
  @State loading: boolean = true;
  @State loadingMore: boolean = false;
  @State isRefreshing: boolean = false;
  /** 下拉刷新的重入保护：isRefreshing 由 Refresh 组件先置 true，不能拿它判断重入。 */
  private refreshInFlight: boolean = false;
  @State isListMode: boolean = false;
  @State catalogItems: BookListItemData[] = [];
  @State currentPage: number = 1;
  @State hasMore: boolean = false;
  @State total: number = 0;
  @State loadError: string = '';
  /** 长按修正连载状态时的目标书籍（用于提示标题与二次确认）。 */
  @State pendingBookId: number = 0;
  @State pendingBookTitle: string = '';
  private statusItems: FilterChipItem[] = [
    { label: '全部', value: 0 },
    { label: '连载中', value: 1 },
    { label: '已完结', value: 2 },
    { label: '未知', value: 3 },
  ];
  private statusValues: string[] = [
    OnlineBookStatus.ALL, OnlineBookStatus.SERIAL,
    OnlineBookStatus.FINISHED, OnlineBookStatus.UNKNOWN,
  ];
  private lastLoadTime: number = 0;
  private featureSupported: boolean = ServerRegistry.supports(ServerFeature.LIBRARY_ONLINE);

  aboutToAppear(): void {
    this.isListMode = BookViewMode.isListMode();
    if (!this.featureSupported) {
      this.loading = false;
      return;
    }
    void this.loadBooks(true).catch((e: Object) => logAsyncFailure('OnlineLibraryPage.loadBooks', e));
  }

  private toast(message: string): void {
    try {
      this.getUIContext().getPromptAction().showToast({ message: message });
    } catch (_error) {
      // 提示失败不影响主流程
    }
  }

  private currentStatus(): string {
    return this.statusValues[this.selectedStatus] ?? OnlineBookStatus.ALL;
  }

  private async loadBooks(reset: boolean): Promise<void> {
    if (reset) {
      // 下拉刷新时保留现有列表，避免闪白
      if (!this.isRefreshing) {
        this.loading = true;
      }
      this.loadError = '';
      this.currentPage = 1;
      this.catalogItems = [];
      this.hasMore = false;
    } else {
      this.loadingMore = true;
    }
    const page = this.currentPage;
    try {
      if (!TalebookService.ensureTalebookConfigured()) {
        this.loadError = '请先配置服务器';
        return;
      }
      if (TalebookService.hasAuthCredentials()) {
        await TalebookService.ensureAuthenticated();
      }
      const rsp: BookListResponse = await ShelfApi.getOnlineLibrary(
        (page - 1) * PaginationConstants.PAGE_SIZE, PaginationConstants.PAGE_SIZE, this.currentStatus());
      if (!isShelfApiOk(rsp)) {
        this.handleLoadFailure(reset, apiErrorMessage(rsp));
        return;
      }
      const fetched = rsp.books ?? [];
      const mapped = fetched.map((book: Record<string, Object>) => this.mapBook(book));
      if (reset) {
        this.catalogItems = mapped;
      } else {
        this.catalogItems = this.catalogItems.concat(mapped);
      }
      this.total = rsp.total ?? this.catalogItems.length;
      this.hasMore = PaginationHelper.computeHasMore(fetched.length);
    } catch (error) {
      this.handleLoadFailure(reset, ErrorFormat.message(error));
    } finally {
      this.loading = false;
      this.loadingMore = false;
      this.lastLoadTime = Date.now();
    }
  }

  /** 失败处理：首屏进错误态，加载更多则 toast 提示并回退页码。 */
  private handleLoadFailure(reset: boolean, message: string): void {
    const text = message.length > 0 ? message : '加载失败';
    if (reset) {
      this.loadError = text;
      return;
    }
    this.toast(text);
    this.currentPage = Math.max(1, this.currentPage - 1);
  }

  private loadMore(): void {
    if (!PaginationHelper.canLoadMore(this.lastLoadTime, this.loadingMore, this.hasMore)) {
      return;
    }
    this.currentPage += 1;
    void this.loadBooks(false).catch((e: Object) => logAsyncFailure('OnlineLibraryPage.loadBooks', e));
  }

  /**
   * 下拉刷新。Refresh 组件在进入刷新态时会先把双向绑定的 isRefreshing 置 true 再回调
   * onRefreshing，所以不能用它判断重入（否则每次下拉都直接返回、且 isRefreshing 再也回不到
   * false，后续下拉会被 Refresh 全部忽略）。重入保护用独立的 refreshInFlight。
   * @throws 内部调用可能抛出异常，由调用方处理
   */
  private async pullRefresh(): Promise<void> {
    if (this.refreshInFlight) {
      return;
    }
    this.refreshInFlight = true;
    this.isRefreshing = true;
    try {
      if (this.loading) {
        // 首屏/上一轮加载未结束：不重复请求，但仍要收起指示器
        hilog.info(0x0000, 'PULLREFRESH', 'online: skipped, previous load in flight');
        return;
      }
      await this.loadBooks(true);
      hilog.info(0x0000, 'PULLREFRESH', 'online: done items=%{public}d', this.catalogItems.length);
    } catch (e) { logAsyncFailure('OnlineLibraryPage.pullRefresh', e as Object); } finally {
      this.refreshInFlight = false;
      this.isRefreshing = false;
    }
  }

  private statusLabel(value: string): string {
    if (value === OnlineBookStatus.SERIAL) {
      return '连载中';
    }
    if (value === OnlineBookStatus.FINISHED) {
      return '已完结';
    }
    if (value === OnlineBookStatus.UNKNOWN) {
      return '状态未知';
    }
    return '';
  }

  /**
   * 长按书籍手动修正连载状态。
   * 对应上游 `SerializeStatusBadge` 的可编辑分支：`POST /api/network/status`
   * （仅 `serial|finished|unknown`；非网络书或未保存时上游返回 params.not_found）。
   */
  private pickSerializeStatus(item: BookListItemData): void {
    const bookId = Number(item.id);
    if (!(bookId > 0)) {
      return;
    }
    this.pendingBookId = bookId;
    this.pendingBookTitle = item.title;
    this.getUIContext().getPromptAction().showActionMenu({
      title: `修正连载状态 · ${this.pendingBookTitle}`,
      buttons: [
        { text: '连载中', color: '#007DFF' },
        { text: '已完结', color: '#007DFF' },
        { text: '未知', color: '#007DFF' },
      ],
    }).then((result) => {
      const values: string[] = [
        ONLINE_STATUS_SERIAL, ONLINE_STATUS_FINISHED, ONLINE_STATUS_UNKNOWN,
      ];
      if (result.index >= 0 && result.index < values.length) {
        this.saveSerializeStatus(bookId, values[result.index]);
      }
    }).catch(() => {});
  }

  private saveSerializeStatus(bookId: number, status: string): void {
    NetworkLibraryApi.setOnlineStatus(bookId, status).then((rsp) => {
      if (!NetworkLibraryApi.isOk(rsp)) {
        this.toast(NetworkLibraryApi.errorMessage(rsp));
        return;
      }
      this.toast(`已置为「${this.statusLabel(status)}」`);
      // 服务端按状态过滤，改完必须重拉才能看到分桶变化
      void this.loadBooks(true).catch((e: Object) => logAsyncFailure('OnlineLibraryPage.loadBooks', e));
    }).catch((e: Object) => {
      this.toast(`保存失败：${ErrorFormat.message(e)}`);
    });
  }

  /** 在公共书籍映射之上补充连载状态副标题。 */
  private mapBook(book: Record<string, Object>): BookListItemData {
    const item = mapTalebookBook(book);
    const status = this.statusLabel(String(book['serialize_status'] ?? ''));
    if (status.length > 0) {
      item.subtitle = item.subtitle !== undefined && item.subtitle.length > 0 ?
        `${status} · ${item.subtitle}` : status;
    }
    return item;
  }

  @Builder
  viewModeAction() {
    BookViewToggleButton({ isListMode: $isListMode });
  }

  build() {
    Column() {
      PageScaffold({
        title: '在线书库',
        showBack: true,
        action: () => {
          this.viewModeAction();
        },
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
    if (!this.featureSupported) {
      EmptyState({
        message: `${ServerRegistry.profile().displayName} 服务端不支持在线书库`,
        detail: '当前服务端未提供网络书库列表接口。',
      });
    } else if (this.loading) {
      LoadingState({});
    } else if (this.loadError.length > 0) {
      EmptyState({
        message: this.loadError,
        actionLabel: this.loadError.includes('配置') ? '去配置' : '',
        onAction: () => AppRouter.pushUrl(this.getUIContext(), { url: 'pages/TalebookConfigPage' }),
      });
    } else if (this.catalogItems.length === 0) {
      EmptyState({ message: '在线书库暂无书籍', detail: '可先通过网络书源搜索并保存书籍。' });
    } else {
      Column() {
        FilterChips({
          items: this.statusItems,
          selected: $selectedStatus,
          onChange: () => {
            void this.loadBooks(true).catch((e: Object) => logAsyncFailure('OnlineLibraryPage.loadBooks', e));
          },
        });
        Text('长按书籍可修正连载状态（服务端会标记为手动指定）。')
          .fontSize(12)
          .fontColor($r('app.color.text_tertiary'))
          .width('100%')
          .padding({ left: 16, right: 16, bottom: 4 });
        Refresh({ refreshing: $$this.isRefreshing }) {
          BookCatalogView({
            items: this.catalogItems,
            isListMode: this.isListMode,
            loadingMore: this.loadingMore,
            header: () => {
              this.listHeader();
            },
            onItemTap: (item: BookListItemData) => AppRouter.pushUrl(this.getUIContext(), {
              url: 'pages/BookDetailPage', params: { bookId: Number(item.id) }
            }),
            onLoadMore: () => this.loadMore(),
            onItemLongPress: (item: BookListItemData) => this.pickSerializeStatus(item),
          });
        }
        .layoutWeight(1)
        .width('100%')
        .backgroundColor($r('app.color.page_background'))
        .pullToRefresh(true)
        .refreshOffset(64)
        .onRefreshing(() => {
          void this.pullRefresh().catch((e: Object) => logAsyncFailure('OnlineLibraryPage.pullRefresh', e));
        });
      }
      .width('100%')
      .height('100%');
    }
  }

  @Builder
  listHeader() {
    Text(this.total > 0 ? `共 ${this.total} 本` : '在线书库')
      .fontSize(12)
      .fontColor($r('app.color.text_secondary'))
      .width('100%')
      .padding({ left: 16, right: 16, top: 8, bottom: 8 });
  }
}
