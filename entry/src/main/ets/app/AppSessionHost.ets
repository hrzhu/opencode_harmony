import { ApplicationStateChangeCallback, common } from '@kit.AbilityKit';
import {
  AuthScheme,
  DEFAULT_API_PREFIX,
  DEFAULT_BASIC_AUTH_USERNAME,
  ModelInfoDto,
  NormalizedSseEvent,
  PermissionDecision,
  PermissionRequestDto,
  PromptAsyncOptionsDto,
  ServerCredential,
  ServerProfile,
  SessionDto,
  SessionMessageEnvelopeDto,
  SessionMessagesResultDto,
  SessionModelRefDto,
  SessionRunState,
  SessionStatusDto,
  SseConnectionState,
  SseFatalError
} from 'core_model';
import {
  CredentialVault,
  LanEndpointProber,
  LanOpenCodeClient,
  LanProbeSummary,
  LanProbeWinner,
  OpenCodeHttpError,
  RcpRestClient,
  RestRawResponse
} from 'core_net';
import { ServerProfileStore } from '../storage/ServerProfileStore';
import { appPreferencesStore } from '../storage/AppPreferencesStore';
import { BatchedDeltaChunk, DeltaBatcher, DeltaStreamKind } from '../feature_chat/stream/DeltaBatcher';
import { IncrementalMarkdownEngine } from '../feature_chat/markdown/IncrementalMarkdownEngine';
import { ApprovalQueueItem, PermissionQueueStore } from '../feature_chat/permission/PermissionQueueStore';

const RECONCILE_DEBOUNCE_MS: number = 200;

/**
 * 配对码兑换响应结构兼容 DTO（严格类型，禁止 any）
 */
interface PairingExchangeRequestDto {
  code: string;
}

interface PairingExchangeUserDto {
  username?: string;
}

interface PairingExchangeResponseDto {
  token?: string;
  sessionToken?: string;
  accessToken?: string;
  secret?: string;
  password?: string;
  username?: string;
  scheme?: string;
  user?: PairingExchangeUserDto;
  data?: PairingExchangeResponseDto;
}

interface PairingExchangeResult {
  candidates: ServerCredential[];
}

interface SelectedSessionModelState {
  id: string;
  providerID: string;
  name: string;
}

/**
 * 发起局域网探测与连接动作的输入参数
 */
export interface ConnectRequestInput {
  candidateUrls: string[];
  allowLoopback?: boolean;
  displayName?: string;
  directory?: string;
  apiPrefix?: string;
  /**
   * 可选一次性配对码（仅在只读并发探测胜出唯一地址后单通道兑换）
   */
  pairingCode?: string;
  /**
   * 可选来自扫码 URL 的原始配对路径（如 /auth/connect/<code> 或 /api/auth/connect/<code>）
   */
  authConnectPath?: string;
  /**
   * 手动表单提交的临时鉴权信息（验证通过并加密写入 CredentialVault 后调用方立刻清空组件明文）
   */
  manualUsername?: string;
  manualPassword?: string;
  /**
   * 若来自点击已保存主机重连，指定既有 serverId
   */
  preferredServerId?: string;
  /**
   * 是否为冷启动后台静默重连
   */
  silentColdStart?: boolean;
}

/**
 * 连接探测动作的结构化返回结果（驱动 ConnectPage 精准承接 401 密码补录与排错提示）
 */
export type ConnectAttemptStatus =
  | 'connected'
  | 'auth_required'
  | 'probe_failed'
  | 'exchange_failed';

export interface ConnectAttemptOutcome {
  status: ConnectAttemptStatus;
  winningBaseUrl?: string;
  rttMs?: number;
  profile?: ServerProfile;
  errorMessage: string;
  failureDetails: string[];
}

/**
 * 供首页会话列表直接渲染的轻量条目视图模型
 */
export interface SessionListEntry {
  session: SessionDto;
  runState: SessionRunState;
  statusMessage?: string;
}

/**
 * 全局连接、会话与实时事件中枢（PRD 第 4.2.3、5.1、5.3 节）
 *
 * - 严格使用 ArkUI V2 @ObservedV2 + @Trace 驱动 UI 局部响应式刷新
 * - sessionLoadEpoch 递增防串台：切换主机或会话时自动丢弃在途旧请求慢响应
 * - reconciling 单飞锁 + 200ms 合并防抖：断线恢复/前台唤醒时批量拉取 /api/session、/api/session/status 与 /api/permission
 * - 预留待审批权限提醒条状态（pendingPermissions / topPendingPermission）与外部订阅钩子，供 Phase 3 PermissionQueueStore 无缝接入
 */
@ObservedV2
export class AppSessionHost {
  @Trace public initialized: boolean = false;
  @Trace public coldStartReconnecting: boolean = false;
  @Trace public connecting: boolean = false;
  @Trace public loadingSessions: boolean = false;
  @Trace public creatingSession: boolean = false;
  @Trace public deletingServerId: string = '';
  @Trace public clearingCredential: boolean = false;
  @Trace public sessionLoadEpoch: number = 0;

  @Trace public savedProfiles: ServerProfile[] = [];
  @Trace public activeProfile: ServerProfile | undefined = undefined;
  @Trace public sseState: SseConnectionState = 'DISCONNECTED';

  @Trace public sessions: SessionDto[] = [];
  @Trace public sessionRunStates: Record<string, SessionRunState> = {};
  @Trace public activeSessionId: string = '';
  @Trace public activeSessionTitle: string = '';
  @Trace public activeSessionDirectory: string = '';

  // Phase 3A 对话加载、发送、停止与当前步元信息（供 Phase 3B ChatPage 消费）
  @Trace public loadingMessages: boolean = false;
  @Trace public sendingPrompt: boolean = false;
  @Trace public stoppingSession: boolean = false;
  @Trace public activeSessionError: string = '';
  @Trace public activeStepAgent: string = '';
  @Trace public activeStepModel: string = '';

  // 会话级 Model 列表、切换进行态与选中态（供 ChatPage 胶囊与 ModelPickerSheet 消费）
  @Trace public availableModels: ModelInfoDto[] = [];
  @Trace public loadingModels: boolean = false;
  @Trace public modelsLoadError: string = '';
  @Trace public switchingModel: boolean = false;
  @Trace public switchingModelTargetKey: string = '';
  @Trace public modelSwitchError: string = '';
  @Trace public activeSessionModelId: string = '';
  @Trace public activeSessionModelProviderId: string = '';
  @Trace public activeSessionModelName: string = '';

  @Trace public connectionBannerMessage: string = '';
  @Trace public sessionListError: string = '';

  // 跨会话权限/表单审批提醒条兼容视图（由 permissionQueue 统一驱动，兼容既有 Index.ets）
  @Trace public pendingPermissions: PermissionRequestDto[] = [];
  @Trace public pendingPermissionCount: number = 0;

  /**
   * 块级增量 Markdown 引擎（@ObservedV2，供 Phase 3B TranscriptListView / TranscriptDataSource 直接绑定）
   */
  public readonly markdownEngine: IncrementalMarkdownEngine = new IncrementalMarkdownEngine();

  /**
   * 统一并发审批与交互表单队列 Store（@ObservedV2，供 Phase 3B PermissionApprovalDock 直接绑定）
   */
  public readonly permissionQueue: PermissionQueueStore = new PermissionQueueStore();

  private readonly deltaBatcher: DeltaBatcher;
  private readonly credentialVault: CredentialVault = new CredentialVault();
  private readonly profileStore: ServerProfileStore;
  private readonly prober: LanEndpointProber = new LanEndpointProber();

  private appContext: common.ApplicationContext | undefined = undefined;
  private appStateCallback: ApplicationStateChangeCallback | undefined = undefined;
  private activeClient: LanOpenCodeClient | undefined = undefined;

  private hostConnectionEpoch: number = 0;
  private optimisticMessageSeq: number = 0;

  private reconciling: boolean = false;
  private reconcileQueuedAfterInFlight: boolean = false;
  private reconcileDebounceTimerId: number = -1;

  private readonly externalEventSubscribers: Set<(event: NormalizedSseEvent) => void> =
    new Set<(event: NormalizedSseEvent) => void>();
  private readonly sessionSelectedModels: Map<string, SelectedSessionModelState> =
    new Map<string, SelectedSessionModelState>();

  private bootstrapTask: Promise<void> | undefined = undefined;

  constructor() {
    this.profileStore = new ServerProfileStore(this.credentialVault);
    this.deltaBatcher = new DeltaBatcher((chunks: BatchedDeltaChunk[]): void => {
      this.applyBatchedDeltas(chunks);
    });
  }

