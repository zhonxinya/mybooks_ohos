import { display } from '@kit.ArkUI';
import { BookGridCard } from './BookGridCard';
import { BookListItem, BookListItemData } from './BookListItem';
import { LoadingState } from './LoadingState';
import { BookCatalogDataSource } from './BookCatalogDataSource';

/**
 * 响应式列数（宽屏断点，vp）：窄屏 3 / 中屏 4 / 宽屏 5 / 平板及以上 6。
 *
 * 列数只由 `columnCount()` 推导：列模板、表头/加载项跨列、预加载阈值都跟着它走，
 * 避免改列数时漏改表头跨列（旧 bug：推荐区只占前两列宽、被挤到屏幕左侧）。
 */
const GRID_BREAKPOINT_MEDIUM_VP: number = 600;
const GRID_BREAKPOINT_WIDE_VP: number = 840;
const GRID_BREAKPOINT_XL_VP: number = 1280;
const GRID_COLUMN_GAP: number = 12;
const GRID_ROW_GAP: number = 14;

function buildColumnsTemplate(columns: number): string {
  const parts: string[] = [];
  for (let i = 0; i < columns; i++) {
    parts.push('1fr');
  }
  return parts.join(' ');
}

@Component
export struct BookCatalogView {
  @Prop @Watch('onItemsChanged') items: BookListItemData[] = [];
  @Prop isListMode: boolean = false;
  @Prop loadingMore: boolean = false;
  /** WindowAbility 写入的窗口宽度（px）；窄屏/宽屏切换时由 AppStorage 触发重绘。 */
  @StorageLink('windowWidth') private windowWidth: number = 0;
  @BuilderParam header: () => void = this.emptyHeader;
  /** 可选：列表/网格项前缀（多选勾选框）。不传时观望感与原来完全一致。 */
  @BuilderParam itemPrefix: (item: BookListItemData) => void = this.emptyItemPrefix;
  onItemTap: (item: BookListItemData) => void = () => {};
  onItemLongPress: (item: BookListItemData) => void = () => {};
  onLoadMore: () => void = () => {};
  private scrollController: Scroller = new Scroller();
  private dataSource: BookCatalogDataSource = new BookCatalogDataSource();

  /** 用真实窗口宽度（px→vp）选列数；未初始化时回落到基线 3 列。 */
  private columnCount(): number {
    let widthVp: number = this.windowWidth;
    try {
      const density: number = display.getDefaultDisplaySync().scaledDensity;
      if (density > 0) {
        widthVp = this.windowWidth / density;
      }
    } catch (_error) {
    }
    if (widthVp >= GRID_BREAKPOINT_XL_VP) {
      return 6;
    }
    if (widthVp >= GRID_BREAKPOINT_WIDE_VP) {
      return 5;
    }
    if (widthVp >= GRID_BREAKPOINT_MEDIUM_VP) {
      return 4;
    }
    return 3;
  }

  @Builder
  emptyHeader() {
  }

  @Builder
  emptyItemPrefix(_item: BookListItemData) {
  }

  aboutToAppear(): void {
    this.dataSource.update(this.items);
  }

  onItemsChanged(): void {
    this.dataSource.sync(this.items);
  }

  build() {
    if (this.isListMode) {
      List({ scroller: this.scrollController, space: 8 }) {
        ListItem() {
          this.header();
        }
        LazyForEach(this.dataSource, (item: BookListItemData) => {
          ListItem() {
            Row() {
              this.itemPrefix(item);
              BookListItem({
                item: item,
                onTap: () => this.onItemTap(item),
              })
                .reuseId('book-list-item')
                .layoutWeight(1)
                .gesture(
                  LongPressGesture({ repeat: false })
                    .onAction(() => this.onItemLongPress(item)),
                );
            }
            .alignItems(VerticalAlign.Center);
          }
          .height($r('app.float.list_item_height'))
          .padding({ left: 16, right: 16 })
          // key 必须包含行内会变化的字段：角标（如「已入库」）是异步补齐的，
          // 元数据同步（#1638）改 title/author/cover 后同样必须重建行——key 直接用
          // DataSource.fingerprint，与 sync 的变更检测共用同一套字段，不再两处漏抄
        }, (item: BookListItemData) => `list-${BookCatalogDataSource.fingerprint(item)}`);
        if (this.loadingMore) {
          ListItem() {
            LoadingState({ hint: '加载更多...' });
          }
        }
      }
      .layoutWeight(1)
      .width('100%')
      .divider({ strokeWidth: 0.5, color: $r('app.color.divider') })
      .cachedCount(8)
      .onReachEnd(() => this.onLoadMore());
    } else {
      Grid() {
        GridItem() {
          Column() {
            this.header();
          }
          .width('100%')
          .padding({ left: 0, right: 0 });
        }
        .columnStart(0)
        .columnEnd(this.columnCount() - 1)

        LazyForEach(this.dataSource, (item: BookListItemData) => {
          GridItem() {
            Stack({ alignContent: Alignment.TopStart }) {
              BookGridCard({
                title: item.title,
                author: item.author ?? '',
                cover: item.cover ?? '',
                format: item.format ?? '',
                subtitle: item.subtitle ?? '',
                badge: item.badge ?? '',
                onTap: () => this.onItemTap(item),
                onLongPress: () => this.onItemLongPress(item),
              })
                .reuseId('book-grid-card');
              this.itemPrefix(item);
            }
            .width('100%')
            .height('100%');
          }
        }, (item: BookListItemData) => `grid-${BookCatalogDataSource.fingerprint(item)}`);

        if (this.loadingMore) {
          GridItem() {
            LoadingState({ hint: '加载更多...' });
          }
          .columnStart(0)
          .columnEnd(this.columnCount() - 1)
        }
      }
      .columnsTemplate(buildColumnsTemplate(this.columnCount()))
      .columnsGap(GRID_COLUMN_GAP)
      .rowsGap(GRID_ROW_GAP)
      .padding({ left: 16, right: 16, bottom: 16 })
      .cachedCount(12)
      .layoutWeight(1)
      .width('100%')
      .onScrollIndex((_first: number, last: number) => {
        if (last >= this.dataSource.totalCount() - this.columnCount() * 2) {
          this.onLoadMore();
        }
      });
    }
  }
}
