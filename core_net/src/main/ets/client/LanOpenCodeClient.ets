import { common } from '@kit.AbilityKit';
import {
  CreateSessionRequestDto,
  FileDiffDto,
  HealthCheckResult,
  IOpenCodeClient,
  MessageInfoDto,
  MessagePartDto,
  NormalizedSseEvent,
  OpenCodeEventListener,
  PermissionDecision,
  PermissionReplyRequestDto,
  PermissionRequestDto,
  PermissionToolRefDto,
  PromptAsyncOptionsDto,
  PromptAsyncRequestDto,
  PromptTextPartInputDto,
  RawPermissionRequestDto,
  RawSessionMessageItemDto,
  RawSseFrame,
  SessionDto,
  SessionListPageDto,
  SessionMessageEnvelopeDto,
  SessionRunState,
  SessionStatusDto,
  SessionTimeDto,
  SseConnectionState,
  SseDirectPayloadDto,
  SseFatalError,
  SseWireEnvelopeDto,
  SseWirePropertiesDto
} from 'core_model';
import { LanGuardError } from '../guard/LanAddressGuard';
import { IAuthHeaderProvider } from '../security/CredentialVault';
import { SseConnectionManager } from '../sse/SseConnectionManager';
import { HttpHeaderUtils } from './HttpHeaderUtils';
import { OpenCodeHttpError, RcpRestClient, RestRawResponse } from './RcpRestClient';

interface CreatedSessionWrapperDto {
  data?: SessionDto;
  session?: SessionDto;
  info?: SessionDto;
}

interface SessionWithAltIdDto {
  sessionID?: string;
}

const MAX_TRACKED_PART_WATERMARKS: number = 2048;

/**
 * LanOpenCodeClient 构造配置项
 */
export interface LanOpenCodeClientOptions {
  baseUrl: string;
  serverId?: string;
  authHeaderProvider?: IAuthHeaderProvider;
  customAuthHeaderResolver?: () => Promise<string | undefined>;
  directory?: string;
  /**
   * API 路由前缀，默认 '/api'
   */
  apiPrefix?: string;
  sseEndpointPath?: '/event' | '/global/event';
  restConnectTimeoutMs?: number;
  restTransferTimeoutMs?: number;
  backgroundGraceMs?: number;
}

/**
 * OpenCode 局域网客户端完整实现（PRD 第 4.1 & 4.2 节）
 *
 * - 默认启用 apiPrefix = '/api'，对接 /api/session、/api/event 等全部核心端点
 * - listSessions() 兼容分页包裹结构 { data, cursor } 与数组结构，会话目录兼容 location.directory ?? directory
 * - SSE 事件归一化同时兼容 { id, type, data }、{ type, properties } 与 { directory, payload } 三种载荷结构
 * - 文本增量同时支持 message.part.delta 主通道与 message.part.updated 长度差分兜底通道
 */
export class LanOpenCodeClient implements IOpenCodeClient {
  private readonly restClient: RcpRestClient;
  private readonly sseEndpointPath: '/event' | '/global/event';
  private readonly sseManager: SseConnectionManager;

  private activeListener: OpenCodeEventListener | undefined = undefined;
  /**
   * 记录每个 `${messageID}:${partID}:${field}` 已投递至上层的文本累计字符长度，
   * 用于 message.part.delta 与 message.part.updated 双通道协同去重与差分补齐。
   */
  private readonly partTextLengths: Map<string, number> = new Map<string, number>();