  /**
   * 在 EntryAbility.onCreate 中初始化 RDB、绑定进程级前后台监听，并触发冷启动静默重连
   */
  public async bootstrap(context: common.UIAbilityContext): Promise<void> {
    if (this.bootstrapTask !== undefined) {
      await this.bootstrapTask;
      return;
    }

    const run = async (): Promise<void> => {
      const appCtx: common.ApplicationContext = context.getApplicationContext();
      this.bindProcessLifecycle(appCtx);

      try {
        await appPreferencesStore.init(appCtx);
        await this.profileStore.init(appCtx);
        this.savedProfiles = await this.profileStore.listProfiles();
        this.initialized = true;
      } catch (err) {
        this.initialized = true;
        const msg: string = err instanceof Error ? err.message : '本地数据库初始化失败';
        this.connectionBannerMessage = msg;
        return;
      }

      // 冷启动静默重连最近一次连接过的主机（失败不弹阻断弹窗，仅在首页温和提示）
      const recent: ServerProfile | undefined = await this.profileStore.getMostRecentProfile();
      if (recent !== undefined && recent.lastConnectedAt > 0 && this.activeProfile === undefined) {
        this.coldStartReconnecting = true;
        this.connectionBannerMessage = `正在静默重连 ${recent.displayName}...`;
        try {
          const outcome: ConnectAttemptOutcome = await this.connectAndActivate({
            candidateUrls: [recent.baseUrl],
            allowLoopback: true,
            displayName: recent.displayName,
            directory: recent.directory,
            apiPrefix: recent.apiPrefix,
            preferredServerId: recent.serverId,
            silentColdStart: true
          });
          if (outcome.status !== 'connected') {
            this.connectionBannerMessage = `上次连接的主机（${recent.displayName}）暂不可达，请确认电脑端 OpenCode 已启动。`;
          } else {
            this.connectionBannerMessage = '';
          }
        } finally {
          this.coldStartReconnecting = false;
        }
      }
    };

    this.bootstrapTask = run();
    await this.bootstrapTask;
  }

  /**
   * 获取当前激活的局域网客户端实例（供 Phase 3/4 对话与 Diff 页面调用）
   */
  public getActiveClient(): LanOpenCodeClient | undefined {
    return this.activeClient;
  }

  /**
   * 订阅归一化后的实时 SSE 事件（供 Phase 3 DeltaBatcher / PermissionQueueStore 接入）
   */
  public subscribeSseEvents(listener: (event: NormalizedSseEvent) => void): () => void {
    this.externalEventSubscribers.add(listener);
    return (): void => {
      this.externalEventSubscribers.delete(listener);
    };
  }

  /**
   * 递增并返回最新会话加载纪元（sessionLoadEpoch），用于切换会话时丢弃慢返回的旧会话水合响应
   */
  public nextSessionLoadEpoch(targetSessionId: string): number {
    this.activeSessionId = targetSessionId;
    this.sessionLoadEpoch++;
    return this.sessionLoadEpoch;
  }

  /**
   * 校验传入的 epoch 是否仍为当前有效会话纪元
   */
  public isCurrentSessionLoadEpoch(epoch: number): boolean {
    return epoch === this.sessionLoadEpoch;
  }

  /**
   * 当前是否已连接有效局域网主机
   */
  public hasActiveConnection(): boolean {
    return this.activeProfile !== undefined && this.activeClient !== undefined;
  }

  /**
   * 获取首条待审批权限/表单请求（供首页顶部跨会话提醒条一键跳转）
   */
  public getTopPendingPermission(): PermissionRequestDto | undefined {
    const topItem: ApprovalQueueItem | undefined = this.permissionQueue.getTopItem();
    if (topItem !== undefined) {
      return topItem.toLegacyPermissionView();
    }
    return this.pendingPermissions.length > 0 ? this.pendingPermissions[0] : undefined;
  }

  /**
   * 仅用于本地单元测试注入模拟客户端（不触达真实网络）
   */
  public attachClientForTesting(client: LanOpenCodeClient | undefined): void {
    this.hostConnectionEpoch++;
    this.activeClient = client;
  }

  /**
   * 打开并水合指定会话历史消息（严格校验 sessionLoadEpoch 防止快速切会话串台）
   */
  public async openSession(sessionId: string, title?: string, directory?: string): Promise<boolean> {
    const trimmedId: string = sessionId.trim();
    if (trimmedId.length === 0) {
      return false;
    }

    const epoch: number = this.nextSessionLoadEpoch(trimmedId);
    const connEpoch: number = this.hostConnectionEpoch;

    this.deltaBatcher.clear();
    this.markdownEngine.reset();
    this.activeSessionError = '';
    this.activeStepAgent = '';
    this.activeStepModel = '';
    this.resetActiveModelTransientState();
    this.restoreInitialSessionModel(trimmedId);
    this.activeSessionTitle = title !== undefined ? title.trim() : this.resolveKnownSessionTitle(trimmedId);
    this.activeSessionDirectory = directory !== undefined ? directory.trim() : this.resolveKnownSessionDirectory(trimmedId);

    const client: LanOpenCodeClient | undefined = this.activeClient;
    if (client === undefined) {
      this.activeSessionError = '当前未连接任何 OpenCode 局域网主机';
      return false;
    }

    // 异步拉取当前工作区可用模型列表，不阻塞历史消息水合（受 sessionLoadEpoch 防串台保护）
    this.loadAvailableModels().catch(() => {
      // modelsLoadError 已由 loadAvailableModels 记录
    });

    this.loadingMessages = true;
    try {
      const result: SessionMessagesResultDto = await client.getSessionMessagesWithMeta(trimmedId);
      if (!this.isCurrentSessionLoadEpoch(epoch) || connEpoch !== this.hostConnectionEpoch) {
        // 用户已快速切换到其他会话或断连，静默丢弃过期响应防串台
        return false;
      }

      this.markdownEngine.hydrateFromMessages(result.messages, true);
      if (this.activeSessionModelId.length === 0) {
        this.inferSessionModelFromMessages(trimmedId, result.messages);
      }
      if (result.endedWithIdle) {
        this.setSessionRunState(trimmedId, 'idle');
      }
      return true;
    } catch (err) {
      if (this.isCurrentSessionLoadEpoch(epoch) && connEpoch === this.hostConnectionEpoch) {
        this.activeSessionError = err instanceof Error ? err.message : '加载会话历史消息失败';
      }
      return false;
    } finally {
      if (this.isCurrentSessionLoadEpoch(epoch) && connEpoch === this.hostConnectionEpoch) {
        this.loadingMessages = false;
      }
    }
  }

  /**
   * 离开当前对话页时清理流式缓冲与会话纪元（保留全局会话列表与跨会话审批队列）
   */
  public leaveActiveSession(): void {
    this.deltaBatcher.clear();
    this.sessionLoadEpoch++;
    this.activeSessionId = '';
    this.activeSessionTitle = '';
    this.activeSessionDirectory = '';
    this.activeSessionError = '';
    this.loadingMessages = false;
    this.stoppingSession = false;
    this.sendingPrompt = false;
    this.resetActiveModelTransientState();
    this.activeSessionModelId = '';
    this.activeSessionModelProviderId = '';
    this.activeSessionModelName = '';
  }

  /**
   * 构造模型唯一选择键（providerID::id）
   */
  public static buildModelSelectionKey(providerId: string, modelId: string): string {
    return `${providerId}::${modelId}`;
  }

  /**
   * 获取当前会话模型胶囊展示文案（未获取到时兜底“选择模型”）
   */
  public resolveActiveModelDisplayLabel(): string {
    if (this.activeSessionModelName.trim().length > 0) {
      return this.activeSessionModelName.trim();
    }
    if (this.activeSessionModelId.trim().length > 0) {
      return this.activeSessionModelId.trim();
    }
    return '选择模型';
  }

  /**
   * 判断候选模型是否为当前活跃会话已选中模型
   */
  public isModelSelected(model: ModelInfoDto): boolean {
    if (this.activeSessionModelId.length === 0) {
      return false;
    }
    const idMatched: boolean =
      model.id === this.activeSessionModelId || model.modelID === this.activeSessionModelId;
    if (!idMatched) {
      return false;
    }
    if (this.activeSessionModelProviderId.length > 0 && model.providerID.length > 0) {
      return model.providerID === this.activeSessionModelProviderId;
    }
    return true;
  }

  /**
   * 拉取当前活跃会话工作区的可用模型列表（GET /api/model?location[directory]=...）
   * 严格校验 sessionLoadEpoch 与 hostConnectionEpoch 防止快切会话串台
   */
  public async loadAvailableModels(): Promise<ModelInfoDto[]> {
    const client: LanOpenCodeClient | undefined = this.activeClient;
    if (client === undefined) {
      this.modelsLoadError = '当前未连接任何 OpenCode 局域网主机';
      return [];
    }

    const epoch: number = this.sessionLoadEpoch;
    const connEpoch: number = this.hostConnectionEpoch;
    const workspaceDir: string | undefined =
      this.activeSessionDirectory.trim().length > 0 ? this.activeSessionDirectory.trim() : undefined;

    this.loadingModels = true;
    this.modelsLoadError = '';
    try {
      const models: ModelInfoDto[] = await client.listModels(workspaceDir);
      if (!this.isCurrentSessionLoadEpoch(epoch) || connEpoch !== this.hostConnectionEpoch) {
        return [];
      }
      this.availableModels = models;
      this.reconcileActiveModelAgainstCatalog(models);
      return models;
    } catch (err) {
      if (this.isCurrentSessionLoadEpoch(epoch) && connEpoch === this.hostConnectionEpoch) {
        this.modelsLoadError = err instanceof Error ? err.message : '拉取可用模型列表失败';
      }
      return [];
    } finally {
      if (this.isCurrentSessionLoadEpoch(epoch) && connEpoch === this.hostConnectionEpoch) {
        this.loadingModels = false;
      }
    }
  }

