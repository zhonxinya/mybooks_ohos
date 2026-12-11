/**
 * 书架批量选择/删除视图（W865）。
 *
 * 自包含：选中集合、勾选框、全选/反选、底部操作栏、二次确认、结果分类展示都在这里。
 * 两区语义由调用方注入的 onDelete 决定（本地删本地记录 / 服务端只移出书架），本组件不碰存储。
 *
 * 设计约束：
 * - 多选入口只有一种（由宿主顶栏的单一按钮切换 selectMode），不再叠加长按/编辑按钮两套。
 * - 确认前绝不调用 onDelete；确认文案由宿主按 onDelete 语义注入（本地删除不可恢复 /
 *   服务端移出书仍留书库），{count} 占位准确条数。
 * - 删除结果分成功/失败，失败原因可读（由 BatchDeleteService 分类）。
 */
import { BookListItemData } from './BookListItem';
import { BookCatalogView } from './BookCatalogView';
import { BatchDeleteResult } from '../services/BatchDeleteService';

@Builder
function emptyBatchHeader(): void {
}

@Component
export struct BatchSelectView {
  @Prop items: BookListItemData[] = [];
  @Prop isListMode: boolean = false;
  @Prop loadingMore: boolean = false;
  @BuilderParam header: () => void = emptyBatchHeader;
  /** 多选入口文案；空串时不显示入口（由宿主决定是否允许批量删除，如空态/有声书页）。 */
  @Prop entryLabel: string = '批量删除';
  /** 二次确认文案可注入：本地=删除不可恢复，服务端=移出且书仍留书库。 */
  @Prop confirmTitle: string = '批量删除';
  @Prop confirmMessage: string = '确定删除选中的 {count} 本书？此操作不可恢复。';
  @Prop confirmAction: string = '删除';
  /** 多选态由组件自持：唯一入口就是顶部这条「批量删除」，不叠加长按/编辑两套。 */
  @State private selectMode: boolean = false;
  onItemTap: (item: BookListItemData) => void = () => {};
  /** 单本管理（详情/阅读/单删）长按需保留：它不是多选入口，不与批量删除冲突。 */
  onItemLongPress: (item: BookListItemData) => void = () => {};
  onLoadMore: () => void = () => {};
  /** 宿主执行删除并返回分类结果（本地/服务端语义由宿主决定）。 */
  onDelete: (ids: string[], titles: Record<string, string>) => Promise<BatchDeleteResult> =
    async (): Promise<BatchDeleteResult> => {
      return { requested: 0, successCount: 0, failCount: 0, succeeded: [], failed: [], stillPresent: [], verified: true };
    };
  @State private checkedIds: string[] = [];
  @State private resultText: string = '';
  @State private showResult: boolean = false;

  private isChecked(id: string): boolean {
    return this.checkedIds.indexOf(id) >= 0;
  }

  private toggle(id: string): void {
    const next: string[] = this.checkedIds.slice();
    const at: number = next.indexOf(id);
    if (at >= 0) {
      next.splice(at, 1);
    } else {
      next.push(id);
    }
    this.checkedIds = next;
  }

  private selectAll(): void {
    const ids: string[] = this.items.map((item: BookListItemData): string => item.id);
    this.checkedIds = this.isAllChecked() ? [] : ids;
  }

  private isAllChecked(): boolean {
    return this.items.length > 0 && this.checkedIds.length === this.items.length;
  }

  private titlesOf(ids: string[]): Record<string, string> {
    const titles: Record<string, string> = {};
    for (const item of this.items) {
      if (ids.indexOf(item.id) >= 0) {
        titles[item.id] = item.title;
      }
    }
    return titles;
  }

  /** 二次确认：宿主注入文案 + 准确条数；确认前不删。 */
  private confirmDelete(): void {
    const count: number = this.checkedIds.length;
    if (count === 0) {
      return;
    }
    const ids: string[] = this.checkedIds.slice();
    const titles: Record<string, string> = this.titlesOf(ids);
    this.getUIContext().showAlertDialog({
      title: this.confirmTitle,
      message: this.confirmMessage.replace('{count}', `${count}`),
      primaryButton: {
        value: this.confirmAction,
        action: () => {
          void this.runDelete(ids, titles);
        },
      },
      secondaryButton: { value: '取消', action: () => {} },
    });
  }

