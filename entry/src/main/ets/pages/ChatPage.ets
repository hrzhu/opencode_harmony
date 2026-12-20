import {
  PermissionDecision,
  SessionDto,
  SessionRunState,
  SseConnectionState
} from 'core_model';
import { appSessionHost } from '../app/AppSessionHost';
import { PermissionApprovalDock } from '../feature_chat/permission/PermissionApprovalDock';
import { TranscriptListView } from '../feature_chat/ui/TranscriptListView';
import { appNavigator } from '../navigation/AppNavigator';
import { ChatRouteParam } from '../navigation/RouteNames';

const QUICK_SLASH_COMMANDS: string[] = ['/help', '/compact', '/clear'];

@Builder
export function ChatPageBuilder(): void {
  ChatPage();
}

/**
 * 完整流式对话页（PRD 第 5.4、5.5 & 6 节）
 *
 * - 严格 ArkUI V2（@ComponentV2 / @Local），零 V1 装饰器与零 any
 * - 顶部栏展示会话标题、实时 SSE 连接态双通道胶囊与跳转 DiffPage 占位页入口
 * - 主体组合：TranscriptListView（虚拟化智能贴底）+ PermissionApprovalDock（非阻塞底部停靠卡）+ 多行/`/` 命令输入栏
 * - 会话处于 busy 时提供一键“停止生成”按钮（真实停止中态，调用 POST /api/session/:id/interrupt?resume=true）
 * - 兼容 KeyboardAvoidMode.RESIZE、折叠屏 640vp 限宽居中、深浅色系统语义色与无障碍热区基线
 */
@ComponentV2
export struct ChatPage {
  @Local sessionId: string = '';
  @Local sessionTitle: string = '会话详情';
  @Local sessionDirectory: string = '';
  @Local draftInput: string = '';

  private navStack: NavPathStack = new NavPathStack();
  private hasLoadedInitialSession: boolean = false;

  aboutToDisappear(): void {
    appSessionHost.leaveActiveSession();
  }

  private resolveDisplayTitle(): string {
    if (appSessionHost.activeSessionTitle.trim().length > 0) {
      return appSessionHost.activeSessionTitle.trim();
    }
    if (this.sessionTitle.trim().length > 0) {
      return this.sessionTitle.trim();
    }
    if (this.sessionId.length > 0) {
      return `会话 ${this.sessionId.slice(0, 8)}`;
    }
    return '会话详情';
  }

  private getCurrentRunState(): SessionRunState {
    if (this.sessionId.length === 0) {
      return 'idle';
    }
    return appSessionHost.getSessionRunState(this.sessionId);
  }

  private isSessionBusy(): boolean {
    const st: SessionRunState = this.getCurrentRunState();
    return st === 'busy' || st === 'retry';
  }

  private formatCompactSseLabel(state: SseConnectionState): string {
    if (state === 'CONNECTED') {
      return '在线';
    }
    if (state === 'CONNECTING') {
      return '建链中';
    }
    if (state === 'RECONNECTING') {
      return '重连中';
    }
    if (state === 'SUSPENDED_BACKGROUND') {
      return '挂起';
    }
    if (state === 'FATAL_AUTH_ERROR') {
      return '鉴权异常';
    }
    return '离线';
  }

