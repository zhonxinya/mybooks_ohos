import { common } from '@kit.AbilityKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import {
  PageScaffold, EmptyState, LoadingState, LazyDataSource,
} from '../components';
import { AuthImage } from '../components/AuthImage';
import {
  ComicApi, ComicManifestResponse, ComicPageInfo, ComicProgress, ComicProgressResponse,
} from '../services/ComicApi';
import { ComicManifestCache } from '../services/ComicManifestCache';
import { TalebookService } from '../services/TalebookService';
import { TalebookServiceStore } from '../services/TalebookServiceStore';
import { TalebookCoreService } from '../services/TalebookCoreService';
import { FnConnect } from '../services/FnConnect';
import { ServerFeature, ServerRegistry } from '../services/ServerProfile';
import { WindowAbility } from '../entryability/WindowAbility';
import { ReaderTheme } from '../models/ReaderTheme';
import { ReaderChrome } from 'reader';
import { ReaderThemeColors } from '../theme/ReaderThemeColors';
import { CoverCache } from '../utils/CoverCache';
import { AppRouter } from '../utils/AppRouter';
import { ErrorFormat } from '../utils/ErrorFormat';
import { logAsyncFailure } from '../utils/AsyncGuard';

/**
 * talebook 漫画阅读器（竖向连续翻页）。
 *
 * 端点（核对自 upstream-reference/mybooks_ohos/talebook/webserver/handlers/comic.py）：
 * - `GET  /api/book/{id}/comic/pages` 页面清单（含 revision、每页尺寸与带 token 的图片地址）；
 * - `GET  /api/book/{id}/comic/pages/{index}` 单页图片二进制，由 AuthImage 走图片通道取回；
 * - `GET  /api/book/{id}/comic/progress` 读取上次进度；
 * - `POST /api/book/{id}/comic/progress` 节流上报进度。
 */

const TAG: string = 'ComicReaderPage';
/**
 * 进度上报节流窗口（毫秒）。
 * 与项目分页防抖思路一致（`PaginationConstants.LOAD_MORE_DEBOUNCE_MS` 的思路），
 * 连续翻页只在窗口结束时发一次请求，避免逐页打服务端。
 */
const PROGRESS_REPORT_THROTTLE_MS: number = 1500;
/** 阅读区底色（深色，避免书页边缘漏白）。 */
const READER_BACKGROUND: string = '#141414';
/** 单页占位高度（宽高未知时的兜底，vp）。 */
const PAGE_FALLBACK_RATIO: number = 1.4;
/** 列表宽度尚未测出时的占位高度（vp，仅首帧短暂出现）。 */
const PAGE_FALLBACK_HEIGHT_VP: number = 360;
/** 页间留白（vp）。 */
const PAGE_GAP_VP: number = 4;
/** 页图落盘探测延迟（毫秒）：超时仍不在缓存中则提示加载失败。 */
const IMAGE_PROBE_DELAY_MS: number = 6000;
/** 失败后的复查间隔（毫秒），图片晚到时自动清除提示。 */
const IMAGE_PROBE_RETRY_MS: number = 5000;
/**
 * 预取触发停留阈值（毫秒）：当前页停留超过它才预取相邻页。
 * 快速翻页时停留短于阈值，一次预取都不发——预取本来只服务「慢慢看」的场景。
 */
const PREFETCH_DWELL_MS: number = 500;
/** 预取相邻页范围：当前页 ±1（翻页常见动作，再远的命中率不值得提前占带宽）。 */
const PREFETCH_RADIUS: number = 1;
/**
 * 首载分段探针开关（偏好 `comic_perf_probe=true` 才打点，默认关）。
 * 只读探测落盘状态、不打网络，开启后给「首页图就绪 / 首屏可交互」两条计时日志，
 * 设备侧据此对比优化前后，关闭时行为与打点前完全一致。
 */
const PERF_PROBE_PREF: string = 'comic_perf_probe';
/** 探针轮询间隔（毫秒）：够密以抓到首图落盘时刻，又不至于扫盘抢 IO。 */
const PERF_PROBE_POLL_MS: number = 100;

