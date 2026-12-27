import { common } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import {
  FLING_DEFAULT_VP,
  FLIP_RATIO_DEFAULT,
  ReaderAnnotation,
  READER_FLIP_DEFAULT,
  READER_FLIP_PREF_KEY,
  READER_SELECT_MODE_PREF_KEY,
  READER_ONE_HAND_PREF_KEY,
  ReaderCallbacks,
  ReaderFlip,
  ReaderFlipTuning,
  ReaderFontOption as ReaderFontOptionView,
  ReaderFontResolve,
  ReaderLocation,
  ReaderLocations,
  ReaderOpenOptions,
  ReaderSettings,
  ReaderTheme,
  ReaderView,
} from 'reader';
import { ReaderFontCatalog, ReaderFontOption } from '../models/ReaderFontCatalog';
import { ReaderFontService } from '../services/ReaderFontService';
import { TalebookService } from '../services/TalebookService';
import { ReadKitSession } from '../services/ReadKitSession';
import { WindowAbility } from '../entryability/WindowAbility';
import { AppRouter } from '../utils/AppRouter';
import { logAsyncFailure } from '../utils/AsyncGuard';

const TAG: string = 'BuiltInReaderPage';

/** 与 `ReaderLauncher` 的 `ReaderOpenParams` 一致。 */
interface BuiltInReaderParams {
  filePath?: string;
  bookId?: string;
  bookTitle?: string;
  format?: string;
  location?: string;
}

const DEFAULT_FONT_SIZE: number = 18;
const DEFAULT_LINE_HEIGHT: number = 1.6;
const MIN_FONT_SIZE: number = 10;
const MAX_FONT_SIZE: number = 48;
const MIN_LINE_HEIGHT: number = 1;
const MAX_LINE_HEIGHT: number = 3;
const FONT_SIZE_KEY: string = 'reader_font_size';
const LINE_HEIGHT_KEY: string = 'reader_line_height';
const THEME_KEY: string = 'reader_theme';
const KEEP_SCREEN_ON_KEY: string = 'reader_keep_screen_on';
/** 翻页手势的两个阈值（内置阅读器专属：面板里「翻页」页签的两条滑杆）。 */
const FLIP_RATIO_KEY: string = 'reader_flip_turn_ratio';
const FLING_VELOCITY_KEY: string = 'reader_fling_velocity';
/** 正文字体偏好键：与 ReaderKit 阅读器（ReadKitReader）共用同一个键。 */
const READER_FONT_ID_KEY: string = 'reader_font_id';
/** 主题取值顺序必须与 `ReaderTheme` 枚举一致。 */
const THEMES: ReaderTheme[] = [ReaderTheme.LIGHT, ReaderTheme.DARK, ReaderTheme.EYE];

const DEFAULT_OPTIONS: ReaderOpenOptions = {
  filePath: '',
  format: '',
  title: '',
  cacheDir: '',
  location: '',
  settings: {
    fontSize: DEFAULT_FONT_SIZE,
    lineHeight: DEFAULT_LINE_HEIGHT,
    theme: ReaderTheme.LIGHT,
    flipMode: READER_FLIP_DEFAULT,
    selectMode: false,
    keepScreenOn: false,
    oneHandMode: false,
    fontId: 'system',
  },
  fontOptions: [],
  annotations: [],
};

const DEFAULT_CALLBACKS: ReaderCallbacks = {
  onProgress: (location: ReaderLocation, chapterTitle: string): void => {},
  onClose: (): void => {},
  onSettingsChanged: (settings: ReaderSettings): void => {},
  onFontSelected: async (fontId: string): Promise<ReaderFontResolve> => {
    return { fontName: 'system', fontPath: '' };
  },
  onAnnotationsChanged: (annotations: ReaderAnnotation[]): void => {},
};

/**
 * 独立阅读器宿主页（设备无 ReaderKit 时由 `ReaderLauncher` 路由到此处）。
 *
 * 本页只做三件事：取路由参数、提供缓存目录、把进度/设置落盘；
 * 解压、解析、分章、渲染全部由 `reader` 模块（`feature/reader`）完成。
 * 阅读设置与 ReaderKit 阅读器共用同一组偏好键，两套阅读器观感一致。
 */