  /**
   * 切换当前活跃会话模型（POST /api/session/:id/model）
   * 严守异步状态真实性：仅服务端确认成功后更新当前已选模型，失败保留原模型并在面板内展示错误
   */
  public async selectActiveSessionModel(model: ModelInfoDto): Promise<boolean> {
    const client: LanOpenCodeClient | undefined = this.activeClient;
    const sessionId: string = this.activeSessionId;
    if (client === undefined || sessionId.length === 0) {
      this.modelSwitchError = '当前未连接会话，无法切换模型';
      return false;
    }
    if (this.switchingModel) {
      return false;
    }
    if (this.isModelSelected(model)) {
      this.modelSwitchError = '';
      return true;
    }

    const epoch: number = this.sessionLoadEpoch;
    const connEpoch: number = this.hostConnectionEpoch;
    this.switchingModel = true;
    this.switchingModelTargetKey = AppSessionHost.buildModelSelectionKey(model.providerID, model.id);
    this.modelSwitchError = '';

    try {
      await client.selectSessionModel(sessionId, model.id, model.providerID);
      if (this.isCurrentSessionLoadEpoch(epoch) && connEpoch === this.hostConnectionEpoch) {
        this.applySelectedModelForSession(sessionId, model.id, model.providerID, model.name);
        return true;
      }
      return false;
    } catch (err) {
      if (this.isCurrentSessionLoadEpoch(epoch) && connEpoch === this.hostConnectionEpoch) {
        this.modelSwitchError = err instanceof Error ? err.message : '切换模型失败，请稍后重试';
      }
      return false;
    } finally {
      this.switchingModel = false;
      this.switchingModelTargetKey = '';
    }
  }

  /**
   * 发送用户消息（乐观插入用户气泡，按 clientMsgId / inboxID 幂等去重；走 v2 /prompt 并保留 404 回退）
   */
  public async sendPrompt(text: string, options?: PromptAsyncOptionsDto): Promise<boolean> {
    const client: LanOpenCodeClient | undefined = this.activeClient;
    const sessionId: string = this.activeSessionId;
    const trimmed: string = text.trim();
    if (client === undefined || sessionId.length === 0 || trimmed.length === 0) {
      return false;
    }
    if (this.sendingPrompt) {
      return false;
    }

    const epoch: number = this.sessionLoadEpoch;
    const connEpoch: number = this.hostConnectionEpoch;
    const clientMsgId: string =
      (options?.messageID !== undefined && options.messageID.trim().length > 0)
        ? options.messageID.trim()
        : this.generateClientMessageId();

    this.sendingPrompt = true;
    this.activeSessionError = '';

    // 先同步刷出未落盘的旧流式文本，再乐观插入用户消息（后续 session.inbox.enqueued 按 inboxID 幂等合并）
    this.deltaBatcher.flushNow();
    this.markdownEngine.appendUserMessage(clientMsgId, trimmed, clientMsgId, 'optimistic');

    const mergedOptions: PromptAsyncOptionsDto = {
      messageID: clientMsgId,
      model: options?.model,
      agent: options?.agent,
      noReply: options?.noReply,
      system: options?.system
    };

    try {
      await client.promptAsync(sessionId, trimmed, mergedOptions);
      if (this.isCurrentSessionLoadEpoch(epoch) && connEpoch === this.hostConnectionEpoch) {
        this.setSessionRunState(sessionId, 'busy');
      }
      return true;
    } catch (err) {
      if (this.isCurrentSessionLoadEpoch(epoch) && connEpoch === this.hostConnectionEpoch) {
        this.activeSessionError = err instanceof Error ? err.message : '发送消息失败';
      }
      return false;
    } finally {
      this.sendingPrompt = false;
    }
  }

  /**
   * 中断当前活跃会话的生成任务（真实停止中态 + v2 POST /api/session/:id/interrupt?resume=true 及 404 回退）
   */
  public async stopActiveSession(): Promise<boolean> {
    const client: LanOpenCodeClient | undefined = this.activeClient;
    const sessionId: string = this.activeSessionId;
    if (client === undefined || sessionId.length === 0 || this.stoppingSession) {
      return false;
    }

    this.stoppingSession = true;
    this.activeSessionError = '';
    try {
      const ok: boolean = await client.abortSession(sessionId);
      if (ok && sessionId === this.activeSessionId) {
        this.deltaBatcher.flushNow();
        this.markdownEngine.finalizeAllOpenStreams(true);
        this.setSessionRunState(sessionId, 'idle');
      }
      return ok;
    } catch (err) {
      this.activeSessionError = err instanceof Error ? err.message : '中断生成失败';
      return false;
    } finally {
      this.stoppingSession = false;
    }
  }

  /**
   * 提交 OpenCode v2 交互表单回复（服务端确认成功才出队，失败保留卡片并展示内联错误）
   */
  public async replyActiveForm(itemId: string, answer: Record<string, string>): Promise<boolean> {
    const client: LanOpenCodeClient | undefined = this.activeClient;
    if (client === undefined) {
      return false;
    }
    const ok: boolean = await this.permissionQueue.submitFormReply(
      itemId,
      answer,
      async (sid: string, fid: string, ans: Record<string, string>): Promise<void> => {
        await client.replyForm(sid, fid, ans);
      }
    );
    this.syncPendingPermissionMirror();
    return ok;
  }

  /**
   * 提交旧版工具权限审批决策（服务端确认成功才出队，失败保留卡片并展示内联错误）
   */
  public async replyActivePermission(
    itemId: string,
    decision: PermissionDecision,
    message?: string
  ): Promise<boolean> {
    const client: LanOpenCodeClient | undefined = this.activeClient;
    if (client === undefined) {
      return false;
    }
    const ok: boolean = await this.permissionQueue.submitPermissionReply(
      itemId,
      decision,
      message,
      async (reqId: string, reply: PermissionDecision, msg?: string): Promise<void> => {
        await client.replyPermission(reqId, reply, msg);
      }
    );
    this.syncPendingPermissionMirror();
    return ok;
  }

  /**
   * 立即刷出 33ms 合帧器中待投递的流式增量
   */
  public flushPendingDeltas(): void {
    this.deltaBatcher.flushNow();
  }

  /**
   * 主动向状态中枢投递一条归一化 SSE 事件（供实时连接回调与单元测试复用）
   */
  public handleSseEvent(event: NormalizedSseEvent): void {
    this.handleRealtimeSseEvent(event);
  }

  /**
   * 查询指定会话当前的运行状态（idle / busy / retry）
   */
  public getSessionRunState(sessionId: string): SessionRunState {
    const st: SessionRunState | undefined = this.sessionRunStates[sessionId];
    return st ?? 'idle';
  }

  /**
   * 刷新已保存主机档案列表
   */
  public async reloadSavedProfiles(): Promise<void> {
    if (!this.profileStore.isInitialized()) {
      return;
    }
    this.savedProfiles = await this.profileStore.listProfiles();
  }