@Entry
@Component
struct ComicReaderPage {
  @State private loading: boolean = true;
  @State private loadError: string = '';
  @State private unsupported: boolean = false;
  @State private reading: boolean = false;
  @State private showBar: boolean = true;
  @State private bookTitle: string = '';
  @State private pages: ComicPageInfo[] = [];
  @State private currentIndex: number = 0;
  @State private contentWidth: number = 0;
  @State private reloadToken: number = 0;
  private bookId: number = 0;
  private routePage: number = -1;
  private pageSource: LazyDataSource<ComicPageInfo> = new LazyDataSource<ComicPageInfo>();
  private listScroller: Scroller = new Scroller();
  private pendingJumpIndex: number = -1;
  private lastReportAt: number = 0;
  private lastReportedIndex: number = -1;
  private pendingReportIndex: number = -1;
  private reportTimer: number = -1;
  private progressHintShown: boolean = false;
  /** 已按「先恢复系统栏再返回」退出过，避免重复恢复。 */
  private immersiveExited: boolean = false;
  /** 章节标识（清单缓存键的一半；本仓漫画按整本清单返回，故默认空串）。 */
  private chapter: string = '';
  private prefetchTimer: number = -1;
  private jumpTimer: number = -1;
  private prefetchInFlight: boolean = false;
  /** 探针开关（默认关）。 */
  private perfProbe: boolean = false;
  /** 本次 load 起点（探针计时基准）。 */
  private loadStartedAt: number = 0;
  private firstScreenLogged: boolean = false;

  aboutToAppear(): void {
    const params = AppRouter.getParams(this.getUIContext()) as Record<string, Object>;
    this.bookId = Number(params['bookId'] ?? 0);
    const page = Number(params['page'] ?? -1);
    this.routePage = Number.isNaN(page) ? -1 : page;
    const chapter = params['chapter'];
    this.chapter = chapter === undefined || chapter === null ? '' : `${chapter}`;
    void this.load().catch((e: Object) => logAsyncFailure('ComicReaderPage.load', e));
  }

  aboutToDisappear(): void {
    this.clearJumpTimer();
    this.clearReportTimer();
    this.cancelPrefetch();
    void this.flushProgress().catch((e: Object) => logAsyncFailure('ComicReaderPage.flushProgress', e));
    // 兜底：正常退出已由 onBackPress 恢复并等待，这里只覆盖进程被回收等异常路径
    if (!this.immersiveExited) {
      this.exitImmersiveMode();
    }
  }

  /**
   * 拦截系统返回键/返回手势：走与返回按钮相同的「先恢复系统栏再返回」路径。
   *
   * 不拦的话系统直接 pop 页面：返回的页面会在窗口仍全屏时先布局一次，等系统栏回来后整页下移
   * 一个状态栏高度，表现为退出时页面猛跳一下。
   */
  onBackPress(): boolean {
    void this.exitImmersiveModeThenBack().catch((e: Object) => logAsyncFailure('ComicReaderPage.exitImmersiveModeThenBack', e));
    return true;
  }

  private toast(message: string): void {
    try {
      this.getUIContext().getPromptAction().showToast({ message: message });
    } catch (_error) {
      // 提示失败不影响主流程
    }
  }

