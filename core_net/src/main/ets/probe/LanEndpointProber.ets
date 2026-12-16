import { rcp } from '@kit.RemoteCommunicationKit';
import { connection } from '@kit.NetworkKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { GlobalHealthDto } from 'core_model';
import {
  LanAddressGuard,
  LanHostKind,
  LanRejectReason,
  LanValidationResult,
  ParsedLanEndpoint
} from '../guard/LanAddressGuard';

const DEFAULT_PROBE_CONNECT_MS: number = 1800;
const DEFAULT_PROBE_TRANSFER_MS: number = 2500;

/**
 * 参与子网亲和度排序后的候选局域网端点
 */
export interface RankedEndpointCandidate {
  rawInput: string;
  baseUrl: string;
  host: string;
  hostKind: LanHostKind;
  affinityScore: number;
  originalIndex: number;
}

/**
 * 被私网守卫拦截的非法/公网/回环候选地址记录
 */
export interface RejectedEndpointCandidate {
  rawInput: string;
  reason: LanRejectReason;
  message: string;
}

/**
 * 单个候选端点探测失败明细
 */
export interface LanProbeFailureItem {
  baseUrl: string;
  statusCode?: number;
  errorCode?: number;
  reason: string;
}

/**
 * 并发探测胜出的局域网服务端端点
 */
export interface LanProbeWinner {
  baseUrl: string;
  host: string;
  affinityScore: number;
  statusCode: number;
  requiresAuth: boolean;
  rttMs: number;
  health?: GlobalHealthDto;
}

/**
 * 多网卡并发竞速探测完整结果
 */
export interface LanProbeSummary {
  winner?: LanProbeWinner;
  rankedCandidates: RankedEndpointCandidate[];
  rejectedCandidates: RejectedEndpointCandidate[];
  failures: LanProbeFailureItem[];
}

/**
 * 并发探测配置参数
 */
export interface LanProbeOptions {
  /**
   * 显式传入的本机 IPv4 地址列表；未传时自动读取系统默认网卡 IPv4
   */
  localIpv4Addresses?: string[];
  /**
   * 是否允许 127.0.0.1 / localhost / ::1 回环候选（扫码场景传 false）
   */
  allowLoopback?: boolean;
  /**
   * 可选 API 路由前缀（默认 ""）
   */
  apiPrefix?: string;
  /**
   * 可选预置 Authorization 请求头（用于已知凭据的一键重连探测）
   */
  authorizationHeader?: string;
  /**
   * 建连超时毫秒数（PRD 默认 1800ms）
   */
  connectTimeoutMs?: number;
  /**
   * 传输超时毫秒数（PRD 默认 2500ms）
   */
  transferTimeoutMs?: number;
}

interface RankCandidatesOutput {
  ranked: RankedEndpointCandidate[];
  rejected: RejectedEndpointCandidate[];
}

/**
 * 多网卡私网并发竞速探测器（PRD 第 5.1 节）
 *
 * 1. 子网亲和度排序：
 *    同 /24 网段 (+100) -> 192.168.* (+60) -> 10.* (+50) -> .local (+30)
 *    -> 其他 172.16-31.* (+20) -> 私网/链路本地 IPv6 (+5) -> Docker 默认网桥 172.17.* (-20)
 * 2. 只读探测与一次性配对码兑换严格解耦：
 *    仅对 GET /global/health 发起并发竞速，首个返回 HTTP 200 或 401 的地址立即胜出并取消其余在途请求。
 */
export class LanEndpointProber {
  /**
   * 按本机 IPv4 子网亲和度对候选 URL 进行校验、去重与降序排列（纯计算函数，可直接单测）
   */
  public static rankCandidates(
    candidateUrls: string[],
    localIpv4Addresses: string[] = [],
    allowLoopback: boolean = true
  ): RankedEndpointCandidate[] {
    const output: RankCandidatesOutput = LanEndpointProber.partitionAndRankCandidates(
      candidateUrls,
      localIpv4Addresses,
      allowLoopback
    );
    return output.ranked;
  }

  /**
   * 计算单个已通过私网校验端点的子网亲和度分值
   */
  public static computeAffinityScore(endpoint: ParsedLanEndpoint, localIpv4OctetsList: number[][]): number {
    if (endpoint.hostKind === 'ipv4_private') {
      const octets: number[] | undefined = LanAddressGuard.parseIpv4Octets(endpoint.host);
      if (octets !== undefined) {
        if (LanEndpointProber.isSameSlash24Subnet(octets, localIpv4OctetsList)) {
          return 100;
        }
        // Docker 默认网桥 172.17.* 降权至 -20
        if (octets[0] === 172 && octets[1] === 17) {
          return -20;
        }
        if (octets[0] === 192 && octets[1] === 168) {
          return 60;
        }
        if (octets[0] === 10) {
          return 50;
        }
        if (octets[0] === 172 && octets[1] >= 16 && octets[1] <= 31) {
          return 20;
        }
      }
    }

    if (endpoint.hostKind === 'mdns_local') {
      return 30;
    }

    if (
      endpoint.hostKind === 'ipv6_ula' ||
      endpoint.hostKind === 'ipv6_link_local' ||
      endpoint.hostKind === 'ipv6_loopback'
    ) {
      return 5;
    }

    // 127.0.0.0/8 与 localhost 回环地址兜底分值 0（高于不可达 Docker 网桥 -20，低于真实局域网网卡）
    return 0;
  }

