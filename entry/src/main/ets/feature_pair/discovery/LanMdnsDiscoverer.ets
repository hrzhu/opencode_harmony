import { mdns } from '@kit.NetworkKit';
import { common } from '@kit.AbilityKit';
import { Callback } from '@kit.BasicServicesKit';
import { DEFAULT_API_PREFIX, DEFAULT_OPENCODE_PORT } from 'core_model';
import {
  LanAddressGuard,
  LanEndpointProber,
  LanProbeSummary,
  LanValidationResult
} from 'core_net';

const MDNS_HTTP_SERVICE_TYPE: string = '_http._tcp';
const MDNS_KEYWORD_OPENCODE: string = 'opencode';

/**
 * 经 mDNS 发现、私网校验与 /api/session 实测验真后的局域网 OpenCode 主机条目
 */
export interface DiscoveredLanServer {
  serviceName: string;
  host: string;
  port: number;
  baseUrl: string;
  rttMs: number;
  requiresAuth: boolean;
  discoveredAt: number;
}

/**
 * mDNS 发现状态监听回调契约
 */
export interface LanMdnsDiscoveryCallbacks {
  onServersChanged: (servers: DiscoveredLanServer[]) => void;
  onSearchStateChanged?: (searching: boolean, statusHint?: string) => void;
}

/**
 * 基于 @kit.NetworkKit mdns 的前台局域网 OpenCode 自动发现器（PRD 第 5.1 节）
 *
 * 严格约束：
 * - 仅在 ConnectPage 前台可见（onShown）时启动监听 _http._tcp
 * - 页面隐藏或卸载（onHidden / onWillDisappear）时立刻调用 stopSearchingMDNS() 并丢弃在途异步结果
 * - 管线：serviceName 含 "opencode" 初筛 -> 串行队列 resolveLocalService（防 2204003 Callback duplicated）
 *   -> LanAddressGuard 私网非回环校验 -> LanEndpointProber 静默单点 /api/session 验真 -> 输出真实 RTT(ms)
 */
export class LanMdnsDiscoverer {
  private readonly callbacks: LanMdnsDiscoveryCallbacks;
  private readonly prober: LanEndpointProber = new LanEndpointProber();

  private discoveryService: mdns.DiscoveryService | undefined = undefined;
  private activeContext: common.Context | undefined = undefined;
  private searching: boolean = false;
  private sessionEpoch: number = 0;

  private readonly pendingQueue: mdns.LocalServiceInfo[] = [];
  private readonly queuedServiceNames: Set<string> = new Set<string>();
  private queueRunning: boolean = false;

  private readonly verifiedByBaseUrl: Map<string, DiscoveredLanServer> = new Map<string, DiscoveredLanServer>();
  private readonly serviceNameToBaseUrl: Map<string, string> = new Map<string, string>();

  private onDiscoveryStartCb: Callback<mdns.DiscoveryEventInfo> | undefined = undefined;
  private onDiscoveryStopCb: Callback<mdns.DiscoveryEventInfo> | undefined = undefined;
  private onServiceFoundCb: Callback<mdns.LocalServiceInfo> | undefined = undefined;
  private onServiceLostCb: Callback<mdns.LocalServiceInfo> | undefined = undefined;

  constructor(callbacks: LanMdnsDiscoveryCallbacks) {
    this.callbacks = callbacks;
  }

  /**
   * 当前是否正在监听局域网 mDNS 广播
   */
  public isSearching(): boolean {
    return this.searching;
  }