  constructor(options: LanOpenCodeClientOptions) {
    this.restClient = new RcpRestClient({
      baseUrl: options.baseUrl,
      serverId: options.serverId,
      authHeaderProvider: options.authHeaderProvider,
      customAuthHeaderResolver: options.customAuthHeaderResolver,
      directory: options.directory,
      apiPrefix: options.apiPrefix,
      connectTimeoutMs: options.restConnectTimeoutMs,
      transferTimeoutMs: options.restTransferTimeoutMs
    });

    this.sseEndpointPath = options.sseEndpointPath ?? '/event';

    this.sseManager = new SseConnectionManager({
      urlProvider: (): string => {
        return this.restClient.buildEndpointUrl(this.sseEndpointPath);
      },
      authHeaderProvider: (): Promise<string | undefined> => {
        return this.restClient.resolveAuthorizationHeader();
      },
      directoryProvider: (): string | undefined => {
        return this.restClient.getDirectory();
      },
      onFrame: (frame: RawSseFrame): void => {
        this.handleIncomingSseFrame(frame);
      },
      onStateChanged: (state: SseConnectionState): void => {
        if (this.activeListener?.onStateChanged !== undefined) {
          this.activeListener.onStateChanged(state);
        }
      },
      onReconcileNeeded: (): void => {
        if (this.activeListener?.onReconcileNeeded !== undefined) {
          this.activeListener.onReconcileNeeded();
        }
      },
      onFatalError: (error: SseFatalError): void => {
        if (this.activeListener?.onFatalError !== undefined) {
          this.activeListener.onFatalError(error);
        }
      },
      backgroundGraceMs: options.backgroundGraceMs
    });
  }

  public getBaseUrl(): string {
    return this.restClient.getBaseUrl();
  }

  public getApiPrefix(): string {
    return this.restClient.getApiPrefix();
  }

  public getDirectory(): string | undefined {
    return this.restClient.getDirectory();
  }

  public setDirectory(directory?: string): void {
    this.restClient.setDirectory(directory);
  }

  /**
   * 绑定进程级 ApplicationContext 自动感知前后台切换（5s 宽限期与唤醒对账）
   */
  public bindApplicationContext(appContext: common.ApplicationContext): void {
    this.sseManager.bindApplicationContext(appContext);
  }

  /**
   * API-01: GET /api/session 连通性与鉴权探测
   * - 200 且 Content-Type 包含 application/json 视为在线且鉴权通过（防 Web SPA text/html 误判）
   * - 401 / 403 视为在线但需鉴权
   */
  public async checkHealth(): Promise<HealthCheckResult> {
    const startAt: number = Date.now();
    try {
      const raw: RestRawResponse = await this.restClient.requestRaw('GET', '/session');
      if (raw.statusCode === 200) {
        if (!HttpHeaderUtils.isJsonContentType(raw.contentType)) {
          return {
            reachable: false,
            requiresAuth: false,
            statusCode: raw.statusCode,
            rttMs: raw.rttMs,
            contentType: raw.contentType
          };
        }
        return {
          reachable: true,
          requiresAuth: false,
          statusCode: 200,
          rttMs: raw.rttMs,
          contentType: raw.contentType,
          health: {
            healthy: true,
            version: 'opencode'
          }
        };
      }

      if (raw.statusCode === 401 || raw.statusCode === 403) {
        return {
          reachable: true,
          requiresAuth: true,
          statusCode: raw.statusCode,
          rttMs: raw.rttMs,
          contentType: raw.contentType
        };
      }

      return {
        reachable: false,
        requiresAuth: false,
        statusCode: raw.statusCode,
        rttMs: raw.rttMs,
        contentType: raw.contentType
      };
    } catch (err) {
      if (err instanceof LanGuardError) {
        throw err;
      }
      const elapsed: number = Math.max(0, Date.now() - startAt);
      const statusCode: number = err instanceof OpenCodeHttpError ? err.statusCode : 0;
      return {
        reachable: false,
        requiresAuth: false,
        statusCode: statusCode,
        rttMs: elapsed
      };
    }
  }

  /**
   * API-02: GET /api/session 拉取会话列表
   * 兼容分页包裹结构 { data: [...], cursor } 与直接数组结构，按 time.updated 倒序返回
   */
  public async listSessions(): Promise<SessionDto[]> {
    const rawPayload: Object = await this.restClient.getJson<Object>('/session');
    return LanOpenCodeClient.normalizeSessionCollection(rawPayload);
  }

  /**
   * 纯函数解析并归一化 /api/session 响应 JSON 文本（供单测与上层复用）
   */
  public static parseSessionListJson(jsonText: string): SessionDto[] {
    const parsed: Object = JSON.parse(jsonText) as Object;
    return LanOpenCodeClient.normalizeSessionCollection(parsed);
  }