@Entry
@Component
struct BuiltInReaderPage {
  private filePath: string = '';
  private bookId: string = '';
  private bookTitle: string = '';
  private bookFormat: string = '';
  private keepScreenOn: boolean = false;
  /** 已按「先恢复系统栏再返回」退出过：`aboutToDisappear` 不必再恢复一次。 */
  private systemBarsRestored: boolean = false;
  private options: ReaderOpenOptions = DEFAULT_OPTIONS;
  private callbacks: ReaderCallbacks = DEFAULT_CALLBACKS;

  aboutToAppear(): void {
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    const params = AppRouter.getParams(this.getUIContext()) as BuiltInReaderParams;
    this.filePath = params.filePath ?? '';
    this.bookId = params.bookId ?? '';
    this.bookTitle = params.bookTitle ?? '';
    this.bookFormat = params.format ?? '';
    ReadKitSession.beginSession(this.bookId, this.filePath);
    // 字体缓存目录初始化：与 ReaderKit 阅读器共用同一套 ReaderFontService（同一目录、同一份缓存）
    ReaderFontService.init(context.filesDir);
    const settings = BuiltInReaderPage.loadSettings();
    this.keepScreenOn = settings.keepScreenOn;
    this.options = {
      filePath: this.filePath,
      format: this.bookFormat,
      title: this.bookTitle,
      cacheDir: context.cacheDir,
      location: params.location ?? '',
      settings: settings,
      // 内置阅读器用 ArkUI 原生字体栈：只列带 ttf/otf 源的字体（woff2 加载不了会静默回退）
      annotations: BuiltInReaderPage.loadAnnotations(this.bookId),
      fontOptions: ReaderFontCatalog.listOptions()
        .filter((option: ReaderFontOption): boolean => {
          return option.id === ReaderFontCatalog.SYSTEM_ID || ReaderFontCatalog.hasTtf(option.id);
        })
        .map((option: ReaderFontOption): ReaderFontOptionView => {
          const view: ReaderFontOptionView = { id: option.id, name: option.name };
          return view;
        }),
    };
    this.callbacks = {
      onProgress: (location: ReaderLocation, chapterTitle: string): void => {
        this.persistProgress(location, chapterTitle);
      },
      onClose: (): void => {
        this.exitReader();
      },
      onFontSelected: async (fontId: string): Promise<ReaderFontResolve> => {
        const resolved = await ReaderFontService.ensureCached(fontId);
        return { fontName: resolved.fontName, fontPath: resolved.fontPath };
      },
      onAnnotationsChanged: (annotations: ReaderAnnotation[]): void => {
        BuiltInReaderPage.saveAnnotations(this.bookId, annotations);
      },
      onSettingsChanged: (settings: ReaderSettings): void => {
        BuiltInReaderPage.saveSettings(settings);
        this.applyKeepScreenOn(settings.keepScreenOn);
      },
    };
    void this.enterImmersiveMode().catch((e: Object) => logAsyncFailure('BuiltInReaderPage.enterImmersiveMode', e));
    this.applyKeepScreenOn(this.keepScreenOn);
  }

  aboutToDisappear(): void {
    ReadKitSession.endSession();
    ReadKitSession.flushProgress();
    // 兜底：正常退出已由 onBackPress 恢复并等待，这里只覆盖进程被回收等异常路径
    if (!this.systemBarsRestored) {
      this.restoreSystemBars();
    }
    this.applyKeepScreenOn(false);
  }

  /**
   * 拦截系统返回键/返回手势，走与点返回按钮相同的「先恢复系统栏再返回」路径。
   *
   * 不拦的话系统直接 pop 页面：书架页会在窗口仍全屏时先布局一次，等系统栏回来后整页下移
   * 一个状态栏高度（实测 132px / 44vp），表现为退出阅读器时页面猛跳一下。
   */
  onBackPress(): boolean {
    this.exitReader();
    return true;
  }

  build() {
    Column() {
      ReaderView({ options: this.options, callbacks: this.callbacks });
    }
    .width('100%')
    .height('100%');
  }

