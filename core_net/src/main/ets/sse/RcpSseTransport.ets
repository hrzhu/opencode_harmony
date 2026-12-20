import { rcp } from '@kit.RemoteCommunicationKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { SseFatalError } from 'core_model';
import { HeaderDictionary, HttpHeaderUtils } from '../client/HttpHeaderUtils';
import { LanAddressGuard, ParsedLanEndpoint } from '../guard/LanAddressGuard';

const LOG_DOMAIN: number = 0x0004;
const LOG_TAG: string = 'RcpSseTransport';
const SSE_CONNECT_TIMEOUT_MS: number = 10000;
const SSE_TRANSFER_TIMEOUT_MS: number = 0;
const SSE_INACTIVITY_TIMEOUT_MS: number = 45000;
const DEFAULT_SSE_ENDPOINT_PATH: string = '/event';

/**
 * RcpSseTransport 启动参数
 * 支持直接传入完整 url，或传入 baseUrl + apiPrefix（默认 '/api'）+ endpointPath（默认 '/event'）
 */
export interface RcpSseTransportRequest {
  url?: string;
  baseUrl?: string;
  apiPrefix?: string;
  endpointPath?: string;
  authorizationHeader?: string;
  directory?: string;
  lastEventId?: string;
  connectTimeoutMs?: number;
  inactivityTimeoutMs?: number;
}

/**
 * RcpSseTransport 流式回调接口
 */
export interface RcpSseTransportCallbacks {
  onConnected: (statusCode: number) => void;
  onChunk: (chunk: ArrayBuffer) => void;
  onDisconnected: (reason: string) => void;
  onFatalError: (error: SseFatalError) => void;
}

/**
 * SSE 响应头与状态码校验结论
 */
export type SseResponseOutcome = 'connected' | 'fatal' | 'retryable';

export interface SseHeaderVerdict {
  outcome: SseResponseOutcome;
  statusCode: number;
  contentType: string;
  isAuthError: boolean;
  message: string;
}

/**
 * 实现 rcp.WriteStream 的零内存累积二进制分片接收流
 */
class SseChunkWriteStream implements rcp.WriteStream {
  private readonly chunkHandler: (chunk: ArrayBuffer) => void;
  private readonly canAcceptChunk: () => boolean;

  constructor(chunkHandler: (chunk: ArrayBuffer) => void, canAcceptChunk: () => boolean) {
    this.chunkHandler = chunkHandler;
    this.canAcceptChunk = canAcceptChunk;
  }

  public write(buffer: ArrayBuffer): Promise<void | number> {
    if (this.canAcceptChunk() && buffer.byteLength > 0) {
      this.chunkHandler(buffer);
    }
    return Promise.resolve(buffer.byteLength);
  }
}

/**
 * 基于 @kit.RemoteCommunicationKit WriteStream 的零缓冲 SSE 传输器（PRD 第 4.2.1 节）
 *
 * - 默认路由前缀 apiPrefix = '/api'（即 /api/event），保留可配置能力
 * - 强制通过 request.destination = { kind: 'stream', stream: writeStream } 接收二进制流，杜绝 response.body OOM
 * - 必须同时满足 HTTP 2xx 且响应头 Content-Type 包含 text/event-stream 才回调 CONNECTED
 * - 若收到 text/html（如无前缀命中 Web SPA）或 HTTP 401/403/404，立即标记为致命错误并终止重连，防止毫秒级死循环
 */
export class RcpSseTransport {
  private session: rcp.Session | undefined = undefined;
  private activeRequest: rcp.Request | undefined = undefined;
  private aborted: boolean = false;
  private terminalHandled: boolean = false;
  private connectedNotified: boolean = false;
  private observedStatusCode: number = 0;
  private observedContentType: string = '';
  private eventStreamHeaderVerified: boolean = false;