  /**
   * 纯函数归一化会话集合：兼容 Array.isArray(raw) ? raw : raw.data，提取 location.directory ?? directory
   */
  public static normalizeSessionCollection(rawPayload: Object): SessionDto[] {
    let rawList: SessionDto[] = [];
    if (Array.isArray(rawPayload)) {
      rawList = rawPayload as SessionDto[];
    } else {
      const page: SessionListPageDto = rawPayload as SessionListPageDto;
      if (page.data !== undefined && Array.isArray(page.data)) {
        rawList = page.data;
      }
    }

    const normalized: SessionDto[] = [];
    for (let i: number = 0; i < rawList.length; i++) {
      normalized.push(LanOpenCodeClient.normalizeSessionDto(rawList[i]));
    }

    normalized.sort((a: SessionDto, b: SessionDto): number => {
      const timeA: number = a.time !== undefined ? a.time.updated : 0;
      const timeB: number = b.time !== undefined ? b.time.updated : 0;
      return timeB - timeA;
    });
    return normalized;
  }

  /**
   * API-03: POST /api/session 创建新会话
   * 兼容服务端直接返回 SessionDto 或包裹在 { data: SessionDto } / { session: SessionDto } / { info: SessionDto } 中
   */
  public async createSession(request?: CreateSessionRequestDto): Promise<SessionDto> {
    const body: CreateSessionRequestDto = request ?? {};
    const rawPayload: Object = await this.restClient.postJson<Object>('/session', body);
    return LanOpenCodeClient.unwrapCreatedSession(rawPayload);
  }

  /**
   * 纯函数解包 POST /api/session 响应（兼容裸 SessionDto、{ data: ... }、{ session: ... }、{ info: ... }）
   */
  public static unwrapCreatedSession(rawPayload: Object): SessionDto {
    const wrapped: CreatedSessionWrapperDto = rawPayload as CreatedSessionWrapperDto;
    let candidate: SessionDto = rawPayload as SessionDto;
    if (wrapped.data !== undefined && typeof wrapped.data.id === 'string' && wrapped.data.id.length > 0) {
      candidate = wrapped.data;
    } else if (wrapped.session !== undefined && typeof wrapped.session.id === 'string' && wrapped.session.id.length > 0) {
      candidate = wrapped.session;
    } else if (wrapped.info !== undefined && typeof wrapped.info.id === 'string' && wrapped.info.id.length > 0) {
      candidate = wrapped.info;
    }

    const normalized: SessionDto = LanOpenCodeClient.normalizeSessionDto(candidate);
    if (normalized.id.length === 0) {
      throw new OpenCodeHttpError(
        200,
        'POST',
        '/session',
        '新建会话响应缺少有效的 session id'
      );
    }
    return normalized;
  }

  /**
   * API-04: GET /api/session/status 批量获取各会话 idle / busy / retry 运行态
   */
  public async getSessionStatuses(): Promise<Record<string, SessionStatusDto>> {
    return await this.restClient.getJson<Record<string, SessionStatusDto>>('/session/status');
  }

  /**
   * API-05: GET /api/session/:id/message 拉取会话完整历史消息与 Parts 快照，并同步流式差分水位
   */
  public async getSessionMessages(sessionId: string): Promise<SessionMessageEnvelopeDto[]> {
    const encodedId: string = encodeURIComponent(sessionId);
    const rawItems: RawSessionMessageItemDto[] =
      await this.restClient.getJson<RawSessionMessageItemDto[]>(`/session/${encodedId}/message`);

    const normalizedList: SessionMessageEnvelopeDto[] = [];
    for (let i: number = 0; i < rawItems.length; i++) {
      const item: RawSessionMessageItemDto = rawItems[i];
      const normalized: SessionMessageEnvelopeDto | undefined = LanOpenCodeClient.normalizeMessageItem(
        item,
        sessionId
      );
      if (normalized !== undefined) {
        normalizedList.push(normalized);
        this.seedPartWatermarksFromMessage(normalized);
      }
    }
    return normalizedList;
  }

