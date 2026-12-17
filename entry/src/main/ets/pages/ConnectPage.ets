import { common } from '@kit.AbilityKit';
import {
  DEFAULT_BASIC_AUTH_USERNAME,
  DEFAULT_OPENCODE_PORT,
  ServerProfile
} from 'core_model';
import { LanAddressGuard, LanValidationResult } from 'core_net';
import {
  appSessionHost,
  ConnectAttemptOutcome
} from '../app/AppSessionHost';
import {
  DiscoveredLanServer,
  LanMdnsDiscoverer
} from '../feature_pair/discovery/LanMdnsDiscoverer';
import {
  PairingQrScanner,
  PairingScanOutcome
} from '../feature_pair/scan/PairingQrScanner';
import { ConnectRouteParam } from '../navigation/RouteNames';

@Builder
export function ConnectPageBuilder(): void {
  ConnectPage();
}

/**
 * 局域网连接、扫码配对、mDNS 发现与主机档案管理页（PRD 第 5.1 & 6 节）
 *
 * - 全量使用 @ComponentV2 + @Local，零 V1 装饰器与零 any
 * - 响应式单栏 + constraintSize({ maxWidth: 560 }) 居中约束，兼容折叠屏展开态
 * - 仅在 onShown 启动 mDNS，onHidden / onWillDisappear 立即 stopSearchingMDNS()
 * - 严守异步状态真实性：探测中锁定动作防连点；命中 401 自动回填地址并展开密码表单；凭据落盘后立即清空内存明文
 */
@ComponentV2
export struct ConnectPage {
  @Local discoveredServers: DiscoveredLanServer[] = [];
  @Local mdnsSearching: boolean = false;
  @Local mdnsStatusHint: string = '';

  @Local manualExpanded: boolean = false;
  @Local manualUrlInput: string = '';
  @Local manualDisplayNameInput: string = '';
  @Local manualDirectoryInput: string = '';
  @Local manualUsernameInput: string = DEFAULT_BASIC_AUTH_USERNAME;
  @Local manualPasswordInput: string = '';

  @Local scanningQr: boolean = false;
  @Local connectingTargetLabel: string = '';
  @Local pendingDeleteServerId: string = '';

  @Local preparedManualUrl: string = '';
  @Local statusBannerTitle: string = '';
  @Local statusBannerBody: string = '';
  @Local statusBannerKind: 'none' | 'warning' | 'error' = 'none';
  @Local failureDetailItems: string[] = [];
  @Local showTroubleshootingTips: boolean = false;

  private navStack: NavPathStack = new NavPathStack();
  private mdnsDiscoverer: LanMdnsDiscoverer | undefined = undefined;

  aboutToAppear(): void {
    this.mdnsDiscoverer = new LanMdnsDiscoverer({
      onServersChanged: (servers: DiscoveredLanServer[]): void => {
        this.discoveredServers = servers;
      },
      onSearchStateChanged: (searching: boolean, statusHint?: string): void => {
        this.mdnsSearching = searching;
        if (statusHint !== undefined && statusHint.length > 0) {
          this.mdnsStatusHint = statusHint;
        } else if (searching) {
          this.mdnsStatusHint = '';
        }
      }
    });
    appSessionHost.reloadSavedProfiles();
  }

  aboutToDisappear(): void {
    this.stopMdnsSafely();
    this.manualPasswordInput = '';
  }

  private getAbilityContext(): common.UIAbilityContext | undefined {
    try {
      return this.getUIContext().getHostContext() as common.UIAbilityContext;
    } catch {
      return undefined;
    }
  }

  private showToastSafe(message: string): void {
    try {
      this.getUIContext().getPromptAction().showToast({
        message: message,
        duration: 2000
      });
    } catch {
      // 忽略页面销毁瞬间的 Toast 异常
    }
  }

  private startMdnsSafely(): void {
    const ctx: common.UIAbilityContext | undefined = this.getAbilityContext();
    if (ctx !== undefined && this.mdnsDiscoverer !== undefined) {
      this.mdnsDiscoverer.start(ctx);
    }
  }

  private stopMdnsSafely(): void {
    if (this.mdnsDiscoverer !== undefined) {
      this.mdnsDiscoverer.stop();
    }
  }

  private refreshMdnsSafely(): void {
    const ctx: common.UIAbilityContext | undefined = this.getAbilityContext();
    if (ctx !== undefined && this.mdnsDiscoverer !== undefined) {
      this.mdnsDiscoverer.refresh(ctx);
    }
  }

  private clearStatusFeedback(): void {
    this.statusBannerKind = 'none';
    this.statusBannerTitle = '';
    this.statusBannerBody = '';
    this.failureDetailItems = [];
    this.showTroubleshootingTips = false;
  }