  /**
   * 解析并校验目标 SSE 完整局域网 URL（默认拼接 /api/event）
   */
  public static resolveTargetUrl(params: RcpSseTransportRequest): ParsedLanEndpoint {
    if (params.url !== undefined && params.url.trim().length > 0) {
      return LanAddressGuard.assertSafeUrl(params.url.trim());
    }
    if (params.baseUrl !== undefined && params.baseUrl.trim().length > 0) {
      const normalizedBase: string = LanAddressGuard.normalizeBaseUrl(params.baseUrl);
      const prefix: string = HttpHeaderUtils.resolveApiPrefix(params.apiPrefix);
      const rawPath: string = params.endpointPath !== undefined && params.endpointPath.trim().length > 0
        ? params.endpointPath.trim()
        : DEFAULT_SSE_ENDPOINT_PATH;
      const cleanPath: string = rawPath.startsWith('/') ? rawPath : `/${rawPath}`;
      return LanAddressGuard.assertSafeUrl(`${normalizedBase}${prefix}${cleanPath}`);
    }
    throw new Error('RcpSseTransport: 必须提供 url 或 baseUrl');
  }

  /**
   * 纯函数评估完整响应头与状态码（供传输层终态核验与单元测试复用）
   */
  public static evaluateResponseHeaders(
    statusCode: number,
    headers?: rcp.ResponseHeaders | HeaderDictionary
  ): SseHeaderVerdict {
    const contentType: string = HttpHeaderUtils.extractContentType(headers);

    if (RcpSseTransport.isFatalStatusCode(statusCode)) {
      return {
        outcome: 'fatal',
        statusCode: statusCode,
        contentType: contentType,
        isAuthError: statusCode === 401 || statusCode === 403,
        message: RcpSseTransport.describeFatalStatus(statusCode)
      };
    }

    if (statusCode >= 200 && statusCode < 300) {
      if (HttpHeaderUtils.isEventStreamContentType(contentType)) {
        return {
          outcome: 'connected',
          statusCode: statusCode,
          contentType: contentType,
          isAuthError: false,
          message: 'OK'
        };
      }
      const displayCt: string = contentType.length > 0 ? contentType : 'missing';
      return {
        outcome: 'fatal',
        statusCode: statusCode,
        contentType: contentType,
        isAuthError: false,
        message: `SSE 端点返回非事件流 Content-Type (${displayCt})，疑似命中 Web SPA 页面，已停止重连`
      };
    }

    // 3xx 或 4xx（非 401/403/404）若返回 text/html 同样视为配置错误致命终止，5xx 保留退避重试
    if (statusCode > 0 && statusCode < 500 && HttpHeaderUtils.isHtmlContentType(contentType)) {
      return {
        outcome: 'fatal',
        statusCode: statusCode,
        contentType: contentType,
        isAuthError: false,
        message: `SSE 端点返回 HTML 页面 (HTTP ${statusCode}, Content-Type: ${contentType})，已停止重连`
      };
    }

    return {
      outcome: 'retryable',
      statusCode: statusCode,
      contentType: contentType,
      isAuthError: false,
      message: `SSE HTTP 状态异常 (${statusCode})`
    };
  }

