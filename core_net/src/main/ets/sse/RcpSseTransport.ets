import { rcp } from '@kit.RemoteCommunicationKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { SseFatalError } from 'core_model';
import { LanAddressGuard, ParsedLanEndpoint } from '../guard/LanAddressGuard';

const SSE_CONNECT_TIMEOUT_MS: number = 10000;
const SSE_TRANSFER_TIMEOUT_MS: number = 0;
const SSE_INACTIVITY_TIMEOUT_MS: number = 45000;

/**
 * RcpSseTransport 启动参数
 */
export interface RcpSseTransportRequest {
  url: string;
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
 * - 强制通过 request.destination = { kind: 'stream', stream: writeStream } 接收二进制流，杜绝 response.body OOM
 * - 超时策略：connectMs = 10000, transferMs = 0（不限制总时长）, inactivityMs = 45000（检测半开假死）
 * - HTTP 401 / 403 / 404 视为致命错误，立即终止连接并通知停止退避重试
 */
export class RcpSseTransport {
  private session: rcp.Session | undefined = undefined;
  private activeRequest: rcp.Request | undefined = undefined;
  private aborted: boolean = false;
  private terminalHandled: boolean = false;
  private connectedNotified: boolean = false;
  private observedStatusCode: number = 0;

  /**
   * 发起单次 SSE 流式连接
   */
  public start(params: RcpSseTransportRequest, callbacks: RcpSseTransportCallbacks): void {
    this.abort();
    this.aborted = false;
    this.terminalHandled = false;
    this.connectedNotified = false;
    this.observedStatusCode = 0;

    // 1. 私网强白名单校验（拦截一切公网地址）
    const safeEndpoint: ParsedLanEndpoint = LanAddressGuard.assertSafeUrl(params.url);

    // 2. 组装请求头（严禁打印 authorization，避免动态索引访问）
    const headers: rcp.RequestHeaders = RcpSseTransport.buildSseHeaders(params);

    const connectMs: number = params.connectTimeoutMs ?? SSE_CONNECT_TIMEOUT_MS;
    const inactivityMs: number = params.inactivityTimeoutMs ?? SSE_INACTIVITY_TIMEOUT_MS;

    const session: rcp.Session = rcp.createSession();
    this.session = session;

    const handleStatusCode = (statusCode: number): void => {
      if (this.aborted || this.terminalHandled) {
        return;
      }
      this.observedStatusCode = statusCode;

      if (statusCode >= 200 && statusCode < 300) {
        if (!this.connectedNotified) {
          this.connectedNotified = true;
          callbacks.onConnected(statusCode);
        }
        return;
      }

      // 401 / 403 / 404 标记为致命错误，立刻终止并停止退避重试
      if (RcpSseTransport.isFatalStatusCode(statusCode)) {
        this.terminalHandled = true;
        this.closeUnderlyingSession();
        const fatalError: SseFatalError = {
          statusCode: statusCode,
          message: RcpSseTransport.describeFatalStatus(statusCode),
          isAuthError: statusCode === 401 || statusCode === 403
        };
        callbacks.onFatalError(fatalError);
        return;
      }

      // 其余非 2xx（如 500 / 502 / 503）作为可重试断连处理
      this.terminalHandled = true;
      this.closeUnderlyingSession();
      callbacks.onDisconnected(`SSE HTTP 状态异常 (${statusCode})`);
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
          }
        }
      }
    };

    const writeStream: SseChunkWriteStream = new SseChunkWriteStream(
      (chunk: ArrayBuffer): void => {
        if (this.aborted || this.terminalHandled) {
          return;
        }
        // 若收到非 2xx 响应体，丢弃不送入 SSE 解析器
        if (this.observedStatusCode !== 0 && (this.observedStatusCode < 200 || this.observedStatusCode >= 300)) {
          return;
        }
        if (!this.connectedNotified) {
          this.connectedNotified = true;
          callbacks.onConnected(200);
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

      const finalStatus: number = response.statusCode;
      if (RcpSseTransport.isFatalStatusCode(finalStatus)) {
        this.terminalHandled = true;
        this.closeUnderlyingSession();
        callbacks.onFatalError({
          statusCode: finalStatus,
          message: RcpSseTransport.describeFatalStatus(finalStatus),
          isAuthError: finalStatus === 401 || finalStatus === 403
        });
        return;
      }

      this.terminalHandled = true;
      this.closeUnderlyingSession();
      callbacks.onDisconnected(`SSE 连接已关闭 (HTTP ${finalStatus})`);
    }).catch((err: BusinessError) => {
      if (this.aborted || this.terminalHandled) {
        this.closeUnderlyingSession();
        return;
      }
      this.terminalHandled = true;
      this.closeUnderlyingSession();
      const errMsg: string = err.message ?? `RCP 网络中断 (code=${err.code})`;
      callbacks.onDisconnected(errMsg);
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
    return `服务端未找到 SSE 事件端点 (HTTP ${statusCode})，请确认 OpenCode 服务版本`;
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