  /**
   * 核心连接闭环：
   * 1. 只读并发竞速探测（LanEndpointProber.probeFastest，严格解耦一次性配对码）
   * 2. 若携带单次配对码，仅向唯一胜出地址发起单通道兑换；若命中 401 且无可用凭据，返回 auth_required 触发 UI 展开手动密码补录
   * 3. 验证鉴权通过（HTTP 200 + application/json）后，凭据加密写入 CredentialVault，档案幂等落盘 RDB
   * 4. 切换活跃 LanOpenCodeClient，拉取会话列表与待处理权限，启动 SSE 实时流
   */
  public async connectAndActivate(input: ConnectRequestInput): Promise<ConnectAttemptOutcome> {
    if (this.connecting && !input.silentColdStart) {
      return {
        status: 'probe_failed',
        errorMessage: '正在执行局域网连接探测，请稍候...',
        failureDetails: []
      };
    }

    const connectEpoch: number = ++this.hostConnectionEpoch;
    if (!input.silentColdStart) {
      this.connecting = true;
    }

    try {
      const apiPrefix: string = input.apiPrefix ?? DEFAULT_API_PREFIX;
      const allowLoopback: boolean = input.allowLoopback ?? true;

      // 若用户已在手动表单填写密码，先在内存中构造一次性探测鉴权头（严禁记录日志）
      const hasManualPassword: boolean =
        input.manualPassword !== undefined && input.manualPassword.length > 0;
      const resolvedUsername: string =
        (input.manualUsername !== undefined && input.manualUsername.trim().length > 0)
          ? input.manualUsername.trim()
          : DEFAULT_BASIC_AUTH_USERNAME;

      let candidateAuthHeader: string | undefined = undefined;
      let pendingCredentialToSave: ServerCredential | undefined = undefined;

      if (hasManualPassword && input.manualPassword !== undefined) {
        pendingCredentialToSave = {
          scheme: 'basic',
          username: resolvedUsername,
          secret: input.manualPassword,
          updatedAt: Date.now()
        };
        candidateAuthHeader = this.credentialVault.formatAuthorizationHeader(pendingCredentialToSave);
      } else if (input.preferredServerId !== undefined && input.preferredServerId.trim().length > 0) {
        candidateAuthHeader = await this.credentialVault.buildAuthHeader(input.preferredServerId);
      }

      // Step 1: 严格只读并发探测 GET /api/session（不消耗单次配对码）
      const probeSummary: LanProbeSummary = await this.prober.probeFastest(input.candidateUrls, {
        allowLoopback: allowLoopback,
        apiPrefix: apiPrefix,
        authorizationHeader: candidateAuthHeader
      });

      if (connectEpoch !== this.hostConnectionEpoch) {
        return {
          status: 'probe_failed',
          errorMessage: '连接请求已被更新的操作替代',
          failureDetails: []
        };
      }

      if (probeSummary.winner === undefined) {
        const details: string[] = AppSessionHost.formatProbeFailures(probeSummary);
        return {
          status: 'probe_failed',
          errorMessage: '未能连通局域网内的 OpenCode 服务端',
          failureDetails: details
        };
      }

      const winner: LanProbeWinner = probeSummary.winner;
      const existingProfile: ServerProfile | undefined = this.profileStore.isInitialized()
        ? await this.profileStore.findByBaseUrl(winner.baseUrl)
        : undefined;
      const targetServerId: string = existingProfile !== undefined
        ? existingProfile.serverId
        : ServerProfileStore.deriveDeterministicServerId(winner.baseUrl);

      // 若首次探测未带 Authorization 头，但本地已有该归一化 baseUrl 对应的安全区凭据，自动尝试复用既有凭据验真
      let storedAuthHeader: string | undefined = candidateAuthHeader;
      if (storedAuthHeader === undefined && existingProfile !== undefined) {
        storedAuthHeader = await this.credentialVault.buildAuthHeader(existingProfile.serverId);
      }

      // Step 2: 若携带单次配对码（opencode pair），仅对唯一胜出的 baseUrl 执行单通道兑换
      // OpenCode 服务端通过 GET /auth/connect/<code> (Accept: application/json) 兑换 session token；
      // 兑换出的令牌可能是 HTTP Basic Auth 的 password（默认用户名 opencode）或 Bearer Token，需按顺序核验鉴权方案。
      let exchangedCandidates: ServerCredential[] = [];
      if (
        input.pairingCode !== undefined &&
        input.pairingCode.trim().length > 0 &&
        pendingCredentialToSave === undefined
      ) {
        const exchangeResult: PairingExchangeResult = await this.tryExchangePairingCode(
          winner.baseUrl,
          apiPrefix,
          input.pairingCode.trim(),
          input.authConnectPath
        );
        exchangedCandidates = exchangeResult.candidates;
        if (exchangedCandidates.length > 0) {
          pendingCredentialToSave = exchangedCandidates[0];
          storedAuthHeader = this.credentialVault.formatAuthorizationHeader(exchangedCandidates[0]);
        } else if (winner.requiresAuth && storedAuthHeader === undefined) {
          // 服务端要求鉴权但配对码未能兑换出有效令牌（可能已过期/已被使用或服务端需手动密码）
          return {
            status: 'auth_required',
            winningBaseUrl: winner.baseUrl,
            rttMs: winner.rttMs,
            errorMessage: '已定位局域网主机，但配对码未能完成自动鉴权（可能已过期或该主机需手动输入密码），请重新扫码或补充密码。',
            failureDetails: []
          };
        }
      }

      // Step 3: 若探测返回 401 Requires Auth，检验可用凭据是否能通过 GET /api/session (200 + JSON)
      if (winner.requiresAuth) {
        if (exchangedCandidates.length > 0) {
          // 逐一验证配对码兑换出的凭据形态（Basic 密码优先 / Bearer 兜底），命中即落盘
          let verifiedCredential: ServerCredential | undefined = undefined;
          for (let i: number = 0; i < exchangedCandidates.length; i++) {
            const candidateCred: ServerCredential = exchangedCandidates[i];
            const candidateHeader: string | undefined =
              this.credentialVault.formatAuthorizationHeader(candidateCred);
            if (candidateHeader === undefined) {
              continue;
            }
            const verifySummary: LanProbeSummary = await this.prober.probeFastest([winner.baseUrl], {
              allowLoopback: allowLoopback,
              apiPrefix: apiPrefix,
              authorizationHeader: candidateHeader
            });
            if (verifySummary.winner !== undefined && !verifySummary.winner.requiresAuth) {
              verifiedCredential = candidateCred;
              break;
            }
          }

          if (verifiedCredential === undefined) {
            return {
              status: 'auth_required',
              winningBaseUrl: winner.baseUrl,
              rttMs: winner.rttMs,
              errorMessage: '配对码兑换的令牌未通过服务端鉴权（HTTP 401），请重新运行 opencode pair 或手动输入密码。',
              failureDetails: []
            };
          }
          pendingCredentialToSave = verifiedCredential;
          storedAuthHeader = this.credentialVault.formatAuthorizationHeader(verifiedCredential);
        } else {
          if (storedAuthHeader === undefined) {
            return {
              status: 'auth_required',
              winningBaseUrl: winner.baseUrl,
              rttMs: winner.rttMs,
              errorMessage: hasManualPassword
                ? '用户名或密码不正确（HTTP 401），请核对后重试。'
                : '该 OpenCode 主机需要访问密码（HTTP 401），请在下方补充密码。',
              failureDetails: []
            };
          }

          const authVerifySummary: LanProbeSummary = await this.prober.probeFastest([winner.baseUrl], {
            allowLoopback: allowLoopback,
            apiPrefix: apiPrefix,
            authorizationHeader: storedAuthHeader
          });

          if (authVerifySummary.winner === undefined || authVerifySummary.winner.requiresAuth) {
            return {
              status: 'auth_required',
              winningBaseUrl: winner.baseUrl,
              rttMs: winner.rttMs,
              errorMessage: hasManualPassword
                ? '用户名或密码验证未通过（HTTP 401），请核对电脑端 OPENCODE_SERVER_PASSWORD。'
                : '已保存的鉴权凭据已失效（HTTP 401），请重新输入密码。',
              failureDetails: []
            };
          }
        }
      }

      // Step 4: 鉴权与连通性全部确认通过后，才将凭据加密写入 AssetStoreKit，并将档案落盘 RDB（严守异步真实性）
      let finalScheme: AuthScheme = existingProfile?.authScheme ?? 'none';
      let finalUsername: string | undefined = existingProfile?.username;

      if (pendingCredentialToSave !== undefined) {
        await this.credentialVault.save(targetServerId, pendingCredentialToSave);
        finalScheme = pendingCredentialToSave.scheme;
        finalUsername = pendingCredentialToSave.scheme === 'basic' ? pendingCredentialToSave.username : undefined;
      } else if (!winner.requiresAuth && storedAuthHeader === undefined) {
        finalScheme = 'none';
        finalUsername = undefined;
      }

      const resolvedDisplayName: string =
        (input.displayName !== undefined && input.displayName.trim().length > 0)
          ? input.displayName.trim()
          : (existingProfile?.displayName ?? ServerProfileStore.deriveDefaultDisplayName(winner.baseUrl));
      const resolvedDirectory: string | undefined =
        (input.directory !== undefined && input.directory.trim().length > 0)
          ? input.directory.trim()
          : existingProfile?.directory;

      const savedProfile: ServerProfile = await this.profileStore.upsertProfile({
        serverId: targetServerId,
        displayName: resolvedDisplayName,
        baseUrl: winner.baseUrl,
        directory: resolvedDirectory,
        apiPrefix: apiPrefix,
        authScheme: finalScheme,
        username: finalUsername
      }, true);

      this.savedProfiles = await this.profileStore.listProfiles();

      // Step 5: 激活新客户端并拉取首屏会话快照 + 建立 SSE 长连接
      await this.activateProfileClient(savedProfile, connectEpoch);

      return {
        status: 'connected',
        winningBaseUrl: savedProfile.baseUrl,
        rttMs: winner.rttMs,
        profile: savedProfile,
        errorMessage: '',
        failureDetails: []
      };
    } catch (err) {
      const msg: string = err instanceof Error ? err.message : '连接主机时发生未知错误';
      return {
        status: 'probe_failed',
        errorMessage: msg,
        failureDetails: []
      };
    } finally {
      if (!input.silentColdStart) {
        this.connecting = false;
      }
    }
  }

  /**
   * 一键重连已保存的服务器档案
   */
  public async reconnectSavedProfile(profile: ServerProfile): Promise<ConnectAttemptOutcome> {
    return await this.connectAndActivate({
      candidateUrls: [profile.baseUrl],
      allowLoopback: true,
      displayName: profile.displayName,
      directory: profile.directory,
      apiPrefix: profile.apiPrefix,
      preferredServerId: profile.serverId,
      silentColdStart: false
    });
  }

