import {
  DEFAULT_API_PREFIX,
  ServerProfile,
  SseConnectionState
} from 'core_model';
import { appSessionHost, ConnectAttemptOutcome } from '../app/AppSessionHost';
import { copyPlainTextToClipboard } from '../feature_chat/ui/MarkdownBlockView';
import { appNavigator } from '../navigation/AppNavigator';
import { SettingsRouteParam } from '../navigation/RouteNames';
import { appPreferencesStore } from '../storage/AppPreferencesStore';

const RECOMMENDED_SERVE_COMMAND: string = 'opencode serve --hostname 0.0.0.0 --port 4096';
const APP_VERSION_NAME: string = '1.0.0';
const APP_TARGET_API_LABEL: string = 'API 20 / HarmonyOS 6.0.0';

@Builder
export function SettingsPageBuilder(): void {
  SettingsPage();
}

/**
 * 设置、服务器管理、显示偏好与局域网排错指南页（PRD 第 5.7 & 6 节）
 *
 * - 连接与多服务器档案管理：展示当前连接详情与 SSE 实时态，支持一键重连、切换/扫码配对、二次确认清除凭据与多主机管理
 * - 本地显示偏好：基于 @kit.ArkData preferences 持久化代码块换行与思考块默认展开状态
 * - 纯本地局域网排错检查卡与权限最小化说明：零公网依赖、零第三方遥测
 * - 全量 ArkUI V2（@ComponentV2 / @Local），主体 640vp 限宽居中兼容折叠屏与深浅色模式
 */
@ComponentV2
export struct SettingsPage {
  @Local reconnectingCurrent: boolean = false;
  @Local connectingServerId: string = '';
  @Local settingDefaultServerId: string = '';
  @Local confirmClearCurrentCred: boolean = false;
  @Local pendingDeleteServerId: string = '';
  @Local copyingServeCmd: boolean = false;
  @Local serveCmdCopyState: 'idle' | 'copied' | 'failed' = 'idle';
  @Local cacheFeedbackMessage: string = '';
  @Local highlightTroubleshooting: boolean = false;
  @Local codeWrapToggleOn: boolean = appPreferencesStore.codeBlockWordWrap;
  @Local reasoningExpandToggleOn: boolean = appPreferencesStore.reasoningDefaultExpanded;

  private readonly pageScroller: Scroller = new Scroller();
  private copyTimerId: number = -1;
  private scrollFocusTimerId: number = -1;

  aboutToAppear(): void {
    this.codeWrapToggleOn = appPreferencesStore.codeBlockWordWrap;
    this.reasoningExpandToggleOn = appPreferencesStore.reasoningDefaultExpanded;
    appSessionHost.reloadSavedProfiles();
  }

  aboutToDisappear(): void {
    if (this.copyTimerId !== -1) {
      clearTimeout(this.copyTimerId);
      this.copyTimerId = -1;
    }
    if (this.scrollFocusTimerId !== -1) {
      clearTimeout(this.scrollFocusTimerId);
      this.scrollFocusTimerId = -1;
    }
  }

  private showToastSafe(message: string): void {
    try {
      this.getUIContext().getPromptAction().showToast({
        message: message,
        duration: 2000
      });
    } catch {
      // 忽略页面销毁瞬间的提示异常
    }
  }

  private formatSseStatusLabel(state: SseConnectionState): string {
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
      return '后台挂起';
    }
    if (state === 'FATAL_AUTH_ERROR') {
      return '鉴权或协议异常';
    }
    return '未连接';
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

  private isServerBusy(): boolean {
    return (
      this.reconnectingCurrent ||
      this.connectingServerId.length > 0 ||
      this.settingDefaultServerId.length > 0 ||
      appSessionHost.connecting ||
      appSessionHost.clearingCredential ||
      appSessionHost.deletingServerId.length > 0
    );
  }

