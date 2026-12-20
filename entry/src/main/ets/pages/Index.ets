import {
  ServerProfile,
  SessionDto,
  SessionRunState,
  SseConnectionState
} from 'core_model';
import { appSessionHost } from '../app/AppSessionHost';
import { ApprovalQueueItem } from '../feature_chat/permission/PermissionQueueStore';
import { appNavigator } from '../navigation/AppNavigator';

/**
 * Opencode Remote 首页根容器（PRD 第 5.3 & 6 节）
 *
 * - 根组件为系统 Navigation(appNavigator.pathStack)，显式锁定 NavigationMode.Stack，配合 route_map.json
 * - 主标题固定为 "Opencode Remote"
 * - 未连接态：响应式居中引导卡（constraintSize({ maxWidth: 560 })），提供连接主机主入口与内置局域网排错说明折叠区
 * - 已连接态：顶部连接与 SSE 状态条、跨会话待审批权限常驻提醒条、支持下拉刷新的会话列表（标题、工作区目录、busy 运行态）、右上角新建会话与切换主机/设置入口
 */
@Entry
@ComponentV2
struct Index {
  @Local showInlineTroubleshooting: boolean = false;
  @Local refreshingList: boolean = false;
  @Local reconnectingServerId: string = '';

  private showToastSafe(message: string): void {
    try {
      this.getUIContext().getPromptAction().showToast({
        message: message,
        duration: 2000
      });
    } catch {
      // 忽略异常
    }
  }

  private async handlePullToRefresh(): Promise<void> {
    this.refreshingList = true;
    try {
      await appSessionHost.refreshSessions();
    } finally {
      this.refreshingList = false;
    }
  }

  private async handleCreateSessionAndEnter(): Promise<void> {
    if (!appSessionHost.hasActiveConnection() || appSessionHost.creatingSession) {
      return;
    }
    try {
      const created: SessionDto = await appSessionHost.createNewSession();
      appSessionHost.nextSessionLoadEpoch(created.id);
      appNavigator.openChat({
        sessionId: created.id,
        title: Index.resolveSessionTitle(created),
        directory: Index.resolveSessionDirectory(created)
      });
    } catch (err) {
      const msg: string = err instanceof Error ? err.message : '新建会话失败';
      this.showToastSafe(msg);
    }
  }

  private handleSelectSession(session: SessionDto): void {
    appSessionHost.nextSessionLoadEpoch(session.id);
    appNavigator.openChat({
      sessionId: session.id,
      title: Index.resolveSessionTitle(session),
      directory: Index.resolveSessionDirectory(session)
    });
  }

  private handleJumpToPendingPermission(): void {
    const topItem: ApprovalQueueItem | undefined = appSessionHost.permissionQueue.getTopItem();
    if (topItem === undefined) {
      return;
    }
    appSessionHost.permissionQueue.selectById(topItem.id);
    let matchedTitle: string = topItem.kind === 'form' ? '待确认会话' : '待审批会话';
    let matchedDir: string = '';
    for (let i: number = 0; i < appSessionHost.sessions.length; i++) {
      const item: SessionDto = appSessionHost.sessions[i];
      if (item.id === topItem.sessionId) {
        matchedTitle = Index.resolveSessionTitle(item);
        matchedDir = Index.resolveSessionDirectory(item);
        break;
      }
    }
    appSessionHost.nextSessionLoadEpoch(topItem.sessionId);
    appNavigator.openChat({
      sessionId: topItem.sessionId,
      title: matchedTitle,
      directory: matchedDir
    });
  }

  private static resolveSessionTitle(session: SessionDto): string {
    const trimmed: string = typeof session.title === 'string' ? session.title.trim() : '';
    if (trimmed.length > 0) {
      return trimmed;
    }
    const safeId: string = typeof session.id === 'string' ? session.id.trim() : '';
    return safeId.length > 0 ? `会话 ${safeId.slice(0, 8)}` : '新建会话';
  }