  /**
   * API-06: POST /api/session/:id/prompt_async 异步发送指令（返回 204，杜绝长同步超时）
   */
  public async promptAsync(sessionId: string, text: string, options?: PromptAsyncOptionsDto): Promise<void> {
    const encodedId: string = encodeURIComponent(sessionId);
    const textPart: PromptTextPartInputDto = {
      type: 'text',
      text: text
    };
    const payload: PromptAsyncRequestDto = {
      messageID: options?.messageID,
      model: options?.model,
      agent: options?.agent,
      noReply: options?.noReply,
      system: options?.system,
      parts: [textPart]
    };
    await this.restClient.postVoid(`/session/${encodedId}/prompt_async`, payload);
  }

  /**
   * API-07: POST /api/session/:id/abort 中断正在生成的会话任务
   */
  public async abortSession(sessionId: string): Promise<boolean> {
    const encodedId: string = encodeURIComponent(sessionId);
    const raw: RestRawResponse = await this.restClient.requestRaw('POST', `/session/${encodedId}/abort`);
    if (raw.statusCode < 200 || raw.statusCode >= 300) {
      throw new OpenCodeHttpError(
        raw.statusCode,
        'POST',
        `/session/${encodedId}/abort`,
        `中断会话任务失败 (HTTP ${raw.statusCode})`,
        raw.bodyText
      );
    }
    const trimmed: string = raw.bodyText.trim();
    if (trimmed === 'false') {
      return false;
    }
    return true;
  }

  /**
   * API-08: GET /api/session/:id/diff 获取会话代码变更列表（兼容 file/path、diff/patch 与 before/after）
   */
  public async getSessionDiff(sessionId: string): Promise<FileDiffDto[]> {
    const encodedId: string = encodeURIComponent(sessionId);
    const diffs: FileDiffDto[] = await this.restClient.getJson<FileDiffDto[]>(`/session/${encodedId}/diff`);
    const normalized: FileDiffDto[] = [];
    for (let i: number = 0; i < diffs.length; i++) {
      const item: FileDiffDto = diffs[i];
      const fileName: string = (item.file !== undefined && item.file.length > 0)
        ? item.file
        : (item.path ?? '');
      normalized.push({
        file: fileName,
        path: item.path ?? fileName,
        status: item.status,
        additions: item.additions,
        deletions: item.deletions,
        diff: item.diff,
        patch: item.patch,
        before: item.before,
        after: item.after
      });
    }
    return normalized;
  }

  /**
   * API-09: GET /api/permission 拉取服务端所有待处理权限请求
   */
  public async listPendingPermissions(): Promise<PermissionRequestDto[]> {
    const rawList: RawPermissionRequestDto[] = await this.restClient.getJson<RawPermissionRequestDto[]>('/permission');
    const result: PermissionRequestDto[] = [];
    for (let i: number = 0; i < rawList.length; i++) {
      const norm: PermissionRequestDto | undefined = LanOpenCodeClient.normalizePermissionDto(rawList[i]);
      if (norm !== undefined) {
        result.push(norm);
      }
    }
    return result;
  }

  /**
   * API-10: POST /api/permission/:requestID/reply 提交权限决策（once | always | reject）
   */
  public async replyPermission(requestId: string, reply: PermissionDecision, message?: string): Promise<void> {
    const encodedId: string = encodeURIComponent(requestId);
    const payload: PermissionReplyRequestDto = {
      reply: reply,
      message: message
    };
    await this.restClient.postVoid(`/permission/${encodedId}/reply`, payload);
  }

  public connectSse(listener: OpenCodeEventListener): void {
    this.activeListener = listener;
    this.sseManager.connect();
  }

  public disconnectSse(): void {
    this.sseManager.disconnect();
    this.activeListener = undefined;
    this.partTextLengths.clear();
  }

  public getSseState(): SseConnectionState {
    return this.sseManager.getState();
  }

  public notifyAppForeground(): void {
    this.sseManager.onAppForeground();
  }

  public notifyAppBackground(): void {
    this.sseManager.onAppBackground();
  }

  public dispose(): void {
    this.sseManager.dispose();
    this.restClient.close();
    this.activeListener = undefined;
    this.partTextLengths.clear();
  }

