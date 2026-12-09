import { PageScaffold, EmptyState, LoadingState, SwipeDeleteAction, PrimaryButton, SecondaryButton, FilterChips, FilterChipItem } from '../components';
import { DownloadTask, DownloadTaskStatus, TalebookService } from '../services/TalebookService';
import { DownloadTaskService } from '../services/DownloadTaskService';
import { ReaderLauncher, ReaderOpenParams } from '../services/ReaderLauncher';
import { SoNovelService } from '../services/SoNovelService';
import { DateFormat } from '../utils/DateFormat';
import { AppRouter } from '../utils/AppRouter';

const FILTER_ALL: number = 0;
const FILTER_TALEBOOK: number = 1;
const FILTER_SONOVEL: number = 2;

@Entry
@Component
struct DownloadManagerPage {
  @State tasks: DownloadTask[] = [];
  @State filteredTasks: DownloadTask[] = [];
  @State loading: boolean = true;
  @State processing: boolean = false;
  @State filterIndex: number = FILTER_ALL;
  /** SoNovel 是否已配置：没配就不给「SoNovel」页签，也不把空态指向搜索页 */
  @State sonovelConfigured: boolean = false;
  @StorageProp('downloadTasksTick') @Watch('onTasksChanged') tasksTick: number = 0;
  /** 墨水屏模式：下载转圈改为不渲染——下方线性进度条与状态文字已表达进度。 */
  @StorageProp('eink_mode') private einkMode: boolean = false;
  @State filterItems: FilterChipItem[] = [];

  /** @throws 内部调用可能抛出异常，由调用方处理 */
  aboutToAppear(): void {
    this.refreshSonovelFilter();
    this.reloadTasks(true);
    this.processQueue();
  }

  /** @throws 内部调用可能抛出异常，由调用方处理 */
  onPageShow(): void {
    this.refreshSonovelFilter();
    this.reloadTasks(false);
    this.processQueue();
  }

  private refreshSonovelFilter(): void {
    this.sonovelConfigured = SoNovelService.isConfigured();
    const items: FilterChipItem[] = [
      { label: '全部', value: FILTER_ALL },
      { label: 'Talebook', value: FILTER_TALEBOOK },
    ];
    if (this.sonovelConfigured) {
      items.push({ label: 'SoNovel', value: FILTER_SONOVEL });
    }
    this.filterItems = items;
    // 页签消失时把选中项收回「全部」，否则会停在一个不存在的筛选上
    if (this.filterIndex === FILTER_SONOVEL && !this.sonovelConfigured) {
      this.filterIndex = FILTER_ALL;
    }
  }

  private onTasksChanged(): void {
    this.reloadTasks(false);
    this.syncProcessingState();
  }

  private syncProcessingState(): void {
    this.processing = DownloadTaskService.isProcessing() ||
      this.tasks.some((task: DownloadTask) =>
        task.status === 'downloading' || task.status === 'pending');
  }

  private reloadTasks(showLoading: boolean): void {
    if (showLoading) {
      this.loading = true;
    }
    this.tasks = DownloadTaskService.getTasks();
    this.applyFilter();
    this.syncProcessingState();
    this.loading = false;
  }

  private applyFilter(): void {
    if (this.filterIndex === FILTER_TALEBOOK) {
      this.filteredTasks = this.tasks.filter((task: DownloadTask) => task.kind === 'talebook');
      return;
    }
    if (this.filterIndex === FILTER_SONOVEL) {
      this.filteredTasks = this.tasks.filter((task: DownloadTask) => task.kind !== 'talebook');
      return;
    }
    this.filteredTasks = this.tasks.slice();
  }

  private onFilterChanged(value: number): void {
    this.filterIndex = value;
    this.applyFilter();
  }

  /** @throws 内部系统调用（提示弹窗）可能抛出，由调用方处理 */
  private processQueue(showFeedback: boolean = false): void {
    this.reloadTasks(false);
    const pendingCount = this.tasks.filter((task: DownloadTask) => task.status === 'pending').length;
    const downloadingCount = this.tasks.filter((task: DownloadTask) => task.status === 'downloading').length;

    if (pendingCount === 0 && downloadingCount === 0) {
      if (showFeedback) {
        this.getUIContext().getPromptAction().showToast({ message: '暂无待下载任务' });
      }
      this.syncProcessingState();
      return;
    }

    DownloadTaskService.processQueue();
    this.syncProcessingState();
    if (showFeedback) {
      const maxConcurrent = DownloadTaskService.maxConcurrentDownloads();
      const active = Math.min(downloadingCount + pendingCount, maxConcurrent);
      this.getUIContext().getPromptAction().showToast({
        message: pendingCount > 0
          ? `正在并发下载（最多 ${maxConcurrent} 本），${pendingCount} 本等待中`
          : `正在下载中（${active}/${maxConcurrent}）`,
      });
    }
  }

