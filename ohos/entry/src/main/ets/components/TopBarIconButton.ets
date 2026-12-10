/**
 * 顶栏图标按钮：圆形底 + 可选数量角标，触控区取 `button_height`（48vp）满足 ≥44。
 *
 * 三个导航页右上角共用（设置页个人中心 / 书架页通知 / 小说页下载管理），
 * 避免每页各写一份圆底与角标样式；尺寸全部走既有间距令牌，不新增硬编码。
 */
@Component
export struct TopBarIconButton {
  icon: Resource = $r('sys.symbol.circle');
  /** 角标文字；空串表示不显示角标。 */
  badgeText: string = '';
  /** 'plain' 卡片底 + 次级色图标；'brand' 浅蓝底 + 主色图标（强调入口）。 */
  tint: string = 'plain';
  /** 无障碍朗读文本（图标按钮没有可见文字，读屏需要它）。 */
  label: string = '';
  onTap?: () => void;

  private glyphColor(): ResourceColor {
    return this.tint === 'brand' ? $r('app.color.brand_primary') : $r('app.color.text_secondary');
  }

  private circleBackground(): ResourceColor {
    return this.tint === 'brand' ? $r('app.color.brand_primary_light') : $r('app.color.card_background');
  }

  build() {
    Stack({ alignContent: Alignment.TopEnd }) {
      Row() {
        SymbolGlyph(this.icon)
          .fontSize(18)
          .fontColor([this.glyphColor()]);
      }
      .width($r('app.float.button_height'))
      .height($r('app.float.button_height'))
      .justifyContent(FlexAlign.Center)
      .borderRadius($r('app.float.button_height'))
      .backgroundColor(this.circleBackground())
      .accessibilityText(this.label)
      .onClick(() => {
        if (this.onTap !== undefined) {
          this.onTap();
        }
      });
      if (this.badgeText.length > 0) {
        Text(this.badgeText)
          .fontSize(10)
          .fontColor($r('app.color.on_brand'))
          .padding({ left: 5, right: 5, top: 1, bottom: 1 })
          .borderRadius($r('app.float.badge_radius'))
          .backgroundColor($r('app.color.brand_primary'));
      }
    }
    .width($r('app.float.button_height'))
    .height($r('app.float.button_height'));
  }
}