  /**
   * 将单帧原始 SSE 事件归一化为 0..N 条 NormalizedSseEvent
   * 载荷字段按优先级兼容：raw.data ?? raw.properties ?? raw.payload（同时支持 /global/event 嵌套 payload）
   */
  public normalizeSseFrame(frame: RawSseFrame): NormalizedSseEvent[] {
    const trimmedData: string = frame.data.trim();
    if (trimmedData.length === 0) {
      return [];
    }

    let envelope: SseWireEnvelopeDto;
    try {
      envelope = JSON.parse(trimmedData) as SseWireEnvelopeDto;
    } catch {
      return [];
    }

    let rawType: string = frame.event;
    let props: SseWirePropertiesDto | undefined = undefined;
    const directory: string | undefined = envelope.directory;
    let effectiveEventId: string | undefined = frame.id ?? envelope.id;

    // 情况 A: 顶层未给 type，由 /global/event 的 payload 嵌套包裹 { directory, payload: { type, data | properties } }
    if (
      (envelope.type === undefined || envelope.type.length === 0) &&
      envelope.payload !== undefined &&
      envelope.payload.type !== undefined &&
      envelope.payload.type.length > 0
    ) {
      rawType = envelope.payload.type;
      props = LanOpenCodeClient.unwrapNestedPayloadProps(envelope.payload);
      if (effectiveEventId === undefined) {
        effectiveEventId = envelope.payload.id;
      }
    } else {
      // 情况 B: 顶层含 type（如实测 /api/event: { id, type, data } 或 { type, properties } 或 { type, payload }）
      if (envelope.type !== undefined && envelope.type.length > 0) {
        rawType = envelope.type;
      }
      if (envelope.data !== undefined) {
        props = envelope.data;
      } else if (envelope.properties !== undefined) {
        props = envelope.properties;
      } else if (envelope.payload !== undefined) {
        props = LanOpenCodeClient.unwrapNestedPayloadProps(envelope.payload);
      }
    }

    const out: NormalizedSseEvent[] = [];

    if (rawType === 'server.connected') {
      out.push({
        kind: 'server.connected',
        rawType: rawType,
        directory: directory,
        lastEventId: effectiveEventId
      });
      return out;
    }

    if (rawType === 'server.heartbeat') {
      out.push({
        kind: 'server.heartbeat',
        rawType: rawType,
        directory: directory,
        lastEventId: effectiveEventId
      });
      return out;
    }

    // 主通道：message.part.delta
    if (rawType === 'message.part.delta') {
      const sessionId: string | undefined = props?.sessionID;
      const messageId: string | undefined = props?.messageID;
      const partId: string | undefined = props?.partID;
      const deltaText: string = props?.delta ?? '';
      const fieldName: string = props?.field ?? 'text';

      if (messageId !== undefined && partId !== undefined && deltaText.length > 0) {
        if (fieldName === 'text' || fieldName === 'reasoning') {
          const key: string = LanOpenCodeClient.buildPartKey(messageId, partId, fieldName);
          const prevLen: number = this.partTextLengths.get(key) ?? 0;
          this.recordPartWatermark(key, prevLen + deltaText.length);
        }
        out.push({
          kind: 'message.text.delta',
          rawType: rawType,
          directory: directory,
          lastEventId: effectiveEventId,
          sessionId: sessionId,
          messageId: messageId,
          partId: partId,
          field: fieldName,
          deltaText: deltaText,
          deltaSource: 'delta'
        });
      }
      return out;
    }

    // 兜底差分通道 + Part 状态更新：message.part.updated
    if (rawType === 'message.part.updated') {
      const part: MessagePartDto | undefined = LanOpenCodeClient.extractMessagePartFromProps(props);
      if (part === undefined) {
        return out;
      }

      if ((part.type === 'text' || part.type === 'reasoning') && part.text !== undefined) {
        const fieldName: string = 'text';
        const key: string = LanOpenCodeClient.buildPartKey(part.messageID, part.id, fieldName);
        const prevLen: number = this.partTextLengths.get(key) ?? 0;
        const fullText: string = part.text;

        if (fullText.length > prevLen) {
          const fallbackDelta: string = fullText.slice(prevLen);
          this.recordPartWatermark(key, fullText.length);
          out.push({
            kind: 'message.text.delta',
            rawType: rawType,
            directory: directory,
            lastEventId: effectiveEventId,
            sessionId: part.sessionID,
            messageId: part.messageID,
            partId: part.id,
            field: fieldName,
            deltaText: fallbackDelta,
            deltaSource: 'updated_diff'
          });
        }
      }

      out.push({
        kind: 'message.part.updated',
        rawType: rawType,
        directory: directory,
        lastEventId: effectiveEventId,
        sessionId: part.sessionID,
        messageId: part.messageID,
        partId: part.id,
        part: part
      });
      return out;
    }

    if (rawType === 'message.part.removed') {
      const messageId: string | undefined = props?.messageID;
      const partId: string | undefined = props?.partID;
      if (messageId !== undefined && partId !== undefined) {
        this.partTextLengths.delete(LanOpenCodeClient.buildPartKey(messageId, partId, 'text'));
        this.partTextLengths.delete(LanOpenCodeClient.buildPartKey(messageId, partId, 'reasoning'));
      }
      out.push({
        kind: 'message.part.removed',
        rawType: rawType,
        directory: directory,
        lastEventId: effectiveEventId,
        sessionId: props?.sessionID,
        messageId: messageId,
        partId: partId
      });
      return out;
    }

    if (rawType === 'message.updated') {
      const msgInfo: MessageInfoDto | undefined = LanOpenCodeClient.extractMessageInfoFromProps(props);
      out.push({
        kind: 'message.updated',
        rawType: rawType,
        directory: directory,
        lastEventId: effectiveEventId,
        sessionId: msgInfo?.sessionID ?? props?.sessionID,
        messageId: msgInfo?.id ?? props?.messageID,
        messageInfo: msgInfo
      });
      return out;
    }

    if (rawType === 'message.removed') {
      out.push({
        kind: 'message.removed',
        rawType: rawType,
        directory: directory,
        lastEventId: effectiveEventId,
        sessionId: props?.sessionID,
        messageId: props?.messageID
      });
      return out;
    }

    if (rawType === 'session.created' || rawType === 'session.updated') {
      const sessionInfo: SessionDto | undefined = LanOpenCodeClient.extractSessionFromProps(props);
      out.push({
        kind: 'session.updated',
        rawType: rawType,
        directory: directory,
        lastEventId: effectiveEventId,
        sessionId: sessionInfo?.id ?? props?.sessionID,
        session: sessionInfo
      });
      return out;
    }

    if (rawType === 'session.deleted') {
      const sessionInfo: SessionDto | undefined = LanOpenCodeClient.extractSessionFromProps(props);
      out.push({
        kind: 'session.deleted',
        rawType: rawType,
        directory: directory,
        lastEventId: effectiveEventId,
        sessionId: sessionInfo?.id ?? props?.sessionID,
        session: sessionInfo
      });
      return out;
    }

    if (rawType === 'session.status') {
      let statusDto: SessionStatusDto | undefined = props?.status;
      if (
        statusDto === undefined &&
        (props?.type === 'idle' || props?.type === 'busy' || props?.type === 'retry')
      ) {
        statusDto = { type: props.type as SessionRunState };
      }
      out.push({
        kind: 'session.status',
        rawType: rawType,
        directory: directory,
        lastEventId: effectiveEventId,
        sessionId: props?.sessionID,
        sessionStatus: statusDto
      });
      return out;
    }

    if (rawType === 'session.idle') {
      const idleStatus: SessionStatusDto = { type: 'idle' };
      out.push({
        kind: 'session.status',
        rawType: rawType,
        directory: directory,
        lastEventId: effectiveEventId,
        sessionId: props?.sessionID,
        sessionStatus: idleStatus
      });
      return out;
    }

    if (rawType === 'session.diff') {
      out.push({
        kind: 'session.diff',
        rawType: rawType,
        directory: directory,
        lastEventId: effectiveEventId,
        sessionId: props?.sessionID,
        diffs: props?.diff
      });
      return out;
    }

    if (rawType === 'session.error') {
      out.push({
        kind: 'session.error',
        rawType: rawType,
        directory: directory,
        lastEventId: effectiveEventId,
        sessionId: props?.sessionID,
        error: props?.error
      });
      return out;
    }

    if (rawType === 'permission.asked' || rawType === 'permission.updated') {
      const rawPermSource: RawPermissionRequestDto | undefined = LanOpenCodeClient.extractRawPermissionFromProps(props);
      const permDto: PermissionRequestDto | undefined =
        rawPermSource !== undefined ? LanOpenCodeClient.normalizePermissionDto(rawPermSource) : undefined;
      if (permDto !== undefined) {
        out.push({
          kind: 'permission.asked',
          rawType: rawType,
          directory: directory,
          lastEventId: effectiveEventId,
          sessionId: permDto.sessionID,
          permissionRequest: permDto,
          permissionRequestId: permDto.id
        });
      }
      return out;
    }

    if (rawType === 'permission.replied') {
      const reqId: string | undefined = props?.requestID ?? props?.permissionID ?? props?.id;
      out.push({
        kind: 'permission.replied',
        rawType: rawType,
        directory: directory,
        lastEventId: effectiveEventId,
        sessionId: props?.sessionID,
        permissionRequestId: reqId,
        permissionReply: props?.reply
      });
      return out;
    }

    out.push({
      kind: 'raw.unknown',
      rawType: rawType,
      directory: directory,
      lastEventId: effectiveEventId,
      sessionId: props?.sessionID
    });
    return out;
  }

