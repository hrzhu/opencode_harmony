import { ApplicationStateChangeCallback, common } from '@kit.AbilityKit';
import { connection } from '@kit.NetworkKit';
import { RawSseFrame, SseConnectionState, SseFatalError } from 'core_model';
import { RcpSseTransport, RcpSseTransportRequest } from './RcpSseTransport';
import { SseStreamParser } from './SseStreamParser';

const DEFAULT_BACKGROUND_GRACE_MS: number = 5000;
const DEFAULT_INITIAL_BACKOFF_MS: number = 1000;
const DEFAULT_MAX_BACKOFF_MS: number = 30000;
const MAX_JITTER_MS: number = 500;

/**
 * SseConnectionManager 初始化参数
 */
export interface SseConnectionManagerOptions {
  /**
   * 动态获取当前 SSE 完整局域网 URL（例如 http://192.168.1.10:4096/event）
   */
  urlProvider: () => string;
  /**
   * 动态获取 Authorization 请求头（由 CredentialVault 安全提供）
   */
  authHeaderProvider?: () => Promise<string | undefined>;
  /**
   * 动态获取可选工作区目录头 x-opencode-directory
   */
  directoryProvider?: () => string | undefined;
  /**
   * 收到完整闭合的原始 SSE 帧回调
   */
  onFrame: (frame: RawSseFrame) => void;
  /**
   * 连接生命周期状态变更回调
   */
  onStateChanged?: (state: SseConnectionState) => void;
  /**
   * 断线重连恢复或后台宽限期内回前台时触发单飞对账回调
   */
  onReconcileNeeded?: () => void;
  /**
   * 致命鉴权/端点错误回调（401 / 403 / 404）
   */
  onFatalError?: (error: SseFatalError) => void;
  /**
   * 切后台宽限期毫秒数（PRD 固定默认 5000ms）
   */
  backgroundGraceMs?: number;
  /**
   * 指数退避初始延迟毫秒数（PRD 默认 1000ms）
   */
  initialBackoffMs?: number;
  /**
   * 指数退避最大上限毫秒数（PRD 默认 30000ms）
   */
  maxBackoffMs?: number;
}

/**
 * 前后台感知与网络自适应的 SSE 连接状态机管理器（PRD 第 4.2.3 节）
 *
 * - 切后台：启动 5 秒宽限期；5 秒内回前台不断链并触发轻量对账；超时主动 abort 进入 SUSPENDED_BACKGROUND
 * - 回前台 / 断网恢复：立即清零退避计数并发起建链，建链成功后触发 onReconcileNeeded
 * - 退避策略：1000ms ~ 30000ms 指数退避 + 0~500ms 随机抖动；无网络时暂停计时器等待 netAvailable 唤醒
 */
export class SseConnectionManager {
  private readonly options: SseConnectionManagerOptions;
  private readonly transport: RcpSseTransport = new RcpSseTransport();
  private readonly parser: SseStreamParser = new SseStreamParser();

  private readonly backgroundGraceMs: number;
  private readonly initialBackoffMs: number;
  private readonly maxBackoffMs: number;

  private state: SseConnectionState = 'DISCONNECTED';
  private active: boolean = false;
  private inBackground: boolean = false;
  private networkAvailable: boolean = true;
  private hasConnectedOnce: boolean = false;
  private needsReconcileOnConnect: boolean = false;
  private retryAttempt: number = 0;
  private connectEpoch: number = 0;

  private retryTimerId: number = -1;
  private backgroundGraceTimerId: number = -1;

  private boundAppContext: common.ApplicationContext | undefined = undefined;
  private appStateCallback: ApplicationStateChangeCallback | undefined = undefined;
  private netConnection: connection.NetConnection | undefined = undefined;

  constructor(options: SseConnectionManagerOptions) {
    this.options = options;
    this.backgroundGraceMs = options.backgroundGraceMs ?? DEFAULT_BACKGROUND_GRACE_MS;
    this.initialBackoffMs = options.initialBackoffMs ?? DEFAULT_INITIAL_BACKOFF_MS;
    this.maxBackoffMs = options.maxBackoffMs ?? DEFAULT_MAX_BACKOFF_MS;
  }