  private isAnyConnectBusy(): boolean {
    return this.scanningQr || appSessionHost.connecting || appSessionHost.deletingServerId.length > 0;
  }

  /**
   * 触发系统 Scan Kit 扫码配对 -> 并发探测 -> 自动落盘跳转或 401 回填
   */
  private async handleScanQrPairing(): Promise<void> {
    if (this.isAnyConnectBusy()) {
      return;
    }
    const ctx: common.UIAbilityContext | undefined = this.getAbilityContext();
    if (ctx === undefined) {
      return;
    }

    this.clearStatusFeedback();
    this.scanningQr = true;
    let scanOutcome: PairingScanOutcome;
    try {
      scanOutcome = await PairingQrScanner.scanFromSystemUi(ctx);
    } finally {
      this.scanningQr = false;
    }

    // 用户主动取消扫码：静默返回不报错
    if (scanOutcome.status === 'canceled') {
      return;
    }

    if (scanOutcome.status === 'loopback_only') {
      this.statusBannerKind = 'warning';
      this.statusBannerTitle = '电脑端仅监听本地回环地址';
      this.statusBannerBody = scanOutcome.userMessage;
      this.showTroubleshootingTips = true;
      return;
    }

    if (scanOutcome.status === 'public_blocked') {
      this.statusBannerKind = 'error';
      this.statusBannerTitle = '已拦截公网地址';
      this.statusBannerBody = scanOutcome.userMessage;
      return;
    }

    if (scanOutcome.status !== 'parsed' || scanOutcome.candidateBaseUrls.length === 0) {
      this.statusBannerKind = 'error';
      this.statusBannerTitle = '二维码无法识别';
      this.statusBannerBody = scanOutcome.userMessage;
      return;
    }

    this.connectingTargetLabel = '扫码候选主机';
    try {
      const connectResult: ConnectAttemptOutcome = await appSessionHost.connectAndActivate({
        candidateUrls: scanOutcome.candidateBaseUrls,
        allowLoopback: false,
        directory: scanOutcome.directory,
        pairingCode: scanOutcome.pairingCode,
        authConnectPath: scanOutcome.authConnectPath
      });
      this.applyConnectOutcome(connectResult, scanOutcome.directory);
    } finally {
      this.connectingTargetLabel = '';
      this.preparedManualUrl = '';
    }
  }

  /**
   * 点击 mDNS 自动发现到的局域网主机发起连接
   */
  private async handleConnectDiscoveredServer(item: DiscoveredLanServer): Promise<void> {
    if (this.isAnyConnectBusy()) {
      return;
    }
    this.clearStatusFeedback();
    this.connectingTargetLabel = item.baseUrl;
    try {
      const result: ConnectAttemptOutcome = await appSessionHost.connectAndActivate({
        candidateUrls: [item.baseUrl],
        allowLoopback: false,
        displayName: item.serviceName
      });
      this.applyConnectOutcome(result, undefined, item.serviceName);
    } finally {
      this.connectingTargetLabel = '';
      this.preparedManualUrl = '';
    }
  }

  /**
   * 提交手动输入表单并验证连接
   */
  private async handleSubmitManualForm(): Promise<void> {
    if (this.isAnyConnectBusy()) {
      return;
    }
    this.clearStatusFeedback();

    const rawAddr: string = this.manualUrlInput.trim();
    if (rawAddr.length === 0) {
      this.statusBannerKind = 'warning';
      this.statusBannerTitle = '请输入局域网地址';
      this.statusBannerBody = `例如 192.168.1.10:${DEFAULT_OPENCODE_PORT} 或 macbook.local:${DEFAULT_OPENCODE_PORT}`;
      return;
    }

    // 若未填写端口且为简单主机名/IPv4，保持用户输入或补全 http:// 后交由 LanAddressGuard 严格校验
    const preparedUrl: string = ConnectPage.prepareManualAddressInput(rawAddr);
    const guardCheck: LanValidationResult = LanAddressGuard.validateUrl(preparedUrl, {
      allowLoopback: true
    });
    if (!guardCheck.allowed || guardCheck.endpoint === undefined) {
      this.statusBannerKind = 'error';
      this.statusBannerTitle = guardCheck.reason === 'PUBLIC_ADDRESS_BLOCKED'
        ? '已拦截公网地址'
        : '局域网地址格式无效';
      this.statusBannerBody = guardCheck.message;
      return;
    }

    const normalizedUrl: string = guardCheck.endpoint.normalizedBaseUrl;
    this.preparedManualUrl = normalizedUrl;
    const passwordSnapshot: string = this.manualPasswordInput;
    const usernameSnapshot: string = this.manualUsernameInput.trim().length > 0
      ? this.manualUsernameInput.trim()
      : DEFAULT_BASIC_AUTH_USERNAME;

    this.connectingTargetLabel = normalizedUrl;
    try {
      const result: ConnectAttemptOutcome = await appSessionHost.connectAndActivate({
        candidateUrls: [normalizedUrl],
        allowLoopback: true,
        displayName: this.manualDisplayNameInput,
        directory: this.manualDirectoryInput,
        manualUsername: usernameSnapshot,
        manualPassword: passwordSnapshot
      });

      if (result.status === 'connected') {
        // 密码安全落盘后立刻清空组件内存明文（PRD 第 5.1 节）
        this.manualPasswordInput = '';
      }
      this.applyConnectOutcome(result);
    } finally {
      this.connectingTargetLabel = '';
      this.preparedManualUrl = '';
    }
  }

