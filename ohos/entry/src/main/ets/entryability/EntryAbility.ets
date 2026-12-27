import { AbilityConstant, Configuration, UIAbility, Want } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { window } from '@kit.ArkUI';
import { deviceInfo } from '@kit.BasicServicesKit';
import { WindowAbility } from './WindowAbility';
import { TalebookService, AUTH_FAILURE_KEY } from '../services/TalebookService';
import { TalebookCoreService } from '../services/TalebookCoreService';
import { AccountManager } from '../services/AccountManager';
import { SERVER_KIND_NOTICE_KEY } from '../services/ServerProbe';
import { ServerRegistry } from '../services/ServerProfile';
import { logAsyncFailure } from '../utils/AsyncGuard';
import { NotificationService } from '../services/NotificationService';
import { DownloadTaskService } from '../services/DownloadTaskService';
import { ReadKitSession } from '../services/ReadKitSession';
import { AppTheme } from '../theme/AppTheme';
import { BookshelfRefresh } from '../utils/BookshelfRefresh';
import { UpdateService } from '../services/UpdateService';
import { PasswordStore } from '../services/PasswordStore';
import { AudioPlaybackService, publishAudioLaunch } from '../services/AudioPlaybackService';
import { FnConnect } from '../services/FnConnect';

const TAG: string = 'EntryAbility';

export default class EntryAbility extends UIAbility {
  /** @throws 内部调用可能抛出异常，由调用方处理 */
  onCreate(want: Want, _launchParam: AbilityConstant.LaunchParam): void {
    hilog.info(0x0000, TAG, 'Ability onCreate');
    publishAudioLaunch(want);
    WindowAbility.getInstance().initContext(this.context);
    TalebookService.init(this.context.filesDir);
    // 凭据存储的 context 注入：Android 端底层存储靠它定位沙箱路径；
    // 漏掉这一步会让密码读写静默失败（表现为「账号保存了但没存密码」）
    PasswordStore.initContext(this.context);
    TalebookCoreService.ensureInitialized(this.context);
    TalebookService.applyLocalConfig();
    NotificationService.init();
    DownloadTaskService.notifyChanged();
    // FN Connect 中继 kit 预热（计划#254）：恢复持久登录态是异步读盘/读凭据，
    // 不阻塞启动；未预热完成前 FN 调用会在封装层等这条链（initPromise）。
    // 会话就绪后立即给 talebook native 同步门 cookie（若配置了 FN 域地址）。
    // kit v0.5.1 #2130：门钥匙被链内换票/静默轮替替换值时 kit 广播 → 重同步
    // native 双栈缓存，根治「kit 槽里是新票、native 还拿旧死票」的业务 403。
    FnConnect.onAccessChanged((): void => {
      TalebookCoreService.syncFnCookie().catch((): void => {});
    });
    FnConnect.init(this.context)
      .then((): void => {
        void TalebookCoreService.syncFnCookie().catch((e: Object) => logAsyncFailure('EntryAbility.syncFnCookie', e));
      })
      .catch((): void => {});
    // #1668：onCreate 里的 fire-and-forget 链尾必须挂 catch，否则任何 rejection
    // 都是无人处理的启动即崩（服务内部兜底已改为坏数据置空，这里是最后一道）
    TalebookService.warmLocalCaches().catch((): void => {});
    BookshelfRefresh.init();
    AppTheme.applyThemeMode(this.context, TalebookService.prefGet('theme_mode', 'system'));
  }

  /**
   * 首帧之后再做的「迁移 + 自愈 + 会话恢复」：
   * 账号迁移/凭据迁移只在升级首启真正做事，其余启动只是空转的读盘；
   * 自动登录依赖网络握手，放在首帧后不影响观感，却能把 onCreate 缩到最短、尽早 loadContent。
   * 迁移必须先于自动登录执行（登录要读迁移后的凭据），因此整段保持原顺序整体后移。
   */
  private startDeferredStartupWork(): void {
    // 升级迁移：把既有单账号配置落成默认账号（其身份根就是 filesDir，不搬移任何文件）
    AccountManager.ensureMigrated();
    // 按当前账号记录重新下发身份：自愈历史上未能落盘的账号配置，避免重启后请求打到空地址
    AccountManager.ensureActiveIdentity();
    // 凭据明文清理：把历史版本明文保存的密码/用户名/资料迁入 Asset Store 后从明文通道删除
    TalebookService.migratePlaintextSecrets();
    // 先预热连接再恢复会话，减轻首次 API 握手等待。
    // #1668：三层嵌套此前层层 void 且全链无 handler——任一层 rejection 即启动上下文
    // unhandled rejection。各层链尾补 catch 静默（自愈失败维持原有「不阻塞启动」语义）
    void TalebookService.warmConnection().then(() => {
      void TalebookService.ensureAuthenticated().then((_ok: boolean) => {
        // 登录页已移除：自动登录失败的原因发布到 AppStorage，由 MainTabs 提示一次
        AppStorage.setOrCreate(AUTH_FAILURE_KEY, TalebookService.consumeAuthFailure());
        // 启动自愈：按服务器实际响应纠正书库类型（选错会导致管理概览等功能整类走错）
        void AccountManager.syncServerKindByProbe().then((corrected: boolean) => {
          if (corrected) {
            AppStorage.setOrCreate(SERVER_KIND_NOTICE_KEY, ServerRegistry.profile().displayName);
          }
        }).catch((e: Object) => logAsyncFailure('EntryAbility.syncServerKindByProbe', e));
      }).catch((e: Object) => logAsyncFailure('EntryAbility.ensureAuthenticated', e));
    }).catch((e: Object) => logAsyncFailure('EntryAbility.warmConnection', e));
    // 初始化「可升级版本」提示键，供设置页订阅（值为空串表示暂无提示）；
    // 设置 Tab 懒构建，放这里不影响首帧，AppStorage 订阅会在值发布后自动刷新
    UpdateService.publishHint();
  }