  /**
   * 获取当前 SSE 连接状态
   */
  public getState(): SseConnectionState {
    return this.state;
  }

  /**
   * 获取当前缓存的 Last-Event-ID
   */
  public getLastEventId(): string {
    return this.parser.getLastEventId();
  }

  /**
   * 绑定进程级 ApplicationContext 前后台状态监听（可在 EntryAbility.onCreate 调用）
   */
  public bindApplicationContext(appContext: common.ApplicationContext): void {
    this.unbindApplicationContext();
    const callback: ApplicationStateChangeCallback = {
      onApplicationForeground: (): void => {
        this.onAppForeground();
      },
      onApplicationBackground: (): void => {
        this.onAppBackground();
      }
    };
    try {
      appContext.on('applicationStateChange', callback);
      this.boundAppContext = appContext;
      this.appStateCallback = callback;
    } catch {
      // 非主线程或测试环境降级由外部显式调用 onAppForeground / onAppBackground
    }
  }

  /**
   * 解绑 ApplicationContext 监听
   */
  public unbindApplicationContext(): void {
    if (this.boundAppContext !== undefined && this.appStateCallback !== undefined) {
      try {
        this.boundAppContext.off('applicationStateChange', this.appStateCallback);
      } catch {
        // 忽略解绑异常
      }
    }
    this.boundAppContext = undefined;
    this.appStateCallback = undefined;
  }

  /**
   * 启动 SSE 长连接与系统网络可达性监听
   */
  public connect(): void {
    this.active = true;
    this.retryAttempt = 0;
    this.clearRetryTimer();
    this.clearBackgroundGraceTimer();
    this.ensureNetworkMonitoring();

    if (this.inBackground) {
      this.needsReconcileOnConnect = true;
      this.setState('SUSPENDED_BACKGROUND');
      return;
    }

    this.needsReconcileOnConnect = this.hasConnectedOnce;
    this.initiateConnection(false);
  }

  /**
   * 主动断开 SSE 连接并清理退避计时器（保留绑定上下文，可再次 connect）
   */
  public disconnect(): void {
    this.active = false;
    this.connectEpoch++;
    this.retryAttempt = 0;
    this.hasConnectedOnce = false;
    this.needsReconcileOnConnect = false;
    this.clearRetryTimer();
    this.clearBackgroundGraceTimer();
    this.transport.abort();
    this.parser.reset(false);
    this.setState('DISCONNECTED');
  }

  /**
   * 彻底释放传输层、系统网络监听器与应用生命周期回调
   */
  public dispose(): void {
    this.disconnect();
    this.stopNetworkMonitoring();
    this.unbindApplicationContext();
  }

  /**
   * 应用切入后台：启动 5 秒宽限期，超时后主动挂起连接节省电量
   */
  public onAppBackground(): void {
    if (this.inBackground) {
      return;
    }
    this.inBackground = true;

    if (!this.active || this.state === 'FATAL_AUTH_ERROR' || this.state === 'DISCONNECTED') {
      return;
    }

    this.clearBackgroundGraceTimer();
    this.backgroundGraceTimerId = setTimeout((): void => {
      this.backgroundGraceTimerId = -1;
      if (!this.inBackground || !this.active || this.state === 'FATAL_AUTH_ERROR') {
        return;
      }
      this.connectEpoch++;
      this.clearRetryTimer();
      this.transport.abort();
      this.parser.reset(true);
      this.needsReconcileOnConnect = true;
      this.setState('SUSPENDED_BACKGROUND');
    }, this.backgroundGraceMs);
  }