  /**
   * 主动断开当前连接主机并清理内存会话态
   */
  public disconnectActiveServer(): void {
    this.hostConnectionEpoch++;
    this.sessionLoadEpoch++;
    this.clearReconcileTimer();
    this.deltaBatcher.clear();
    this.markdownEngine.reset();
    this.permissionQueue.clear();

    if (this.activeClient !== undefined) {
      this.activeClient.dispose();
      this.activeClient = undefined;
    }

    this.activeProfile = undefined;
    this.sseState = 'DISCONNECTED';
    this.sessions = [];
    this.sessionRunStates = {};
    this.activeSessionId = '';
    this.activeSessionTitle = '';
    this.activeSessionDirectory = '';
    this.activeSessionError = '';
    this.loadingMessages = false;
    this.sendingPrompt = false;
    this.stoppingSession = false;
    this.activeStepAgent = '';
    this.activeStepModel = '';
    this.sessionSelectedModels.clear();
    this.resetActiveModelTransientState();
    this.activeSessionModelId = '';
    this.activeSessionModelProviderId = '';
    this.activeSessionModelName = '';
    this.pendingPermissions = [];
    this.pendingPermissionCount = 0;
    this.sessionListError = '';
    this.connectionBannerMessage = '';
  }

  /**
   * 断开当前连接并安全清除当前主机保存在硬件安全区（AssetStoreKit）的鉴权凭据
   */
  public async disconnectAndClearCurrentCredential(): Promise<boolean> {
    if (this.clearingCredential) {
      return false;
    }
    const currentProfile: ServerProfile | undefined = this.activeProfile;
    if (currentProfile === undefined) {
      this.disconnectActiveServer();
      return true;
    }

    this.clearingCredential = true;
    try {
      await this.credentialVault.remove(currentProfile.serverId);
      if (this.profileStore.isInitialized()) {
        await this.profileStore.upsertProfile({
          serverId: currentProfile.serverId,
          displayName: currentProfile.displayName,
          baseUrl: currentProfile.baseUrl,
          directory: currentProfile.directory,
          apiPrefix: currentProfile.apiPrefix,
          authScheme: 'none',
          username: undefined
        }, false);
        this.savedProfiles = await this.profileStore.listProfiles();
      }
      this.disconnectActiveServer();
      return true;
    } catch {
      return false;
    } finally {
      this.clearingCredential = false;
    }
  }

  /**
   * 将已保存的指定服务器设为默认（更新最近使用时间戳，冷启动优先重连）
   */
  public async setDefaultSavedProfile(serverId: string): Promise<boolean> {
    if (!this.profileStore.isInitialized() || serverId.trim().length === 0) {
      return false;
    }
    try {
      await this.profileStore.touchLastConnected(serverId, Date.now());
      this.savedProfiles = await this.profileStore.listProfiles();
      return true;
    } catch {
      return false;
    }
  }

  /**
   * 清理本地内存态错误横幅与未活跃会话视图缓存（不影响 RDB 主机档案与硬件安全区凭据）
   */
  public clearTransientViewCache(): void {
    this.connectionBannerMessage = '';
    this.sessionListError = '';
    this.activeSessionError = '';
    if (this.activeSessionId.length === 0) {
      this.deltaBatcher.clear();
      this.markdownEngine.reset();
    }
  }

  /**
   * 删除指定已保存主机档案（级联清除 RDB + AssetStoreKit；若为当前活跃主机则同步断连）
   */
  public async deleteSavedProfile(serverId: string): Promise<void> {
    if (this.deletingServerId.length > 0) {
      return;
    }
    this.deletingServerId = serverId;
    try {
      if (this.activeProfile !== undefined && this.activeProfile.serverId === serverId) {
        this.disconnectActiveServer();
      }
      await this.profileStore.deleteProfile(serverId);
      this.savedProfiles = await this.profileStore.listProfiles();
    } finally {
      this.deletingServerId = '';
    }
  }

  /**
   * 手动触发会话列表与运行态刷新（下拉刷新调用）
   */
  public async refreshSessions(): Promise<void> {
    const client: LanOpenCodeClient | undefined = this.activeClient;
    if (client === undefined) {
      return;
    }
    const epoch: number = this.hostConnectionEpoch;
    this.loadingSessions = true;
    this.sessionListError = '';

    try {
      await this.performReconcileSnapshot(client, epoch);
    } catch (err) {
      if (epoch === this.hostConnectionEpoch) {
        this.sessionListError = err instanceof Error ? err.message : '刷新会话列表失败';
      }
    } finally {
      if (epoch === this.hostConnectionEpoch) {
        this.loadingSessions = false;
      }
    }
  }

  /**
   * 在当前连接主机上新建会话（API-03 POST /api/session），仅在服务端确认返回后才插入列表并返回
   */
  public async createNewSession(title?: string): Promise<SessionDto> {
    const client: LanOpenCodeClient | undefined = this.activeClient;
    if (client === undefined) {
      throw new Error('当前未连接任何 OpenCode 局域网主机');
    }
    if (this.creatingSession) {
      throw new Error('正在创建会话，请勿重复点击');
    }

    const epoch: number = this.hostConnectionEpoch;
    this.creatingSession = true;
    try {
      const trimmedTitle: string | undefined =
        (title !== undefined && title.trim().length > 0) ? title.trim() : undefined;
      const created: SessionDto = await client.createSession(
        trimmedTitle !== undefined ? { title: trimmedTitle } : undefined
      );
      if (epoch === this.hostConnectionEpoch) {
        this.upsertSessionIntoList(created);
      }
      return created;
    } finally {
      this.creatingSession = false;
    }
  }

  /**
   * 销毁全局状态中枢并释放底层连接与生命周期监听（EntryAbility.onDestroy 调用）
   */
  public dispose(): void {
    this.disconnectActiveServer();
    this.unbindProcessLifecycle();
    this.externalEventSubscribers.clear();
  }

  private async activateProfileClient(profile: ServerProfile, connectEpoch: number): Promise<void> {
    if (this.activeClient !== undefined) {
      this.activeClient.dispose();
      this.activeClient = undefined;
    }

    const client: LanOpenCodeClient = new LanOpenCodeClient({
      baseUrl: profile.baseUrl,
      serverId: profile.serverId,
      authHeaderProvider: this.credentialVault,
      directory: profile.directory,
      apiPrefix: profile.apiPrefix ?? DEFAULT_API_PREFIX
    });

    if (this.appContext !== undefined) {
      client.bindApplicationContext(this.appContext);
    }

    this.activeClient = client;
    this.activeProfile = profile;
    this.deltaBatcher.clear();
    this.markdownEngine.reset();
    this.permissionQueue.clear();
    this.sessions = [];
    this.sessionRunStates = {};
    this.sessionSelectedModels.clear();
    this.resetActiveModelTransientState();
    this.activeSessionModelId = '';
    this.activeSessionModelProviderId = '';
    this.activeSessionModelName = '';
    this.pendingPermissions = [];
    this.pendingPermissionCount = 0;
    this.sessionListError = '';
    this.connectionBannerMessage = '';
    this.sseState = 'CONNECTING';

    // 启动 SSE 实时流订阅
    client.connectSse({
      onEvent: (event: NormalizedSseEvent): void => {
        if (connectEpoch !== this.hostConnectionEpoch) {
          return;
        }
        this.handleRealtimeSseEvent(event);
      },
      onStateChanged: (state: SseConnectionState): void => {
        if (connectEpoch !== this.hostConnectionEpoch) {
          return;
        }
        this.sseState = state;
        if (state === 'CONNECTED') {
          this.connectionBannerMessage = '';
        } else if (state === 'RECONNECTING') {
          this.connectionBannerMessage = '实时事件流已断开，正在自动重连...';
        }
      },
      onReconcileNeeded: (): void => {
        if (connectEpoch !== this.hostConnectionEpoch) {
          return;
        }
        this.scheduleDebouncedReconcile();
      },
      onFatalError: (fatal: SseFatalError): void => {
        if (connectEpoch !== this.hostConnectionEpoch) {
          return;
        }
        this.sseState = 'FATAL_AUTH_ERROR';
        this.connectionBannerMessage = fatal.isAuthError
          ? '服务端鉴权已失效（HTTP 401/403），请重新验证主机密码。'
          : fatal.message;
      }
    });

    // 拉取首屏会话列表、会话运行态与待审批权限
    await this.refreshSessions();
  }

  /**
   * 200ms 防抖 + reconciling 单飞锁对账调度（PRD 第 4.2.3 & 5.3 节）
   */
  public scheduleDebouncedReconcile(): void {
    this.clearReconcileTimer();
    this.reconcileDebounceTimerId = setTimeout((): void => {
      this.reconcileDebounceTimerId = -1;
      this.executeSingleFlightReconcile();
    }, RECONCILE_DEBOUNCE_MS);
  }

  private executeSingleFlightReconcile(): void {
    const client: LanOpenCodeClient | undefined = this.activeClient;
    if (client === undefined) {
      return;
    }
    if (this.reconciling) {
      this.reconcileQueuedAfterInFlight = true;
      return;
    }

    this.reconciling = true;
    const epoch: number = this.hostConnectionEpoch;

    this.performReconcileSnapshot(client, epoch)
      .catch(() => {
        // 静默对账偶发网络抖动由下次重连或下拉刷新兜底
      })
      .finally((): void => {
        this.reconciling = false;
        if (this.reconcileQueuedAfterInFlight && epoch === this.hostConnectionEpoch) {
          this.reconcileQueuedAfterInFlight = false;
          this.scheduleDebouncedReconcile();
        }
      });
  }

