import { rcp } from '@kit.RemoteCommunicationKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { LanAddressGuard, ParsedLanEndpoint } from '../guard/LanAddressGuard';
import { IAuthHeaderProvider } from '../security/CredentialVault';
import { HttpHeaderUtils } from './HttpHeaderUtils';

const LOG_DOMAIN: number = 0x0005;
const LOG_TAG: string = 'RcpRestClient';
const DEFAULT_REST_CONNECT_MS: number = 8000;
const DEFAULT_REST_TRANSFER_MS: number = 20000;
const MAX_ERROR_SNIPPET_LENGTH: number = 512;

/**
 * RcpRestClient 初始化选项
 */
export interface RcpRestClientOptions {
  baseUrl: string;
  serverId?: string;
  authHeaderProvider?: IAuthHeaderProvider;
  customAuthHeaderResolver?: () => Promise<string | undefined>;
  directory?: string;
  /**
   * API 路由前缀，默认 '/api'（传 '' 可显式关闭前缀）
   */
  apiPrefix?: string;
  connectTimeoutMs?: number;
  transferTimeoutMs?: number;
}

/**
 * 单次 REST 调用附加选项
 */
export interface RestCallOptions {
  connectTimeoutMs?: number;
  transferTimeoutMs?: number;
}

/**
 * RcpRestClient 原始响应结果
 */
export interface RestRawResponse {
  statusCode: number;
  contentType: string;
  bodyText: string;
  rttMs: number;
}

/**
 * OpenCode REST HTTP 状态或传输异常（严禁包含任何鉴权凭据）
 */
export class OpenCodeHttpError extends Error {
  public readonly statusCode: number;
  public readonly method: string;
  public readonly path: string;
  public readonly responseBody: string;
  public readonly networkCode?: number;

  constructor(
    statusCode: number,
    method: string,
    path: string,
    message: string,
    responseBody: string = '',
    networkCode?: number
  ) {
    super(message);
    this.name = 'OpenCodeHttpError';
    this.statusCode = statusCode;
    this.method = method;
    this.path = path;
    this.responseBody = responseBody;
    this.networkCode = networkCode;
  }

  public isAuthFailure(): boolean {
    return this.statusCode === 401 || this.statusCode === 403;
  }
}

/**
 * 基于 @kit.RemoteCommunicationKit 的纯局域网 REST 客户端（PRD 第 4.1 节）
 *
 * - 所有请求出口强制执行 LanAddressGuard.assertSafeUrl 私网白名单校验，关闭自动重定向防止公网逃逸
 * - 按需自动注入 Authorization 头与可选工作区头 x-opencode-directory
 * - 默认启用 apiPrefix = '/api'（避免无前缀请求命中 Web SPA text/html），同时保留可配置能力
 */
export class RcpRestClient {
  private readonly baseUrl: string;
  private readonly serverId?: string;
  private readonly authHeaderProvider?: IAuthHeaderProvider;
  private readonly customAuthHeaderResolver?: () => Promise<string | undefined>;
  private readonly apiPrefix: string;
  private readonly defaultConnectMs: number;
  private readonly defaultTransferMs: number;

  private directory?: string;
  private session: rcp.Session | undefined = undefined;
  private closed: boolean = false;

  constructor(options: RcpRestClientOptions) {
    this.baseUrl = LanAddressGuard.normalizeBaseUrl(options.baseUrl);
    this.serverId = options.serverId;
    this.authHeaderProvider = options.authHeaderProvider;
    this.customAuthHeaderResolver = options.customAuthHeaderResolver;
    this.directory = RcpRestClient.normalizeOptionalDirectory(options.directory);
    this.apiPrefix = HttpHeaderUtils.resolveApiPrefix(options.apiPrefix);
    this.defaultConnectMs = options.connectTimeoutMs ?? DEFAULT_REST_CONNECT_MS;
    this.defaultTransferMs = options.transferTimeoutMs ?? DEFAULT_REST_TRANSFER_MS;
  }

  public getBaseUrl(): string {
    return this.baseUrl;
  }

  public getApiPrefix(): string {
    return this.apiPrefix;
  }

  public getDirectory(): string | undefined {
    return this.directory;
  }