  private async load(): Promise<void> {
    this.reading = false;
    this.loading = true;
    this.loadError = '';
    this.unsupported = false;
    const startedAt: number = Date.now();
    this.loadStartedAt = startedAt;
    this.firstScreenLogged = false;
    this.perfProbe = TalebookServiceStore.prefGet(PERF_PROBE_PREF, 'false') === 'true';
    let authMs: number = 0;
    let manifestMs: number = 0;
    let cacheState: string = 'off';
    try {
      // 能力门控：不支持时直接给空态，不发任何请求
      if (!ServerRegistry.supports(ServerFeature.COMIC)) {
        this.unsupported = true;
        return;
      }
      if (!TalebookService.ensureTalebookConfigured()) {
        this.loadError = '请先配置 Talebook 服务器';
        return;
      }
      if (this.bookId <= 0) {
        this.loadError = '书籍参数无效';
        return;
      }
      const authed = await TalebookService.ensureAuthenticated();
      if (!authed) {
        this.loadError = '登录状态已失效，请重新登录';
        return;
      }
      authMs = Date.now() - startedAt;
      // 进度查询不依赖 manifest：先并发发出，省掉一次串行往返（首屏只等较慢的那个）。
      const progressAhead: Promise<ComicProgressResponse> | null = this.routePage >= 0
        ? null : ComicApi.getProgress(this.bookId)
          .catch((): ComicProgressResponse => ({ err: 'comic.progress_unavailable' }));
      // 清单缓存（W588）：命中即省一次完整往返 + JSON 解析，首页图请求可以立刻发出。
      const manifestAt: number = Date.now();
      const cached: ComicManifestResponse | null = ComicManifestCache.load(this.bookId, this.chapter);
      let manifest: ComicManifestResponse;
      if (cached !== null) {
        cacheState = 'hit';
        manifest = cached;
      } else {
        cacheState = 'miss';
        manifest = await ComicApi.getManifest(this.bookId);
        if (ComicApi.isOk(manifest)) {
          ComicManifestCache.save(this.bookId, this.chapter, manifest);
        }
      }
      manifestMs = Date.now() - manifestAt;
      if (!ComicApi.isOk(manifest)) {
        // 清单报错：缓存里的那份也一并作废，下次一定回源
        ComicManifestCache.invalidate(this.bookId);
        // W704：门凭据没就绪时不要只丢服务端原文（多半是门页 HTML / 403），
        // 直接给可执行的续期提示——「已登录但请求没带凭据」要显式，不能静默空白。
        this.loadError = TalebookCoreService.fnCookieState() === 'missing'
          ? FnConnect.authHint()
          : (ComicApi.errorMessage(manifest) || '无法打开漫画');
        return;
      }
      const pages = ComicApi.parsePages(manifest.pages);
      if (pages.length === 0) {
        this.pages = [];
        this.pageSource.update(this.pages);
        return;
      }
      this.bookTitle = manifest.title !== undefined && manifest.title.length > 0
        ? manifest.title : '漫画';
      this.pages = pages;
      this.pageSource.update(pages);
      const target = await this.resolveStartIndex(pages.length, progressAhead);
      this.currentIndex = target;
      this.pendingJumpIndex = target;
      this.reading = true;
      this.showBar = true;
      void this.enterImmersiveMode().catch((e: Object) => logAsyncFailure('ComicReaderPage.enterImmersiveMode', e));
      // 列表首帧构建后才能定位，避免 Scroller 在数据生效前调用
      this.schedulePendingJump();
      this.scheduleProgressReport(target, true);
      if (this.perfProbe) {
        hilog.info(0x0000, TAG, 'PROBE reader-ready sinceOpen=%{public}d', Date.now() - startedAt);
      }
      // 首屏耗时拆段（网络/清单/解析）：设备侧据此判断瓶颈在哪一段，别凭感觉优化
      hilog.info(0x0000, TAG,
        'comic first-load book=%{public}d cache=%{public}s auth=%{public}d manifest=%{public}d '
          + 'parse=%{public}d pages=%{public}d total=%{public}d probe=%{public}s',
        this.bookId, cacheState, authMs, manifestMs,
        Date.now() - startedAt - authMs - manifestMs, pages.length, Date.now() - startedAt,
        `${this.perfProbe}`);
      this.schedulePrefetch(target);
    } catch (error) {
      this.loadError = `${ErrorFormat.message(error)}`;
      this.pages = [];
      this.pageSource.update(this.pages);
      hilog.warn(0x0000, TAG, 'load failed: %{public}s', `${error}`);
    } finally {
      this.loading = false;
    }
  }

  /** 起始页：路由 `page` 参数优先，其次服务端进度（读进度失败不阻塞阅读）。 */
  private async resolveStartIndex(total: number, progressAhead: Promise<ComicProgressResponse> | null = null): Promise<number> {
    if (this.routePage >= 0) {
      return this.clampIndex(this.routePage, total);
    }
    const rsp: ComicProgressResponse = progressAhead === null
      ? await ComicApi.getProgress(this.bookId) : await progressAhead;
    if (!ComicApi.isOk(rsp)) {
      return this.clampIndex(0, total);
    }
    const progress: ComicProgress | null = ComicApi.parseProgress(rsp.progress);
    if (progress === null) {
      return this.clampIndex(0, total);
    }
    return this.clampIndex(progress.pageIndex, total);
  }

  /** 预取开关（默认开；偏好写 'false' 关闭）。 */
  private prefetchEnabled(): boolean {
    return TalebookServiceStore.prefGet('comic_prefetch_enabled', 'true') !== 'false';
  }