  /** 沉浸式：全屏布局 + 隐藏状态栏/导航栏（与既有阅读器一致）。 */
  private async enterImmersiveMode(): Promise<void> {
    const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
    try {
      await WindowAbility.getInstance().setWindowLayoutFullScreen(true);
      WindowAbility.getInstance().toggleWindowSystemBar([], context);
    } catch (error) {
      hilog.warn(0x0000, TAG, 'enterImmersiveMode failed: %{public}s', (error as Error).message);
    }
  }

  /** 退出阅读器：恢复系统栏后返回（恢复动作放这里，保证点返回与手势返回都覆盖）。 */
  private exitReader(): void {
    void this.restoreSystemBarsThenBack().catch((e: Object) => logAsyncFailure('BuiltInReaderPage.restoreSystemBarsThenBack', e));
  }

  /**
   * 先恢复系统栏与窗口布局、**等生效后再**返回。
   *
   * 顺序不能颠倒：先 `router.back()` 的话，书架页会在「系统栏未恢复 + 窗口仍全屏」时先布局一次，
   * 等系统栏回来后整页再下移一个状态栏高度（实测 132px / 44vp），看起来就是退出时页面猛跳。
   */
  private async restoreSystemBarsThenBack(): Promise<void> {
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      await WindowAbility.getInstance().exitImmersiveMode(context);
      this.systemBarsRestored = true;
    } catch (error) {
      hilog.warn(0x0000, TAG, 'restoreSystemBars failed: %{public}s', (error as Error).message);
    }
    AppRouter.back(this.getUIContext());
  }

  private restoreSystemBars(): void {
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      WindowAbility.getInstance().toggleWindowSystemBar(['status', 'navigation'], context);
      void WindowAbility.getInstance().setWindowLayoutFullScreen(false).catch((e: Object) => logAsyncFailure('BuiltInReaderPage.setWindowLayoutFullScreen', e));
    } catch (error) {
      hilog.warn(0x0000, TAG, 'restoreSystemBars failed: %{public}s', (error as Error).message);
    }
  }

  /** 阅读时常亮屏幕；离开阅读器时关闭，避免影响其它页面。 */
  private applyKeepScreenOn(keepOn: boolean): void {
    try {
      const context = this.getUIContext().getHostContext() as common.UIAbilityContext;
      window.getLastWindow(context).then((win: window.Window) => {
        win.setWindowKeepScreenOn(keepOn);
      }).catch(() => {});
    } catch (error) {
      hilog.warn(0x0000, TAG, 'setWindowKeepScreenOn failed: %{public}s', (error as Error).message);
    }
  }

  /** 进度落盘：复用既有的历史/进度通道，location 与 ReaderKit 阅读器同结构。 */
  private persistProgress(location: ReaderLocation, chapterTitle: string): void {
    ReadKitSession.handleProgress(
      this.bookId,
      this.bookTitle,
      this.filePath,
      this.bookFormat,
      chapterTitle,
      location.chapterIndex + 1,
      ReaderLocations.encode(location),
    );
  }

  private static loadSettings(): ReaderSettings {
    const rawTheme = Number(TalebookService.prefGet(THEME_KEY, '0'));
    const theme: ReaderTheme = Number.isNaN(rawTheme) || rawTheme < 0 || rawTheme >= THEMES.length ?
      ReaderTheme.LIGHT : THEMES[Math.floor(rawTheme)];
    return {
      fontSize: BuiltInReaderPage.clamp(Number(TalebookService.prefGet(FONT_SIZE_KEY, `${DEFAULT_FONT_SIZE}`)),
        MIN_FONT_SIZE, MAX_FONT_SIZE, DEFAULT_FONT_SIZE),
      lineHeight: BuiltInReaderPage.clamp(Number(TalebookService.prefGet(LINE_HEIGHT_KEY, `${DEFAULT_LINE_HEIGHT}`)),
        MIN_LINE_HEIGHT, MAX_LINE_HEIGHT, DEFAULT_LINE_HEIGHT),
      theme: theme,
      flipMode: ReaderFlip.normalize(TalebookService.prefGet(READER_FLIP_PREF_KEY, READER_FLIP_DEFAULT)),
      flipTurnRatio: ReaderFlipTuning.normalizeRatio(
        Number(TalebookService.prefGet(FLIP_RATIO_KEY, `${FLIP_RATIO_DEFAULT}`))),
      flingVelocity: ReaderFlipTuning.normalizeFling(
        Number(TalebookService.prefGet(FLING_VELOCITY_KEY, `${FLING_DEFAULT_VP}`))),
      keepScreenOn: TalebookService.prefGet(KEEP_SCREEN_ON_KEY, 'false') === 'true',
      oneHandMode: TalebookService.prefGet(READER_ONE_HAND_PREF_KEY, 'false') === 'true',
      selectMode: TalebookService.prefGet(READER_SELECT_MODE_PREF_KEY, 'false') === 'true',
      fontId: BuiltInReaderPage.loadFontId(),
    };
  }

  /** 正文字体偏好与 ReaderKit 阅读器共用 `reader_font_id`，两者切换字体后互相看到。 */
  private static loadFontId(): string {
    const fontId = TalebookService.prefGet(READER_FONT_ID_KEY, ReaderFontCatalog.SYSTEM_ID);
    return ReaderFontCatalog.findById(fontId) === null ? ReaderFontCatalog.SYSTEM_ID : fontId;
  }

  private static saveSettings(settings: ReaderSettings): void {
    const values: Record<string, string> = {};
    values[FONT_SIZE_KEY] = `${settings.fontSize}`;
    values[LINE_HEIGHT_KEY] = `${settings.lineHeight}`;
    values[THEME_KEY] = `${settings.theme}`;
    values[READER_FLIP_PREF_KEY] = ReaderFlip.normalize(settings.flipMode);
    values[FLIP_RATIO_KEY] = `${ReaderFlipTuning.normalizeRatio(settings.flipTurnRatio ?? FLIP_RATIO_DEFAULT)}`;
    values[FLING_VELOCITY_KEY] = `${ReaderFlipTuning.normalizeFling(settings.flingVelocity ?? FLING_DEFAULT_VP)}`;
    values[KEEP_SCREEN_ON_KEY] = settings.keepScreenOn ? 'true' : 'false';
    values[READER_ONE_HAND_PREF_KEY] = settings.oneHandMode ? 'true' : 'false';
    values[READER_SELECT_MODE_PREF_KEY] = settings.selectMode ? 'true' : 'false';
    values[READER_FONT_ID_KEY] = settings.fontId.length > 0 ?
      settings.fontId : ReaderFontCatalog.SYSTEM_ID;
    TalebookService.prefSetBatch(values);
  }

  /**
   * 读取某本书的划线批注。
   *
   * 按书分键存成一段 JSON（与其它阅读偏好同一套偏好存储）；解析失败按「没有批注」处理，
   * 不能让一条坏数据把阅读页打开都拦掉。
   */
  private static loadAnnotations(bookId: string): ReaderAnnotation[] {
    const raw = TalebookService.prefGet(BuiltInReaderPage.annotationKey(bookId), '');
    if (raw.length === 0) {
      return [];
    }
    try {
      const parsed = JSON.parse(raw) as ReaderAnnotation[];
      return Array.isArray(parsed) ? parsed : [];
    } catch (error) {
      hilog.warn(0x0000, TAG, 'loadAnnotations failed: %{public}s', (error as Error).message);
      return [];
    }
  }

  /** 落盘划线批注（阅读器已在内存里限了条数上限，这里按原样写）。 */
  private static saveAnnotations(bookId: string, annotations: ReaderAnnotation[]): void {
    const values: Record<string, string> = {};
    values[BuiltInReaderPage.annotationKey(bookId)] = JSON.stringify(annotations);
    TalebookService.prefSetBatch(values);
  }

  private static annotationKey(bookId: string): string {
    return `reader_annotations_${bookId}`;
  }

  private static clamp(value: number, min: number, max: number, fallback: number): number {
    if (Number.isNaN(value)) {
      return fallback;
    }
    return Math.min(max, Math.max(min, value));
  }
}