  /**
   * 一键重连已保存的服务器档案
   */
  private async handleReconnectSavedProfile(profile: ServerProfile): Promise<void> {
    if (this.isAnyConnectBusy()) {
      return;
    }
    this.clearStatusFeedback();
    this.pendingDeleteServerId = '';
    this.connectingTargetLabel = profile.serverId;
    try {
      const result: ConnectAttemptOutcome = await appSessionHost.reconnectSavedProfile(profile);
      this.applyConnectOutcome(result, profile.directory, profile.displayName);
    } finally {
      this.connectingTargetLabel = '';
      this.preparedManualUrl = '';
    }
  }

  /**
   * 确认删除已保存主机档案（级联清除 RDB 与 AssetStoreKit 硬件安全区密钥）
   */
  private async handleConfirmDeleteProfile(profile: ServerProfile): Promise<void> {
    if (this.isAnyConnectBusy()) {
      return;
    }
    try {
      await appSessionHost.deleteSavedProfile(profile.serverId);
      this.pendingDeleteServerId = '';
      this.showToastSafe(`已删除主机 ${profile.displayName} 及其安全区凭据`);
    } catch (err) {
      const msg: string = err instanceof Error ? err.message : '删除主机档案失败';
      this.statusBannerKind = 'error';
      this.statusBannerTitle = '删除主机失败';
      this.statusBannerBody = msg;
    }
  }

  /**
   * 统一处理连接探测结果：
   * - connected: 真实确认落盘完成后返回首页会话列表
   * - auth_required (401): 自动回填胜出地址、展开手动表单并聚焦提示补输密码
   * - probe_failed: 输出失败明细与结构化局域网排错提示
   */
  private applyConnectOutcome(
    outcome: ConnectAttemptOutcome,
    prefillDirectory?: string,
    prefillDisplayName?: string
  ): void {
    if (outcome.status === 'connected' && outcome.profile !== undefined) {
      this.manualPasswordInput = '';
      this.stopMdnsSafely();
      this.showToastSafe(`已连接 ${outcome.profile.displayName}`);
      if (this.navStack.size() > 0) {
        this.navStack.pop(true);
      }
      return;
    }

    if (outcome.status === 'auth_required') {
      if (outcome.winningBaseUrl !== undefined && outcome.winningBaseUrl.length > 0) {
        this.manualUrlInput = outcome.winningBaseUrl;
      }
      if (
        prefillDisplayName !== undefined &&
        prefillDisplayName.trim().length > 0 &&
        this.manualDisplayNameInput.trim().length === 0
      ) {
        this.manualDisplayNameInput = prefillDisplayName.trim();
      }
      if (
        prefillDirectory !== undefined &&
        prefillDirectory.trim().length > 0 &&
        this.manualDirectoryInput.trim().length === 0
      ) {
        this.manualDirectoryInput = prefillDirectory.trim();
      }
      if (this.manualUsernameInput.trim().length === 0) {
        this.manualUsernameInput = DEFAULT_BASIC_AUTH_USERNAME;
      }
      this.manualExpanded = true;
      this.statusBannerKind = 'warning';
      this.statusBannerTitle = '需要访问密码（HTTP 401）';
      this.statusBannerBody = outcome.errorMessage;
      this.showTroubleshootingTips = false;
      return;
    }

    this.statusBannerKind = 'error';
    this.statusBannerTitle = '局域网连接探测未通过';
    this.statusBannerBody = outcome.errorMessage;
    this.failureDetailItems = outcome.failureDetails;
    this.showTroubleshootingTips = true;
  }