  public setDirectory(directory?: string): void {
    this.directory = RcpRestClient.normalizeOptionalDirectory(directory);
  }

  /**
   * 组装带 apiPrefix 并通过私网白名单校验的完整端点 URL
   */
  public buildEndpointUrl(path: string): string {
    const cleanPath: string = path.startsWith('/') ? path : `/${path}`;
    const fullUrl: string = `${this.baseUrl}${this.apiPrefix}${cleanPath}`;
    const safeEndpoint: ParsedLanEndpoint = LanAddressGuard.assertSafeUrl(fullUrl);
    return safeEndpoint.normalizedFullUrl;
  }

  /**
   * 解析当前应当注入的 Authorization 头（严禁记录日志）
   */
  public async resolveAuthorizationHeader(): Promise<string | undefined> {
    if (this.customAuthHeaderResolver !== undefined) {
      return await this.customAuthHeaderResolver();
    }
    if (this.authHeaderProvider !== undefined && this.serverId !== undefined && this.serverId.length > 0) {
      return await this.authHeaderProvider.buildAuthHeader(this.serverId);
    }
    return undefined;
  }

  /**
   * 执行底层 HTTP 请求并返回原始状态码、Content-Type、UTF-8 文本与耗时
   */
  public async requestRaw(
    method: rcp.HttpMethod,
    path: string,
    jsonBody?: Object,
    callOptions?: RestCallOptions
  ): Promise<RestRawResponse> {
    if (this.closed) {
      throw new OpenCodeHttpError(0, method, path, 'RcpRestClient 已关闭');
    }

    const fullUrl: string = this.buildEndpointUrl(path);
    const authHeader: string | undefined = await this.resolveAuthorizationHeader();
    let serializedBody: string | undefined = undefined;
    if (jsonBody !== undefined) {
      serializedBody = JSON.stringify(jsonBody);
    }
    const headers: rcp.RequestHeaders = RcpRestClient.buildRestHeaders(
      authHeader,
      this.directory,
      serializedBody !== undefined
    );

    const reqConfig: rcp.Configuration = {
      transfer: {
        autoRedirect: false,
        timeout: {
          connectMs: callOptions?.connectTimeoutMs ?? this.defaultConnectMs,
          transferMs: callOptions?.transferTimeoutMs ?? this.defaultTransferMs
        }
      }
    };

    const request: rcp.Request = new rcp.Request(
      fullUrl,
      method,
      headers,
      serializedBody,
      undefined,
      undefined,
      reqConfig
    );

    const activeSession: rcp.Session = this.ensureSession();
    const startAt: number = Date.now();
    try {
      const response: rcp.Response = await activeSession.fetch(request);
      const rttMs: number = Math.max(0, Date.now() - startAt);
      const contentType: string = HttpHeaderUtils.extractContentType(response.headers);
      const text: string = response.toString() ?? '';
      return {
        statusCode: response.statusCode,
        contentType: contentType,
        bodyText: text,
        rttMs: rttMs
      };
    } catch (err) {
      const bizErr: BusinessError = err as BusinessError;
      throw new OpenCodeHttpError(
        0,
        method,
        path,
        `局域网请求失败 (${method} ${path}): ${bizErr.message ?? '网络不可达'}`,
        '',
        bizErr.code
      );
    }
  }

  /**
   * 发送 GET 请求并反序列化 JSON 响应体（同时校验非 HTML 响应）
   */
  public async getJson<T>(path: string, callOptions?: RestCallOptions): Promise<T> {
    const raw: RestRawResponse = await this.requestRaw('GET', path, undefined, callOptions);
    this.assertSuccessStatus('GET', path, raw);
    return this.parseJsonPayload<T>('GET', path, raw);
  }

  /**
   * 发送 POST 请求并反序列化 JSON 响应体
   */
  public async postJson<T>(path: string, body?: Object, callOptions?: RestCallOptions): Promise<T> {
    const raw: RestRawResponse = await this.requestRaw('POST', path, body, callOptions);
    this.assertSuccessStatus('POST', path, raw);
    return this.parseJsonPayload<T>('POST', path, raw);
  }