  /**
   * 应用切回前台：
   * - 若在 5 秒宽限期内且仍处于 CONNECTED，则不断链并立刻触发轻量对账
   * - 若已进入 SUSPENDED_BACKGROUND 或断连状态，则清零退避立即重连
   */
  public onAppForeground(): void {
    if (!this.inBackground) {
      return;
    }
    this.inBackground = false;

    const withinGraceWindow: boolean = this.backgroundGraceTimerId !== -1;
    this.clearBackgroundGraceTimer();

    if (!this.active || this.state === 'FATAL_AUTH_ERROR') {
      return;
    }

    if (withinGraceWindow && this.state === 'CONNECTED') {
      if (this.options.onReconcileNeeded !== undefined) {
        this.options.onReconcileNeeded();
      }
      return;
    }

    if (this.state === 'CONNECTING') {
      return;
    }

    this.retryAttempt = 0;
    this.clearRetryTimer();
    this.needsReconcileOnConnect = true;
    this.initiateConnection(this.hasConnectedOnce);
  }

  /**
   * 计算带 0~500ms 随机抖动的指数退避延迟（上限严格不超过 maxBackoffMs）
   */
  public computeBackoffDelayMs(attempt: number): number {
    const serverRetryMs: number | undefined = this.parser.getRetryMs();
    let baseMs: number = this.initialBackoffMs;
    if (serverRetryMs !== undefined && serverRetryMs > 0) {
      baseMs = Math.max(this.initialBackoffMs, Math.min(this.maxBackoffMs, serverRetryMs));
    }

    const cappedAttempt: number = Math.max(0, Math.min(attempt, 10));
    const exponentialMs: number = Math.min(this.maxBackoffMs, baseMs * Math.pow(2, cappedAttempt));
    const jitterMs: number = Math.floor(Math.random() * (MAX_JITTER_MS + 1));

    if (exponentialMs + jitterMs > this.maxBackoffMs) {
      return Math.max(this.initialBackoffMs, this.maxBackoffMs - MAX_JITTER_MS) + jitterMs;
    }
    return exponentialMs + jitterMs;
  }

  private initiateConnection(isReconnect: boolean): void {
    if (!this.active || (this.inBackground && this.state === 'SUSPENDED_BACKGROUND')) {
      return;
    }

    if (!this.networkAvailable) {
      this.setState('RECONNECTING');
      return;
    }

    const epoch: number = ++this.connectEpoch;
    this.clearRetryTimer();
    this.parser.reset(true);
    this.setState(isReconnect ? 'RECONNECTING' : 'CONNECTING');

    this.resolveTransportRequest().then((reqParams: RcpSseTransportRequest) => {
      if (!this.active || epoch !== this.connectEpoch) {
        return;
      }

      this.transport.start(reqParams, {
        onConnected: (): void => {
          if (!this.active || epoch !== this.connectEpoch) {
            return;
          }
          const shouldReconcile: boolean = this.needsReconcileOnConnect || this.hasConnectedOnce;
          this.hasConnectedOnce = true;
          this.needsReconcileOnConnect = false;
          this.retryAttempt = 0;
          this.setState('CONNECTED');

          if (shouldReconcile && this.options.onReconcileNeeded !== undefined) {
            this.options.onReconcileNeeded();
          }
        },
        onChunk: (chunk: ArrayBuffer): void => {
          if (!this.active || epoch !== this.connectEpoch) {
            return;
          }
          const frames: RawSseFrame[] = this.parser.pushChunk(chunk);
          for (let i: number = 0; i < frames.length; i++) {
            this.options.onFrame(frames[i]);
          }
        },
        onDisconnected: (): void => {
          if (!this.active || epoch !== this.connectEpoch) {
            return;
          }
          const tailFrames: RawSseFrame[] = this.parser.flush();
          for (let i: number = 0; i < tailFrames.length; i++) {
            this.options.onFrame(tailFrames[i]);
          }
          this.scheduleReconnect();
        },
        onFatalError: (fatalError: SseFatalError): void => {
          if (!this.active || epoch !== this.connectEpoch) {
            return;
          }
          this.active = false;
          this.clearRetryTimer();
          this.clearBackgroundGraceTimer();
          this.setState('FATAL_AUTH_ERROR');
          if (this.options.onFatalError !== undefined) {
            this.options.onFatalError(fatalError);
          }
        }
      });
    }).catch(() => {
      if (!this.active || epoch !== this.connectEpoch) {
        return;
      }
      this.scheduleReconnect();
    });
  }