  /**
   * 清空已完成任务。
   * @throws 内部系统调用（提示弹窗）可能抛出，由调用方处理
   */
  private clearCompletedTasks(): void {
    const completedCount = this.tasks.filter((task: DownloadTask) => task.status === 'completed').length;
    DownloadTaskService.clearCompleted();
    this.reloadTasks(false);
    if (completedCount > 0) {
      this.getUIContext().getPromptAction().showToast({ message: `已清空 ${completedCount} 个已完成任务` });
    } else {
      this.getUIContext().getPromptAction().showToast({ message: '没有已完成任务' });
    }
  }

  /** @throws 内部系统调用（提示弹窗）可能抛出，由调用方处理 */
  private openTask(task: DownloadTask): void {
    if (task.status === 'completed') {
      if (task.kind === 'talebook') {
        this.getUIContext().getPromptAction().showToast({
          message: `《${task.title}》已下载并加入书架`,
        });
        return;
      }
      if (task.filePath.length > 0) {
        // 历史任务的本地成品仍可点开阅读；新任务不再拉回本地（见 completedHint）
        const params: ReaderOpenParams = {
          filePath: task.filePath,
          bookId: task.bookId,
          bookTitle: task.title,
          format: task.format,
          location: TalebookService.resolveSavedLocation(task.bookId, task.filePath),
        };
        if (!ReaderLauncher.open(this.getUIContext(), params)) {
          this.getUIContext().getPromptAction().showToast({
            message: ReaderLauncher.UNAVAILABLE_MESSAGE,
          });
        }
        return;
      }
      this.getUIContext().getPromptAction().showToast({
        message: `《${task.title}》已在 SoNovel 服务器下载完成，${task.message.length > 0 ? task.message : '已入云端书库'}，未自动加入本地书架`,
      });
      return;
    }
    if (task.status === 'failed') {
      this.getUIContext().getPromptAction().showToast({
        message: task.error.length > 0 ? task.error : '下载失败',
      });
      return;
    }
    if (task.status === 'pending') {
      this.getUIContext().getPromptAction().showToast({ message: '任务已排队，将按顺序下载' });
      this.processQueue(false);
      return;
    }
    if (task.status === 'downloading') {
      this.getUIContext().getPromptAction().showToast({
        message: task.message.length > 0 ? task.message : '正在下载中',
      });
    }
  }

  private showTaskActions(task: DownloadTask): void {
    if (task.status === 'failed') {
      this.getUIContext().getPromptAction().showActionMenu({
        title: task.title,
        buttons: [
          { text: '重试', color: '#007DFF' },
          { text: '删除', color: '#E84026' },
        ],
      }).then((result) => {
        if (result.index === 0) {
          DownloadTaskService.retry(task.id);
          this.processQueue(false);
        } else if (result.index === 1) {
          DownloadTaskService.remove(task.id);
        }
      }).catch(() => {});
      return;
    }
    if (task.status === 'completed') {
      this.getUIContext().getPromptAction().showActionMenu({
        title: task.title,
        buttons: [
          { text: '删除', color: '#E84026' },
        ],
      }).then((result) => {
        if (result.index === 0) {
          DownloadTaskService.remove(task.id);
        }
      }).catch(() => {});
    }
  }

  /** @throws 内部系统调用（提示弹窗）可能抛出，由调用方处理 */
  private deleteTask(task: DownloadTask): void {
    DownloadTaskService.remove(task.id);
    this.tasks = this.tasks.filter((item) => item.id !== task.id);
    this.getUIContext().getPromptAction().showToast({ message: '已删除' });
  }

  @Builder
  deleteAction(task: DownloadTask) {
    SwipeDeleteAction({ onDelete: () => this.deleteTask(task) });
  }

  private statusColor(status: DownloadTaskStatus): ResourceColor {
    if (status === 'completed') {
      return $r('app.color.brand_primary');
    }
    if (status === 'failed') {
      // 深色下 #E84026 对比不足，走自适应 error 令牌（#FF9500 下载中为亮橙、深底可读，保留）
      return $r('app.color.error');
    }
    if (status === 'downloading') {
      return '#FF9500';
    }
    return $r('app.color.text_secondary');
  }

  /**
   * 完成态的次要说明：文案主体取 task.message（由完成钩子写入），UI 不硬编码书库结果；
   * 仅 SoNovel 任务展示，Talebook 完成仍是「已加入书架」旧口径。
   */
  private completedHint(task: DownloadTask): string {
    if (task.kind === 'talebook' || task.status !== 'completed' || task.message.length === 0) {
      return '';
    }
    return `${task.message} · 未自动加入本地书架`;
  }

  private taskSubtitle(task: DownloadTask): string {
    if (task.status === 'downloading' && task.message.length > 0) {
      return task.message;
    }
    return `${DownloadTaskService.statusLabel(task.status)} · ${DateFormat.formatDateTime(task.updatedAt)}`;
  }