  private async handleReconnectActive(): Promise<void> {
    const active: ServerProfile | undefined = appSessionHost.activeProfile;
    if (active === undefined || this.isServerBusy()) {
      return;
    }
    this.confirmClearCurrentCred = false;
    this.reconnectingCurrent = true;
    try {
      const outcome: ConnectAttemptOutcome = await appSessionHost.reconnectSavedProfile(active);
      if (outcome.status === 'connected') {
        this.showToastSafe(`已重新连接到 ${active.displayName}`);
      } else if (outcome.status === 'auth_required') {
        appNavigator.pushConnect({
          prefillBaseUrl: outcome.winningBaseUrl ?? active.baseUrl,
          expandManualForm: true,
          reasonMessage: outcome.errorMessage
        });
      } else {
        this.showToastSafe(outcome.errorMessage.length > 0 ? outcome.errorMessage : '重连失败，请检查局域网连接');
      }
    } finally {
      this.reconnectingCurrent = false;
    }
  }

  private async handleConfirmDisconnectAndClearCred(): Promise<void> {
    if (this.isServerBusy()) {
      return;
    }
    const ok: boolean = await appSessionHost.disconnectAndClearCurrentCredential();
    this.confirmClearCurrentCred = false;
    if (ok) {
      this.showToastSafe('已断开连接并清除该主机的本地凭据');
    } else {
      this.showToastSafe('清除凭据失败，请稍后重试');
    }
  }

  private async handleConnectProfile(profile: ServerProfile): Promise<void> {
    if (this.isServerBusy()) {
      return;
    }
    this.pendingDeleteServerId = '';
    this.confirmClearCurrentCred = false;
    this.connectingServerId = profile.serverId;
    try {
      const outcome: ConnectAttemptOutcome = await appSessionHost.reconnectSavedProfile(profile);
      if (outcome.status === 'connected') {
        this.showToastSafe(`已切换并连接到 ${profile.displayName}`);
      } else if (outcome.status === 'auth_required') {
        appNavigator.pushConnect({
          prefillBaseUrl: outcome.winningBaseUrl ?? profile.baseUrl,
          expandManualForm: true,
          reasonMessage: outcome.errorMessage
        });
      } else {
        this.showToastSafe(outcome.errorMessage.length > 0 ? outcome.errorMessage : '连接主机失败');
      }
    } finally {
      this.connectingServerId = '';
    }
  }

  private async handleSetDefaultProfile(profile: ServerProfile): Promise<void> {
    if (this.isServerBusy()) {
      return;
    }
    this.settingDefaultServerId = profile.serverId;
    try {
      const ok: boolean = await appSessionHost.setDefaultSavedProfile(profile.serverId);
      this.showToastSafe(ok ? `已将 ${profile.displayName} 设为冷启动默认主机` : '更新默认主机失败');
    } finally {
      this.settingDefaultServerId = '';
    }
  }

  private async handleConfirmDeleteProfile(profile: ServerProfile): Promise<void> {
    if (this.isServerBusy()) {
      return;
    }
    try {
      await appSessionHost.deleteSavedProfile(profile.serverId);
      this.pendingDeleteServerId = '';
      this.showToastSafe(`已删除 ${profile.displayName} 及其安全区凭据`);
    } catch (err) {
      const msg: string = err instanceof Error ? err.message : '删除主机档案失败';
      this.showToastSafe(msg);
    }
  }

  private async handleToggleCodeBlockWordWrap(isOn: boolean): Promise<void> {
    const previous: boolean = appPreferencesStore.codeBlockWordWrap;
    this.codeWrapToggleOn = isOn;
    const ok: boolean = await appPreferencesStore.setCodeBlockWordWrap(isOn);
    if (!ok) {
      this.codeWrapToggleOn = previous;
      this.showToastSafe('保存代码块换行偏好失败，已恢复原设置');
    }
  }

  private async handleToggleReasoningExpanded(isOn: boolean): Promise<void> {
    const previous: boolean = appPreferencesStore.reasoningDefaultExpanded;
    this.reasoningExpandToggleOn = isOn;
    const ok: boolean = await appPreferencesStore.setReasoningDefaultExpanded(isOn);
    if (!ok) {
      this.reasoningExpandToggleOn = previous;
      this.showToastSafe('保存思考块展开偏好失败，已恢复原设置');
    }
  }