  /**
   * 启动 _http._tcp 局域网服务搜索（幂等）
   */
  public start(context: common.Context): void {
    if (this.searching) {
      return;
    }
    if (!canIUse('SystemCapability.Communication.NetManager.MDNS')) {
      this.notifySearchState(false, '当前设备不支持 mDNS 局域网发现，请使用扫码或手动输入连接');
      return;
    }

    this.stop();
    const currentEpoch: number = ++this.sessionEpoch;
    this.activeContext = context;

    try {
      const service: mdns.DiscoveryService = mdns.createDiscoveryService(context, MDNS_HTTP_SERVICE_TYPE);
      this.discoveryService = service;

      this.onDiscoveryStartCb = (event: mdns.DiscoveryEventInfo): void => {
        if (currentEpoch !== this.sessionEpoch) {
          return;
        }
        if (event.errorCode !== undefined) {
          this.searching = false;
          this.notifySearchState(false, '局域网自动发现暂不可用，请扫码或手动输入内网地址');
          return;
        }
        this.searching = true;
        this.notifySearchState(true);
      };

      this.onDiscoveryStopCb = (_event: mdns.DiscoveryEventInfo): void => {
        if (currentEpoch !== this.sessionEpoch) {
          return;
        }
        this.searching = false;
        this.notifySearchState(false);
      };

      this.onServiceFoundCb = (serviceInfo: mdns.LocalServiceInfo): void => {
        if (currentEpoch !== this.sessionEpoch) {
          return;
        }
        this.handleServiceFound(serviceInfo, currentEpoch);
      };

      this.onServiceLostCb = (serviceInfo: mdns.LocalServiceInfo): void => {
        if (currentEpoch !== this.sessionEpoch) {
          return;
        }
        this.handleServiceLost(serviceInfo);
      };

      service.on('discoveryStart', this.onDiscoveryStartCb);
      service.on('discoveryStop', this.onDiscoveryStopCb);
      service.on('serviceFound', this.onServiceFoundCb);
      service.on('serviceLost', this.onServiceLostCb);

      this.searching = true;
      this.notifySearchState(true);
      service.startSearchingMDNS();
    } catch {
      this.searching = false;
      this.discoveryService = undefined;
      this.notifySearchState(false, '局域网自动发现启动失败，请使用扫码或手动输入内网地址');
    }
  }

  /**
   * 立即停止 mDNS 搜索并清理回调与在途解析队列
   */
  public stop(): void {
    this.sessionEpoch++;
    this.pendingQueue.length = 0;
    this.queuedServiceNames.clear();
    this.queueRunning = false;

    const service: mdns.DiscoveryService | undefined = this.discoveryService;
    this.discoveryService = undefined;
    this.activeContext = undefined;

    if (service !== undefined) {
      try {
        service.stopSearchingMDNS();
      } catch {
        // 忽略未处于激活态时的停止异常
      }
      try {
        if (this.onDiscoveryStartCb !== undefined) {
          service.off('discoveryStart', this.onDiscoveryStartCb);
        }
        if (this.onDiscoveryStopCb !== undefined) {
          service.off('discoveryStop', this.onDiscoveryStopCb);
        }
        if (this.onServiceFoundCb !== undefined) {
          service.off('serviceFound', this.onServiceFoundCb);
        }
        if (this.onServiceLostCb !== undefined) {
          service.off('serviceLost', this.onServiceLostCb);
        }
      } catch {
        // 忽略解绑异常
      }
    }

    this.onDiscoveryStartCb = undefined;
    this.onDiscoveryStopCb = undefined;
    this.onServiceFoundCb = undefined;
    this.onServiceLostCb = undefined;

    if (this.searching) {
      this.searching = false;
      this.notifySearchState(false);
    }
  }

  /**
   * 清空已发现缓存并重新发起一次前台搜索
   */
  public refresh(context: common.Context): void {
    this.stop();
    this.verifiedByBaseUrl.clear();
    this.serviceNameToBaseUrl.clear();
    this.emitServersSnapshot();
    this.start(context);
  }

  /**
   * 初筛 mDNS 服务名称是否包含 opencode（不区分大小写，纯函数便于单测）
   */
  public static isOpenCodeServiceName(serviceName: string): boolean {
    return serviceName.trim().toLowerCase().indexOf(MDNS_KEYWORD_OPENCODE) >= 0;
  }

  /**
   * 从 resolveLocalService 解析出的 LocalServiceInfo 构造安全的局域网 Base URL（拦截回环与公网）
   */
  public static buildSafeCandidateUrl(resolved: mdns.LocalServiceInfo): string | undefined {
    const rawAddr: string = resolved.host?.address !== undefined ? resolved.host.address.trim() : '';
    if (rawAddr.length === 0) {
      return undefined;
    }
    const port: number = (resolved.port !== undefined && resolved.port > 0 && resolved.port <= 65535)
      ? resolved.port
      : DEFAULT_OPENCODE_PORT;

    const hostLiteral: string = (rawAddr.indexOf(':') >= 0 && !rawAddr.startsWith('['))
      ? `[${rawAddr}]`
      : rawAddr;
    const candidateUrl: string = `http://${hostLiteral}:${port}`;

    const check: LanValidationResult = LanAddressGuard.validateUrl(candidateUrl, {
      allowLoopback: false
    });
    if (!check.allowed || check.endpoint === undefined) {
      return undefined;
    }
    return check.endpoint.normalizedBaseUrl;
  }