  private handleIncomingSseFrame(frame: RawSseFrame): void {
    if (this.activeListener === undefined) {
      return;
    }
    const events: NormalizedSseEvent[] = this.normalizeSseFrame(frame);
    for (let i: number = 0; i < events.length; i++) {
      this.activeListener.onEvent(events[i]);
    }
  }

  private seedPartWatermarksFromMessage(envelope: SessionMessageEnvelopeDto): void {
    for (let i: number = 0; i < envelope.parts.length; i++) {
      const part: MessagePartDto = envelope.parts[i];
      if ((part.type === 'text' || part.type === 'reasoning') && part.text !== undefined) {
        const key: string = LanOpenCodeClient.buildPartKey(part.messageID, part.id, 'text');
        const currentLen: number = this.partTextLengths.get(key) ?? 0;
        if (part.text.length > currentLen) {
          this.recordPartWatermark(key, part.text.length);
        }
      }
    }
  }

  private recordPartWatermark(key: string, length: number): void {
    if (!this.partTextLengths.has(key) && this.partTextLengths.size >= MAX_TRACKED_PART_WATERMARKS) {
      const oldestKey: IteratorResult<string> = this.partTextLengths.keys().next();
      if (!oldestKey.done && oldestKey.value !== undefined) {
        this.partTextLengths.delete(oldestKey.value);
      }
    }
    this.partTextLengths.set(key, length);
  }