  private resolveSseDotColor(state: SseConnectionState): Resource {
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

  private shouldShowSlashSuggestions(): boolean {
    const trimmedStart: string = this.draftInput.trimStart();
    if (!trimmedStart.startsWith('/')) {
      return false;
    }
    return trimmedStart.indexOf(' ') < 0 && trimmedStart.indexOf('\n') < 0;
  }

  private getFilteredSlashCommands(): string[] {
    const prefix: string = this.draftInput.trim().toLowerCase();
    if (prefix.length === 0 || prefix === '/') {
      return QUICK_SLASH_COMMANDS;
    }
    const matched: string[] = [];
    for (let i: number = 0; i < QUICK_SLASH_COMMANDS.length; i++) {
      if (QUICK_SLASH_COMMANDS[i].startsWith(prefix)) {
        matched.push(QUICK_SLASH_COMMANDS[i]);
      }
    }
    return matched;
  }

  private lookupKnownSessionTitle(targetId: string): string {
    for (let i: number = 0; i < appSessionHost.sessions.length; i++) {
      const s: SessionDto = appSessionHost.sessions[i];
      if (s.id === targetId) {
        return s.title.trim().length > 0 ? s.title.trim() : `会话 ${s.id.slice(0, 8)}`;
      }
    }
    return `会话 ${targetId.slice(0, 8)}`;
  }

  private lookupKnownSessionDirectory(targetId: string): string {
    for (let i: number = 0; i < appSessionHost.sessions.length; i++) {
      const s: SessionDto = appSessionHost.sessions[i];
      if (s.id === targetId) {
        return (s.location?.directory ?? s.directory ?? '').trim();
      }
    }
    return '';
  }

  private loadTargetSession(targetSessionId: string, title?: string, directory?: string): void {
    const cleanId: string = targetSessionId.trim();
    if (cleanId.length === 0) {
      return;
    }
    const resolvedTitle: string =
      (title !== undefined && title.trim().length > 0)
        ? title.trim()
        : this.lookupKnownSessionTitle(cleanId);
    const resolvedDir: string =
      (directory !== undefined && directory.trim().length > 0)
        ? directory.trim()
        : this.lookupKnownSessionDirectory(cleanId);

    this.sessionId = cleanId;
    this.sessionTitle = resolvedTitle;
    this.sessionDirectory = resolvedDir;
    this.hasLoadedInitialSession = true;

    appSessionHost.openSession(cleanId, resolvedTitle, resolvedDir);
  }

  private async handleSendPrompt(): Promise<void> {
    const trimmed: string = this.draftInput.trim();
    if (trimmed.length === 0 || appSessionHost.sendingPrompt || !appSessionHost.hasActiveConnection()) {
      return;
    }
    const ok: boolean = await appSessionHost.sendPrompt(trimmed);
    if (ok) {
      this.draftInput = '';
    }
  }

  private async handleStopGeneration(): Promise<void> {
    if (appSessionHost.stoppingSession || !appSessionHost.hasActiveConnection()) {
      return;
    }
    await appSessionHost.stopActiveSession();
  }

  private handleOpenDiff(): void {
    if (this.sessionId.length === 0) {
      return;
    }
    appNavigator.pushDiff({
      sessionId: this.sessionId,
      title: this.resolveDisplayTitle()
    });
  }

  private handleSubmitFormReply(itemId: string, answer: Record<string, string>): void {
    if (!appSessionHost.hasActiveConnection()) {
      const current = appSessionHost.permissionQueue.getCurrentItem();
      if (current !== undefined && current.id === itemId) {
        current.inlineError = '当前未连接局域网主机，请重连后再提交';
      }
      return;
    }
    appSessionHost.replyActiveForm(itemId, answer);
  }

  private handleSubmitPermissionReply(itemId: string, decision: PermissionDecision): void {
    if (!appSessionHost.hasActiveConnection()) {
      const current = appSessionHost.permissionQueue.getCurrentItem();
      if (current !== undefined && current.id === itemId) {
        current.inlineError = '当前未连接局域网主机，请重连后再提交';
      }
      return;
    }
    appSessionHost.replyActivePermission(itemId, decision);
  }

  private handleJumpToOtherSession(targetSessionId: string): void {
    if (targetSessionId.trim().length === 0 || targetSessionId === this.sessionId) {
      return;
    }
    this.loadTargetSession(targetSessionId);
  }

  @Builder
  private buildTopToolbar(): void {
    Row({ space: 8 }) {
      // 实时 SSE 连接态双通道胶囊（状态点 + 文本）
      Row({ space: 5 }) {
        Row()
          .width(7)
          .height(7)
          .borderRadius(4)
          .backgroundColor(this.resolveSseDotColor(appSessionHost.sseState))

        Text(this.formatCompactSseLabel(appSessionHost.sseState))
          .fontSize(11)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('sys.color.font_primary'))
      }
      .padding({ left: 8, right: 8, top: 5, bottom: 5 })
      .borderRadius(12)
      .backgroundColor($r('sys.color.comp_background_tertiary'))
      .accessibilityGroup(true)
      .accessibilityText(`实时事件流状态：${this.formatCompactSseLabel(appSessionHost.sseState)}`)

      // 跳转 DiffPage 占位页入口（热区 >= 40x40vp + 明确无障碍文案）
      Button({ type: ButtonType.Circle, stateEffect: true }) {
        SymbolGlyph($r('sys.symbol.doc_plaintext'))
          .fontSize(19)
          .fontColor([$r('sys.color.font_primary')])
      }
      .width(40)
      .height(40)
      .backgroundColor($r('sys.color.comp_background_tertiary'))
      .enabled(this.sessionId.length > 0)
      .accessibilityText('查看当前会话代码变更 Diff')
      .onClick(() => {
        this.handleOpenDiff();
      })
    }
    .height('100%')
    .padding({ right: 12 })
    .alignItems(VerticalAlign.Center)
  }