  /**
   * 补全用户手动输入的缺省 http:// 协议头；若用户仅填了主机名/IPv4 而未填端口，自动补全默认端口 4096
   */
  private static prepareManualAddressInput(rawInput: string): string {
    const trimmed: string = rawInput.trim();
    const hasScheme: boolean = trimmed.indexOf('://') >= 0;
    const withScheme: string = hasScheme ? trimmed : `http://${trimmed}`;

    // 检查 authority 部分是否显式包含端口号
    const afterScheme: string = withScheme.slice(withScheme.indexOf('://') + 3);
    let authorityEnd: number = afterScheme.length;
    const slashIdx: number = afterScheme.indexOf('/');
    const queryIdx: number = afterScheme.indexOf('?');
    if (slashIdx >= 0 && slashIdx < authorityEnd) {
      authorityEnd = slashIdx;
    }
    if (queryIdx >= 0 && queryIdx < authorityEnd) {
      authorityEnd = queryIdx;
    }
    const authority: string = afterScheme.slice(0, authorityEnd);
    const restPath: string = afterScheme.slice(authorityEnd);

    if (authority.startsWith('[')) {
      const closeBracket: number = authority.indexOf(']');
      if (closeBracket > 0 && closeBracket === authority.length - 1) {
        const prefixScheme: string = withScheme.slice(0, withScheme.indexOf('://') + 3);
        return `${prefixScheme}${authority}:${DEFAULT_OPENCODE_PORT}${restPath}`;
      }
      return withScheme;
    }

    if (authority.length > 0 && authority.indexOf(':') < 0) {
      const prefixScheme: string = withScheme.slice(0, withScheme.indexOf('://') + 3);
      return `${prefixScheme}${authority}:${DEFAULT_OPENCODE_PORT}${restPath}`;
    }
    return withScheme;
  }

  private static formatAuthBadgeText(scheme: string): string {
    if (scheme === 'basic') {
      return 'Basic 鉴权';
    }
    if (scheme === 'bearer') {
      return '配对令牌';
    }
    return '免密直连';
  }

