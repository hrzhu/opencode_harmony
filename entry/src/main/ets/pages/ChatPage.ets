import {
  ModelInfoDto,
  PermissionDecision,
  SessionDto,
  SessionRunState,
  SseConnectionState
} from 'core_model';
import { appSessionHost } from '../app/AppSessionHost';
import { PermissionApprovalDock } from '../feature_chat/permission/PermissionApprovalDock';
import { ModelPickerSheet } from '../feature_chat/ui/ModelPickerSheet';
import { TranscriptListView } from '../feature_chat/ui/TranscriptListView';
import { appNavigator } from '../navigation/AppNavigator';
import { ChatRouteParam } from '../navigation/RouteNames';

interface SlashCommandOption {
  command: string;
  description: string;
}

const QUICK_SLASH_COMMANDS: SlashCommandOption[] = [
  { command: '/compact', description: '压缩当前会话上下文' },
  { command: '/automation', description: '创建或管理定时自动化' },
  { command: '/btw', description: '问一个旁支问题，不进入上下文' }
];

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
  @Local showModelPicker: boolean = false;

  private navStack: NavPathStack = new NavPathStack();
  private hasLoadedInitialSession: boolean = false;

  aboutToDisappear(): void {
    this.showModelPicker = false;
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

  private getFilteredSlashCommands(): SlashCommandOption[] {
    const prefix: string = this.draftInput.trim().toLowerCase();
    if (prefix.length === 0 || prefix === '/') {
      return QUICK_SLASH_COMMANDS;
    }
    const matched: SlashCommandOption[] = [];
    for (let i: number = 0; i < QUICK_SLASH_COMMANDS.length; i++) {
      if (QUICK_SLASH_COMMANDS[i].command.startsWith(prefix)) {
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

  private handleOpenModelPicker(): void {
    if (!appSessionHost.hasActiveConnection() || this.sessionId.length === 0) {
      return;
    }
    appSessionHost.modelSwitchError = '';
    this.showModelPicker = true;
    if (appSessionHost.availableModels.length === 0 && !appSessionHost.loadingModels) {
      appSessionHost.loadAvailableModels();
    }
  }

  private async handleSelectSessionModel(model: ModelInfoDto): Promise<void> {
    const ok: boolean = await appSessionHost.selectActiveSessionModel(model);
    if (ok) {
      this.showModelPicker = false;
    }
  }

  @Builder
  private buildModelPickerSheet(): void {
    ModelPickerSheet({
      models: appSessionHost.availableModels,
      selectedModelId: appSessionHost.activeSessionModelId,
      selectedProviderId: appSessionHost.activeSessionModelProviderId,
      selectedModelName: appSessionHost.activeSessionModelName,
      loading: appSessionHost.loadingModels,
      switching: appSessionHost.switchingModel,
      switchingTargetKey: appSessionHost.switchingModelTargetKey,
      loadError: appSessionHost.modelsLoadError,
      switchError: appSessionHost.modelSwitchError,
      onSelectModel: (model: ModelInfoDto): void => {
        this.handleSelectSessionModel(model);
      },
      onRefresh: (): void => {
        appSessionHost.loadAvailableModels();
      },
      onClose: (): void => {
        this.showModelPicker = false;
      },
      onDismissSwitchError: (): void => {
        appSessionHost.modelSwitchError = '';
      }
    })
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
        // `/` 斜杠命令纵向选择列表
        if (this.shouldShowSlashSuggestions() && this.getFilteredSlashCommands().length > 0) {
          Scroll() {
            Column({ space: 2 }) {
              ForEach(
                this.getFilteredSlashCommands(),
                (item: SlashCommandOption) => {
                  Row({ space: 12 }) {
                    Column() {
                      Text('/')
                        .fontSize(13)
                        .fontWeight(FontWeight.Bold)
                        .fontFamily('monospace')
                        .fontColor($r('sys.color.font_primary'))
                    }
                    .width(24)
                    .height(24)
                    .borderRadius(7)
                    .backgroundColor($r('sys.color.comp_background_tertiary'))
                    .justifyContent(FlexAlign.Center)
                    .alignItems(HorizontalAlign.Center)

                    Text(item.command)
                      .fontSize(15)
                      .fontWeight(FontWeight.Medium)
                      .fontFamily('monospace')
                      .fontColor($r('sys.color.font_primary'))

                    Text(item.description)
                      .fontSize(13)
                      .fontColor($r('sys.color.font_secondary'))
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                      .layoutWeight(1)
                  }
                  .width('100%')
                  .constraintSize({ minHeight: 48 })
                  .padding({ left: 14, right: 14, top: 10, bottom: 10 })
                  .borderRadius(10)
                  .alignItems(VerticalAlign.Center)
                  .stateStyles({
                    normal: {
                      .backgroundColor(Color.Transparent)
                    },
                    pressed: {
                      .backgroundColor($r('sys.color.comp_background_tertiary'))
                    }
                  })
                  .accessibilityGroup(true)
                  .accessibilityText(`命令 ${item.command}，${item.description}`)
                  .onClick(() => {
                    this.draftInput = `${item.command} `;
                  })
                },
                (item: SlashCommandOption): string => item.command
              )
            }
            .width('100%')
            .padding({ left: 6, right: 6, top: 6, bottom: 6 })
          }
          .width('100%')
          .constraintSize({ maxHeight: 220 })
          .scrollBar(BarState.Auto)
          .borderRadius(16)
          .backgroundColor($r('sys.color.comp_background_list_card'))
          .borderWidth(1)
          .borderColor($r('sys.color.comp_divider'))
          .shadow({
            radius: 14,
            color: '#2E000000',
            offsetX: 0,
            offsetY: 4
          })
          .clip(true)
        }

        // 紧凑型会话模型切换胶囊（位于输入栏正上方，点击打开底部半模态模型选择面板）
        Row() {
          Button({ type: ButtonType.Capsule, stateEffect: true }) {
            Row({ space: 6 }) {
              if (appSessionHost.switchingModel) {
                LoadingProgress()
                  .width(13)
                  .height(13)
                  .color($r('sys.color.brand'))
              } else {
                SymbolGlyph($r('sys.symbol.ai_edit'))
                  .fontSize(14)
                  .fontColor([$r('sys.color.brand')])
              }

              Text(
                appSessionHost.switchingModel
                  ? '切换模型中...'
                  : appSessionHost.resolveActiveModelDisplayLabel()
              )
                .fontSize(12)
                .fontWeight(FontWeight.Medium)
                .fontColor($r('sys.color.font_primary'))
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
                .constraintSize({ maxWidth: 220 })

              SymbolGlyph($r('sys.symbol.chevron_down'))
                .fontSize(12)
                .fontColor([$r('sys.color.font_secondary')])
            }
            .padding({ left: 12, right: 10, top: 6, bottom: 6 })
            .alignItems(VerticalAlign.Center)
          }
          .constraintSize({ minHeight: 40 })
          .backgroundColor($r('sys.color.comp_background_list_card'))
          .borderWidth(1)
          .borderColor($r('sys.color.comp_divider'))
          .enabled(appSessionHost.hasActiveConnection() && this.sessionId.length > 0)
          .accessibilityText(
            `当前会话模型：${appSessionHost.resolveActiveModelDisplayLabel()}，点击打开模型选择面板`
          )
          .onClick(() => {
            this.handleOpenModelPicker();
          })
        }
        .width('100%')
        .justifyContent(FlexAlign.Start)

        Row({ space: 6 }) {
          TextArea({
            placeholder: appSessionHost.hasActiveConnection()
              ? '输入消息或 / 命令...'
              : '当前未连接局域网主机',
            text: this.draftInput
          })
            .layoutWeight(1)
            .constraintSize({ minHeight: 40, maxHeight: 120 })
            .maxLines(4)
            .fontSize(15)
            .fontColor($r('sys.color.font_primary'))
            .placeholderColor($r('sys.color.font_tertiary'))
            .backgroundColor(Color.Transparent)
            .padding({ left: 8, right: 4, top: 8, bottom: 8 })
            .accessibilityText('消息输入框，支持多行文本与斜杠命令')
            .enabled(appSessionHost.hasActiveConnection() && !appSessionHost.sendingPrompt)
            .onChange((val: string) => {
              this.draftInput = val;
            })

          // 会话 busy 时提供一键“停止生成”图标按钮（展示真实停止进行态）
          if (this.isSessionBusy() || appSessionHost.stoppingSession) {
            Button({ type: ButtonType.Normal, stateEffect: true }) {
              if (appSessionHost.stoppingSession) {
                LoadingProgress()
                  .width(16)
                  .height(16)
                  .color($r('sys.color.font_on_primary'))
              } else {
                SymbolGlyph($r('sys.symbol.square_fill'))
                  .fontSize(14)
                  .fontColor([$r('sys.color.font_on_primary')])
              }
            }
            .width(40)
            .height(40)
            .borderRadius(12)
            .backgroundColor($r('sys.color.alert'))
            .enabled(!appSessionHost.stoppingSession && appSessionHost.hasActiveConnection())
            .accessibilityText(appSessionHost.stoppingSession ? '正在停止模型生成' : '停止模型生成')
            .onClick(() => {
              this.handleStopGeneration();
            })
          }

          // 发送消息向上箭头按钮（未忙时常驻；忙态且用户输入了新内容时并排提供）
          if ((!this.isSessionBusy() && !appSessionHost.stoppingSession) || this.draftInput.trim().length > 0) {
            Button({ type: ButtonType.Normal, stateEffect: true }) {
              if (appSessionHost.sendingPrompt) {
                LoadingProgress()
                  .width(16)
                  .height(16)
                  .color($r('sys.color.font_on_primary'))
              } else {
                SymbolGlyph($r('sys.symbol.arrow_up'))
                  .fontSize(19)
                  .fontColor([
                    (appSessionHost.hasActiveConnection() && this.draftInput.trim().length > 0)
                      ? $r('sys.color.font_on_primary')
                      : $r('sys.color.font_tertiary')
                  ])
              }
            }
            .width(40)
            .height(40)
            .borderRadius(12)
            .backgroundColor(
              (appSessionHost.hasActiveConnection() && (this.draftInput.trim().length > 0 || appSessionHost.sendingPrompt))
                ? $r('sys.color.brand')
                : $r('sys.color.comp_background_tertiary')
            )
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
        .padding({ left: 6, right: 6, top: 4, bottom: 4 })
        .borderRadius(18)
        .backgroundColor($r('sys.color.comp_background_list_card'))
        .borderWidth(1)
        .borderColor($r('sys.color.comp_divider'))
        .alignItems(VerticalAlign.Bottom)
      }
      .width('100%')
      .constraintSize({ maxWidth: 640 })
      .padding({ left: 12, right: 12, top: 8, bottom: 10 })
    }
    .width('100%')
    .alignItems(HorizontalAlign.Center)
    .backgroundColor($r('sys.color.background_secondary'))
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
            sessionDirectory: this.sessionDirectory,
            sessionLoadEpoch: appSessionHost.sessionLoadEpoch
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
      .bindSheet(this.showModelPicker!!, this.buildModelPickerSheet(), {
        detents: [SheetSize.MEDIUM, SheetSize.LARGE],
        preferType: SheetType.BOTTOM,
        dragBar: true,
        showClose: false,
        backgroundColor: $r('sys.color.background_secondary'),
        onDisappear: (): void => {
          this.showModelPicker = false;
        }
      })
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
