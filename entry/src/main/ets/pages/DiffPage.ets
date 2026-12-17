import { DiffRouteParam } from '../navigation/RouteNames';

@Builder
export function DiffPageBuilder(): void {
  DiffPage();
}

/**
 * 行级 Unified Diff 审查页（Phase 2 安全路由占位容器，完整虚拟化 Diff 查看器在 Phase 4 实现）
 */
@ComponentV2
export struct DiffPage {
  @Local sessionId: string = '';
  @Local sessionTitle: string = '代码变更审查';
  private navStack: NavPathStack = new NavPathStack();

  build() {
    NavDestination() {
      Column() {
        Column({ space: 12 }) {
          Text('行级 Unified Diff 审查器将在 Phase 4 接入')
            .fontSize(15)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('sys.color.font_primary'))
            .width('100%')

          if (this.sessionId.length > 0) {
            Text(`关联会话 ID：${this.sessionId}`)
              .fontSize(13)
              .fontColor($r('sys.color.font_secondary'))
              .width('100%')
          }

          Button('返回上一页', { type: ButtonType.Capsule, stateEffect: true })
            .width('100%')
            .constraintSize({ minHeight: 44 })
            .margin({ top: 8 })
            .onClick(() => {
              if (this.navStack.size() > 0) {
                this.navStack.pop(true);
              }
            })
        }
        .width('100%')
        .constraintSize({ maxWidth: 640 })
        .padding(16)
        .margin({ left: 16, right: 16, top: 16 })
        .borderRadius(16)
        .backgroundColor($r('sys.color.comp_background_list_card'))
      }
      .width('100%')
      .height('100%')
      .alignItems(HorizontalAlign.Center)
      .backgroundColor($r('sys.color.background_secondary'))
    }
    .title(this.sessionTitle)
    .onReady((context: NavDestinationContext) => {
      this.navStack = context.pathStack;
      const paramObj: Object | undefined = context.pathInfo.param as Object | undefined;
      if (paramObj !== undefined) {
        const routeParam: DiffRouteParam = paramObj as DiffRouteParam;
        this.sessionId = routeParam.sessionId ?? '';
        if (routeParam.title !== undefined && routeParam.title.trim().length > 0) {
          this.sessionTitle = `${routeParam.title.trim()} · 变更`;
        }
      }
    })
  }
}