  onDestroy(): void {
    hilog.info(0x0000, TAG, 'Ability onDestroy');
    AudioPlaybackService.getInstance().release();
  }

  /** 应用已在运行时，从播控中心卡片再次点入：走 onNewWant，同样落到 AppStorage 交给 MainTabs 处理。 */
  onNewWant(want: Want, _launchParam: AbilityConstant.LaunchParam): void {
    publishAudioLaunch(want);
  }

  /** @throws 内部调用可能抛出异常，由调用方处理 */
  onWindowStageCreate(windowStage: window.WindowStage): void {
    hilog.info(0x0000, TAG, 'Ability onWindowStageCreate');
    WindowAbility.getInstance().setWindowStage(windowStage);
    AppStorage.setOrCreate('colorMode', this.context.config.colorMode);
    windowStage.loadContent('pages/MainTabs', (err) => {
      if (err.code !== 0) {
        hilog.error(0x0000, TAG, 'Failed to load MainTabs: %{public}s', err.message);
      }
      // 墨水屏灰阶必须等窗口内容加载完才能设置（setWindowGrayScale 要求在 loadContent 之后调用）
      AppTheme.applyGrayScale(this.context, TalebookService.prefGet('theme_mode', 'system'));
      // 内容已加载（首帧已出）：再跑账号迁移与自动登录，避免拖慢 onCreate
      this.startDeferredStartupWork();
    });
    windowStage.getMainWindow((err, windowClass) => {
      if (err.code !== 0) {
        return;
      }
      WindowAbility.getInstance().initAvoidArea(windowClass);
      const systemBarProperties: window.SystemBarProperties = {
        statusBarContentColor: this.context.config.colorMode ? '#000000' : '#FFFFFF'
      };
      windowClass.setWindowSystemBarProperties(systemBarProperties).catch(() => {
        hilog.error(0x0000, TAG, 'setWindowSystemBarProperties failed');
      });
    });
    WindowAbility.getInstance().setWindowLayoutFullScreen(false);
    if (deviceInfo.deviceType === 'tablet') {
      WindowAbility.getInstance().setOrientation(windowStage, window.Orientation.AUTO_ROTATION_RESTRICTED);
    }
    WindowAbility.getInstance().initWindowSize();
  }

  onConfigurationUpdate(newConfig: Configuration): void {
    const colorMode: number | undefined = AppStorage.get('colorMode');
    if (colorMode !== newConfig.colorMode) {
      AppStorage.setOrCreate('colorMode', newConfig.colorMode);
    }
  }

  onWindowStageDestroy(): void {
    hilog.info(0x0000, TAG, 'Ability onWindowStageDestroy');
  }

  onForeground(): void {
    hilog.info(0x0000, TAG, 'Ability onForeground');
    ReadKitSession.resumeSession();
    // 后台回来先补空闲门票：否则首个原生请求必旧票撞 403（core 通道还看不到 status）
    void TalebookService.ensureFreshFnAccess().catch((e: Object) => logAsyncFailure('EntryAbility.ensureFreshFnAccess', e));
    void NotificationService.refreshUnreadCount().catch((e: Object) => logAsyncFailure('EntryAbility.refreshUnreadCount', e));
    DownloadTaskService.processQueue();
  }

  onBackground(): void {
    hilog.info(0x0000, TAG, 'Ability onBackground');
    // 退到后台只把阅读进度落盘。书架刷新留到回到前台 / 退出阅读器，避免后台整表重建。
    ReadKitSession.pauseSession();
    ReadKitSession.flushProgress(false);
    DownloadTaskService.flushPersist();
  }
}