  /**
   * 停留触发：当前页停留超过 `PREFETCH_DWELL_MS` 才预取相邻页。
   * 连续快速翻页会不断重置计时器，实际一次预取都不发——只服务慢慢看的场景。
   */
  private schedulePrefetch(index: number): void {
    this.cancelPrefetch();
    if (!this.prefetchEnabled() || this.pages.length <= 1) {
      return;
    }
    const target: number = this.clampIndex(index, this.pages.length);
    this.prefetchTimer = setTimeout(() => {
      this.prefetchTimer = -1;
      void this.prefetchAround(target).catch((e: Object) => logAsyncFailure('ComicReaderPage.prefetchAround', e));
    }, PREFETCH_DWELL_MS);
  }

  private cancelPrefetch(): void {
    if (this.prefetchTimer >= 0) {
      clearTimeout(this.prefetchTimer);
      this.prefetchTimer = -1;
    }
  }

  private clearJumpTimer(): void {
    if (this.jumpTimer >= 0) {
      clearTimeout(this.jumpTimer);
      this.jumpTimer = -1;
    }
  }

  private schedulePendingJump(): void {
    this.clearJumpTimer();
    this.jumpTimer = setTimeout(() => {
      this.jumpTimer = -1;
      this.applyPendingJump();
    }, 0);
  }

  /** 预取当前页 ±PREFETCH_RADIUS；已在缓存里的跳过。失败静默，绝不阻塞阅读。 */
  private async prefetchAround(index: number): Promise<void> {
    if (this.prefetchInFlight) {
      return;
    }
    this.prefetchInFlight = true;
    try {
      const first: number = index - PREFETCH_RADIUS;
      const last: number = index + PREFETCH_RADIUS;
      for (let i = first; i <= last; i++) {
        if (i < 0 || i >= this.pages.length || i === index) {
          continue;
        }
        try {
          await this.prefetchPage(this.pages[i]);
        } catch (error) {
          hilog.info(0x0000, TAG, 'prefetch page skipped: %{public}s', ErrorFormat.message(error));
        }
      }
    } finally {
      this.prefetchInFlight = false;
    }
  }

  /**
   * 预取单页：与 AuthImage 走同一条落盘路径（CoverCache.pathFor），
   * 所以真到翻页时 AuthImage 直接命中缓存，不再发请求。
   */
  private async prefetchPage(page: ComicPageInfo): Promise<void> {
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    CoverCache.ensureDir(context);
    const destPath: string = CoverCache.pathFor(context, TalebookService.resolveCoverUrl(page.url));
    if (CoverCache.isPresent(destPath)) {
      return;
    }
    const envelope = await TalebookService.fetchImageCacheAsync(
      TalebookService.resolveCoverUrl(page.url), destPath);
    // 与 AuthImage 同一判据：2xx 才算取到，其余静默放弃
    if (envelope.status >= 200 && envelope.status < 300) {
      const finalPath = String(envelope.body?.['filePath'] ?? destPath);
      CoverCache.markPresent(finalPath);
      if (this.perfProbe) {
        hilog.info(0x0000, TAG, 'PROBE prefetch-ok index=%{public}d sinceOpen=%{public}d',
          page.index, Date.now() - this.loadStartedAt);
      } else {
        hilog.info(0x0000, TAG, 'prefetch page ok index=%{public}d', page.index);
      }
    }
  }

  private clampIndex(index: number, total: number): number {
    if (total <= 0) {
      return 0;
    }
    if (index < 0) {
      return 0;
    }
    return index > total - 1 ? total - 1 : index;
  }

  private applyPendingJump(): void {
    if (this.pendingJumpIndex < 0 || this.pages.length === 0) {
      return;
    }
    const target = this.clampIndex(this.pendingJumpIndex, this.pages.length);
    this.pendingJumpIndex = -1;
    try {
      this.listScroller.scrollToIndex(target, false);
    } catch (error) {
      hilog.warn(0x0000, TAG, 'scrollToIndex failed: %{public}s', `${error}`);
    }
  }

  private onVisibleRangeChanged(first: number): void {
    if (!this.reading || this.pages.length === 0) {
      return;
    }
    const index = this.clampIndex(first, this.pages.length);
    if (index === this.currentIndex) {
      return;
    }
    this.currentIndex = index;
    this.scheduleProgressReport(index, false);
    this.schedulePrefetch(index);
  }