  private handleClearLocalCache(): void {
    appSessionHost.clearTransientViewCache();
    this.cacheFeedbackMessage = '已清理内存态错误提示与会话视图缓存（已保存的主机档案与安全区凭据不受影响）。';
    this.showToastSafe('本地视图缓存已清理');
  }

  private async handleCopyServeCommand(): Promise<void> {
    if (this.copyingServeCmd) {
      return;
    }
    this.copyingServeCmd = true;
    if (this.copyTimerId !== -1) {
      clearTimeout(this.copyTimerId);
      this.copyTimerId = -1;
    }
    try {
      const ok: boolean = await copyPlainTextToClipboard(RECOMMENDED_SERVE_COMMAND);
      this.serveCmdCopyState = ok ? 'copied' : 'failed';
      this.showToastSafe(ok ? '已复制电脑端启动命令' : '复制失败，请手动抄写命令');
      this.copyTimerId = setTimeout((): void => {
        this.copyTimerId = -1;
        this.serveCmdCopyState = 'idle';
      }, 2000);
    } finally {
      this.copyingServeCmd = false;
    }
  }

  private isDefaultSavedProfile(profile: ServerProfile, index: number): boolean {
    return index === 0 && profile.lastConnectedAt > 0;
  }

  @Builder
  private buildCurrentConnectionSection(): void {
    Column({ space: 12 }) {
      Row({ space: 8 }) {
        Text('当前连接与主机状态')
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('sys.color.font_primary'))
          .layoutWeight(1)

        Row({ space: 6 }) {
          Row()
            .width(8)
            .height(8)
            .borderRadius(4)
            .backgroundColor(this.resolveSseDotColor(appSessionHost.sseState))
          Text(this.formatSseStatusLabel(appSessionHost.sseState))
            .fontSize(12)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('sys.color.font_primary'))
        }
        .padding({ left: 8, right: 8, top: 4, bottom: 4 })
        .borderRadius(10)
        .backgroundColor($r('sys.color.comp_background_tertiary'))
        .accessibilityGroup(true)
        .accessibilityText(`当前 SSE 连接状态：${this.formatSseStatusLabel(appSessionHost.sseState)}`)
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      if (appSessionHost.activeProfile !== undefined) {
        Column({ space: 6 }) {
          Row({ space: 8 }) {
            Text('主机名称')
              .fontSize(12)
              .fontColor($r('sys.color.font_tertiary'))
              .width(68)
            Text(appSessionHost.activeProfile.displayName)
              .fontSize(14)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('sys.color.font_primary'))
              .layoutWeight(1)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          .width('100%')

          Row({ space: 8 }) {
            Text('局域网地址')
              .fontSize(12)
              .fontColor($r('sys.color.font_tertiary'))
              .width(68)
            Text(appSessionHost.activeProfile.baseUrl)
              .fontSize(13)
              .fontFamily('monospace')
              .fontColor($r('sys.color.font_secondary'))
              .layoutWeight(1)
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
          }
          .width('100%')

          Row({ space: 8 }) {
            Text('协议前缀')
              .fontSize(12)
              .fontColor($r('sys.color.font_tertiary'))
              .width(68)
            Text(
              (appSessionHost.activeProfile.apiPrefix ?? DEFAULT_API_PREFIX).length > 0
                ? (appSessionHost.activeProfile.apiPrefix ?? DEFAULT_API_PREFIX)
                : '/（无前缀）'
            )
              .fontSize(13)
              .fontFamily('monospace')
              .fontColor($r('sys.color.font_secondary'))
              .layoutWeight(1)
          }
          .width('100%')

          if (
            appSessionHost.activeProfile.directory !== undefined &&
            appSessionHost.activeProfile.directory.trim().length > 0
          ) {
            Row({ space: 8 }) {
              Text('默认目录')
                .fontSize(12)
                .fontColor($r('sys.color.font_tertiary'))
                .width(68)
              Text(appSessionHost.activeProfile.directory)
                .fontSize(12)
                .fontFamily('monospace')
                .fontColor($r('sys.color.font_secondary'))
                .layoutWeight(1)
                .maxLines(1)
                .textOverflow({ overflow: TextOverflow.Ellipsis })
            }
            .width('100%')
          }
        }
        .width('100%')
        .padding(12)
        .borderRadius(12)
        .backgroundColor($r('sys.color.comp_background_tertiary'))

        Row({ space: 10 }) {
          Button(
            this.reconnectingCurrent ? '重连中...' : '重新连接',
            { type: ButtonType.Capsule, stateEffect: true }
          )
            .layoutWeight(1)
            .constraintSize({ minHeight: 44 })
            .fontSize(14)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('sys.color.font_on_primary'))
            .backgroundColor($r('sys.color.brand'))
            .enabled(!this.isServerBusy())
            .onClick(() => {
              this.handleReconnectActive();
            })

          Button('切换 / 扫码配对', { type: ButtonType.Capsule, stateEffect: true })
            .layoutWeight(1)
            .constraintSize({ minHeight: 44 })
            .fontSize(14)
            .fontColor($r('sys.color.font_primary'))
            .backgroundColor($r('sys.color.comp_background_tertiary'))
            .enabled(!this.isServerBusy())
            .onClick(() => {
              appNavigator.pushConnect();
            })
        }
        .width('100%')

        if (!this.confirmClearCurrentCred) {
          Button('断开并清除当前凭据', { type: ButtonType.Capsule, stateEffect: true })
            .width('100%')
            .constraintSize({ minHeight: 44 })
            .fontSize(13)
            .fontColor($r('sys.color.alert'))
            .backgroundColor($r('sys.color.comp_background_tertiary'))
            .enabled(!this.isServerBusy())
            .onClick(() => {
              this.confirmClearCurrentCred = true;
            })
        } else {
          Column({ space: 10 }) {
            Text('确认断开当前连接，并从硬件安全区（AssetStoreKit）清除此主机的鉴权密码/令牌？下次连接需重新扫码或输入密码。')
              .fontSize(12)
              .lineHeight(18)
              .fontColor($r('sys.color.alert'))
              .width('100%')

            Row({ space: 10 }) {
              Button('取消', { type: ButtonType.Capsule, stateEffect: true })
                .layoutWeight(1)
                .constraintSize({ minHeight: 40 })
                .fontSize(13)
                .fontColor($r('sys.color.font_primary'))
                .backgroundColor($r('sys.color.comp_background_tertiary'))
                .enabled(!appSessionHost.clearingCredential)
                .onClick(() => {
                  this.confirmClearCurrentCred = false;
                })

              Button(
                appSessionHost.clearingCredential ? '正在清除...' : '确认断开并清除',
                { type: ButtonType.Capsule, stateEffect: true }
              )
                .layoutWeight(1)
                .constraintSize({ minHeight: 40 })
                .fontSize(13)
                .fontWeight(FontWeight.Medium)
                .fontColor($r('sys.color.font_on_primary'))
                .backgroundColor($r('sys.color.alert'))
                .enabled(!appSessionHost.clearingCredential)
                .onClick(() => {
                  this.handleConfirmDisconnectAndClearCred();
                })
            }
            .width('100%')
          }
          .width('100%')
          .padding(12)
          .borderRadius(12)
          .backgroundColor($r('sys.color.comp_background_list_card'))
          .borderWidth(1)
          .borderColor($r('sys.color.alert'))
        }
      } else {
        Text('当前尚未连接任何局域网 OpenCode 主机。您可以通过 Scan Kit 扫码配对或手动填写私网地址建立连接。')
          .fontSize(13)
          .lineHeight(20)
          .fontColor($r('sys.color.font_secondary'))
          .width('100%')

        Button('切换服务器 / 前往扫码配对', { type: ButtonType.Capsule, stateEffect: true })
          .width('100%')
          .constraintSize({ minHeight: 44 })
          .fontSize(14)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('sys.color.font_on_primary'))
          .backgroundColor($r('sys.color.brand'))
          .onClick(() => {
            appNavigator.pushConnect();
          })
      }
    }
    .width('100%')
    .padding(16)
    .borderRadius(16)
    .backgroundColor($r('sys.color.comp_background_list_card'))
  }

  @Builder
  private buildSavedServersSection(): void {
    if (appSessionHost.savedProfiles.length > 0) {
      Column({ space: 12 }) {
        Row({ space: 8 }) {
          Text(`已保存的局域网主机（${appSessionHost.savedProfiles.length}）`)
            .fontSize(16)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('sys.color.font_primary'))
            .layoutWeight(1)

          Button('添加主机', { type: ButtonType.Capsule, stateEffect: true })
            .constraintSize({ minHeight: 40 })
            .fontSize(12)
            .fontColor($r('sys.color.brand'))
            .backgroundColor($r('sys.color.comp_background_tertiary'))
            .onClick(() => {
              appNavigator.pushConnect();
            })
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)

        ForEach(
          appSessionHost.savedProfiles,
          (profile: ServerProfile, index: number) => {
            Column({ space: 8 }) {
              Row({ space: 8 }) {
                Column({ space: 3 }) {
                  Row({ space: 6 }) {
                    Text(profile.displayName)
                      .fontSize(14)
                      .fontWeight(FontWeight.Medium)
                      .fontColor($r('sys.color.font_primary'))
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                      .layoutWeight(1)

                    if (
                      appSessionHost.activeProfile !== undefined &&
                      appSessionHost.activeProfile.serverId === profile.serverId
                    ) {
                      Text('当前已连')
                        .fontSize(10)
                        .fontWeight(FontWeight.Medium)
                        .fontColor($r('sys.color.confirm'))
                        .padding({ left: 6, right: 6, top: 2, bottom: 2 })
                        .borderRadius(6)
                        .backgroundColor($r('sys.color.comp_background_list_card'))
                    } else if (this.isDefaultSavedProfile(profile, index)) {
                      Text('默认')
                        .fontSize(10)
                        .fontWeight(FontWeight.Medium)
                        .fontColor($r('sys.color.brand'))
                        .padding({ left: 6, right: 6, top: 2, bottom: 2 })
                        .borderRadius(6)
                        .backgroundColor($r('sys.color.comp_background_list_card'))
                    }
                  }
                  .alignItems(VerticalAlign.Center)

                  Text(`${profile.baseUrl} · 前缀 ${profile.apiPrefix ?? DEFAULT_API_PREFIX}`)
                    .fontSize(12)
                    .fontFamily('monospace')
                    .fontColor($r('sys.color.font_secondary'))
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                }
                .layoutWeight(1)
                .alignItems(HorizontalAlign.Start)
              }
              .width('100%')

              Row({ space: 8 }) {
                Button(
                  this.connectingServerId === profile.serverId
                    ? '连接中...'
                    : (appSessionHost.activeProfile?.serverId === profile.serverId ? '重连' : '切换连接'),
                  { type: ButtonType.Capsule, stateEffect: true }
                )
                  .constraintSize({ minHeight: 40 })
                  .fontSize(12)
                  .fontColor($r('sys.color.font_on_primary'))
                  .backgroundColor($r('sys.color.brand'))
                  .enabled(!this.isServerBusy())
                  .accessibilityText(
                    `${appSessionHost.activeProfile?.serverId === profile.serverId ? '重连' : '切换并连接'}主机 ${profile.displayName}`
                  )
                  .onClick(() => {
                    this.handleConnectProfile(profile);
                  })

                if (!this.isDefaultSavedProfile(profile, index)) {
                  Button(
                    this.settingDefaultServerId === profile.serverId ? '保存中...' : '设为默认',
                    { type: ButtonType.Capsule, stateEffect: true }
                  )
                    .constraintSize({ minHeight: 40 })
                    .fontSize(12)
                    .fontColor($r('sys.color.font_primary'))
                    .backgroundColor($r('sys.color.comp_background_list_card'))
                    .enabled(!this.isServerBusy())
                    .accessibilityText(`将主机 ${profile.displayName} 设为冷启动默认主机`)
                    .onClick(() => {
                      this.handleSetDefaultProfile(profile);
                    })
                }

                Blank()

                if (this.pendingDeleteServerId === profile.serverId) {
                  Button('取消', { type: ButtonType.Capsule, stateEffect: true })
                    .constraintSize({ minHeight: 40 })
                    .fontSize(12)
                    .fontColor($r('sys.color.font_primary'))
                    .backgroundColor($r('sys.color.comp_background_list_card'))
                    .onClick(() => {
                      this.pendingDeleteServerId = '';
                    })

                  Button(
                    appSessionHost.deletingServerId === profile.serverId ? '删除中...' : '确认删除',
                    { type: ButtonType.Capsule, stateEffect: true }
                  )
                    .constraintSize({ minHeight: 40 })
                    .fontSize(12)
                    .fontColor($r('sys.color.font_on_primary'))
                    .backgroundColor($r('sys.color.alert'))
                    .enabled(!this.isServerBusy())
                    .onClick(() => {
                      this.handleConfirmDeleteProfile(profile);
                    })
                } else {
                  Button('删除', { type: ButtonType.Capsule, stateEffect: true })
                    .constraintSize({ minHeight: 40 })
                    .fontSize(12)
                    .fontColor($r('sys.color.alert'))
                    .backgroundColor($r('sys.color.comp_background_list_card'))
                    .enabled(!this.isServerBusy())
                    .accessibilityText(`删除已保存主机 ${profile.displayName}`)
                    .onClick(() => {
                      this.pendingDeleteServerId = profile.serverId;
                    })
                }
              }
              .width('100%')
              .alignItems(VerticalAlign.Center)
            }
            .width('100%')
            .padding(12)
            .borderRadius(12)
            .backgroundColor($r('sys.color.comp_background_tertiary'))
          },
          (profile: ServerProfile, index: number): string =>
            `${profile.serverId}_${profile.lastConnectedAt}_${index}`
        )
      }
      .width('100%')
      .padding(16)
      .borderRadius(16)
      .backgroundColor($r('sys.color.comp_background_list_card'))
    }
  }

  @Builder
  private buildDisplayPreferencesSection(): void {
    Column({ space: 12 }) {
      Text('对话与显示偏好')
        .fontSize(16)
        .fontWeight(FontWeight.Medium)
        .fontColor($r('sys.color.font_primary'))
        .width('100%')

      Row({ space: 12 }) {
        Column({ space: 3 }) {
          Text('代码块自动换行')
            .fontSize(14)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('sys.color.font_primary'))
          Text(
            appPreferencesStore.codeBlockWordWrap
              ? '当前：长代码自动换行展示'
              : '当前：保留原始缩进并横向滚动'
          )
            .fontSize(12)
            .fontColor($r('sys.color.font_secondary'))
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)

        Toggle({ type: ToggleType.Switch, isOn: this.codeWrapToggleOn })
          .selectedColor($r('sys.color.brand'))
          .enabled(!appPreferencesStore.saving)
          .accessibilityText('切换代码块自动换行或横向滚动')
          .onChange((isOn: boolean) => {
            if (isOn !== this.codeWrapToggleOn) {
              this.handleToggleCodeBlockWordWrap(isOn);
            }
          })
      }
      .width('100%')
      .constraintSize({ minHeight: 48 })
      .alignItems(VerticalAlign.Center)

      Divider()
        .color($r('sys.color.comp_divider'))

      Row({ space: 12 }) {
        Column({ space: 3 }) {
          Text('默认展开思考过程')
            .fontSize(14)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('sys.color.font_primary'))
          Text(
            appPreferencesStore.reasoningDefaultExpanded
              ? '当前：新思考块（ReasoningCard）默认展开'
              : '当前：新思考块默认折叠，点击可随时展开'
          )
            .fontSize(12)
            .fontColor($r('sys.color.font_secondary'))
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)

        Toggle({ type: ToggleType.Switch, isOn: this.reasoningExpandToggleOn })
          .selectedColor($r('sys.color.brand'))
          .enabled(!appPreferencesStore.saving)
          .accessibilityText('切换思考过程卡片默认折叠或展开')
          .onChange((isOn: boolean) => {
            if (isOn !== this.reasoningExpandToggleOn) {
              this.handleToggleReasoningExpanded(isOn);
            }
          })
      }
      .width('100%')
      .constraintSize({ minHeight: 48 })
      .alignItems(VerticalAlign.Center)

      Divider()
        .color($r('sys.color.comp_divider'))

      Row({ space: 12 }) {
        Column({ space: 3 }) {
          Text('清理本地视图缓存')
            .fontSize(14)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('sys.color.font_primary'))
          Text('清除异常提示条与未打开会话的内存缓存，不删除主机与密码')
            .fontSize(12)
            .fontColor($r('sys.color.font_secondary'))
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)

        Button('清理缓存', { type: ButtonType.Capsule, stateEffect: true })
          .constraintSize({ minHeight: 40 })
          .fontSize(12)
          .fontColor($r('sys.color.font_primary'))
          .backgroundColor($r('sys.color.comp_background_tertiary'))
          .onClick(() => {
            this.handleClearLocalCache();
          })
      }
      .width('100%')
      .constraintSize({ minHeight: 48 })
      .alignItems(VerticalAlign.Center)

      if (this.cacheFeedbackMessage.length > 0) {
        Text(this.cacheFeedbackMessage)
          .fontSize(12)
          .lineHeight(18)
          .fontColor($r('sys.color.confirm'))
          .width('100%')
          .padding({ left: 10, right: 10, top: 8, bottom: 8 })
          .borderRadius(10)
          .backgroundColor($r('sys.color.comp_background_tertiary'))
      }
    }
    .width('100%')
    .padding(16)
    .borderRadius(16)
    .backgroundColor($r('sys.color.comp_background_list_card'))
  }

  @Builder
  private buildTroubleshootingSection(): void {
    Column({ space: 12 }) {
      Row({ space: 8 }) {
        SymbolGlyph($r('sys.symbol.ohos_wifi'))
          .fontSize(18)
          .fontColor([$r('sys.color.brand')])
        Text('局域网连接与排错检查卡')
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('sys.color.font_primary'))
          .layoutWeight(1)
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      // 可复制的电脑端启动命令块
      Row({ space: 8 }) {
        Text(RECOMMENDED_SERVE_COMMAND)
          .fontSize(12)
          .fontFamily('monospace')
          .fontColor($r('sys.color.font_primary'))
          .copyOption(CopyOptions.LocalDevice)
          .layoutWeight(1)

        Button(
          this.serveCmdCopyState === 'copied'
            ? '已复制'
            : (this.copyingServeCmd ? '复制中' : '复制命令'),
          { type: ButtonType.Capsule, stateEffect: true }
        )
          .constraintSize({ minHeight: 40 })
          .fontSize(12)
          .fontColor($r('sys.color.brand'))
          .backgroundColor($r('sys.color.comp_background_list_card'))
          .enabled(!this.copyingServeCmd)
          .accessibilityText('复制电脑端启动命令 opencode serve --hostname 0.0.0.0 --port 4096')
          .onClick(() => {
            this.handleCopyServeCommand();
          })
      }
      .width('100%')
      .padding({ left: 12, right: 8, top: 8, bottom: 8 })
      .borderRadius(12)
      .backgroundColor($r('sys.color.comp_background_tertiary'))
      .alignItems(VerticalAlign.Center)

      Column({ space: 8 }) {
        Text('1. 启动参数：电脑端需监听 0.0.0.0（例如上方命令或运行 opencode pair 扫码配对），切勿仅绑定 127.0.0.1。')
          .fontSize(13)
          .lineHeight(20)
          .fontColor($r('sys.color.font_secondary'))
          .width('100%')

        Text('2. 同 Wi-Fi 与隔离：确认手机与电脑连接同一局域网 Wi-Fi，路由器未开启 AP 隔离或访客网络隔离。')
          .fontSize(13)
          .lineHeight(20)
          .fontColor($r('sys.color.font_secondary'))
          .width('100%')

        Text('3. Windows / 系统防火墙：请在“高级安全 Windows Defender 防火墙”放行 OpenCode 端口（默认入站 TCP 4096），并确认网络配置为“专用网络”。')
          .fontSize(13)
          .lineHeight(20)
          .fontColor($r('sys.color.font_secondary'))
          .width('100%')

        Text('4. Basic Auth 凭据核对：命中 HTTP 401 时，请核对默认用户名 opencode 及电脑端环境变量 OPENCODE_SERVER_PASSWORD，或重新生成 opencode pair 一次性二维码。')
          .fontSize(13)
          .lineHeight(20)
          .fontColor($r('sys.color.font_secondary'))
          .width('100%')
      }
      .width('100%')

      Divider()
        .color($r('sys.color.comp_divider'))

      Column({ space: 6 }) {
        Text('权限与隐私最小化说明')
          .fontSize(14)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('sys.color.font_primary'))
          .width('100%')

        Text('• 纯局域网直连：LanAddressGuard 仅放行私网 IP、IPv6 链路本地/ULA 与 *.local，自动拦截全部公网 IP 与公网域名。\n• 零云端与零遥测：无云端中转、无 Push 推送、无第三方统计上报。\n• 最小权限与硬件隔离：仅申请 INTERNET 与 GET_NETWORK_INFO 两项基础网络权限；主机档案保存在本机沙箱 RDB（S1），密码与令牌隔离保存在鸿蒙硬件级 AssetStoreKit，卸载应用即彻底销毁。')
          .fontSize(12.5)
          .lineHeight(20)
          .fontColor($r('sys.color.font_secondary'))
          .width('100%')
      }
      .width('100%')
    }
    .width('100%')
    .padding(16)
    .borderRadius(16)
    .backgroundColor($r('sys.color.comp_background_list_card'))
    .borderWidth(this.highlightTroubleshooting ? 1.5 : 0)
    .borderColor(this.highlightTroubleshooting ? $r('sys.color.brand') : Color.Transparent)
  }

  @Builder
  private buildAboutSection(): void {
    Column({ space: 10 }) {
      Text('关于 Opencode Remote')
        .fontSize(16)
        .fontWeight(FontWeight.Medium)
        .fontColor($r('sys.color.font_primary'))
        .width('100%')

      Row() {
        Text('应用版本')
          .fontSize(13)
          .fontColor($r('sys.color.font_secondary'))
        Blank()
        Text(`v${APP_VERSION_NAME}`)
          .fontSize(13)
          .fontFamily('monospace')
          .fontColor($r('sys.color.font_primary'))
      }
      .width('100%')

      Row() {
        Text('系统兼容基线')
          .fontSize(13)
          .fontColor($r('sys.color.font_secondary'))
        Blank()
        Text(APP_TARGET_API_LABEL)
          .fontSize(13)
          .fontFamily('monospace')
          .fontColor($r('sys.color.font_primary'))
      }
      .width('100%')

      Row() {
        Text('开源协议与致谢')
          .fontSize(13)
          .fontColor($r('sys.color.font_secondary'))
        Blank()
        Text('OpenCode (Pure LAN Client)')
          .fontSize(13)
          .fontColor($r('sys.color.font_primary'))
      }
      .width('100%')
    }
    .width('100%')
    .padding(16)
    .borderRadius(16)
    .backgroundColor($r('sys.color.comp_background_list_card'))
  }

  build() {
    NavDestination() {
      Scroll(this.pageScroller) {
        Column() {
          Column({ space: 14 }) {
            this.buildCurrentConnectionSection()
            this.buildSavedServersSection()
            this.buildDisplayPreferencesSection()
            this.buildTroubleshootingSection()
            this.buildAboutSection()
          }
          .width('100%')
          .constraintSize({ maxWidth: 640 })
          .padding({ left: 16, right: 16, top: 14, bottom: 32 })
        }
        .width('100%')
        .alignItems(HorizontalAlign.Center)
      }
      .width('100%')
      .height('100%')
      .scrollBar(BarState.Auto)
      .edgeEffect(EdgeEffect.Spring)
      .backgroundColor($r('sys.color.background_secondary'))
    }
    .title('设置与排错指南')
    .onReady((context: NavDestinationContext) => {
      const paramObj: Object | undefined = context.pathInfo.param as Object | undefined;
      if (paramObj !== undefined) {
        const routeParam: SettingsRouteParam = paramObj as SettingsRouteParam;
        if (routeParam.focusTroubleshooting === true) {
          this.highlightTroubleshooting = true;
          this.scrollFocusTimerId = setTimeout((): void => {
            this.scrollFocusTimerId = -1;
            try {
              this.pageScroller.scrollEdge(Edge.Bottom);
            } catch {
              // 忽略视图未就绪异常
            }
          }, 120);
        }
      }
    })
  }
}