  /**
   * 发送期望 204 / 200 空响应或布尔结果的 POST 请求（例如 prompt_async / permission reply）
   */
  public async postVoid(path: string, body?: Object, callOptions?: RestCallOptions): Promise<void> {
    const raw: RestRawResponse = await this.requestRaw('POST', path, body, callOptions);
    this.assertSuccessStatus('POST', path, raw);
  }

  /**
   * 关闭底层 RCP Session 并释放资源
   */
  public close(): void {
    this.closed = true;
    if (this.session !== undefined) {
      try {
        this.session.cancel();
      } catch {
        // 忽略取消异常
      }
      try {
        this.session.close();
      } catch {
        // 忽略关闭异常
      }
      this.session = undefined;
    }
  }

  private ensureSession(): rcp.Session {
    if (this.session === undefined) {
      try {
        this.session = rcp.createSession();
      } catch (err) {
        const bizErr: BusinessError = err as BusinessError;
        hilog.error(LOG_DOMAIN, LOG_TAG, 'Failed to create RCP REST session, code=%{public}d', bizErr.code ?? -1);
        throw new OpenCodeHttpError(
          0,
          'SESSION',
          '/',
          `创建 RCP 网络会话失败 (code=${bizErr.code ?? -1})`,
          '',
          bizErr.code
        );
      }
    }
    return this.session;
  }

  private assertSuccessStatus(method: string, path: string, raw: RestRawResponse): void {
    if (raw.statusCode >= 200 && raw.statusCode < 300) {
      return;
    }
    const snippet: string = raw.bodyText.length > MAX_ERROR_SNIPPET_LENGTH
      ? raw.bodyText.slice(0, MAX_ERROR_SNIPPET_LENGTH)
      : raw.bodyText;
    throw new OpenCodeHttpError(
      raw.statusCode,
      method,
      path,
      `服务端响应错误 HTTP ${raw.statusCode} (${method} ${path})`,
      snippet
    );
  }

  private parseJsonPayload<T>(method: string, path: string, raw: RestRawResponse): T {
    if (HttpHeaderUtils.isHtmlContentType(raw.contentType)) {
      throw new OpenCodeHttpError(
        raw.statusCode,
        method,
        path,
        `服务端返回了 Web SPA HTML 页面而非 JSON (${method} ${path}, Content-Type=${raw.contentType})，请检查 /api 前缀`
      );
    }

    const trimmed: string = raw.bodyText.trim();
    if (trimmed.length === 0) {
      throw new OpenCodeHttpError(
        raw.statusCode,
        method,
        path,
        `服务端返回了空的 JSON 响应体 (${method} ${path})`
      );
    }
    try {
      return JSON.parse(trimmed) as T;
    } catch {
      const snippet: string = trimmed.length > MAX_ERROR_SNIPPET_LENGTH
        ? trimmed.slice(0, MAX_ERROR_SNIPPET_LENGTH)
        : trimmed;
      throw new OpenCodeHttpError(
        raw.statusCode,
        method,
        path,
        `服务端 JSON 反序列化失败 (${method} ${path})`,
        snippet
      );
    }
  }

  private static buildRestHeaders(
    authHeader: string | undefined,
    directory: string | undefined,
    hasJsonBody: boolean
  ): rcp.RequestHeaders {
    const hasDir: boolean = directory !== undefined && directory.length > 0;
    let headers: rcp.RequestHeaders;

    if (hasDir && hasJsonBody) {
      headers = {
        'accept': 'application/json',
        'content-type': 'application/json',
        'x-opencode-directory': directory
      };
    } else if (hasDir) {
      headers = {
        'accept': 'application/json',
        'x-opencode-directory': directory
      };
    } else if (hasJsonBody) {
      headers = {
        'accept': 'application/json',
        'content-type': 'application/json'
      };
    } else {
      headers = {
        'accept': 'application/json'
      };
    }

    if (authHeader !== undefined && authHeader.length > 0) {
      headers.authorization = authHeader;
    }
    return headers;
  }

  private static normalizeOptionalDirectory(directory?: string): string | undefined {
    if (directory === undefined) {
      return undefined;
    }
    const trimmed: string = directory.trim();
    return trimmed.length > 0 ? trimmed : undefined;
  }
}