  private async performReconcileSnapshot(client: LanOpenCodeClient, epoch: number): Promise<void> {
    const activeSidAtStart: string = this.activeSessionId;
    const activeLoadEpochAtStart: number = this.sessionLoadEpoch;

    const sessionsTask: Promise<SessionDto[]> = client.listSessions();

    // OpenCode v2 已废弃 GET /api/session/status（返回 400）与 GET /api/permission（返回 404），
    // 对账遇到 400/404 必须静默跳过，绝不报错或阻断当前会话消息水合。
    let legacyPermissionSupported: boolean = true;
    const statusTask: Promise<Record<string, SessionStatusDto>> = client
      .getSessionStatuses()
      .catch((err: Object): Record<string, SessionStatusDto> => {
        if (err instanceof OpenCodeHttpError && (err.statusCode === 400 || err.statusCode === 404)) {
          const empty: Record<string, SessionStatusDto> = {};
          return empty;
        }
        const empty: Record<string, SessionStatusDto> = {};
        return empty;
      });

    const permissionsTask: Promise<PermissionRequestDto[]> = client
      .listPendingPermissions()
      .catch((err: Object): PermissionRequestDto[] => {
        if (err instanceof OpenCodeHttpError && (err.statusCode === 400 || err.statusCode === 404)) {
          legacyPermissionSupported = false;
        }
        return [];
      });

    const messagesTask: Promise<SessionMessagesResultDto | undefined> =
      activeSidAtStart.length > 0
        ? client.getSessionMessagesWithMeta(activeSidAtStart).catch((): SessionMessagesResultDto | undefined => {
            return undefined;
          })
        : Promise.resolve(undefined);

    const results: [
      SessionDto[],
      Record<string, SessionStatusDto>,
      PermissionRequestDto[],
      SessionMessagesResultDto | undefined
    ] = await Promise.all([sessionsTask, statusTask, permissionsTask, messagesTask]);

    if (epoch !== this.hostConnectionEpoch) {
      return;
    }

    const sessionList: SessionDto[] = results[0];
    this.sessions = sessionList;

    // 优先依据 GET /api/session 的 time.busy / time.idle 推导会话运行态，再用旧版 /session/status 叠加覆盖
    const nextStates: Record<string, SessionRunState> = {};
    for (let i: number = 0; i < sessionList.length; i++) {
      const s: SessionDto = sessionList[i];
      nextStates[s.id] = LanOpenCodeClient.deriveSessionRunState(s);
    }

    const statusMap: Record<string, SessionStatusDto> = results[1];
    const statusKeys: string[] = Object.keys(statusMap);
    for (let i: number = 0; i < statusKeys.length; i++) {
      const sid: string = statusKeys[i];
      const item: SessionStatusDto | undefined = statusMap[sid];
      if (item !== undefined && (item.type === 'idle' || item.type === 'busy' || item.type === 'retry')) {
        nextStates[sid] = item.type;
      }
    }

    // 同步历史消息水合（严格校验 sessionLoadEpoch 防串台；后台对账不强拉用户已上滑的阅读位置）
    const messageResult: SessionMessagesResultDto | undefined = results[3];
    if (
      messageResult !== undefined &&
      activeSidAtStart.length > 0 &&
      this.activeSessionId === activeSidAtStart &&
      this.isCurrentSessionLoadEpoch(activeLoadEpochAtStart)
    ) {
      this.deltaBatcher.clear();
      this.markdownEngine.hydrateFromMessages(messageResult.messages, false);
      if (messageResult.endedWithIdle) {
        nextStates[activeSidAtStart] = 'idle';
      }
    }

    this.sessionRunStates = nextStates;

    if (legacyPermissionSupported) {
      this.permissionQueue.syncLegacyPermissions(results[2]);
      this.syncPendingPermissionMirror();
    }
  }

  private handleRealtimeSseEvent(event: NormalizedSseEvent): void {
    // 1. 高频流式增量进入 33ms DeltaBatcher，不立即触发引擎重排
    if (
      event.kind === 'session.reasoning.delta' ||
      event.kind === 'session.text.delta' ||
      event.kind === 'message.text.delta'
    ) {
      if (
        this.isEventForActiveSession(event.sessionId) &&
        event.messageId !== undefined &&
        event.messageId.length > 0 &&
        event.deltaText !== undefined &&
        event.deltaText.length > 0
      ) {
        const streamKind: DeltaStreamKind =
          (event.kind === 'session.reasoning.delta' || event.field === 'reasoning') ? 'reasoning' : 'text';
        const ordinal: number = event.partOrdinal ?? 0;
        this.deltaBatcher.enqueue(
          event.sessionId ?? this.activeSessionId,
          event.messageId,
          streamKind,
          ordinal,
          event.deltaText,
          event.partId
        );
      }
      this.notifyExternalSubscribers(event);
      return;
    }

    // 2. 所有控制事件到达前强制 flushNow()，保证“文本说明先于工具卡、审批卡与结束态”的因果顺序
    if (AppSessionHost.shouldFlushDeltasBeforeEvent(event.kind)) {
      this.deltaBatcher.flushNow();
    }

    if (event.kind === 'session.updated' && event.session !== undefined) {
      this.upsertSessionIntoList(event.session);
      const derivedState: SessionRunState = LanOpenCodeClient.deriveSessionRunState(event.session);
      if (event.session.time?.busy !== undefined || event.session.time?.idle !== undefined) {
        this.setSessionRunState(event.session.id, derivedState);
      }
      if (event.session.model !== undefined) {
        this.applySessionModelRef(event.session.id, event.session.model);
      }
    } else if (event.kind === 'session.deleted' && event.sessionId !== undefined) {
      const targetId: string = event.sessionId;
      const filtered: SessionDto[] = [];
      for (let i: number = 0; i < this.sessions.length; i++) {
        if (this.sessions[i].id !== targetId) {
          filtered.push(this.sessions[i]);
        }
      }
      this.sessions = filtered;
    } else if (
      event.kind === 'session.status' &&
      event.sessionId !== undefined &&
      event.sessionStatus !== undefined
    ) {
      this.setSessionRunState(event.sessionId, event.sessionStatus.type);
      if (event.sessionStatus.type === 'idle' && event.sessionId === this.activeSessionId) {
        const isInterrupted: boolean = LanOpenCodeClient.isInterruptedOutcome(event.executionOutcome);
        this.markdownEngine.finalizeAllOpenStreams(isInterrupted);
      }
    } else if (event.kind === 'session.inbox.enqueued') {
      if (
        this.isEventForActiveSession(event.sessionId) &&
        event.inboxId !== undefined &&
        event.inboxId.length > 0 &&
        event.inboxText !== undefined
      ) {
        this.markdownEngine.reconcileInboxUserMessage(event.inboxId, event.inboxText);
      }
    } else if (event.kind === 'session.model.selected') {
      const targetSid: string =
        (event.sessionId !== undefined && event.sessionId.length > 0)
          ? event.sessionId
          : this.activeSessionId;
      const incomingId: string = event.modelId ?? event.model ?? '';
      const incomingProvider: string = event.providerId ?? '';
      const incomingName: string = event.modelName ?? '';
      if (targetSid.length > 0 && (incomingId.length > 0 || incomingName.length > 0)) {
        const matched: ModelInfoDto | undefined =
          targetSid === this.activeSessionId
            ? this.findModelInCatalog(incomingId, incomingProvider)
            : undefined;
        const resolvedId: string = matched !== undefined ? matched.id : incomingId;
        const resolvedProvider: string = matched !== undefined ? matched.providerID : incomingProvider;
        const resolvedName: string =
          incomingName.length > 0
            ? incomingName
            : (matched !== undefined ? matched.name : resolvedId);
        this.applySelectedModelForSession(targetSid, resolvedId, resolvedProvider, resolvedName);
        if (targetSid === this.activeSessionId) {
          this.modelSwitchError = '';
        }
      }
    } else if (event.kind === 'session.step.started') {
      if (this.isEventForActiveSession(event.sessionId)) {
        if (event.agent !== undefined) {
          this.activeStepAgent = event.agent;
        }
        if (event.model !== undefined) {
          this.activeStepModel = event.model;
        }
        if (
          this.activeSessionModelId.length === 0 &&
          event.modelId !== undefined &&
          event.modelId.length > 0 &&
          this.activeSessionId.length > 0
        ) {
          const matched: ModelInfoDto | undefined = this.findModelInCatalog(
            event.modelId,
            event.providerId ?? ''
          );
          const resolvedId: string = matched !== undefined ? matched.id : event.modelId;
          const resolvedProvider: string = matched !== undefined ? matched.providerID : (event.providerId ?? '');
          const resolvedName: string =
            (event.modelName !== undefined && event.modelName.length > 0)
              ? event.modelName
              : (matched !== undefined ? matched.name : resolvedId);
          this.applySelectedModelForSession(this.activeSessionId, resolvedId, resolvedProvider, resolvedName);
        }
      }
    } else if (event.kind === 'session.step.ended') {
      if (this.isEventForActiveSession(event.sessionId)) {
        if (event.agent !== undefined) {
          this.activeStepAgent = event.agent;
        }
        if (event.model !== undefined) {
          this.activeStepModel = event.model;
        }
      }
    } else if (event.kind === 'session.reasoning.started') {
      if (this.isEventForActiveSession(event.sessionId) && event.messageId !== undefined) {
        this.markdownEngine.startReasoning(event.messageId, event.partOrdinal ?? 0);
      }
    } else if (event.kind === 'session.reasoning.ended') {
      if (this.isEventForActiveSession(event.sessionId) && event.messageId !== undefined) {
        this.markdownEngine.endReasoning(event.messageId, event.partOrdinal ?? 0, event.finalText);
      }
    } else if (event.kind === 'session.text.started') {
      if (this.isEventForActiveSession(event.sessionId) && event.messageId !== undefined) {
        this.markdownEngine.startText(event.messageId, event.partOrdinal ?? 0);
      }
    } else if (event.kind === 'session.text.ended') {
      if (this.isEventForActiveSession(event.sessionId) && event.messageId !== undefined) {
        this.markdownEngine.endText(event.messageId, event.partOrdinal ?? 0, event.finalText);
      }
    } else if (event.kind === 'session.tool.updated' && event.part !== undefined) {
      if (this.isEventForActiveSession(event.sessionId ?? event.part.sessionID)) {
        this.markdownEngine.upsertToolFromPart(event.part);
      }
    } else if (event.kind === 'message.part.updated' && event.part !== undefined) {
      if (event.part.type === 'tool' && this.isEventForActiveSession(event.sessionId ?? event.part.sessionID)) {
        this.markdownEngine.upsertToolFromPart(event.part);
      }
    } else if (event.kind === 'form.created' && event.formRequest !== undefined) {
      this.permissionQueue.enqueueForm(event.formRequest);
      this.syncPendingPermissionMirror();
    } else if (event.kind === 'form.replied' && event.formId !== undefined) {
      this.permissionQueue.removeById(event.formId);
      this.syncPendingPermissionMirror();
    } else if (event.kind === 'permission.asked' && event.permissionRequest !== undefined) {
      this.permissionQueue.enqueuePermission(event.permissionRequest);
      this.syncPendingPermissionMirror();
    } else if (event.kind === 'permission.replied' && event.permissionRequestId !== undefined) {
      this.permissionQueue.removeById(event.permissionRequestId);
      this.syncPendingPermissionMirror();
    } else if (event.kind === 'session.error' && event.error !== undefined) {
      if (this.isEventForActiveSession(event.sessionId)) {
        this.activeSessionError = event.error.message ?? event.error.data?.message ?? event.error.name;
      }
    }

    this.notifyExternalSubscribers(event);
  }