  private async resolveTransportRequest(): Promise<RcpSseTransportRequest> {
    const targetUrl: string = this.options.urlProvider();
    let authHeader: string | undefined = undefined;
    if (this.options.authHeaderProvider !== undefined) {
      authHeader = await this.options.authHeaderProvider();
    }
    const directory: string | undefined =
      this.options.directoryProvider !== undefined ? this.options.directoryProvider() : undefined;
    const lastEventId: string = this.parser.getLastEventId();

    return {
      url: targetUrl,
      authorizationHeader: authHeader,
      directory: directory,
      lastEventId: lastEventId.length > 0 ? lastEventId : undefined
    };
  }

  private scheduleReconnect(): void {
    if (!this.active || this.state === 'FATAL_AUTH_ERROR') {
      return;
    }

    if (this.inBackground && this.backgroundGraceTimerId === -1) {
      this.needsReconcileOnConnect = true;
      this.setState('SUSPENDED_BACKGROUND');
      return;
    }

    this.needsReconcileOnConnect = true;
    this.setState('RECONNECTING');

    // 无网络时暂停退避计时器，等待 netAvailable 事件立即唤醒
    if (!this.networkAvailable) {
      this.clearRetryTimer();
      return;
    }

    this.clearRetryTimer();
    const delayMs: number = this.computeBackoffDelayMs(this.retryAttempt);
    this.retryAttempt++;

    this.retryTimerId = setTimeout((): void => {
      this.retryTimerId = -1;
      if (!this.active || this.state === 'FATAL_AUTH_ERROR' || this.state === 'SUSPENDED_BACKGROUND') {
        return;
      }
      this.initiateConnection(true);
    }, delayMs);
  }

  private ensureNetworkMonitoring(): void {
    if (this.netConnection !== undefined) {
      return;
    }
    try {
      const netConn: connection.NetConnection = connection.createNetConnection();
      netConn.on('netAvailable', (): void => {
        const wasOffline: boolean = !this.networkAvailable;
        this.networkAvailable = true;
        if (
          this.active &&
          !this.inBackground &&
          this.state !== 'FATAL_AUTH_ERROR' &&
          this.state !== 'CONNECTED' &&
          this.state !== 'CONNECTING' &&
          (wasOffline || this.state === 'RECONNECTING')
        ) {
          this.retryAttempt = 0;
          this.clearRetryTimer();
          this.needsReconcileOnConnect = this.hasConnectedOnce;
          this.initiateConnection(this.hasConnectedOnce);
        }
      });

      netConn.on('netLost', (): void => {
        this.networkAvailable = false;
        this.clearRetryTimer();
      });

      netConn.on('netUnavailable', (): void => {
        this.networkAvailable = false;
        this.clearRetryTimer();
      });

      netConn.register((): void => {
        // 注册结果由系统托管，权限已在 module.json5 声明 GET_NETWORK_INFO
      });
      this.netConnection = netConn;
    } catch {
      // 本地单元测试环境无系统 NetManager 时降级保持 networkAvailable = true
      this.netConnection = undefined;
    }
  }

  private stopNetworkMonitoring(): void {
    if (this.netConnection !== undefined) {
      try {
        this.netConnection.unregister((): void => {});
      } catch {
        // 忽略解绑异常
      }
      this.netConnection = undefined;
    }
  }

  private clearRetryTimer(): void {
    if (this.retryTimerId !== -1) {
      clearTimeout(this.retryTimerId);
      this.retryTimerId = -1;
    }
  }

  private clearBackgroundGraceTimer(): void {
    if (this.backgroundGraceTimerId !== -1) {
      clearTimeout(this.backgroundGraceTimerId);
      this.backgroundGraceTimerId = -1;
    }
  }

  private setState(nextState: SseConnectionState): void {
    if (this.state === nextState) {
      return;
    }
    this.state = nextState;
    if (this.options.onStateChanged !== undefined) {
      this.options.onStateChanged(nextState);
    }
  }
}