  @Builder
  taskItem(task: DownloadTask) {
    Row({ space: 12 }) {
      Column({ space: 4 }) {
        Text(task.title)
          .fontSize(16)
          .fontColor($r('app.color.text_primary'))
          .maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis });
        Text(`${task.author} · ${DownloadTaskService.kindLabel(task.kind)} · ${task.sourceName}`)
          .fontSize(13)
          .fontColor($r('app.color.text_secondary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis });
        Text(this.taskSubtitle(task))
          .fontSize(12)
          .fontColor(this.statusColor(task.status));
        if (this.completedHint(task).length > 0) {
          Text(this.completedHint(task))
            .fontSize(12)
            .fontColor($r('app.color.text_tertiary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis });
        }
        if (task.status === 'downloading' && task.progress >= 0) {
          Progress({ value: task.progress, total: 100, type: ProgressType.Linear })
            .width('100%')
            .height(4)
            .color($r('app.color.brand_primary'));
        }
        if (task.error.length > 0 && task.status === 'failed') {
          Text(task.error)
            .fontSize(12)
            .fontColor($r('app.color.error'))
            .maxLines(2)
            .textOverflow({ overflow: TextOverflow.Ellipsis });
        }
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1);

      if (task.status === 'downloading') {
        if (!this.einkMode) {
          LoadingProgress()
            .width(24)
            .height(24)
            .color($r('app.color.brand_primary'));
        }
      } else if (task.status === 'completed') {
        SymbolGlyph($r('sys.symbol.checkmark_circle_fill'))
          .fontSize(20)
          .fontColor([$r('app.color.brand_primary')]);
      }
    }
    .width('100%')
    .padding(16)
    .onClick(() => this.openTask(task))
    .gesture(
      LongPressGesture({ repeat: false })
        .onAction(() => this.showTaskActions(task)),
    );
  }

  @Builder
  managerContent() {
    Column({ space: 12 }) {
      Row({ space: 8 }) {
        PrimaryButton({
          label: this.processing ? '下载中...' : '开始下载',
          fullWidth: false,
          buttonEnabled: true,
          onTap: () => this.processQueue(true),
        })
          .layoutWeight(1);
        SecondaryButton({
          label: '清空已完成',
          fullWidth: false,
          compact: true,
          onTap: () => this.clearCompletedTasks(),
        })
          .layoutWeight(1);
      }
      .width('100%');

      FilterChips({
        items: this.filterItems,
        selected: $filterIndex,
        onChange: (value: number) => this.onFilterChanged(value),
      })
        .width('100%');

      Text(`最多 ${DownloadTaskService.maxConcurrentDownloads()} 本并发下载，Talebook 下载完成后自动加入书架`)
        .fontSize(12)
        .fontColor($r('app.color.text_tertiary'))
        .width('100%');

      Text('SoNovel 由服务器转换，完成后自动进入云端书库，不会自动写入本地书架；加入本地书架需用户显式操作')
        .fontSize(12)
        .fontColor($r('app.color.text_tertiary'))
        .width('100%');

      if (this.loading) {
        LoadingState({});
      } else if (this.filteredTasks.length === 0) {
        EmptyState({
          message: this.tasks.length === 0 ? '暂无下载任务' : '当前筛选无任务',
          detail: this.filterIndex === FILTER_TALEBOOK
            ? '在 Talebook 书籍详情页点击下载'
            : this.filterIndex === FILTER_SONOVEL
              ? '在 SoNovel 搜索页选择书籍并下载'
              : (this.sonovelConfigured
                ? 'Talebook 详情页或 SoNovel 搜索页均可添加任务'
                : '在 Talebook 书籍详情页点击下载'),
          actionLabel: this.filterIndex === FILTER_TALEBOOK || !this.sonovelConfigured ? '去书库' : '去搜索',
          onAction: () => AppRouter.pushUrl(this.getUIContext(), {
            url: this.filterIndex === FILTER_TALEBOOK || !this.sonovelConfigured
              ? 'pages/MainTabs'
              : 'pages/SoNovelSearchPage',
          }),
        });
      } else {
        List({ space: 8 }) {
          ForEach(this.filteredTasks, (task: DownloadTask) => {
            ListItem() {
              this.taskItem(task);
            }
            .borderRadius($r('app.float.card_radius'))
            .backgroundColor($r('app.color.card_background'))
            .swipeAction({
              end: {
                builder: () => {
                  this.deleteAction(task);
                },
              },
            });
          // key 必须含会原地变化的展示字段：DownloadTaskService 直接改 tasksCache 里的
          // status/progress/message/error（不换对象），只按 id 做 key 时 ListItem 会复用旧节点，
          // 页面停留期间完成态/进度/失败原因都不重建，必须重进页面才看到。
          }, (task: DownloadTask) => `${task.id}|${task.status}|${task.progress}|${task.message}|${task.error}`);
        }
        .layoutWeight(1)
        .width('100%');
      }
    }
    .width('100%')
    .height('100%')
    .padding($r('app.float.page_padding'));
  }

  build() {
    Column() {
      PageScaffold({
        title: '下载管理',
        showBack: true,
        content: () => {
          this.managerContent();
        },
      });
    }
    .width('100%')
    .height('100%');
  }
}