  /**
   * 读取本机当前活跃网络的 IPv4 地址列表（无网络或无权限时安全降级为空数组）
   */
  public static readLocalIpv4Addresses(): string[] {
    const addresses: string[] = [];
    try {
      const netHandle: connection.NetHandle = connection.getDefaultNetSync();
      if (netHandle.netId === 0) {
        return addresses;
      }
      const props: connection.ConnectionProperties = connection.getConnectionPropertiesSync(netHandle);
      for (let i: number = 0; i < props.linkAddresses.length; i++) {
        const addr: string = props.linkAddresses[i].address.address;
        if (LanAddressGuard.parseIpv4Octets(addr) !== undefined) {
          addresses.push(addr);
        }
      }
    } catch {
      // 无默认网络或单元测试环境无系统服务时静默返回空列表
    }
    return addresses;
  }

  /**
   * 对候选局域网地址并发发起 GET /global/health 竞速探测
   * 首个返回 200 或 401 的地址立即胜出并取消所有其余请求
   */
  public async probeFastest(candidateUrls: string[], options?: LanProbeOptions): Promise<LanProbeSummary> {
    const allowLoopback: boolean = options?.allowLoopback ?? true;
    const localIps: string[] = options?.localIpv4Addresses ?? LanEndpointProber.readLocalIpv4Addresses();
    const partitioned: RankCandidatesOutput = LanEndpointProber.partitionAndRankCandidates(
      candidateUrls,
      localIps,
      allowLoopback
    );

    const ranked: RankedEndpointCandidate[] = partitioned.ranked;
    const rejected: RejectedEndpointCandidate[] = partitioned.rejected;
    const failures: LanProbeFailureItem[] = [];

    if (ranked.length === 0) {
      return {
        winner: undefined,
        rankedCandidates: ranked,
        rejectedCandidates: rejected,
        failures: failures
      };
    }

    const connectMs: number = options?.connectTimeoutMs ?? DEFAULT_PROBE_CONNECT_MS;
    const transferMs: number = options?.transferTimeoutMs ?? DEFAULT_PROBE_TRANSFER_MS;
    const apiPrefix: string = LanEndpointProber.normalizeApiPrefix(options?.apiPrefix);
    const session: rcp.Session = rcp.createSession();

    return new Promise<LanProbeSummary>((resolve) => {
      let settled: boolean = false;
      let finishedCount: number = 0;
      const activeRequests: rcp.Request[] = [];

      const closeSessionSafely = (): void => {
        try {
          session.cancel(activeRequests);
        } catch {
          // 忽略取消已完成请求的异常
        }
        try {
          session.close();
        } catch {
          // 忽略重复关闭异常
        }
      };

      const checkAllFailed = (): void => {
        if (!settled && finishedCount >= ranked.length) {
          settled = true;
          closeSessionSafely();
          resolve({
            winner: undefined,
            rankedCandidates: ranked,
            rejectedCandidates: rejected,
            failures: failures
          });
        }
      };

      for (let i: number = 0; i < ranked.length; i++) {
        const candidate: RankedEndpointCandidate = ranked[i];
        const healthUrl: string = `${candidate.baseUrl}${apiPrefix}/global/health`;
        const validation: LanValidationResult = LanAddressGuard.validateUrl(healthUrl, {
          allowLoopback: allowLoopback
        });
        if (!validation.allowed || validation.endpoint === undefined) {
          finishedCount++;
          failures.push({
            baseUrl: candidate.baseUrl,
            reason: validation.message
          });
          checkAllFailed();
          continue;
        }

        const headers: rcp.RequestHeaders = {
          'accept': 'application/json'
        };
        if (options?.authorizationHeader !== undefined && options.authorizationHeader.length > 0) {
          headers.authorization = options.authorizationHeader;
        }

        const reqConfig: rcp.Configuration = {
          transfer: {
            autoRedirect: false,
            timeout: {
              connectMs: connectMs,
              transferMs: transferMs
            }
          }
        };

        const req: rcp.Request = new rcp.Request(
          validation.endpoint.normalizedFullUrl,
          'GET',
          headers,
          undefined,
          undefined,
          undefined,
          reqConfig
        );
        activeRequests.push(req);

        const startAt: number = Date.now();
        session.fetch(req).then((response: rcp.Response) => {
          if (settled) {
            return;
          }
          const rttMs: number = Math.max(0, Date.now() - startAt);
          const status: number = response.statusCode;

          if (status === 200 || status === 401) {
            settled = true;
            let healthDto: GlobalHealthDto | undefined = undefined;
            if (status === 200) {
              healthDto = LanEndpointProber.tryParseHealthBody(response);
            }
            closeSessionSafely();
            const winner: LanProbeWinner = {
              baseUrl: candidate.baseUrl,
              host: candidate.host,
              affinityScore: candidate.affinityScore,
              statusCode: status,
              requiresAuth: status === 401,
              rttMs: rttMs,
              health: healthDto
            };
            resolve({
              winner: winner,
              rankedCandidates: ranked,
              rejectedCandidates: rejected,
              failures: failures
            });
            return;
          }

          finishedCount++;
          failures.push({
            baseUrl: candidate.baseUrl,
            statusCode: status,
            reason: `HTTP ${status}`
          });
          checkAllFailed();
        }).catch((err: BusinessError) => {
          if (settled) {
            return;
          }
          finishedCount++;
          failures.push({
            baseUrl: candidate.baseUrl,
            errorCode: err.code,
            reason: err.message ?? '网络连接不可达或超时'
          });
          checkAllFailed();
        });
      }
    });
  }