  private async runDelete(ids: string[], titles: Record<string, string>): Promise<void> {
    try {
      const result: BatchDeleteResult = await this.onDelete(ids, titles);
      this.resultText = BatchSelectView.formatResult(result);
    } catch (error) {
      this.resultText = '删除失败：接口调用异常';
    }
    this.checkedIds = [];
    this.selectMode = false;
    this.showResult = true;
  }

  /** 结果文案：与 BatchDeleteService.resultText 同源的展示口径。 */
  private static formatResult(result: BatchDeleteResult): string {
    let text = `成功 ${result.successCount} 本`;
    if (result.failCount > 0) {
      text += `，失败 ${result.failCount} 本`;
      const reasons: string[] = result.failed.map((f): string => `${f.title}（${f.reason}）`);
      text += '：' + reasons.join('；');
    }
    if (!result.verified) {
      text += '；读回校验未完成，请刷新确认';
    } else if (result.stillPresent.length > 0) {
      text += `；读回仍有 ${result.stillPresent.length} 本未删净`;
    }
    return text;
  }

  @Builder
  checkboxFor(item: BookListItemData) {
    if (this.selectMode) {
      Toggle({ type: ToggleType.Checkbox, isOn: this.isChecked(item.id) })
        .selectedColor($r('app.color.error'))
        .onChange(() => this.toggle(item.id))
        .width(28)
        .height(28)
        .margin({ right: 4 });
    }
  }

  build() {
    Column() {
      if (!this.selectMode && this.entryLabel.length > 0 && this.items.length > 0) {
        Row() {
          Text(this.entryLabel)
            .fontSize(13)
            .fontColor($r('app.color.brand_primary'));
        }
        .width('100%')
        .justifyContent(FlexAlign.End)
        .padding({ left: 16, right: 16, top: 4, bottom: 4 })
        .onClick(() => {
          this.checkedIds = [];
          this.selectMode = true;
        });
      }
      BookCatalogView({
        items: this.items,
        isListMode: this.isListMode,
        loadingMore: this.loadingMore,
        header: (): void => this.header(),
        onItemTap: (item: BookListItemData): void => {
          if (this.selectMode) {
            this.toggle(item.id);
          } else {
            this.onItemTap(item);
          }
        },
        onItemLongPress: (item: BookListItemData): void => {
          if (!this.selectMode) {
            this.onItemLongPress(item);
          }
        },
        onLoadMore: (): void => this.onLoadMore(),
        itemPrefix: (item: BookListItemData): void => this.checkboxFor(item),
      });
      if (this.selectMode) {
        this.bottomBar();
      }
      if (this.showResult) {
        this.resultBar();
      }
    }
    .width('100%')
    .layoutWeight(1);
  }

  @Builder
  bottomBar() {
    Row() {
      Text(this.isAllChecked() ? '取消全选' : '全选')
        .fontSize(14)
        .fontColor($r('app.color.brand_primary'))
        .padding({ left: 16, right: 16, top: 12, bottom: 12 })
        .onClick(() => this.selectAll());
      Text(`已选 ${this.checkedIds.length} 本`)
        .fontSize(14)
        .fontColor($r('app.color.text_secondary'))
        .layoutWeight(1);
      Text('删除')
        .fontSize(14)
        .fontColor(this.checkedIds.length > 0 ? $r('app.color.error') : $r('app.color.text_tertiary'))
        .padding({ left: 16, right: 16, top: 12, bottom: 12 })
        .onClick(() => this.confirmDelete());
      Text('取消')
        .fontSize(14)
        .fontColor($r('app.color.text_secondary'))
        .padding({ left: 12, right: 16, top: 12, bottom: 12 })
        .onClick(() => {
          this.checkedIds = [];
          this.selectMode = false;
        });
    }
    .width('100%')
    .height(48)
    .alignItems(VerticalAlign.Center)
    .backgroundColor($r('app.color.card_background'));
  }

  @Builder
  resultBar() {
    Row() {
      Text(this.resultText)
        .fontSize(12)
        .fontColor($r('app.color.text_secondary'))
        .maxLines(3)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
        .layoutWeight(1);
      Text('知道了')
        .fontSize(13)
        .fontColor($r('app.color.brand_primary'))
        .padding({ left: 12, top: 8, bottom: 8 })
        .onClick(() => {
          this.showResult = false;
        });
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 8, bottom: 8 })
    .backgroundColor($r('app.color.card_background'));
  }
}