  private static resolveSessionDirectory(session: SessionDto): string {
    const locDir: string = session.location?.directory ?? '';
    if (locDir.trim().length > 0) {
      return locDir.trim();
    }
    const directDir: string = session.directory ?? '';
    return directDir.trim();
  }

  private static formatRelativeUpdatedTime(timestampMs: number): string {
    if (timestampMs <= 0) {
      return '';
    }
    // 兼容秒级与毫秒级时间戳
    const normalizedMs: number = timestampMs < 100000000000 ? timestampMs * 1000 : timestampMs;
    const diffSec: number = Math.floor((Date.now() - normalizedMs) / 1000);
    if (diffSec < 60) {
      return '刚刚';
    }
    const diffMin: number = Math.floor(diffSec / 60);
    if (diffMin < 60) {
      return `${diffMin} 分钟前`;
    }
    const diffHour: number = Math.floor(diffMin / 60);
    if (diffHour < 24) {
      return `${diffHour} 小时前`;
    }
    const date: Date = new Date(normalizedMs);
    const month: string = (date.getMonth() + 1).toString().padStart(2, '0');
    const day: string = date.getDate().toString().padStart(2, '0');
    return `${month}-${day}`;
  }

  private static formatSseStateLabel(state: SseConnectionState): string {
    if (state === 'CONNECTED') {
      return '实时流在线';
    }
    if (state === 'CONNECTING') {
      return '正在建链...';
    }
    if (state === 'RECONNECTING') {
      return '断线重连中...';
    }
    if (state === 'SUSPENDED_BACKGROUND') {
      return '后台节能挂起';
    }
    if (state === 'FATAL_AUTH_ERROR') {
      return '鉴权或协议异常';
    }
    return '未连接';
  }

  private static resolveSseStateColor(state: SseConnectionState): Resource {
    if (state === 'CONNECTED') {
      return $r('sys.color.confirm');
    }
    if (state === 'FATAL_AUTH_ERROR') {
      return $r('sys.color.alert');
    }
    if (state === 'CONNECTING' || state === 'RECONNECTING') {
      return $r('sys.color.warning');
    }
    return $r('sys.color.font_tertiary');
  }

  @Builder
  private buildTopActionToolbar(): void {
    Row({ space: 6 }) {
      if (appSessionHost.hasActiveConnection()) {
        Button({ type: ButtonType.Circle, stateEffect: true }) {
          if (appSessionHost.creatingSession) {
            LoadingProgress()
              .width(18)
              .height(18)
              .color($r('sys.color.font_primary'))
          } else {
            SymbolGlyph($r('sys.symbol.plus'))
              .fontSize(20)
              .fontColor([$r('sys.color.font_primary')])
          }
        }
        .width(40)
        .height(40)
        .backgroundColor($r('sys.color.comp_background_tertiary'))
        .accessibilityText(appSessionHost.creatingSession ? '正在新建会话' : '新建会话')
        .enabled(!appSessionHost.creatingSession)
        .onClick(() => {
          this.handleCreateSessionAndEnter();
        })
      }

      Button({ type: ButtonType.Circle, stateEffect: true }) {
        SymbolGlyph($r('sys.symbol.ohos_wifi'))
          .fontSize(20)
          .fontColor([$r('sys.color.font_primary')])
      }
      .width(40)
      .height(40)
      .backgroundColor($r('sys.color.comp_background_tertiary'))
      .accessibilityText(appSessionHost.hasActiveConnection() ? '切换或管理局域网主机' : '连接局域网主机')
      .onClick(() => {
        appNavigator.pushConnect();
      })

      Button({ type: ButtonType.Circle, stateEffect: true }) {
        SymbolGlyph($r('sys.symbol.gearshape'))
          .fontSize(20)
          .fontColor([$r('sys.color.font_primary')])
      }
      .width(40)
      .height(40)
      .backgroundColor($r('sys.color.comp_background_tertiary'))
      .accessibilityText('设置与局域网排错指南')
      .onClick(() => {
        appNavigator.pushSettings();
      })
    }
    .height('100%')
    .padding({ right: 12 })
    .alignItems(VerticalAlign.Center)
  }