  private handleServiceFound(serviceInfo: mdns.LocalServiceInfo, epoch: number): void {
    const name: string = serviceInfo.serviceName ?? '';
    if (!LanMdnsDiscoverer.isOpenCodeServiceName(name)) {
      return;
    }
    if (this.queuedServiceNames.has(name)) {
      return;
    }
    this.queuedServiceNames.add(name);
    this.pendingQueue.push(serviceInfo);
    this.drainResolveQueue(epoch);
  }

  private handleServiceLost(serviceInfo: mdns.LocalServiceInfo): void {
    const name: string = serviceInfo.serviceName ?? '';
    if (name.length === 0) {
      return;
    }
    this.queuedServiceNames.delete(name);
    const mappedBaseUrl: string | undefined = this.serviceNameToBaseUrl.get(name);
    if (mappedBaseUrl !== undefined) {
      this.serviceNameToBaseUrl.delete(name);
      if (this.verifiedByBaseUrl.delete(mappedBaseUrl)) {
        this.emitServersSnapshot();
      }
    }
  }

  /**
   * 串行执行 mdns.resolveLocalService，彻底规避鸿蒙 mDNS 并发解析触发 2204003 Callback duplicated
   */
  private drainResolveQueue(epoch: number): void {
    if (this.queueRunning || epoch !== this.sessionEpoch) {
      return;
    }
    this.queueRunning = true;

    const processNext = async (): Promise<void> => {
      while (this.pendingQueue.length > 0 && epoch === this.sessionEpoch) {
        const nextItem: mdns.LocalServiceInfo | undefined = this.pendingQueue.shift();
        if (nextItem === undefined) {
          continue;
        }
        const ctx: common.Context | undefined = this.activeContext;
        if (ctx === undefined) {
          break;
        }

        let resolved: mdns.LocalServiceInfo | undefined = undefined;
        try {
          resolved = await mdns.resolveLocalService(ctx, nextItem);
        } catch {
          this.queuedServiceNames.delete(nextItem.serviceName);
          continue;
        }

        if (epoch !== this.sessionEpoch || resolved === undefined) {
          break;
        }

        const safeBaseUrl: string | undefined = LanMdnsDiscoverer.buildSafeCandidateUrl(resolved);
        if (safeBaseUrl === undefined) {
          continue;
        }

        // 静默单点探测 /api/session（校验 200 + application/json 或 401，防止其他 Web 服务误入列表）
        try {
          const summary: LanProbeSummary = await this.prober.probeFastest([safeBaseUrl], {
            allowLoopback: false,
            apiPrefix: DEFAULT_API_PREFIX,
            connectTimeoutMs: 1500,
            transferTimeoutMs: 2000
          });

          if (epoch !== this.sessionEpoch) {
            break;
          }

          if (summary.winner !== undefined) {
            const port: number = (resolved.port !== undefined && resolved.port > 0)
              ? resolved.port
              : DEFAULT_OPENCODE_PORT;
            const entry: DiscoveredLanServer = {
              serviceName: resolved.serviceName,
              host: summary.winner.host,
              port: port,
              baseUrl: summary.winner.baseUrl,
              rttMs: summary.winner.rttMs,
              requiresAuth: summary.winner.requiresAuth,
              discoveredAt: Date.now()
            };
            this.verifiedByBaseUrl.set(entry.baseUrl, entry);
            this.serviceNameToBaseUrl.set(resolved.serviceName, entry.baseUrl);
            this.emitServersSnapshot();
          }
        } catch {
          // 单点探测超时或非 OpenCode 服务时静默忽略
        }
      }
      if (epoch === this.sessionEpoch) {
        this.queueRunning = false;
      }
    };

    processNext();
  }

  private emitServersSnapshot(): void {
    const list: DiscoveredLanServer[] = Array.from(this.verifiedByBaseUrl.values());
    list.sort((a: DiscoveredLanServer, b: DiscoveredLanServer): number => {
      if (a.rttMs !== b.rttMs) {
        return a.rttMs - b.rttMs;
      }
      return a.serviceName.localeCompare(b.serviceName);
    });
    this.callbacks.onServersChanged(list);
  }

  private notifySearchState(searching: boolean, hint?: string): void {
    if (this.callbacks.onSearchStateChanged !== undefined) {
      this.callbacks.onSearchStateChanged(searching, hint);
    }
  }
}