  @Builder
  private buildStatusAndErrorBanners(): void {
    Column({ space: 6 }) {
      if (appSessionHost.activeSessionError.length > 0) {
        Row({ space: 8 }) {
          SymbolGlyph($r('sys.symbol.exclamationmark_triangle'))
            .fontSize(16)
            .fontColor([$r('sys.color.alert')])

          Text(appSessionHost.activeSessionError)
            .fontSize(12)
            .lineHeight(18)
            .fontColor($r('sys.color.alert'))
            .layoutWeight(1)

          if (this.sessionId.length > 0 && appSessionHost.markdownEngine.blockCount === 0) {
            Button('重试加载', { type: ButtonType.Capsule, stateEffect: true })
              .constraintSize({ minHeight: 40 })
              .fontSize(12)
              .fontColor($r('sys.color.brand'))
              .backgroundColor($r('sys.color.comp_background_tertiary'))
              .onClick(() => {
                this.loadTargetSession(this.sessionId, this.sessionTitle, this.sessionDirectory);
              })
          } else {
            Button({ type: ButtonType.Circle, stateEffect: true }) {
              SymbolGlyph($r('sys.symbol.xmark'))
                .fontSize(14)
                .fontColor([$r('sys.color.font_secondary')])
            }
            .width(40)
            .height(40)
            .backgroundColor(Color.Transparent)
            .accessibilityText('关闭错误提示')
            .onClick(() => {
              appSessionHost.activeSessionError = '';
            })
          }
        }
        .width('100%')
        .padding({ left: 12, right: 8, top: 6, bottom: 6 })
        .borderRadius(12)
        .backgroundColor($r('sys.color.comp_background_list_card'))
        .borderWidth(1)
        .borderColor($r('sys.color.alert'))
        .alignItems(VerticalAlign.Center)
      }

      if (this.isSessionBusy() || appSessionHost.stoppingSession) {
        Row({ space: 8 }) {
          LoadingProgress()
            .width(14)
            .height(14)
            .color(appSessionHost.stoppingSession ? $r('sys.color.warning') : $r('sys.color.brand'))

          Text(
            appSessionHost.stoppingSession
              ? '正在请求中断生成...'
              : (this.getCurrentRunState() === 'retry' ? '服务端重试中...' : '模型正在生成回复...')
          )
            .fontSize(12)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('sys.color.font_primary'))
            .layoutWeight(1)
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })

          if (appSessionHost.activeStepModel.length > 0) {
            Text(appSessionHost.activeStepModel)
              .fontSize(11)
              .fontFamily('monospace')
              .fontColor($r('sys.color.font_secondary'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .constraintSize({ maxWidth: 160 })
          }
        }
        .width('100%')
        .padding({ left: 12, right: 12, top: 7, bottom: 7 })
        .borderRadius(10)
        .backgroundColor($r('sys.color.comp_background_list_card'))
        .alignItems(VerticalAlign.Center)
      }
    }
    .width('100%')
    .constraintSize({ maxWidth: 640 })
    .padding({ left: 12, right: 12, top: 6 })
  }

  @Builder
  private buildBottomInputBar(): void {
    Column() {
      Column({ space: 8 }) {
        // `/` 基础斜杠命令快捷补全提示条
        if (this.shouldShowSlashSuggestions() && this.getFilteredSlashCommands().length > 0) {
          Row({ space: 8 }) {
            ForEach(
              this.getFilteredSlashCommands(),
              (cmd: string) => {
                Button(cmd, { type: ButtonType.Capsule, stateEffect: true })
                  .constraintSize({ minHeight: 40 })
                  .fontSize(12)
                  .fontFamily('monospace')
                  .fontColor($r('sys.color.brand'))
                  .backgroundColor($r('sys.color.comp_background_tertiary'))
                  .onClick(() => {
                    this.draftInput = `${cmd} `;
                  })
              },
              (cmd: string): string => cmd
            )
          }
          .width('100%')
        }

        Row({ space: 8 }) {
          TextArea({
            placeholder: appSessionHost.hasActiveConnection()
              ? '输入消息或 / 命令...'
              : '当前未连接局域网主机',
            text: this.draftInput
          })
            .layoutWeight(1)
            .constraintSize({ minHeight: 42, maxHeight: 120 })
            .maxLines(4)
            .fontSize(15)
            .fontColor($r('sys.color.font_primary'))
            .placeholderColor($r('sys.color.font_tertiary'))
            .backgroundColor($r('sys.color.comp_background_tertiary'))
            .borderRadius(14)
            .accessibilityText('消息输入框，支持多行文本与斜杠命令')
            .enabled(appSessionHost.hasActiveConnection() && !appSessionHost.sendingPrompt)
            .onChange((val: string) => {
              this.draftInput = val;
            })

          // 会话 busy 时提供一键“停止生成”按钮（展示真实“正在停止...”进行态）
          if (this.isSessionBusy() || appSessionHost.stoppingSession) {
            Button({ type: ButtonType.Capsule, stateEffect: true }) {
              Row({ space: 5 }) {
                if (appSessionHost.stoppingSession) {
                  LoadingProgress()
                    .width(14)
                    .height(14)
                    .color($r('sys.color.brand_font_contrary'))
                  Text('正在停止...')
                    .fontSize(13)
                    .fontWeight(FontWeight.Medium)
                    .fontColor($r('sys.color.brand_font_contrary'))
                } else {
                  Text(this.draftInput.trim().length > 0 ? '停止' : '停止生成')
                    .fontSize(13)
                    .fontWeight(FontWeight.Medium)
                    .fontColor($r('sys.color.brand_font_contrary'))
                }
              }
              .padding({ left: 12, right: 12 })
            }
            .constraintSize({ minWidth: 44, minHeight: 42 })
            .backgroundColor($r('sys.color.alert'))
            .enabled(!appSessionHost.stoppingSession && appSessionHost.hasActiveConnection())
            .accessibilityText(appSessionHost.stoppingSession ? '正在停止模型生成' : '停止模型生成')
            .onClick(() => {
              this.handleStopGeneration();
            })
          }

          // 发送按钮（未忙时常驻；忙态且用户输入了新内容时并排提供）
          if ((!this.isSessionBusy() && !appSessionHost.stoppingSession) || this.draftInput.trim().length > 0) {
            Button({ type: ButtonType.Capsule, stateEffect: true }) {
              Row({ space: 5 }) {
                if (appSessionHost.sendingPrompt) {
                  LoadingProgress()
                    .width(14)
                    .height(14)
                    .color($r('sys.color.brand_font_contrary'))
                  Text('发送中')
                    .fontSize(13)
                    .fontWeight(FontWeight.Medium)
                    .fontColor($r('sys.color.brand_font_contrary'))
                } else {
                  Text('发送')
                    .fontSize(13)
                    .fontWeight(FontWeight.Medium)
                    .fontColor($r('sys.color.brand_font_contrary'))
                }
              }
              .padding({ left: 14, right: 14 })
            }
            .constraintSize({ minWidth: 56, minHeight: 42 })
            .backgroundColor($r('sys.color.brand'))
            .enabled(
              appSessionHost.hasActiveConnection() &&
              !appSessionHost.sendingPrompt &&
              this.draftInput.trim().length > 0
            )
            .accessibilityText(appSessionHost.sendingPrompt ? '正在发送消息' : '发送消息')
            .onClick(() => {
              this.handleSendPrompt();
            })
          }
        }
        .width('100%')
        .alignItems(VerticalAlign.Bottom)
      }
      .width('100%')
      .constraintSize({ maxWidth: 640 })
      .padding({ left: 12, right: 12, top: 8, bottom: 10 })
    }
    .width('100%')
    .alignItems(HorizontalAlign.Center)
    .backgroundColor($r('sys.color.comp_background_list_card'))
    .border({
      width: { top: 1 },
      color: $r('sys.color.comp_divider')
    })
  }

  build() {
    NavDestination() {
      Column() {
        if (appSessionHost.activeSessionError.length > 0 || this.isSessionBusy() || appSessionHost.stoppingSession) {
          Column() {
            this.buildStatusAndErrorBanners()
          }
          .width('100%')
          .alignItems(HorizontalAlign.Center)
        }

        // 主对话转录区（自动随 KeyboardAvoidMode.RESIZE 压缩视口）
        Column() {
          TranscriptListView({
            engine: appSessionHost.markdownEngine,
            loadingMessages: appSessionHost.loadingMessages,
            sessionDirectory: this.sessionDirectory
          })
        }
        .width('100%')
        .layoutWeight(1)

        // 统一审批与交互表单底部停靠卡（停靠在输入栏正上方，绝不使用全屏模态遮挡上下文）
        PermissionApprovalDock({
          store: appSessionHost.permissionQueue,
          currentSessionId: this.sessionId,
          onSubmitForm: (itemId: string, answer: Record<string, string>): void => {
            this.handleSubmitFormReply(itemId, answer);
          },
          onSubmitPermission: (itemId: string, decision: PermissionDecision): void => {
            this.handleSubmitPermissionReply(itemId, decision);
          },
          onJumpToSession: (targetSessionId: string): void => {
            this.handleJumpToOtherSession(targetSessionId);
          }
        })

        // 底部输入栏
        this.buildBottomInputBar()
      }
      .width('100%')
      .height('100%')
      .backgroundColor($r('sys.color.background_secondary'))
    }
    .title(this.resolveDisplayTitle())
    .menus(this.buildTopToolbar())
    .onReady((context: NavDestinationContext) => {
      this.navStack = context.pathStack;
      const paramObj: Object | undefined = context.pathInfo.param as Object | undefined;
      if (paramObj !== undefined) {
        const routeParam: ChatRouteParam = paramObj as ChatRouteParam;
        const incomingId: string = routeParam.sessionId ?? '';
        if (incomingId.length > 0 && (!this.hasLoadedInitialSession || incomingId !== this.sessionId)) {
          this.loadTargetSession(incomingId, routeParam.title, routeParam.directory);
        }
      }
    })
  }
}