  @Builder
  private buildScanHeroCard(): void {
    Column({ space: 12 }) {
      Row({ space: 10 }) {
        SymbolGlyph($r('sys.symbol.qrcode'))
          .fontSize(22)
          .fontColor([$r('sys.color.brand')])

        Column({ space: 2 }) {
          Text('扫码快速配对')
            .fontSize(16)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('sys.color.font_primary'))
          Text('在电脑终端运行 opencode pair，支持直接扫码或从相册选取截图')
            .fontSize(13)
            .lineHeight(18)
            .fontColor($r('sys.color.font_secondary'))
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)
      }
      .width('100%')
      .alignItems(VerticalAlign.Top)

      Button({ type: ButtonType.Capsule, stateEffect: true }) {
        Row({ space: 8 }) {
          if (this.scanningQr || (appSessionHost.connecting && this.connectingTargetLabel === '扫码候选主机')) {
            LoadingProgress()
              .width(18)
              .height(18)
              .color($r('sys.color.brand_font_contrary'))
            Text(this.scanningQr ? '正在打开扫码界面...' : '正在并发探测局域网网卡...')
              .fontSize(15)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('sys.color.brand_font_contrary'))
          } else {
            SymbolGlyph($r('sys.symbol.qrcode'))
              .fontSize(18)
              .fontColor([$r('sys.color.brand_font_contrary')])
            Text('扫描配对二维码')
              .fontSize(15)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('sys.color.brand_font_contrary'))
          }
        }
        .justifyContent(FlexAlign.Center)
        .alignItems(VerticalAlign.Center)
      }
      .width('100%')
      .constraintSize({ minHeight: 44 })
      .backgroundColor($r('sys.color.brand'))
      .enabled(!this.isAnyConnectBusy())
      .onClick(() => {
        this.handleScanQrPairing();
      })
    }
    .width('100%')
    .padding(16)
    .borderRadius(16)
    .backgroundColor($r('sys.color.comp_background_list_card'))
  }

  @Builder
  private buildStatusBannerCard(): void {
    if (this.statusBannerKind !== 'none' && this.statusBannerTitle.length > 0) {
      Column({ space: 8 }) {
        Row({ space: 8 }) {
          SymbolGlyph($r('sys.symbol.exclamationmark_triangle'))
            .fontSize(18)
            .fontColor([
              this.statusBannerKind === 'error'
                ? $r('sys.color.alert')
                : $r('sys.color.warning')
            ])

          Text(this.statusBannerTitle)
            .fontSize(14)
            .fontWeight(FontWeight.Medium)
            .fontColor(
              this.statusBannerKind === 'error'
                ? $r('sys.color.alert')
                : $r('sys.color.warning')
            )
            .layoutWeight(1)
        }
        .width('100%')

        if (this.statusBannerBody.length > 0) {
          Text(this.statusBannerBody)
            .fontSize(13)
            .lineHeight(19)
            .fontColor($r('sys.color.font_primary'))
            .width('100%')
        }

        if (this.failureDetailItems.length > 0) {
          Column({ space: 4 }) {
            ForEach(
              this.failureDetailItems,
              (detail: string, idx: number) => {
                Text(`• ${detail}`)
                  .fontSize(12)
                  .lineHeight(17)
                  .fontColor($r('sys.color.font_secondary'))
                  .width('100%')
              },
              (detail: string, idx: number): string => `${idx}_${detail}`
            )
          }
          .width('100%')
          .padding({ top: 4 })
        }

        if (this.showTroubleshootingTips) {
          Divider()
            .color($r('sys.color.comp_divider'))
            .margin({ top: 4, bottom: 4 })

          Column({ space: 4 }) {
            Text('局域网排错检查项：')
              .fontSize(12)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('sys.color.font_primary'))
              .width('100%')
            Text('1. 确认手机与电脑连接同一局域网 Wi-Fi（未开启 AP 隔离）')
              .fontSize(12)
              .lineHeight(18)
              .fontColor($r('sys.color.font_secondary'))
              .width('100%')
            Text('2. 确认电脑端以 opencode serve --hostname 0.0.0.0 启动（而非仅 127.0.0.1）')
              .fontSize(12)
              .lineHeight(18)
              .fontColor($r('sys.color.font_secondary'))
              .width('100%')
            Text('3. 确认电脑系统防火墙已放行 OpenCode TCP 端口（默认 4096）')
              .fontSize(12)
              .lineHeight(18)
              .fontColor($r('sys.color.font_secondary'))
              .width('100%')
          }
          .width('100%')
        }
      }
      .width('100%')
      .padding(14)
      .borderRadius(14)
      .backgroundColor($r('sys.color.comp_background_list_card'))
      .borderWidth(1)
      .borderColor(
        this.statusBannerKind === 'error'
          ? $r('sys.color.alert')
          : $r('sys.color.warning')
      )
    }
  }

  @Builder
  private buildMdnsDiscoverySection(): void {
    Column({ space: 10 }) {
      Row() {
        Row({ space: 8 }) {
          SymbolGlyph($r('sys.symbol.ohos_wifi'))
            .fontSize(18)
            .fontColor([$r('sys.color.brand')])
          Text('局域网自动发现 (mDNS)')
            .fontSize(15)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('sys.color.font_primary'))
        }
        .layoutWeight(1)

        if (this.mdnsSearching) {
          LoadingProgress()
            .width(16)
            .height(16)
            .color($r('sys.color.font_secondary'))
            .margin({ right: 6 })
        }

        Button({ type: ButtonType.Circle, stateEffect: true }) {
          SymbolGlyph($r('sys.symbol.arrow_clockwise'))
            .fontSize(18)
            .fontColor([$r('sys.color.font_primary')])
        }
        .width(40)
        .height(40)
        .backgroundColor($r('sys.color.comp_background_tertiary'))
        .accessibilityText('重新扫描局域网 mDNS 主机')
        .enabled(!this.isAnyConnectBusy())
        .onClick(() => {
          this.refreshMdnsSafely();
        })
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      if (this.discoveredServers.length === 0) {
        Text(
          this.mdnsStatusHint.length > 0
            ? this.mdnsStatusHint
            : (this.mdnsSearching
                ? '正在监听局域网内的 OpenCode 服务广播（若当前 CLI 版本未发送 mDNS 广播，请直接扫码或手动输入内网 IP）...'
                : '暂未发现局域网广播主机，可点击右上角刷新或手动输入地址。')
        )
          .fontSize(13)
          .lineHeight(19)
          .fontColor($r('sys.color.font_secondary'))
          .width('100%')
          .padding({ top: 4, bottom: 4 })
      } else {
        Column({ space: 8 }) {
          ForEach(
            this.discoveredServers,
            (srv: DiscoveredLanServer) => {
              Row({ space: 10 }) {
                Column({ space: 4 }) {
                  Row({ space: 6 }) {
                    Text(srv.serviceName)
                      .fontSize(15)
                      .fontWeight(FontWeight.Medium)
                      .fontColor($r('sys.color.font_primary'))
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })

                    Text(`${srv.rttMs} ms`)
                      .fontSize(11)
                      .fontColor($r('sys.color.confirm'))
                      .padding({ left: 6, right: 6, top: 2, bottom: 2 })
                      .borderRadius(8)
                      .backgroundColor($r('sys.color.comp_background_tertiary'))

                    if (srv.requiresAuth) {
                      Text('需密码')
                        .fontSize(11)
                        .fontColor($r('sys.color.warning'))
                        .padding({ left: 6, right: 6, top: 2, bottom: 2 })
                        .borderRadius(8)
                        .backgroundColor($r('sys.color.comp_background_tertiary'))
                    }
                  }

                  Text(srv.baseUrl)
                    .fontSize(12)
                    .fontColor($r('sys.color.font_secondary'))
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                }
                .layoutWeight(1)
                .alignItems(HorizontalAlign.Start)

                Button(
                  appSessionHost.connecting && this.connectingTargetLabel === srv.baseUrl
                    ? '连接中...'
                    : '连接',
                  { type: ButtonType.Capsule, stateEffect: true }
                )
                  .constraintSize({ minWidth: 72, minHeight: 40 })
                  .fontSize(13)
                  .enabled(!this.isAnyConnectBusy())
                  .onClick(() => {
                    this.handleConnectDiscoveredServer(srv);
                  })
              }
              .width('100%')
              .padding(12)
              .borderRadius(12)
              .backgroundColor($r('sys.color.comp_background_secondary'))
            },
            (srv: DiscoveredLanServer): string => srv.baseUrl
          )
        }
        .width('100%')
      }
    }
    .width('100%')
    .padding(16)
    .borderRadius(16)
    .backgroundColor($r('sys.color.comp_background_list_card'))
  }

  @Builder
  private buildManualInputSection(): void {
    Column({ space: 12 }) {
      Row() {
        Column({ space: 2 }) {
          Text('手动输入局域网地址')
            .fontSize(15)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('sys.color.font_primary'))
          Text('支持私网 IPv4 / IPv6 / *.local 主机与 Basic Auth 鉴权')
            .fontSize(12)
            .fontColor($r('sys.color.font_secondary'))
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)

        SymbolGlyph(
          this.manualExpanded
            ? $r('sys.symbol.chevron_up')
            : $r('sys.symbol.chevron_down')
        )
          .fontSize(18)
          .fontColor([$r('sys.color.font_primary')])
          .width(40)
          .height(40)
      }
      .width('100%')
      .constraintSize({ minHeight: 44 })
      .alignItems(VerticalAlign.Center)
      .accessibilityGroup(true)
      .accessibilityText(
        this.manualExpanded
          ? '手动输入局域网地址，当前已展开，点击收起表单'
          : '手动输入局域网地址，当前已收起，点击展开表单'
      )
      .onClick(() => {
        this.manualExpanded = !this.manualExpanded;
      })

      if (this.manualExpanded) {
        Divider().color($r('sys.color.comp_divider'))

        Column({ space: 12 }) {
          Column({ space: 6 }) {
            Text('局域网服务地址（必填）')
              .fontSize(13)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('sys.color.font_primary'))
            TextInput({
              text: this.manualUrlInput,
              placeholder: `http://192.168.1.10:${DEFAULT_OPENCODE_PORT}`
            })
              .width('100%')
              .constraintSize({ minHeight: 44 })
              .enabled(!this.isAnyConnectBusy())
              .onChange((val: string) => {
                this.manualUrlInput = val;
              })
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)

          Column({ space: 6 }) {
            Text('主机备注名称（可选）')
              .fontSize(13)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('sys.color.font_primary'))
            TextInput({
              text: this.manualDisplayNameInput,
              placeholder: '例如：书房开发工作站'
            })
              .width('100%')
              .constraintSize({ minHeight: 44 })
              .enabled(!this.isAnyConnectBusy())
              .onChange((val: string) => {
                this.manualDisplayNameInput = val;
              })
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)

          Column({ space: 6 }) {
            Text('默认工作区目录（可选，x-opencode-directory）')
              .fontSize(13)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('sys.color.font_primary'))
            TextInput({
              text: this.manualDirectoryInput,
              placeholder: '留空则使用服务端当前启动目录'
            })
              .width('100%')
              .constraintSize({ minHeight: 44 })
              .enabled(!this.isAnyConnectBusy())
              .onChange((val: string) => {
                this.manualDirectoryInput = val;
              })
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)

          Column({ space: 6 }) {
            Text('Basic Auth 用户名（默认 opencode）')
              .fontSize(13)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('sys.color.font_primary'))
            TextInput({
              text: this.manualUsernameInput,
              placeholder: DEFAULT_BASIC_AUTH_USERNAME
            })
              .width('100%')
              .constraintSize({ minHeight: 44 })
              .enabled(!this.isAnyConnectBusy())
              .onChange((val: string) => {
                this.manualUsernameInput = val;
              })
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)

          Column({ space: 6 }) {
            Text('Basic Auth 访问密码（服务端设置密码时填写）')
              .fontSize(13)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('sys.color.font_primary'))
            TextInput({
              text: this.manualPasswordInput,
              placeholder: '验证通过后加密存入硬件安全区并立即清除明文'
            })
              .type(InputType.Password)
              .width('100%')
              .constraintSize({ minHeight: 44 })
              .enabled(!this.isAnyConnectBusy())
              .onChange((val: string) => {
                this.manualPasswordInput = val;
              })
          }
          .width('100%')
          .alignItems(HorizontalAlign.Start)

          Button({ type: ButtonType.Capsule, stateEffect: true }) {
            Row({ space: 8 }) {
              if (
                appSessionHost.connecting &&
                this.preparedManualUrl.length > 0 &&
                this.connectingTargetLabel === this.preparedManualUrl
              ) {
                LoadingProgress()
                  .width(18)
                  .height(18)
                  .color($r('sys.color.brand_font_contrary'))
              }
              Text(
                appSessionHost.connecting &&
                this.preparedManualUrl.length > 0 &&
                this.connectingTargetLabel === this.preparedManualUrl
                  ? '正在验证连通性与鉴权...'
                  : '验证并连接主机'
              )
                .fontSize(15)
                .fontWeight(FontWeight.Medium)
                .fontColor($r('sys.color.brand_font_contrary'))
            }
            .justifyContent(FlexAlign.Center)
          }
          .width('100%')
          .constraintSize({ minHeight: 44 })
          .backgroundColor($r('sys.color.brand'))
          .enabled(!this.isAnyConnectBusy())
          .onClick(() => {
            this.handleSubmitManualForm();
          })
        }
        .width('100%')
      }
    }
    .width('100%')
    .padding(16)
    .borderRadius(16)
    .backgroundColor($r('sys.color.comp_background_list_card'))
  }

  @Builder
  private buildSavedProfilesSection(): void {
    Column({ space: 10 }) {
      Text('已保存主机档案')
        .fontSize(15)
        .fontWeight(FontWeight.Medium)
        .fontColor($r('sys.color.font_primary'))
        .width('100%')

      if (appSessionHost.savedProfiles.length === 0) {
        Text('尚无已保存主机。首次扫码或手动连接成功后，档案将自动保存在本机。')
          .fontSize(13)
          .lineHeight(19)
          .fontColor($r('sys.color.font_secondary'))
          .width('100%')
          .padding({ top: 4, bottom: 4 })
      } else {
        Column({ space: 10 }) {
          ForEach(
            appSessionHost.savedProfiles,
            (profile: ServerProfile) => {
              Column({ space: 8 }) {
                Row({ space: 8 }) {
                  Column({ space: 4 }) {
                    Row({ space: 6 }) {
                      Text(profile.displayName)
                        .fontSize(15)
                        .fontWeight(FontWeight.Medium)
                        .fontColor($r('sys.color.font_primary'))
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })

                      if (
                        appSessionHost.activeProfile !== undefined &&
                        appSessionHost.activeProfile.serverId === profile.serverId
                      ) {
                        Text('当前连接')
                          .fontSize(11)
                          .fontColor($r('sys.color.confirm'))
                          .padding({ left: 6, right: 6, top: 2, bottom: 2 })
                          .borderRadius(8)
                          .backgroundColor($r('sys.color.comp_background_tertiary'))
                      }

                      Text(ConnectPage.formatAuthBadgeText(profile.authScheme))
                        .fontSize(11)
                        .fontColor($r('sys.color.font_secondary'))
                        .padding({ left: 6, right: 6, top: 2, bottom: 2 })
                        .borderRadius(8)
                        .backgroundColor($r('sys.color.comp_background_tertiary'))
                    }

                    Text(profile.baseUrl)
                      .fontSize(12)
                      .fontColor($r('sys.color.font_secondary'))
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })

                    if (profile.directory !== undefined && profile.directory.length > 0) {
                      Text(`目录：${profile.directory}`)
                        .fontSize(12)
                        .fontColor($r('sys.color.font_tertiary'))
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                    }
                  }
                  .layoutWeight(1)
                  .alignItems(HorizontalAlign.Start)

                  Row({ space: 6 }) {
                    Button(
                      appSessionHost.connecting && this.connectingTargetLabel === profile.serverId
                        ? '重连中...'
                        : '连接',
                      { type: ButtonType.Capsule, stateEffect: true }
                    )
                      .constraintSize({ minWidth: 68, minHeight: 40 })
                      .fontSize(13)
                      .enabled(!this.isAnyConnectBusy())
                      .onClick(() => {
                        this.handleReconnectSavedProfile(profile);
                      })

                    Button({ type: ButtonType.Circle, stateEffect: true }) {
                      SymbolGlyph($r('sys.symbol.trash'))
                        .fontSize(17)
                        .fontColor([$r('sys.color.alert')])
                    }
                    .width(40)
                    .height(40)
                    .backgroundColor($r('sys.color.comp_background_tertiary'))
                    .accessibilityText(`删除主机 ${profile.displayName}`)
                    .enabled(!this.isAnyConnectBusy())
                    .onClick(() => {
                      if (this.pendingDeleteServerId === profile.serverId) {
                        this.pendingDeleteServerId = '';
                      } else {
                        this.pendingDeleteServerId = profile.serverId;
                      }
                    })
                  }
                }
                .width('100%')
                .alignItems(VerticalAlign.Center)

                // 轻二次确认行（防止误删主机与硬件安全区凭据，且展示真实删除进行态）
                if (this.pendingDeleteServerId === profile.serverId) {
                  Row({ space: 8 }) {
                    Text('将同步清除本机档案与安全区密码，确认删除？')
                      .fontSize(12)
                      .fontColor($r('sys.color.alert'))
                      .layoutWeight(1)

                    Button('取消', { type: ButtonType.Capsule, stateEffect: true })
                      .constraintSize({ minWidth: 60, minHeight: 40 })
                      .fontSize(12)
                      .fontColor($r('sys.color.font_primary'))
                      .backgroundColor($r('sys.color.comp_background_tertiary'))
                      .enabled(appSessionHost.deletingServerId !== profile.serverId)
                      .onClick(() => {
                        this.pendingDeleteServerId = '';
                      })

                    Button(
                      appSessionHost.deletingServerId === profile.serverId ? '删除中...' : '确认删除',
                      { type: ButtonType.Capsule, stateEffect: true }
                    )
                      .constraintSize({ minWidth: 76, minHeight: 40 })
                      .fontSize(12)
                      .fontColor($r('sys.color.brand_font_contrary'))
                      .backgroundColor($r('sys.color.alert'))
                      .enabled(!this.isAnyConnectBusy())
                      .onClick(() => {
                        this.handleConfirmDeleteProfile(profile);
                      })
                  }
                  .width('100%')
                  .padding({ top: 6 })
                  .alignItems(VerticalAlign.Center)
                }
              }
              .width('100%')
              .padding(12)
              .borderRadius(12)
              .backgroundColor($r('sys.color.comp_background_secondary'))
            },
            (profile: ServerProfile): string =>
              `${profile.serverId}_${profile.lastConnectedAt}_${profile.authScheme}`
          )
        }
        .width('100%')
      }
    }
    .width('100%')
    .padding(16)
    .borderRadius(16)
    .backgroundColor($r('sys.color.comp_background_list_card'))
  }

  build() {
    NavDestination() {
      Scroll() {
        Column() {
          Column({ space: 14 }) {
            this.buildScanHeroCard()
            this.buildStatusBannerCard()
            this.buildMdnsDiscoverySection()
            this.buildManualInputSection()
            this.buildSavedProfilesSection()
          }
          .width('100%')
          .constraintSize({ maxWidth: 560 })
          .padding({ left: 16, right: 16, top: 12, bottom: 32 })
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
    .title('连接局域网主机')
    .onReady((context: NavDestinationContext) => {
      this.navStack = context.pathStack;
      const paramObj: Object | undefined = context.pathInfo.param as Object | undefined;
      if (paramObj !== undefined) {
        const routeParam: ConnectRouteParam = paramObj as ConnectRouteParam;
        if (routeParam.prefillBaseUrl !== undefined && routeParam.prefillBaseUrl.trim().length > 0) {
          this.manualUrlInput = routeParam.prefillBaseUrl.trim();
        }
        if (routeParam.expandManualForm === true) {
          this.manualExpanded = true;
        }
        if (routeParam.reasonMessage !== undefined && routeParam.reasonMessage.trim().length > 0) {
          this.statusBannerKind = 'warning';
          this.statusBannerTitle = '请确认主机连接信息';
          this.statusBannerBody = routeParam.reasonMessage.trim();
        }
      }
    })
    .onShown(() => {
      appSessionHost.reloadSavedProfiles();
      this.startMdnsSafely();
    })
    .onHidden(() => {
      this.stopMdnsSafely();
    })
    .onWillDisappear(() => {
      this.stopMdnsSafely();
      this.manualPasswordInput = '';
    })
  }
}