  private static unwrapNestedPayloadProps(payload: SseDirectPayloadDto): SseWirePropertiesDto {
    if (payload.data !== undefined) {
      return payload.data;
    }
    if (payload.properties !== undefined) {
      return payload.properties;
    }
    return payload;
  }

  private static normalizeSessionDto(raw: SessionDto): SessionDto {
    const rawWithSessionId: SessionWithAltIdDto = raw as Object as SessionWithAltIdDto;
    const resolvedId: string =
      (typeof raw.id === 'string' && raw.id.trim().length > 0)
        ? raw.id.trim()
        : (typeof rawWithSessionId.sessionID === 'string' ? rawWithSessionId.sessionID.trim() : '');
    const resolvedDir: string = raw.location?.directory ?? raw.directory ?? '';
    const safeTime: SessionTimeDto = raw.time ?? { created: 0, updated: 0 };
    const safeTitle: string = typeof raw.title === 'string' ? raw.title : '';
    return {
      id: resolvedId,
      projectID: raw.projectID,
      directory: resolvedDir,
      location: raw.location,
      parentID: raw.parentID,
      title: safeTitle,
      version: raw.version,
      time: safeTime,
      summary: raw.summary,
      share: raw.share,
      revert: raw.revert
    };
  }

  private static extractSessionFromProps(props?: SseWirePropertiesDto): SessionDto | undefined {
    if (props === undefined) {
      return undefined;
    }
    if (props.info !== undefined) {
      return LanOpenCodeClient.normalizeSessionDto(props.info as SessionDto);
    }
    if (props.id !== undefined) {
      return LanOpenCodeClient.normalizeSessionDto(props as Object as SessionDto);
    }
    return undefined;
  }

