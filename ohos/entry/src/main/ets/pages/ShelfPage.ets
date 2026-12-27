/**
 * 我的书架（Talebook `/api/shelf`）。
 *
 * 上游 `BookShelf.get` 一次性返回全部在架书籍且不支持 `start`/`size`，
 * 因此分页在本地完成：首屏和下拉刷新拉整架，之后「加载更多」只展开已在内存里的下一页。
 */
import {
  PageScaffold, BookCatalogView, BatchSelectView, BookViewToggleButton, BookListItemData,
  LoadingState, EmptyState,
} from '../components';
import { BatchDeleteService, BatchDeleteResult } from '../services/BatchDeleteService';
import { TalebookService } from '../services/TalebookService';
import { apiErrorMessage } from '../services/TalebookApi';
import { ServerFeature, ServerRegistry } from '../services/ServerProfile';
import { BookListResponse, ShelfApi, isShelfApiOk } from '../services/ShelfApi';
import { PaginationConstants, PaginationHelper } from '../utils/PaginationHelper';
import { BookViewMode } from '../utils/BookViewMode';
import { mapTalebookBook } from '../utils/BookMapper';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { AppRouter } from '../utils/AppRouter';
import { ErrorFormat } from '../utils/ErrorFormat';
import { logAsyncFailure } from '../utils/AsyncGuard';

@Entry
@Component
struct ShelfPage {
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
  /** 服务端返回的完整书架（本地分页的数据源）。 */
  private shelfBooks: Record<string, Object>[] = [];
  private lastLoadTime: number = 0;
  private featureSupported: boolean = ServerRegistry.supports(ServerFeature.BOOK_SHELF);

  aboutToAppear(): void {
    this.isListMode = BookViewMode.isListMode();
    if (!this.featureSupported) {
      this.loading = false;
      return;
    }
    void this.loadShelf(true).catch((e: Object) => logAsyncFailure('ShelfPage.loadShelf', e));
  }

  private toast(message: string): void {
    try {
      this.getUIContext().getPromptAction().showToast({ message: message });
    } catch (_error) {
      // 提示失败不影响主流程
    }
  }

  /** 首屏和下拉刷新。加载更多只在本地展开，不重新请求。 */
  private async loadShelf(reset: boolean): Promise<void> {
    if (reset) {
      // 下拉刷新时保留现有列表，避免闪白（Refresh 自带进度指示）
      if (!this.isRefreshing) {
        this.loading = true;
      }
      this.loadError = '';
      this.currentPage = 1;
      this.shelfBooks = [];
      this.catalogItems = [];
      this.hasMore = false;
    } else {
      this.loadingMore = true;
    }
    try {
      if (!TalebookService.ensureTalebookConfigured()) {
        this.loadError = '请先配置服务器';
        return;
      }
      if (TalebookService.hasAuthCredentials()) {
        await TalebookService.ensureAuthenticated();
      }
      const rsp: BookListResponse = await ShelfApi.getShelf();
      if (!isShelfApiOk(rsp)) {
        this.handleLoadFailure(reset, apiErrorMessage(rsp));
        return;
      }
      this.shelfBooks = rsp.books ?? [];
      this.total = rsp.total ?? this.shelfBooks.length;
      this.applyPage();
    } catch (error) {
      this.handleLoadFailure(reset, ErrorFormat.message(error));
    } finally {
      this.loading = false;
      this.loadingMore = false;
      this.lastLoadTime = Date.now();
    }
  }

  /** 按当前页码截取展示数据；`hasMore` 基于本地剩余条数判断。 */
  private applyPage(): void {
    const pageBooks = this.shelfBooks.slice(0, this.currentPage * PaginationConstants.PAGE_SIZE);
    this.catalogItems = pageBooks.map((book: Record<string, Object>) => mapTalebookBook(book));
    this.hasMore = pageBooks.length < this.shelfBooks.length;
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
    this.applyPage();
    this.lastLoadTime = Date.now();
  }