  /**
   * 发起单次 SSE 流式连接
   */
  public start(params: RcpSseTransportRequest, callbacks: RcpSseTransportCallbacks): void {
    this.abort();
    this.aborted = false;
    this.terminalHandled = false;
    this.connectedNotified = false;
    this.observedStatusCode = 0;
    this.observedContentType = '';
    this.eventStreamHeaderVerified = false;

    // 1. 私网强白名单校验（拦截一切公网地址）
    const safeEndpoint: ParsedLanEndpoint = RcpSseTransport.resolveTargetUrl(params);

    // 2. 组装请求头（严禁打印 authorization，避免动态索引访问）
    const headers: rcp.RequestHeaders = RcpSseTransport.buildSseHeaders(params);

    const connectMs: number = params.connectTimeoutMs ?? SSE_CONNECT_TIMEOUT_MS;
    const inactivityMs: number = params.inactivityTimeoutMs ?? SSE_INACTIVITY_TIMEOUT_MS;

    let session: rcp.Session;
    try {
      session = rcp.createSession();
    } catch (err) {
      const bizErr: BusinessError = err as BusinessError;
      hilog.error(LOG_DOMAIN, LOG_TAG, 'Failed to create RCP SSE session, code=%{public}d', bizErr.code ?? -1);
      this.terminalHandled = true;
      callbacks.onDisconnected(`创建 SSE 会话失败 (code=${bizErr.code ?? -1})`);
      return;
    }
    this.session = session;

    const failFatally = (statusCode: number, message: string, isAuthError: boolean): void => {
      if (this.aborted || this.terminalHandled) {
        return;
      }
      this.terminalHandled = true;
      this.closeUnderlyingSession();
      callbacks.onFatalError({
        statusCode: statusCode,
        message: message,
        isAuthError: isAuthError
      });
    };

    const failRetryably = (reason: string): void => {
      if (this.aborted || this.terminalHandled) {
        return;
      }
      this.terminalHandled = true;
      this.closeUnderlyingSession();
      callbacks.onDisconnected(reason);
    };

    const tryNotifyConnected = (): void => {
      if (this.aborted || this.terminalHandled || this.connectedNotified) {
        return;
      }
      if (
        this.observedStatusCode >= 200 &&
        this.observedStatusCode < 300 &&
        this.eventStreamHeaderVerified
      ) {
        this.connectedNotified = true;
        callbacks.onConnected(this.observedStatusCode);
      }
    };

    const handleStatusCode = (statusCode: number): void => {
      if (this.aborted || this.terminalHandled) {
        return;
      }
      this.observedStatusCode = statusCode;

      if (RcpSseTransport.isFatalStatusCode(statusCode)) {
        failFatally(
          statusCode,
          RcpSseTransport.describeFatalStatus(statusCode),
          statusCode === 401 || statusCode === 403
        );
        return;
      }

      if (statusCode >= 200 && statusCode < 300) {
        if (this.observedContentType.length > 0 && !this.eventStreamHeaderVerified) {
          failFatally(
            statusCode,
            `SSE 端点返回非事件流 Content-Type (${this.observedContentType})，已停止重连`,
            false
          );
          return;
        }
        tryNotifyConnected();
        return;
      }

      failRetryably(`SSE HTTP 状态异常 (${statusCode})`);
    };

    const handleHeaders = (respHeaders: rcp.ResponseHeaders): void => {
      if (this.aborted || this.terminalHandled) {
        return;
      }
      const ct: string = HttpHeaderUtils.extractContentType(respHeaders);
      if (ct.length === 0) {
        return;
      }
      this.observedContentType = ct;

      if (HttpHeaderUtils.isEventStreamContentType(ct)) {
        this.eventStreamHeaderVerified = true;
        tryNotifyConnected();
        return;
      }

      // 若状态码尚未到达或为 2xx/3xx/4xx，且明确返回了非 text/event-stream（尤其是 text/html），立即作为致命错误终止
      if (this.observedStatusCode < 500) {
        const effectiveStatus: number = this.observedStatusCode > 0 ? this.observedStatusCode : 200;
        failFatally(
          effectiveStatus,
          `SSE 端点返回非事件流 Content-Type (${ct})，疑似命中 Web SPA 页面，已停止重连`,
          false
        );
      }
    };

    const reqConfig: rcp.Configuration = {
      transfer: {
        autoRedirect: false,
        timeout: {
          connectMs: connectMs,
          transferMs: SSE_TRANSFER_TIMEOUT_MS,
          inactivityMs: inactivityMs
        }
      },
      tracing: {
        httpEventsHandler: {
          onStatusCodeReceive: (statusCode: number): void => {
            handleStatusCode(statusCode);
          },
          onHeaderReceive: (respHeaders: rcp.ResponseHeaders): void => {
            handleHeaders(respHeaders);
          }
        }
      }
    };

    const writeStream: SseChunkWriteStream = new SseChunkWriteStream(
      (chunk: ArrayBuffer): void => {
        if (this.aborted || this.terminalHandled) {
          return;
        }
        // 收到首个响应体字节时 HTTP 头部必然已全部到达：若仍未确认 text/event-stream，立即致命拦截防死循环
        if (!this.eventStreamHeaderVerified) {
          const displayCt: string = this.observedContentType.length > 0 ? this.observedContentType : 'missing';
          const code: number = this.observedStatusCode > 0 ? this.observedStatusCode : 200;
          failFatally(
            code,
            `SSE 端点未返回 text/event-stream 响应头 (Content-Type: ${displayCt})，已终止重连`,
            false
          );
          return;
        }

        if (!this.connectedNotified) {
          this.connectedNotified = true;
          callbacks.onConnected(this.observedStatusCode > 0 ? this.observedStatusCode : 200);
        }
        callbacks.onChunk(chunk);
      },
      (): boolean => {
        if (this.aborted || this.terminalHandled) {
          return false;
        }
        if (this.observedStatusCode !== 0 && (this.observedStatusCode < 200 || this.observedStatusCode >= 300)) {
          return false;
        }
        return true;
      }
    );

    const request: rcp.Request = new rcp.Request(
      safeEndpoint.normalizedFullUrl,
      'GET',
      headers,
      undefined,
      undefined,
      undefined,
      reqConfig
    );
    const streamDestination: rcp.DownloadToStream = {
      kind: 'stream',
      stream: writeStream
    };
    request.destination = streamDestination;
    this.activeRequest = request;

    session.fetch(request).then((response: rcp.Response) => {
      if (this.aborted || this.terminalHandled) {
        this.closeUnderlyingSession();
        return;
      }

      // 若在流建立前即结束（例如空体 HTML / 401 / 404），按最终响应头与状态码判定是否为致命错误
      if (!this.eventStreamHeaderVerified) {
        const verdict: SseHeaderVerdict = RcpSseTransport.evaluateResponseHeaders(
          response.statusCode,
          response.headers
        );
        if (verdict.outcome === 'fatal') {
          failFatally(verdict.statusCode, verdict.message, verdict.isAuthError);
          return;
        }
      }

      failRetryably(`SSE 连接已关闭 (HTTP ${response.statusCode})`);
    }).catch((err: BusinessError) => {
      if (this.aborted || this.terminalHandled) {
        this.closeUnderlyingSession();
        return;
      }
      const errMsg: string = err.message ?? `RCP 网络中断 (code=${err.code})`;
      failRetryably(errMsg);
    });
  }