  private static extractMessageInfoFromProps(props?: SseWirePropertiesDto): MessageInfoDto | undefined {
    if (props === undefined) {
      return undefined;
    }
    if (props.info !== undefined) {
      return props.info as MessageInfoDto;
    }
    if (props.id !== undefined && props.role !== undefined && props.sessionID !== undefined) {
      return {
        id: props.id,
        sessionID: props.sessionID,
        role: props.role,
        error: props.error
      };
    }
    return undefined;
  }

  private static extractMessagePartFromProps(props?: SseWirePropertiesDto): MessagePartDto | undefined {
    if (props === undefined) {
      return undefined;
    }
    if (props.part !== undefined) {
      return props.part;
    }
    if (
      props.id !== undefined &&
      props.sessionID !== undefined &&
      props.messageID !== undefined &&
      props.type !== undefined
    ) {
      return {
        id: props.id,
        sessionID: props.sessionID,
        messageID: props.messageID,
        type: props.type,
        text: props.text,
        tool: typeof props.tool === 'string' ? props.tool : undefined,
        callID: props.callID,
        state: props.state
      };
    }
    return undefined;
  }

  private static buildPartKey(messageId: string, partId: string, field: string): string {
    return `${messageId}:${partId}:${field}`;
  }

  private static normalizeMessageItem(
    raw: RawSessionMessageItemDto,
    fallbackSessionId: string
  ): SessionMessageEnvelopeDto | undefined {
    const parts: MessagePartDto[] = raw.parts ?? [];
    if (raw.info !== undefined) {
      return {
        info: raw.info,
        parts: parts
      };
    }
    if (raw.id !== undefined && raw.role !== undefined) {
      const synthesizedInfo: MessageInfoDto = {
        id: raw.id,
        sessionID: raw.sessionID ?? fallbackSessionId,
        role: raw.role,
        time: raw.time,
        parentID: raw.parentID,
        modelID: raw.modelID,
        providerID: raw.providerID,
        agent: raw.agent,
        error: raw.error
      };
      return {
        info: synthesizedInfo,
        parts: parts
      };
    }
    return undefined;
  }

  private static extractRawPermissionFromProps(props?: SseWirePropertiesDto): RawPermissionRequestDto | undefined {
    if (props === undefined) {
      return undefined;
    }
    if (props.info !== undefined) {
      return props.info as RawPermissionRequestDto;
    }
    let toolRef: PermissionToolRefDto | undefined = props.toolRef;
    if (toolRef === undefined && props.tool !== undefined && typeof props.tool === 'object') {
      toolRef = props.tool as PermissionToolRefDto;
    }
    return {
      id: props.id,
      requestID: props.requestID,
      sessionID: props.sessionID,
      permission: props.permission,
      type: props.type,
      title: props.title,
      patterns: props.patterns,
      pattern: props.pattern,
      metadata: props.metadata,
      always: props.always,
      tool: toolRef,
      time: props.time
    };
  }

  private static normalizePermissionDto(raw: RawPermissionRequestDto): PermissionRequestDto | undefined {
    const id: string | undefined = raw.id ?? raw.requestID;
    const sessionId: string | undefined = raw.sessionID;
    if (id === undefined || id.length === 0 || sessionId === undefined || sessionId.length === 0) {
      return undefined;
    }
    const permissionName: string =
      (raw.permission !== undefined && raw.permission.length > 0)
        ? raw.permission
        : ((raw.type !== undefined && raw.type.length > 0) ? raw.type : 'unknown');

    let patterns: string[] = [];
    if (raw.patterns !== undefined) {
      patterns = raw.patterns.slice();
    } else if (raw.pattern !== undefined && raw.pattern.length > 0) {
      patterns = [raw.pattern];
    }

    return {
      id: id,
      sessionID: sessionId,
      permission: permissionName,
      type: raw.type,
      title: raw.title,
      patterns: patterns,
      metadata: raw.metadata,
      always: raw.always,
      tool: raw.tool,
      time: raw.time
    };
  }
}
