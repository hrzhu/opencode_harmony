import { ChatRouteParam } from '../navigation/RouteNames';

@Builder
export function ChatPageBuilder(): void {
  ChatPage();
}

/**
 * 会话对话页（Phase 2 安全路由占位容器，完整增量流式 Markdown 与权限审批停靠卡在 Phase 3 实现）
 */
@ComponentV2
export struct ChatPage {
  @Local sessionId: string = '';
  @Local sessionTitle: string = '会话详情';
  @Local sessionDirectory: string = '';
  private navStack: NavPathStack = new NavPathStack();

  build() {
    NavDestination() {
      Column() {
        Column({ space: 16 }) {
          Column({ space: 8 }) {
            Text(this.sessionTitle.length > 0 ? this.sessionTitle : '未命名会话')
              .fontSize(18)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('sys.color.font_primary'))
              .width('100%')

            if (this.sessionId.length > 0) {
              Text(`会话 ID：${this.sessionId}`)
                .fontSize(13)
                .fontColor($r('sys.color.font_secondary'))
                .width('100%')
            }

            if (this.sessionDirectory.length > 0) {
              Text(`工作区：${this.sessionDirectory}`)
                .fontSize(13)
                .fontColor($r('sys.color.font_secondary'))
                .width('100%')
            }
          }
          .width('100%')
          .padding(16)
          .borderRadius(16)
          .backgroundColor($r('sys.color.comp_background_list_card'))

          Column({ space: 10 }) {
            Text('流式对话与权限审批视图将在 Phase 3 接入')
              .fontSize(15)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('sys.color.font_primary'))
              .width('100%')

            Text('当前已完成局域网主机配对、SSE 实时连接中枢与会话列表同步。您可返回首页切换会话或管理局域网连接。')
              .fontSize(13)
              .lineHeight(20)
              .fontColor($r('sys.color.font_secondary'))
              .width('100%')

            Button('返回会话列表', { type: ButtonType.Capsule, stateEffect: true })
              .width('100%')
              .constraintSize({ minHeight: 44 })
              .margin({ top: 6 })
              .onClick(() => {
                if (this.navStack.size() > 0) {
                  this.navStack.pop(true);
                }
              })
          }
          .width('100%')
          .padding(16)
          .borderRadius(16)
          .backgroundColor($r('sys.color.comp_background_list_card'))
        }
        .width('100%')
        .constraintSize({ maxWidth: 640 })
        .padding({ left: 16, right: 16, top: 16, bottom: 24 })
      }
      .width('100%')
      .height('100%')
      .alignItems(HorizontalAlign.Center)
      .backgroundColor($r('sys.color.background_secondary'))
    }
    .title(this.sessionTitle.length > 0 ? this.sessionTitle : '会话详情')
    .onReady((context: NavDestinationContext) => {
      this.navStack = context.pathStack;
      const paramObj: Object | undefined = context.pathInfo.param as Object | undefined;
      if (paramObj !== undefined) {
        const routeParam: ChatRouteParam = paramObj as ChatRouteParam;
        this.sessionId = routeParam.sessionId ?? '';
        if (routeParam.title !== undefined && routeParam.title.trim().length > 0) {
          this.sessionTitle = routeParam.title.trim();
        }
        this.sessionDirectory = routeParam.directory ?? '';
      }
    })
  }
}