  /**
   * 主动中断当前在途 SSE 流并释放 RCP 会话句柄
   */
  public abort(): void {
    this.aborted = true;
    this.closeUnderlyingSession();
  }

  /**
   * 判断 HTTP 状态码是否属于不可通过退避重试恢复的致命错误
   */
  public static isFatalStatusCode(statusCode: number): boolean {
    return statusCode === 401 || statusCode === 403 || statusCode === 404;
  }

  private static buildSseHeaders(params: RcpSseTransportRequest): rcp.RequestHeaders {
    const dir: string = params.directory !== undefined ? params.directory.trim() : '';
    const lastId: string = params.lastEventId ?? '';
    let headers: rcp.RequestHeaders;

    if (dir.length > 0 && lastId.length > 0) {
      headers = {
        'accept': 'text/event-stream',
        'cache-control': 'no-cache',
        'x-opencode-directory': dir,
        'last-event-id': lastId
      };
    } else if (dir.length > 0) {
      headers = {
        'accept': 'text/event-stream',
        'cache-control': 'no-cache',
        'x-opencode-directory': dir
      };
    } else if (lastId.length > 0) {
      headers = {
        'accept': 'text/event-stream',
        'cache-control': 'no-cache',
        'last-event-id': lastId
      };
    } else {
      headers = {
        'accept': 'text/event-stream',
        'cache-control': 'no-cache'
      };
    }

    if (params.authorizationHeader !== undefined && params.authorizationHeader.length > 0) {
      headers.authorization = params.authorizationHeader;
    }
    return headers;
  }

  private static describeFatalStatus(statusCode: number): string {
    if (statusCode === 401 || statusCode === 403) {
      return `服务端鉴权失败 (HTTP ${statusCode})，请重新配对或更新访问密码`;
    }
    return `服务端未找到 SSE 事件端点 (HTTP ${statusCode})，请确认 OpenCode 服务版本与 /api 前缀`;
  }

  private closeUnderlyingSession(): void {
    const currentSession: rcp.Session | undefined = this.session;
    const currentRequest: rcp.Request | undefined = this.activeRequest;
    this.session = undefined;
    this.activeRequest = undefined;

    if (currentSession !== undefined) {
      if (currentRequest !== undefined) {
        try {
          currentSession.cancel(currentRequest);
        } catch {
          // 忽略已结束请求的取消异常
        }
      }
      try {
        currentSession.close();
      } catch {
        // 忽略重复关闭异常
      }
    }
  }
}