  /** 首视图构建完成（列表 onAppear）：探针据此记「首屏可交互」。 */
  private logFirstScreen(): void {
    if (!this.perfProbe || this.firstScreenLogged) {
      return;
    }
    this.firstScreenLogged = true;
    hilog.info(0x0000, TAG, 'PROBE first-screen sinceOpen=%{public}d',
      Date.now() - this.loadStartedAt);
  }

  /**
   * 节流上报：距上次上报超过窗口立即发送，否则合并到窗口结束时发一次；
   * `immediate` 用于进入阅读器时的首次上报。
   */
  private scheduleProgressReport(index: number, immediate: boolean): void {
    const target = this.clampIndex(index, this.pages.length);
    this.pendingReportIndex = target;
    if (!immediate && target === this.lastReportedIndex) {
      return;
    }
    const elapsed = Date.now() - this.lastReportAt;
    if (immediate || elapsed >= PROGRESS_REPORT_THROTTLE_MS) {
      void this.flushProgress().catch((e: Object) => logAsyncFailure('ComicReaderPage.flushProgress', e));
      return;
    }
    if (this.reportTimer >= 0) {
      return;
    }
    const wait = PROGRESS_REPORT_THROTTLE_MS - elapsed;
    this.reportTimer = setTimeout(() => {
      this.reportTimer = -1;
      void this.flushProgress().catch((e: Object) => logAsyncFailure('ComicReaderPage.flushProgress', e));
    }, wait);
  }

  private clearReportTimer(): void {
    if (this.reportTimer >= 0) {
      clearTimeout(this.reportTimer);
      this.reportTimer = -1;
    }
  }

  private async flushProgress(): Promise<void> {
    const index = this.pendingReportIndex;
    if (index < 0 || index >= this.pages.length) {
      return;
    }
    const page: ComicPageInfo = this.pages[index];
    this.pendingReportIndex = -1;
    this.lastReportedIndex = index;
    this.lastReportAt = Date.now();
    try {
      const rsp: ComicProgressResponse = await ComicApi.saveProgress(this.bookId, page, index,
        this.pages.length);
      if (!ComicApi.isOk(rsp)) {
        // 失败后保留待上报页，下次翻页（或离开页面时）重试
        this.lastReportedIndex = -1;
        this.pendingReportIndex = index;
        this.notifyProgressFailure(ComicApi.errorMessage(rsp) || '阅读进度暂未保存');
        return;
      }
      this.progressHintShown = false;
    } catch (error) {
      this.lastReportedIndex = -1;
      this.pendingReportIndex = index;
      this.notifyProgressFailure('阅读进度暂未保存，将在后续翻页时重试');
      hilog.warn(0x0000, TAG, 'saveProgress failed: %{public}s', `${error}`);
    }
  }

  /** 进度保存失败只提示一次，避免连续翻页时反复弹 Toast。 */
  private notifyProgressFailure(message: string): void {
    if (this.progressHintShown) {
      return;
    }
    this.progressHintShown = true;
    this.toast(message);
  }

  private async enterImmersiveMode(): Promise<void> {
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    try {
      await WindowAbility.getInstance().setWindowLayoutFullScreen(true);
      WindowAbility.getInstance().toggleWindowSystemBar([], context);
    } catch (error) {
      hilog.warn(0x0000, TAG, 'enterImmersiveMode failed: %{public}s', `${error}`);
    }
  }