  @Builder
  private buildDisconnectedGuideView(): void {
    Scroll() {
      Column() {
        Column({ space: 16 }) {
          if (appSessionHost.coldStartReconnecting) {
            Row({ space: 10 }) {
              LoadingProgress()
                .width(18)
                .height(18)
                .color($r('sys.color.brand'))
              Text(appSessionHost.connectionBannerMessage.length > 0
                ? appSessionHost.connectionBannerMessage
                : '正在静默重连最近使用的局域网主机...')
                .fontSize(13)
                .fontColor($r('sys.color.font_primary'))
                .layoutWeight(1)
            }
            .width('100%')
            .padding(14)
            .borderRadius(14)
            .backgroundColor($r('sys.color.comp_background_list_card'))
          } else if (appSessionHost.connectionBannerMessage.length > 0) {
            Row({ space: 10 }) {
              SymbolGlyph($r('sys.symbol.exclamationmark_triangle'))
                .fontSize(18)
                .fontColor([$r('sys.color.warning')])
              Text(appSessionHost.connectionBannerMessage)
                .fontSize(13)
                .lineHeight(19)
                .fontColor($r('sys.color.font_primary'))
                .layoutWeight(1)
            }
            .width('100%')
            .padding(14)
            .borderRadius(14)
            .backgroundColor($r('sys.color.comp_background_list_card'))
          }

          Column({ space: 14 }) {
            Row({ space: 12 }) {
              Column() {
                SymbolGlyph($r('sys.symbol.ohos_wifi'))
                  .fontSize(26)
                  .fontColor([$r('sys.color.brand')])
              }
              .width(48)
              .height(48)
              .borderRadius(14)
              .justifyContent(FlexAlign.Center)
              .alignItems(HorizontalAlign.Center)
              .backgroundColor($r('sys.color.comp_background_tertiary'))

              Column({ space: 4 }) {
                Text('连接您的局域网 OpenCode 主机')
                  .fontSize(17)
                  .fontWeight(FontWeight.Medium)
                  .fontColor($r('sys.color.font_primary'))
                Text('纯局域网直连架构 · 零公网中继 · 硬件级密钥保护')
                  .fontSize(12)
                  .fontColor($r('sys.color.font_secondary'))
              }
              .layoutWeight(1)
              .alignItems(HorizontalAlign.Start)
            }
            .width('100%')

            Text('在电脑端局域网内启动 OpenCode 服务后，可通过手机扫码配对或手动填写内网地址立即管理会话、查看流式输出与审批工具权限。')
              .fontSize(14)
              .lineHeight(21)
              .fontColor($r('sys.color.font_secondary'))
              .width('100%')

            Button('连接局域网主机', { type: ButtonType.Capsule, stateEffect: true })
              .width('100%')
              .constraintSize({ minHeight: 44 })
              .fontSize(15)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('sys.color.brand_font_contrary'))
              .backgroundColor($r('sys.color.brand'))
              .onClick(() => {
                appNavigator.pushConnect();
              })

            Button(
              this.showInlineTroubleshooting ? '收起局域网排错提示' : '查看局域网连接与排错说明',
              { type: ButtonType.Capsule, stateEffect: true }
            )
              .width('100%')
              .constraintSize({ minHeight: 44 })
              .fontSize(14)
              .fontColor($r('sys.color.font_primary'))
              .backgroundColor($r('sys.color.comp_background_tertiary'))
              .onClick(() => {
                this.showInlineTroubleshooting = !this.showInlineTroubleshooting;
              })
          }
          .width('100%')
          .padding(20)
          .borderRadius(18)
          .backgroundColor($r('sys.color.comp_background_list_card'))

          if (this.showInlineTroubleshooting) {
            Column({ space: 10 }) {
              Text('局域网启动与排错指南')
                .fontSize(15)
                .fontWeight(FontWeight.Medium)
                .fontColor($r('sys.color.font_primary'))
                .width('100%')

              Text('1. 电脑端绑定局域网网卡：请运行 opencode serve --hostname 0.0.0.0 --port 4096（或运行 opencode pair 生成局域网二维码）。若仅监听 127.0.0.1，手机将无法访问。')
                .fontSize(13)
                .lineHeight(19)
                .fontColor($r('sys.color.font_secondary'))
                .width('100%')

              Text('2. 同一 Wi-Fi 与路由器设置：请确认手机与电脑连接同一局域网，且未开启访客网络或路由器 AP 隔离。')
                .fontSize(13)
                .lineHeight(19)
                .fontColor($r('sys.color.font_secondary'))
                .width('100%')

              Text('3. 防火墙放行端口：Windows / macOS / Linux 防火墙需允许局域网入站访问 OpenCode 端口（默认 TCP 4096）。')
                .fontSize(13)
                .lineHeight(19)
                .fontColor($r('sys.color.font_secondary'))
                .width('100%')

              Button('打开完整设置与数据说明页', { type: ButtonType.Capsule, stateEffect: true })
                .width('100%')
                .constraintSize({ minHeight: 40 })
                .fontSize(13)
                .fontColor($r('sys.color.brand'))
                .backgroundColor($r('sys.color.comp_background_tertiary'))
                .margin({ top: 4 })
                .onClick(() => {
                  appNavigator.pushSettings({ focusTroubleshooting: true });
                })
            }
            .width('100%')
            .padding(16)
            .borderRadius(16)
            .backgroundColor($r('sys.color.comp_background_list_card'))
          }

          // 若存在历史保存过的主机档案，首页直接提供快捷重连列表
          if (appSessionHost.savedProfiles.length > 0) {
            Column({ space: 10 }) {
              Text('最近保存的主机')
                .fontSize(14)
                .fontWeight(FontWeight.Medium)
                .fontColor($r('sys.color.font_secondary'))
                .width('100%')

              ForEach(
                appSessionHost.savedProfiles,
                (profile: ServerProfile) => {
                  Row({ space: 10 }) {
                    Column({ space: 3 }) {
                      Text(profile.displayName)
                        .fontSize(15)
                        .fontWeight(FontWeight.Medium)
                        .fontColor($r('sys.color.font_primary'))
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                      Text(profile.baseUrl)
                        .fontSize(12)
                        .fontColor($r('sys.color.font_secondary'))
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                    }
                    .layoutWeight(1)
                    .alignItems(HorizontalAlign.Start)

                    Button(
                      appSessionHost.connecting && this.reconnectingServerId === profile.serverId
                        ? '连接中...'
                        : '重连',
                      { type: ButtonType.Capsule, stateEffect: true }
                    )
                      .constraintSize({ minWidth: 68, minHeight: 40 })
                      .fontSize(13)
                      .enabled(!appSessionHost.connecting && !appSessionHost.coldStartReconnecting)
                      .onClick(async () => {
                        this.reconnectingServerId = profile.serverId;
                        try {
                          const res = await appSessionHost.reconnectSavedProfile(profile);
                          if (res.status === 'auth_required') {
                            appNavigator.pushConnect({
                              prefillBaseUrl: res.winningBaseUrl ?? profile.baseUrl,
                              expandManualForm: true,
                              reasonMessage: res.errorMessage
                            });
                          } else if (res.status !== 'connected') {
                            this.showToastSafe(res.errorMessage);
                          }
                        } finally {
                          this.reconnectingServerId = '';
                        }
                      })
                  }
                  .width('100%')
                  .padding(12)
                  .borderRadius(12)
                  .backgroundColor($r('sys.color.comp_background_list_card'))
                },
                (profile: ServerProfile): string => `${profile.serverId}_${profile.lastConnectedAt}`
              )
            }
            .width('100%')
          }
        }
        .width('100%')
        .constraintSize({ maxWidth: 560 })
        .padding({ left: 16, right: 16, top: 16, bottom: 32 })
      }
      .width('100%')
      .alignItems(HorizontalAlign.Center)
    }
    .width('100%')
    .layoutWeight(1)
    .scrollBar(BarState.Auto)
    .edgeEffect(EdgeEffect.Spring)
  }

  @Builder
  private buildConnectionStatusHeader(profile: ServerProfile): void {
    Column({ space: 8 }) {
      Row({ space: 10 }) {
        // 状态圆点 + 文本双通道表达，避免仅靠颜色区分状态（无障碍规范 & API 20 零警告兼容）
        Row({ space: 6 }) {
          Row()
            .width(8)
            .height(8)
            .borderRadius(4)
            .backgroundColor(Index.resolveSseStateColor(appSessionHost.sseState))
          Text(Index.formatSseStateLabel(appSessionHost.sseState))
            .fontSize(12)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('sys.color.font_primary'))
        }
        .padding({ left: 8, right: 8, top: 4, bottom: 4 })
        .borderRadius(10)
        .backgroundColor($r('sys.color.comp_background_tertiary'))

        Column({ space: 2 }) {
          Text(profile.displayName)
            .fontSize(14)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('sys.color.font_primary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
          Text(profile.baseUrl)
            .fontSize(11)
            .fontColor($r('sys.color.font_secondary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)

        Button('切换主机', { type: ButtonType.Capsule, stateEffect: true })
          .constraintSize({ minHeight: 40 })
          .fontSize(12)
          .fontColor($r('sys.color.font_primary'))
          .backgroundColor($r('sys.color.comp_background_tertiary'))
          .onClick(() => {
            appNavigator.pushConnect();
          })
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      if (appSessionHost.sseState === 'FATAL_AUTH_ERROR') {
        Row({ space: 8 }) {
          Text(
            appSessionHost.connectionBannerMessage.length > 0
              ? appSessionHost.connectionBannerMessage
              : '鉴权失效，请前往重新输入密码'
          )
            .fontSize(12)
            .fontColor($r('sys.color.alert'))
            .layoutWeight(1)

          Button('去验证', { type: ButtonType.Capsule, stateEffect: true })
            .constraintSize({ minHeight: 40 })
            .fontSize(12)
            .fontColor($r('sys.color.brand_font_contrary'))
            .backgroundColor($r('sys.color.alert'))
            .onClick(() => {
              appNavigator.pushConnect({
                prefillBaseUrl: profile.baseUrl,
                expandManualForm: true,
                reasonMessage: appSessionHost.connectionBannerMessage
              });
            })
        }
        .width('100%')
      } else if (appSessionHost.connectionBannerMessage.length > 0) {
        Text(appSessionHost.connectionBannerMessage)
          .fontSize(12)
          .fontColor($r('sys.color.warning'))
          .width('100%')
      }
    }
    .width('100%')
    .padding({ left: 14, right: 14, top: 10, bottom: 10 })
    .borderRadius(14)
    .backgroundColor($r('sys.color.comp_background_list_card'))
  }

  @Builder
  private buildPendingPermissionAlertBar(): void {
    if (appSessionHost.permissionQueue.totalCount > 0 && appSessionHost.permissionQueue.getTopItem() !== undefined) {
      Row({ space: 10 }) {
        SymbolGlyph(
          (appSessionHost.permissionQueue.getTopItem() as ApprovalQueueItem).highRisk
            ? $r('sys.symbol.exclamationmark_triangle')
            : $r('sys.symbol.ai_edit')
        )
          .fontSize(18)
          .fontColor([
            (appSessionHost.permissionQueue.getTopItem() as ApprovalQueueItem).highRisk
              ? $r('sys.color.alert')
              : $r('sys.color.warning')
          ])

        Column({ space: 2 }) {
          Text(
            `有 ${appSessionHost.permissionQueue.totalCount} 项待处理${
              (appSessionHost.permissionQueue.getTopItem() as ApprovalQueueItem).kind === 'form'
                ? '交互表单 / 审批'
                : '工具权限审批'
            }`
          )
            .fontSize(13)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('sys.color.font_primary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')

          Text((appSessionHost.permissionQueue.getTopItem() as ApprovalQueueItem).title)
            .fontSize(12)
            .fontColor($r('sys.color.font_secondary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)

        Text('前往处理')
          .fontSize(13)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('sys.color.brand'))

        SymbolGlyph($r('sys.symbol.chevron_right'))
          .fontSize(16)
          .fontColor([$r('sys.color.brand')])
      }
      .width('100%')
      .constraintSize({ minHeight: 48 })
      .padding({ left: 14, right: 14, top: 10, bottom: 10 })
      .borderRadius(14)
      .backgroundColor($r('sys.color.comp_background_list_card'))
      .borderWidth(
        (appSessionHost.permissionQueue.getTopItem() as ApprovalQueueItem).highRisk ? 1.5 : 1
      )
      .borderColor(
        (appSessionHost.permissionQueue.getTopItem() as ApprovalQueueItem).highRisk
          ? $r('sys.color.alert')
          : $r('sys.color.warning')
      )
      .stateStyles({
        normal: {
          .opacity(1)
        },
        pressed: {
          .opacity(0.75)
        }
      })
      .accessibilityGroup(true)
      .accessibilityText(
        `有 ${appSessionHost.permissionQueue.totalCount} 项待处理表单或权限请求：${
          (appSessionHost.permissionQueue.getTopItem() as ApprovalQueueItem).title
        }，点击前往对应会话处理`
      )
      .onClick(() => {
        this.handleJumpToPendingPermission();
      })
    }
  }

  @Builder
  private buildSessionRowCard(session: SessionDto): void {
    Row({ space: 12 }) {
      Column({ space: 6 }) {
        Row({ space: 8 }) {
          Text(Index.resolveSessionTitle(session))
            .fontSize(16)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('sys.color.font_primary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)

          if (appSessionHost.getSessionRunState(session.id) === 'busy') {
            Row({ space: 4 }) {
              LoadingProgress()
                .width(12)
                .height(12)
                .color($r('sys.color.brand'))
              Text('运行中')
                .fontSize(11)
                .fontWeight(FontWeight.Medium)
                .fontColor($r('sys.color.brand'))
            }
            .padding({ left: 8, right: 8, top: 2, bottom: 2 })
            .borderRadius(10)
            .backgroundColor($r('sys.color.comp_background_tertiary'))
          } else if (appSessionHost.getSessionRunState(session.id) === 'retry') {
            Text('重试中')
              .fontSize(11)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('sys.color.warning'))
              .padding({ left: 8, right: 8, top: 2, bottom: 2 })
              .borderRadius(10)
              .backgroundColor($r('sys.color.comp_background_tertiary'))
          }
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)

        Row({ space: 8 }) {
          Text(
            Index.resolveSessionDirectory(session).length > 0
              ? Index.resolveSessionDirectory(session)
              : '默认工作区'
          )
            .fontSize(12)
            .fontColor($r('sys.color.font_secondary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .layoutWeight(1)

          if (session.time !== undefined && session.time.updated > 0) {
            Text(Index.formatRelativeUpdatedTime(session.time.updated))
              .fontSize(12)
              .fontColor($r('sys.color.font_tertiary'))
          }
        }
        .width('100%')
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)

      SymbolGlyph($r('sys.symbol.chevron_right'))
        .fontSize(16)
        .fontColor([$r('sys.color.font_tertiary')])
    }
    .width('100%')
    .constraintSize({ minHeight: 68 })
    .padding({ left: 16, right: 14, top: 14, bottom: 14 })
    .borderRadius(16)
    .backgroundColor($r('sys.color.comp_background_list_card'))
    .onClick(() => {
      this.handleSelectSession(session);
    })
  }

  @Builder
  private buildConnectedWorkspaceView(profile: ServerProfile): void {
    Column() {
      Column({ space: 10 }) {
        this.buildConnectionStatusHeader(profile)
        this.buildPendingPermissionAlertBar()

        if (appSessionHost.sessionListError.length > 0) {
          Row({ space: 8 }) {
            Text(appSessionHost.sessionListError)
              .fontSize(13)
              .fontColor($r('sys.color.alert'))
              .layoutWeight(1)

            Button('重试', { type: ButtonType.Capsule, stateEffect: true })
              .constraintSize({ minHeight: 40 })
              .fontSize(12)
              .onClick(() => {
                appSessionHost.refreshSessions();
              })
          }
          .width('100%')
          .padding(12)
          .borderRadius(12)
          .backgroundColor($r('sys.color.comp_background_list_card'))
        }
      }
      .width('100%')
      .constraintSize({ maxWidth: 640 })
      .padding({ left: 16, right: 16, top: 8, bottom: 8 })

      Refresh({ refreshing: $$this.refreshingList }) {
        List({ space: 10 }) {
          if (appSessionHost.loadingSessions && appSessionHost.sessions.length === 0) {
            ListItem() {
              Column({ space: 10 }) {
                LoadingProgress()
                  .width(28)
                  .height(28)
                  .color($r('sys.color.brand'))
                Text('正在同步局域网主机上的会话列表...')
                  .fontSize(13)
                  .fontColor($r('sys.color.font_secondary'))
              }
              .width('100%')
              .padding({ top: 48, bottom: 48 })
              .alignItems(HorizontalAlign.Center)
            }
          } else if (appSessionHost.sessions.length === 0) {
            ListItem() {
              Column({ space: 12 }) {
                Text('当前工作区暂无会话')
                  .fontSize(16)
                  .fontWeight(FontWeight.Medium)
                  .fontColor($r('sys.color.font_primary'))
                Text('点击下方按钮或右上角“+”在当前局域网主机上创建第一个 OpenCode 会话。')
                  .fontSize(13)
                  .lineHeight(19)
                  .fontColor($r('sys.color.font_secondary'))
                  .textAlign(TextAlign.Center)

                Button(
                  appSessionHost.creatingSession ? '正在创建会话...' : '新建会话',
                  { type: ButtonType.Capsule, stateEffect: true }
                )
                  .constraintSize({ minWidth: 160, minHeight: 44 })
                  .fontSize(14)
                  .fontWeight(FontWeight.Medium)
                  .fontColor($r('sys.color.brand_font_contrary'))
                  .backgroundColor($r('sys.color.brand'))
                  .enabled(!appSessionHost.creatingSession)
                  .onClick(() => {
                    this.handleCreateSessionAndEnter();
                  })
              }
              .width('100%')
              .padding(24)
              .borderRadius(16)
              .backgroundColor($r('sys.color.comp_background_list_card'))
              .alignItems(HorizontalAlign.Center)
            }
          } else {
            ForEach(
              appSessionHost.sessions,
              (session: SessionDto) => {
                ListItem() {
                  this.buildSessionRowCard(session)
                }
              },
              (session: SessionDto): string => {
                const runSt: SessionRunState = appSessionHost.getSessionRunState(session.id);
                const updated: number = session.time !== undefined ? session.time.updated : 0;
                return `${session.id}_${updated}_${session.title}_${runSt}`;
              }
            )
          }
        }
        .width('100%')
        .height('100%')
        .constraintSize({ maxWidth: 640 })
        .padding({ left: 16, right: 16, top: 4, bottom: 28 })
        .scrollBar(BarState.Auto)
        .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
      }
      .width('100%')
      .layoutWeight(1)
      .onRefreshing(() => {
        this.handlePullToRefresh();
      })
    }
    .width('100%')
    .layoutWeight(1)
    .alignItems(HorizontalAlign.Center)
  }

  build() {
    Navigation(appNavigator.pathStack) {
      Column() {
        if (appSessionHost.activeProfile !== undefined && appSessionHost.hasActiveConnection()) {
          this.buildConnectedWorkspaceView(appSessionHost.activeProfile)
        } else {
          this.buildDisconnectedGuideView()
        }
      }
      .width('100%')
      .height('100%')
      .backgroundColor($r('sys.color.background_secondary'))
    }
    .title('Opencode Remote')
    .titleMode(NavigationTitleMode.Mini)
    .hideBackButton(true)
    .mode(appNavigator.getNavigationMode())
    .menus(this.buildTopActionToolbar())
    .width('100%')
    .height('100%')
    .backgroundColor($r('sys.color.background_secondary'))
  }
}