  private applyBatchedDeltas(chunks: BatchedDeltaChunk[]): void {
    for (let i: number = 0; i < chunks.length; i++) {
      const chunk: BatchedDeltaChunk = chunks[i];
      if (!this.isEventForActiveSession(chunk.sessionId)) {
        continue;
      }
      if (chunk.kind === 'reasoning') {
        this.markdownEngine.appendReasoningDelta(chunk.messageId, chunk.ordinal, chunk.deltaText);
      } else {
        this.markdownEngine.appendTextDelta(chunk.messageId, chunk.ordinal, chunk.deltaText);
      }
    }
  }

  private notifyExternalSubscribers(event: NormalizedSseEvent): void {
    this.externalEventSubscribers.forEach((subscriber: (ev: NormalizedSseEvent) => void): void => {
      subscriber(event);
    });
  }

  private isEventForActiveSession(sessionId?: string): boolean {
    if (this.activeSessionId.length === 0) {
      return false;
    }
    if (sessionId === undefined || sessionId.length === 0) {
      return true;
    }
    return sessionId === this.activeSessionId;
  }

  private setSessionRunState(sessionId: string, state: SessionRunState): void {
    const nextMap: Record<string, SessionRunState> = {};
    const existingKeys: string[] = Object.keys(this.sessionRunStates);
    for (let i: number = 0; i < existingKeys.length; i++) {
      const k: string = existingKeys[i];
      nextMap[k] = this.sessionRunStates[k];
    }
    nextMap[sessionId] = state;
    this.sessionRunStates = nextMap;
  }

  private syncPendingPermissionMirror(): void {
    const mirror: PermissionRequestDto[] = this.permissionQueue.toLegacyPermissionList();
    this.pendingPermissions = mirror;
    this.pendingPermissionCount = this.permissionQueue.totalCount;
  }

  private generateClientMessageId(): string {
    this.optimisticMessageSeq++;
    return `msg_${Date.now()}_${this.optimisticMessageSeq}`;
  }

  private resetActiveModelTransientState(): void {
    this.availableModels = [];
    this.loadingModels = false;
    this.modelsLoadError = '';
    this.switchingModel = false;
    this.switchingModelTargetKey = '';
    this.modelSwitchError = '';
  }

  private restoreInitialSessionModel(sessionId: string): void {
    const cached: SelectedSessionModelState | undefined = this.sessionSelectedModels.get(sessionId);
    if (cached !== undefined) {
      this.activeSessionModelId = cached.id;
      this.activeSessionModelProviderId = cached.providerID;
      this.activeSessionModelName = cached.name;
      return;
    }

    for (let i: number = 0; i < this.sessions.length; i++) {
      const s: SessionDto = this.sessions[i];
      if (s.id === sessionId && s.model !== undefined) {
        this.applySessionModelRef(sessionId, s.model);
        return;
      }
    }

    this.activeSessionModelId = '';
    this.activeSessionModelProviderId = '';
    this.activeSessionModelName = '';
  }

  private applySessionModelRef(sessionId: string, modelRef: SessionModelRefDto): void {
    const refId: string = (modelRef.id ?? modelRef.modelID ?? '').trim();
    const refProvider: string = (modelRef.providerID ?? '').trim();
    const refName: string = (modelRef.name ?? '').trim();
    if (refId.length === 0 && refName.length === 0) {
      return;
    }
    const matched: ModelInfoDto | undefined =
      sessionId === this.activeSessionId ? this.findModelInCatalog(refId, refProvider) : undefined;
    const resolvedId: string = matched !== undefined ? matched.id : refId;
    const resolvedProvider: string = matched !== undefined ? matched.providerID : refProvider;
    const resolvedName: string =
      refName.length > 0 ? refName : (matched !== undefined ? matched.name : resolvedId);
    this.applySelectedModelForSession(sessionId, resolvedId, resolvedProvider, resolvedName);
  }

  private inferSessionModelFromMessages(sessionId: string, messages: SessionMessageEnvelopeDto[]): void {
    for (let i: number = messages.length - 1; i >= 0; i--) {
      const info = messages[i].info;
      const mid: string = typeof info.modelID === 'string' ? info.modelID.trim() : '';
      const pid: string = typeof info.providerID === 'string' ? info.providerID.trim() : '';
      if (mid.length > 0) {
        const matched: ModelInfoDto | undefined = this.findModelInCatalog(mid, pid);
        const resolvedId: string = matched !== undefined ? matched.id : mid;
        const resolvedProvider: string = matched !== undefined ? matched.providerID : pid;
        const resolvedName: string = matched !== undefined ? matched.name : resolvedId;
        this.applySelectedModelForSession(sessionId, resolvedId, resolvedProvider, resolvedName);
        return;
      }
    }
  }

  private applySelectedModelForSession(
    sessionId: string,
    modelId: string,
    providerId: string,
    modelName: string
  ): void {
    const cleanId: string = modelId.trim();
    const cleanProvider: string = providerId.trim();
    const cleanName: string = modelName.trim().length > 0 ? modelName.trim() : cleanId;
    const state: SelectedSessionModelState = {
      id: cleanId,
      providerID: cleanProvider,
      name: cleanName
    };
    this.sessionSelectedModels.set(sessionId, state);
    if (sessionId === this.activeSessionId) {
      this.activeSessionModelId = cleanId;
      this.activeSessionModelProviderId = cleanProvider;
      this.activeSessionModelName = cleanName;
    }
  }

  private findModelInCatalog(modelId: string, providerId: string): ModelInfoDto | undefined {
    const cleanId: string = modelId.trim();
    const cleanProvider: string = providerId.trim();
    if (cleanId.length === 0) {
      return undefined;
    }
    if (cleanProvider.length > 0) {
      for (let i: number = 0; i < this.availableModels.length; i++) {
        const m: ModelInfoDto = this.availableModels[i];
        if (m.providerID === cleanProvider && (m.id === cleanId || m.modelID === cleanId)) {
          return m;
        }
      }
    }
    for (let i: number = 0; i < this.availableModels.length; i++) {
      const m: ModelInfoDto = this.availableModels[i];
      if (m.id === cleanId || m.modelID === cleanId) {
        return m;
      }
    }
    return undefined;
  }

  private reconcileActiveModelAgainstCatalog(models: ModelInfoDto[]): void {
    if (this.activeSessionId.length === 0 || this.activeSessionModelId.length === 0 || models.length === 0) {
      return;
    }
    const matched: ModelInfoDto | undefined = this.findModelInCatalog(
      this.activeSessionModelId,
      this.activeSessionModelProviderId
    );
    if (matched !== undefined) {
      this.applySelectedModelForSession(
        this.activeSessionId,
        matched.id,
        matched.providerID,
        matched.name
      );
    }
  }