  private exitImmersiveMode(): void {
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      WindowAbility.getInstance().toggleWindowSystemBar(['status', 'navigation'], context);
      void WindowAbility.getInstance().setWindowLayoutFullScreen(false).catch((e: Object) => logAsyncFailure('ComicReaderPage.setWindowLayoutFullScreen', e));
    } catch (error) {
      hilog.warn(0x0000, TAG, 'exitImmersiveMode failed: %{public}s', `${error}`);
    }
  }

  /**
   * 退出阅读器：先恢复系统栏/窗口并**等生效后再**返回。
   *
   * 顺序不能颠倒：先 `router.back()` 的话，返回的页面会在「系统栏未恢复 + 窗口仍全屏」时先布局
   * 一次，等系统栏回来后整页再下移一个状态栏高度，看起来就是退出时页面猛跳。
   */
  private async exitImmersiveModeThenBack(): Promise<void> {
    if (this.immersiveExited) {
      return;
    }
    this.immersiveExited = true;
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      await WindowAbility.getInstance().exitImmersiveMode(context);
    } catch (error) {
      hilog.warn(0x0000, TAG, 'exitImmersiveMode failed: %{public}s', `${error}`);
    }
    AppRouter.back(this.getUIContext());
  }

  private close(): void {
    void this.exitImmersiveModeThenBack().catch((e: Object) => logAsyncFailure('ComicReaderPage.exitImmersiveModeThenBack', e));
  }

  /** 重新取图：变更 LazyForEach 键强制重建页面项，失败的页会重新走一次图片通道。 */
  private reloadImages(): void {
    // 用户点刷新=怀疑当前内容不对：清单缓存一并作废，下次进页回源
    ComicManifestCache.invalidate(this.bookId);
    this.reloadToken = this.reloadToken + 1;
    this.pendingJumpIndex = this.currentIndex;
    this.schedulePendingJump();
    this.toast('正在重新加载页面');
  }

  /** 按服务端给出的原始宽高比换算显示高度，避免页图被裁切。 */
  private pageHeight(page: ComicPageInfo): number {
    if (page.width <= 0 || page.height <= 0) {
      return Math.round(this.contentWidth * PAGE_FALLBACK_RATIO);
    }
    return Math.round(this.contentWidth * page.height / page.width);
  }

  /**
   * 阅读区宽度实测值变化（首帧/旋转/窗口缩放）：页图高度按宽度换算，
   * 宽度变化后需要重建列表项，并回到当前页。
   */
  private applyListWidth(width: number): void {
    if (width <= 0 || width === this.contentWidth) {
      return;
    }
    this.contentWidth = width;
    if (!this.reading) {
      return;
    }
    this.pendingJumpIndex = this.currentIndex;
    this.pageSource.update(this.pages);
    this.schedulePendingJump();
  }

  private pageIndicator(): string {
    if (this.pages.length === 0) {
      return '';
    }
    return `${this.currentIndex + 1} / ${this.pages.length}`;
  }

  build() {
    if (this.reading) {
      this.readerView();
    } else {
      PageScaffold({
        title: '漫画阅读',
        showBack: true,
        content: () => {
          this.pageContent();
        },
      });
    }
  }

  @Builder
  pageContent() {
    if (this.unsupported) {
      EmptyState({ message: `${ServerRegistry.profile().displayName} 服务端不支持漫画阅读` });
    } else if (this.loading) {
      LoadingState({ hint: '正在加载漫画…' });
    } else if (this.loadError.length > 0) {
      EmptyState({
        message: this.loadError,
        actionLabel: '重试',
        onAction: () => {
          void this.load().catch((e: Object) => logAsyncFailure('ComicReaderPage.load', e));
        },
      });
    } else {
      EmptyState({ message: '该漫画没有可阅读的页面' });
    }
  }

  @Builder
  readerView() {
    Stack({ alignContent: Alignment.TopStart }) {
      List({ scroller: this.listScroller }) {
        LazyForEach(this.pageSource, (page: ComicPageInfo) => {
          ListItem() {
            this.pageItem(page);
          }
        }, (page: ComicPageInfo) => `${page.id}-${this.reloadToken}`);
      }
      .width('100%')
      .height('100%')
      .scrollBar(BarState.Off)
      .cachedCount(1)
      .onAreaChange((_oldArea: Area, newArea: Area) => {
        this.applyListWidth(newArea.width as number);
      })
      .onScrollIndex((first: number, _last: number) => {
        this.onVisibleRangeChanged(first);
      })
      .onAppear(() => {
        this.applyPendingJump();
        this.logFirstScreen();
      })
      .onClick(() => {
        this.showBar = !this.showBar;
      });

      if (this.showBar) {
        // 与电子书阅读器共用同一套顶栏（漫画固定深色主题，页码放章节行）
        ReaderChrome({
          bookTitle: this.bookTitle.length > 0 ? this.bookTitle : '漫画',
          chapterTitle: this.pageIndicator(),
          theme: ReaderTheme.DARK,
          expanded: true,
          showBookmarkActions: false,
          onBack: () => this.close(),
          onRefresh: () => this.reloadImages(),
        });
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(READER_BACKGROUND);
  }

  @Builder
  pageItem(page: ComicPageInfo) {
    if (this.contentWidth > 0) {
      ComicPageImage({
        url: page.url,
        imageWidth: this.contentWidth,
        imageHeight: this.pageHeight(page),
        label: `第 ${page.index + 1} 页`,
        probe: this.perfProbe,
        probeFrom: this.loadStartedAt,
        probeEntry: page.index === this.currentIndex,
      })
    } else {
      Column() {
        Row()
          .width('100%')
          .height(PAGE_FALLBACK_HEIGHT_VP)
          .backgroundColor(READER_BACKGROUND);
      }
      .width('100%');
    }
  }
}

/**
 * 单页书图：用 `AuthImage` 走鉴权图片通道取图；延迟探测其落盘缓存，
 * 未落盘时在图片下方给出「加载失败」提示（只读探测，不自行下载二进制）。
 */
@Component
struct ComicPageImage {
  @Prop url: string = '';
  @Prop imageWidth: number = 0;
  @Prop imageHeight: number = 0;
  @Prop label: string = '';
  /** 首载探针：开启后快速轮询落盘状态，打到「本页图就绪」日志。 */
  @Prop probe: boolean = false;
  @Prop probeFrom: number = 0;
  @Prop probeEntry: boolean = false;
  @State private failed: boolean = false;
  private timer: number = -1;
  private appearedAt: number = 0;

  aboutToAppear(): void {
    this.appearedAt = Date.now();
    if (this.probe) {
      this.poll();
    } else {
      this.scheduleProbe(IMAGE_PROBE_DELAY_MS);
    }
  }

  aboutToDisappear(): void {
    this.cancelProbe();
  }

  private cancelProbe(): void {
    if (this.timer >= 0) {
      clearTimeout(this.timer);
      this.timer = -1;
    }
  }

  private scheduleProbe(delay: number): void {
    this.cancelProbe();
    this.timer = setTimeout(() => {
      this.timer = -1;
      this.failed = !this.cached();
      if (this.failed) {
        this.scheduleProbe(IMAGE_PROBE_RETRY_MS);
      }
    }, delay);
  }

  /**
   * 探针轮询：每 `PERF_PROBE_POLL_MS` 查一次落盘，命中即打点并停止；
   * 到 `IMAGE_PROBE_DELAY_MS` 仍没有则落回原有的失败提示 + 慢复查逻辑。
   */
  private poll(): void {
    if (this.cached()) {
      if (this.probe) {
        const now: number = Date.now();
        hilog.info(0x0000, TAG,
          'PROBE page-ready index=%{public}d entry=%{public}s sinceOpen=%{public}d '
            + 'sinceAppear=%{public}d',
          this.pageIndex(), `${this.probeEntry}`, now - this.probeFrom, now - this.appearedAt);
      }
      return;
    }
    if (Date.now() - this.appearedAt >= IMAGE_PROBE_DELAY_MS) {
      this.failed = true;
      this.scheduleProbe(IMAGE_PROBE_RETRY_MS);
      return;
    }
    this.timer = setTimeout(() => {
      this.timer = -1;
      this.poll();
    }, PERF_PROBE_POLL_MS);
  }

  /** 页码（从 label 反推会多一次分配，这里按 label 里的数字取）。 */
  private pageIndex(): number {
    const matched: RegExpMatchArray | null = this.label.match(/\d+/);
    return matched === null ? -1 : Number(matched[0]) - 1;
  }

  /** 探测 AuthImage 的缓存落盘位置（与 AuthImage 内部保持一致）。 */
  private cached(): boolean {
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      CoverCache.ensureDir(context);
      const destPath = CoverCache.pathFor(context, TalebookService.resolveCoverUrl(this.url));
      return fs.accessSync(destPath);
    } catch (_error) {
      return false;
    }
  }

  build() {
    Column({ space: 2 }) {
      AuthImage({
        url: this.url,
        imageWidth: this.imageWidth,
        imageHeight: this.imageHeight,
      })
      Text(this.failed ? `${this.label} 加载失败，可点右上角刷新` : this.label)
        .fontSize(12)
        .fontColor(ReaderThemeColors.textHint(ReaderTheme.DARK))
        .padding({ top: 2, bottom: PAGE_GAP_VP });
    }
    .width('100%')
    .alignItems(HorizontalAlign.Center)
    .justifyContent(FlexAlign.Center);
  }
}