  /** 服务端批量移出书架：删完从服务器重取，读回由服务内部 getShelf 完成。 */
  private async batchDelete(ids: string[], titles: Record<string, string>): Promise<BatchDeleteResult> {
    const result: BatchDeleteResult = await BatchDeleteService.deleteShelf(ids, titles);
    await this.loadShelf(true);
    if (result.successCount > 0) {
      this.toast(`已移出 ${result.successCount} 本`);
    }
    return result;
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
        hilog.info(0x0000, 'PULLREFRESH', 'shelf: skipped, previous load in flight');
        return;
      }
      await this.loadShelf(true);
      hilog.info(0x0000, 'PULLREFRESH', 'shelf: done items=%{public}d', this.catalogItems.length);
    } catch (e) { logAsyncFailure('ShelfPage.pullRefresh', e as Object); } finally {
      this.refreshInFlight = false;
      this.isRefreshing = false;
    }
  }

  private confirmRemove(item: BookListItemData): void {
    this.getUIContext().showAlertDialog({
      title: '从服务端书架移出',
      message: `确定将《${item.title}》从服务端书架移出吗？书籍仍留在服务器书库。`,
      primaryButton: {
        value: '移出',
        action: () => {
          void this.removeFromShelf(Number(item.id)).catch((e: Object) => logAsyncFailure('ShelfPage.removeFromShelf', e));
        },
      },
      secondaryButton: { value: '取消', action: () => {} },
    });
  }

  private async removeFromShelf(bookId: number): Promise<void> {
    try {
      await TalebookService.ensureAuthenticated();
      const rsp = await ShelfApi.setShelf(bookId, false);
      if (!isShelfApiOk(rsp)) {
        this.toast(apiErrorMessage(rsp));
        return;
      }
      this.toast('已从服务端书架移出');
      // 本地同步移除，避免整页重回加载态
      const remain: Record<string, Object>[] = [];
      for (let i = 0; i < this.shelfBooks.length; i++) {
        const book = this.shelfBooks[i];
        if (Number(book['id'] ?? 0) !== bookId) {
          remain.push(book);
        }
      }
      this.shelfBooks = remain;
      this.total = Math.max(0, this.total - 1);
      this.applyPage();
    } catch (error) {
      this.toast(`操作失败：${ErrorFormat.message(error)}`);
    }
  }

  @Builder
  viewModeAction() {
    BookViewToggleButton({ isListMode: $isListMode });
  }

  @Builder
  listHeader() {
    Text(this.total > 0 ? `服务器上共 ${this.total} 本` : '长按书籍可移出服务端书架')
      .fontSize(12)
      .fontColor($r('app.color.text_secondary'))
      .width('100%')
      .padding({ left: 16, right: 16, top: 8, bottom: 8 });
  }

  build() {
    Column() {
      PageScaffold({
        title: '服务端书架',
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
        message: `${ServerRegistry.profile().displayName} 服务端不支持书架`,
        detail: '当前服务端未提供书架接口。',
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
      EmptyState({
        message: '服务端书架还没有书',
        detail: '在书籍详情页点「加入书架」，只记在服务器上，不会下载到本机；已下载的书在「书架」页。',
      });
    } else {
      Refresh({ refreshing: $$this.isRefreshing }) {
        BatchSelectView({
          items: this.catalogItems,
          isListMode: this.isListMode,
          loadingMore: this.loadingMore,
          header: () => {
            this.listHeader();
          },
          onItemTap: (item: BookListItemData) => AppRouter.pushUrl(this.getUIContext(), {
            url: 'pages/BookDetailPage', params: { bookId: Number(item.id) }
          }),
          onItemLongPress: (item: BookListItemData) => this.confirmRemove(item),
          onLoadMore: () => this.loadMore(),
          onDelete: (ids: string[], titles: Record<string, string>) => this.batchDelete(ids, titles),
          confirmTitle: '批量移出',
          confirmMessage: '确定移出选中的 {count} 本？书籍仍留在服务器书库，可重新加入书架。',
          confirmAction: '移出',
        });
      }
      .layoutWeight(1)
      .width('100%')
      .backgroundColor($r('app.color.page_background'))
      .pullToRefresh(true)
      .refreshOffset(64)
      .onRefreshing(() => {
        void this.pullRefresh().catch((e: Object) => logAsyncFailure('ShelfPage.pullRefresh', e));
      });
    }
  }
}
