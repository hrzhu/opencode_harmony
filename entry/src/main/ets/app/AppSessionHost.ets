import { ApplicationStateChangeCallback, common } from '@kit.AbilityKit';
import {
  AuthScheme,
  DEFAULT_API_PREFIX,
  DEFAULT_BASIC_AUTH_USERNAME,
  NormalizedSseEvent,
  PermissionRequestDto,
  ServerCredential,
  ServerProfile,
  SessionDto,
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
  RcpRestClient,
  RestRawResponse
} from 'core_net';
import { ServerProfileStore } from '../storage/ServerProfileStore';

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

  @Trace public savedProfiles: ServerProfile[] = [];
  @Trace public activeProfile: ServerProfile | undefined = undefined;
  @Trace public sseState: SseConnectionState = 'DISCONNECTED';

  @Trace public sessions: SessionDto[] = [];
  @Trace public sessionRunStates: Record<string, SessionRunState> = {};
  @Trace public activeSessionId: string = '';

  @Trace public connectionBannerMessage: string = '';
  @Trace public sessionListError: string = '';

  // 预留跨会话权限审批提醒条状态（Phase 3 PermissionQueueStore 可直接消费并复用）
  @Trace public pendingPermissions: PermissionRequestDto[] = [];
  @Trace public pendingPermissionCount: number = 0;

  private readonly credentialVault: CredentialVault = new CredentialVault();
  private readonly profileStore: ServerProfileStore;
  private readonly prober: LanEndpointProber = new LanEndpointProber();

  private appContext: common.ApplicationContext | undefined = undefined;
  private appStateCallback: ApplicationStateChangeCallback | undefined = undefined;
  private activeClient: LanOpenCodeClient | undefined = undefined;

  private hostConnectionEpoch: number = 0;
  private sessionLoadEpoch: number = 0;

  private reconciling: boolean = false;
  private reconcileQueuedAfterInFlight: boolean = false;
  private reconcileDebounceTimerId: number = -1;

  private readonly externalEventSubscribers: Set<(event: NormalizedSseEvent) => void> =
    new Set<(event: NormalizedSseEvent) => void>();

  private bootstrapTask: Promise<void> | undefined = undefined;

  constructor() {
    this.profileStore = new ServerProfileStore(this.credentialVault);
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
   * 获取首条待审批权限请求（供首页顶部跨会话提醒条一键跳转）
   */
  public getTopPendingPermission(): PermissionRequestDto | undefined {
    return this.pendingPermissions.length > 0 ? this.pendingPermissions[0] : undefined;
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

    if (this.activeClient !== undefined) {
      this.activeClient.dispose();
      this.activeClient = undefined;
    }

    this.activeProfile = undefined;
    this.sseState = 'DISCONNECTED';
    this.sessions = [];
    this.sessionRunStates = {};
    this.activeSessionId = '';
    this.pendingPermissions = [];
    this.pendingPermissionCount = 0;
    this.sessionListError = '';
    this.connectionBannerMessage = '';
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
    this.sessions = [];
    this.sessionRunStates = {};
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
    const sessionsTask: Promise<SessionDto[]> = client.listSessions();
    const statusTask: Promise<Record<string, SessionStatusDto>> = client
      .getSessionStatuses()
      .catch((): Record<string, SessionStatusDto> => {
        const empty: Record<string, SessionStatusDto> = {};
        return empty;
      });
    const permissionsTask: Promise<PermissionRequestDto[]> = client
      .listPendingPermissions()
      .catch((): PermissionRequestDto[] => {
        return [];
      });

    const results: [SessionDto[], Record<string, SessionStatusDto>, PermissionRequestDto[]] =
      await Promise.all([sessionsTask, statusTask, permissionsTask]);

    if (epoch !== this.hostConnectionEpoch) {
      return;
    }

    this.sessions = results[0];

    const nextStates: Record<string, SessionRunState> = {};
    const statusMap: Record<string, SessionStatusDto> = results[1];
    const keys: string[] = Object.keys(statusMap);
    for (let i: number = 0; i < keys.length; i++) {
      const sid: string = keys[i];
      const item: SessionStatusDto | undefined = statusMap[sid];
      if (item !== undefined && (item.type === 'idle' || item.type === 'busy' || item.type === 'retry')) {
        nextStates[sid] = item.type;
      }
    }
    this.sessionRunStates = nextStates;

    this.pendingPermissions = results[2];
    this.pendingPermissionCount = results[2].length;
  }

  private handleRealtimeSseEvent(event: NormalizedSseEvent): void {
    if (event.kind === 'session.updated' && event.session !== undefined) {
      this.upsertSessionIntoList(event.session);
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
      const nextMap: Record<string, SessionRunState> = {};
      const existingKeys: string[] = Object.keys(this.sessionRunStates);
      for (let i: number = 0; i < existingKeys.length; i++) {
        const k: string = existingKeys[i];
        nextMap[k] = this.sessionRunStates[k];
      }
      nextMap[event.sessionId] = event.sessionStatus.type;
      this.sessionRunStates = nextMap;
    } else if (event.kind === 'permission.asked' && event.permissionRequest !== undefined) {
      const incoming: PermissionRequestDto = event.permissionRequest;
      const nextPerms: PermissionRequestDto[] = [];
      let replaced: boolean = false;
      for (let i: number = 0; i < this.pendingPermissions.length; i++) {
        if (this.pendingPermissions[i].id === incoming.id) {
          nextPerms.push(incoming);
          replaced = true;
        } else {
          nextPerms.push(this.pendingPermissions[i]);
        }
      }
      if (!replaced) {
        nextPerms.push(incoming);
      }
      this.pendingPermissions = nextPerms;
      this.pendingPermissionCount = nextPerms.length;
    } else if (event.kind === 'permission.replied' && event.permissionRequestId !== undefined) {
      const targetReqId: string = event.permissionRequestId;
      const remaining: PermissionRequestDto[] = [];
      for (let i: number = 0; i < this.pendingPermissions.length; i++) {
        if (this.pendingPermissions[i].id !== targetReqId) {
          remaining.push(this.pendingPermissions[i]);
        }
      }
      this.pendingPermissions = remaining;
      this.pendingPermissionCount = remaining.length;
    }

    // 分发给外部订阅者（如 Phase 3 ChatPage / DeltaBatcher / PermissionQueueStore）
    this.externalEventSubscribers.forEach((subscriber: (ev: NormalizedSseEvent) => void): void => {
      subscriber(event);
    });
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