  private static partitionAndRankCandidates(
    candidateUrls: string[],
    localIpv4Addresses: string[],
    allowLoopback: boolean
  ): RankCandidatesOutput {
    const localOctetsList: number[][] = [];
    for (let i: number = 0; i < localIpv4Addresses.length; i++) {
      const parsed: number[] | undefined = LanAddressGuard.parseIpv4Octets(localIpv4Addresses[i].trim());
      if (parsed !== undefined) {
        localOctetsList.push(parsed);
      }
    }

    const seenBaseUrls: Set<string> = new Set<string>();
    const ranked: RankedEndpointCandidate[] = [];
    const rejected: RejectedEndpointCandidate[] = [];

    for (let i: number = 0; i < candidateUrls.length; i++) {
      const raw: string = candidateUrls[i].trim();
      if (raw.length === 0) {
        continue;
      }
      const withScheme: string = raw.indexOf('://') >= 0 ? raw : `http://${raw}`;
      const check: LanValidationResult = LanAddressGuard.validateUrl(withScheme, {
        allowLoopback: allowLoopback
      });
      if (!check.allowed || check.endpoint === undefined) {
        rejected.push({
          rawInput: raw,
          reason: check.reason,
          message: check.message
        });
        continue;
      }

      const baseUrl: string = check.endpoint.normalizedBaseUrl;
      if (seenBaseUrls.has(baseUrl)) {
        continue;
      }
      seenBaseUrls.add(baseUrl);

      const score: number = LanEndpointProber.computeAffinityScore(check.endpoint, localOctetsList);
      ranked.push({
        rawInput: raw,
        baseUrl: baseUrl,
        host: check.endpoint.host,
        hostKind: check.endpoint.hostKind,
        affinityScore: score,
        originalIndex: i
      });
    }

    ranked.sort((a: RankedEndpointCandidate, b: RankedEndpointCandidate): number => {
      if (b.affinityScore !== a.affinityScore) {
        return b.affinityScore - a.affinityScore;
      }
      return a.originalIndex - b.originalIndex;
    });

    return {
      ranked: ranked,
      rejected: rejected
    };
  }

  private static isSameSlash24Subnet(candidateOctets: number[], localOctetsList: number[][]): boolean {
    for (let i: number = 0; i < localOctetsList.length; i++) {
      const local: number[] = localOctetsList[i];
      if (
        candidateOctets[0] === local[0] &&
        candidateOctets[1] === local[1] &&
        candidateOctets[2] === local[2]
      ) {
        return true;
      }
    }
    return false;
  }

  private static normalizeApiPrefix(prefix?: string): string {
    if (prefix === undefined) {
      return '';
    }
    let clean: string = prefix.trim();
    if (clean.length === 0 || clean === '/') {
      return '';
    }
    if (!clean.startsWith('/')) {
      clean = `/${clean}`;
    }
    while (clean.endsWith('/')) {
      clean = clean.slice(0, clean.length - 1);
    }
    return clean;
  }

  private static tryParseHealthBody(response: rcp.Response): GlobalHealthDto | undefined {
    try {
      const bodyText: string | null = response.toString();
      if (bodyText === null || bodyText.trim().length === 0) {
        return undefined;
      }
      const dto: GlobalHealthDto = JSON.parse(bodyText) as GlobalHealthDto;
      if (typeof dto.healthy === 'boolean' && typeof dto.version === 'string') {
        return dto;
      }
      return undefined;
    } catch {
      return undefined;
    }
  }
}