  private resolveKnownSessionTitle(sessionId: string): string {
    for (let i: number = 0; i < this.sessions.length; i++) {
      if (this.sessions[i].id === sessionId) {
        return this.sessions[i].title;
      }
    }
    return '';
  }

  private resolveKnownSessionDirectory(sessionId: string): string {
    for (let i: number = 0; i < this.sessions.length; i++) {
      if (this.sessions[i].id === sessionId) {
        return this.sessions[i].location?.directory ?? this.sessions[i].directory ?? '';
      }
    }
    return '';
  }

  private static shouldFlushDeltasBeforeEvent(kind: string): boolean {
    return (
      kind === 'session.reasoning.started' ||
      kind === 'session.reasoning.ended' ||
      kind === 'session.text.started' ||
      kind === 'session.text.ended' ||
      kind === 'session.tool.updated' ||
      kind === 'message.part.updated' ||
      kind === 'form.created' ||
      kind === 'form.replied' ||
      kind === 'permission.asked' ||
      kind === 'permission.replied' ||
      kind === 'session.step.started' ||
      kind === 'session.step.ended' ||
      kind === 'session.status' ||
      kind === 'session.inbox.enqueued' ||
      kind === 'session.error'
    );
  }

  private upsertSessionIntoList(incoming: SessionDto): void {
    const nextList: SessionDto[] = [];
    let found: boolean = false;
    for (let i: number = 0; i < this.sessions.length; i++) {
      if (this.sessions[i].id === incoming.id) {
        nextList.push(incoming);
        found = true;
      } else {
        nextList.push(this.sessions[i]);
      }
    }
    if (!found) {
      nextList.push(incoming);
    }
    nextList.sort((a: SessionDto, b: SessionDto): number => {
      const ta: number = a.time !== undefined ? a.time.updated : 0;
      const tb: number = b.time !== undefined ? b.time.updated : 0;
      return tb - ta;
    });
    this.sessions = nextList;
  }

  /**
   * 仅在并发只读探测确定唯一胜出地址后，单通道兑换一次性配对码（防止多网卡双通冲废单次 code）
   *
   * 协议顺序：
   * 1. 优先使用 OpenCode 标准端点 GET /auth/connect/<code>（携带 Accept: application/json 获取 JSON 令牌）
   * 2. 兼容带 /api 前缀的 GET /api/auth/connect/<code>
   * 3. 最后兜底 POST /auth/connect/<code> 与 POST /api/auth/connect/<code>
   */
  private async tryExchangePairingCode(
    winningBaseUrl: string,
    apiPrefix: string,
    pairingCode: string,
    authConnectPath?: string
  ): Promise<PairingExchangeResult> {
    const encodedCode: string = encodeURIComponent(pairingCode);
    const defaultPath: string = `/auth/connect/${encodedCode}`;
    const targetPaths: string[] = [];

    if (authConnectPath !== undefined && authConnectPath.trim().length > 0) {
      targetPaths.push(authConnectPath.trim());
    }
    if (targetPaths.indexOf(defaultPath) < 0) {
      targetPaths.push(defaultPath);
    }
    if (apiPrefix.length > 0) {
      const prefixedPath: string = `${apiPrefix}${defaultPath}`;
      if (targetPaths.indexOf(prefixedPath) < 0) {
        targetPaths.push(prefixedPath);
      }
    }

    const tempRest: RcpRestClient = new RcpRestClient({
      baseUrl: winningBaseUrl,
      apiPrefix: '',
      connectTimeoutMs: 2500,
      transferTimeoutMs: 4000
    });

    try {
      // 优先执行 GET（OpenCode 标准 server.connect 协议）
      for (let i: number = 0; i < targetPaths.length; i++) {
        try {
          const resp: RestRawResponse = await tempRest.requestRaw('GET', targetPaths[i]);
          const parsed: ServerCredential[] = AppSessionHost.parseExchangedCredentials(resp);
          if (parsed.length > 0) {
            return { candidates: parsed };
          }
          // 若服务端明确返回 401/403/410 说明码已失效或已被消费，停止盲试避免反复打错路径
          if (resp.statusCode === 401 || resp.statusCode === 410) {
            return { candidates: [] };
          }
        } catch {
          // 继续尝试下一个候选路径
        }
      }

      // 兜底尝试 POST（兼容旧版或自定义反代实现）
      const reqBody: PairingExchangeRequestDto = {
        code: pairingCode
      };
      for (let i: number = 0; i < targetPaths.length; i++) {
        try {
          const resp: RestRawResponse = await tempRest.requestRaw('POST', targetPaths[i], reqBody);
          const parsed: ServerCredential[] = AppSessionHost.parseExchangedCredentials(resp);
          if (parsed.length > 0) {
            return { candidates: parsed };
          }
        } catch {
          // 忽略并继续
        }
      }
    } finally {
      tempRest.close();
    }

    return { candidates: [] };
  }

  /**
   * 从配对兑换响应 JSON 中提取所有可能的候选凭据（纯函数，可直接单测）
   * OpenCode GET /auth/connect/:code 返回的 session token 可能用作 HTTP Basic password（用户名 opencode）或 Bearer token
   */
  public static parseExchangedCredentials(resp: RestRawResponse): ServerCredential[] {
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      return [];
    }
    const body: string = resp.bodyText.trim();
    if (body.length === 0) {
      return [];
    }
    try {
      const root: PairingExchangeResponseDto = JSON.parse(body) as PairingExchangeResponseDto;
      const parsed: PairingExchangeResponseDto = root.data !== undefined ? root.data : root;
      const now: number = Date.now();
      const resolvedUser: string = AppSessionHost.resolveExchangedUsername(parsed);
      const out: ServerCredential[] = [];

      const rawToken: string | undefined = parsed.sessionToken ?? parsed.token ?? parsed.accessToken;
      if (typeof rawToken === 'string' && rawToken.trim().length > 0) {
        const cleanToken: string = rawToken.trim();
        const explicitScheme: string = typeof parsed.scheme === 'string' ? parsed.scheme.trim().toLowerCase() : '';
        if (explicitScheme === 'bearer') {
          out.push({ scheme: 'bearer', secret: cleanToken, updatedAt: now });
          out.push({ scheme: 'basic', username: resolvedUser, secret: cleanToken, updatedAt: now });
        } else {
          // OpenCode 文档说明 GET /auth/connect/:code 返回的 session token 默认可作为 Basic Auth password 使用，同时保留 Bearer 兜底
          out.push({ scheme: 'basic', username: resolvedUser, secret: cleanToken, updatedAt: now });
          out.push({ scheme: 'bearer', secret: cleanToken, updatedAt: now });
        }
        return out;
      }

      const basicSecret: string | undefined = parsed.password ?? parsed.secret;
      if (typeof basicSecret === 'string' && basicSecret.length > 0) {
        out.push({
          scheme: 'basic',
          username: resolvedUser,
          secret: basicSecret,
          updatedAt: now
        });
        out.push({
          scheme: 'bearer',
          secret: basicSecret,
          updatedAt: now
        });
        return out;
      }
    } catch {
      // 非 JSON 兑换响应（如误命中 HTML 页面）忽略
    }
    return [];
  }

  private static resolveExchangedUsername(parsed: PairingExchangeResponseDto): string {
    if (typeof parsed.username === 'string' && parsed.username.trim().length > 0) {
      return parsed.username.trim();
    }
    if (parsed.user !== undefined && typeof parsed.user.username === 'string' && parsed.user.username.trim().length > 0) {
      return parsed.user.username.trim();
    }
    return DEFAULT_BASIC_AUTH_USERNAME;
  }

  private bindProcessLifecycle(appContext: common.ApplicationContext): void {
    this.unbindProcessLifecycle();
    this.appContext = appContext;

    const cb: ApplicationStateChangeCallback = {
      onApplicationForeground: (): void => {
        if (this.activeClient !== undefined) {
          this.activeClient.notifyAppForeground();
        }
      },
      onApplicationBackground: (): void => {
        if (this.activeClient !== undefined) {
          this.activeClient.notifyAppBackground();
        }
      }
    };

    try {
      appContext.on('applicationStateChange', cb);
      this.appStateCallback = cb;
    } catch {
      this.appStateCallback = undefined;
    }
  }

  private unbindProcessLifecycle(): void {
    if (this.appContext !== undefined && this.appStateCallback !== undefined) {
      try {
        this.appContext.off('applicationStateChange', this.appStateCallback);
      } catch {
        // 忽略解绑异常
      }
    }
    this.appStateCallback = undefined;
  }

  private clearReconcileTimer(): void {
    if (this.reconcileDebounceTimerId !== -1) {
      clearTimeout(this.reconcileDebounceTimerId);
      this.reconcileDebounceTimerId = -1;
    }
  }

  private static formatProbeFailures(summary: LanProbeSummary): string[] {
    const lines: string[] = [];
    for (let i: number = 0; i < summary.rejectedCandidates.length; i++) {
      const rej = summary.rejectedCandidates[i];
      lines.push(`${rej.rawInput}：${rej.message}`);
    }
    for (let i: number = 0; i < summary.failures.length; i++) {
      const fail = summary.failures[i];
      lines.push(`${fail.baseUrl}：${fail.reason}`);
    }
    return lines;
  }
}

export const appSessionHost: AppSessionHost = new AppSessionHost();
