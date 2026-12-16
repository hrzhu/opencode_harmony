import { common } from '@kit.AbilityKit';
import {
  CreateSessionRequestDto,
  FileDiffDto,
  GlobalHealthDto,
  HealthCheckResult,
  IOpenCodeClient,
  MessageInfoDto,
  MessagePartDto,
  NormalizedSseEvent,
  OpenCodeEventListener,
  PermissionDecision,
  PermissionReplyRequestDto,
  PermissionRequestDto,
  PromptAsyncOptionsDto,
  PromptAsyncRequestDto,
  PromptTextPartInputDto,
  RawPermissionRequestDto,
  RawSessionMessageItemDto,
  RawSseFrame,
  SessionDto,
  SessionMessageEnvelopeDto,
  SessionStatusDto,
  SseConnectionState,
  SseFatalError,
  SseWireEnvelopeDto,
  SseWirePropertiesDto
} from 'core_model';
import { LanGuardError } from '../guard/LanAddressGuard';
import { IAuthHeaderProvider } from '../security/CredentialVault';
import { SseConnectionManager } from '../sse/SseConnectionManager';
import { OpenCodeHttpError, RcpRestClient, RestRawResponse } from './RcpRestClient';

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
  apiPrefix?: string;
  sseEndpointPath?: '/event' | '/global/event';
  restConnectTimeoutMs?: number;
  restTransferTimeoutMs?: number;
  backgroundGraceMs?: number;
}

/**
 * OpenCode 局域网客户端完整实现（PRD 第 4.1 & 4.2 节）
 *
 * - 完整对接 API-01 ~ API-10 十个核心 REST 端点
 * - 统一归一化 /event（{ type, properties }）与 /global/event（{ directory, payload }）SSE 帧
 * - 同时支持 message.part.delta 主通道与 message.part.updated 全量文本长度差分兜底通道，零重复吐字
 */
export class LanOpenCodeClient implements IOpenCodeClient {
  private readonly restClient: RcpRestClient;
  private readonly sseEndpointPath: '/event' | '/global/event';
  private readonly sseManager: SseConnectionManager;

  private activeListener: OpenCodeEventListener | undefined = undefined;
  /**
   * 记录每个 `${messageID}:${partID}` 已投递至上层的文本累计字符长度，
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
   * API-01: GET /global/health 连通性与版本探测（200 正常，401 视为在线但需鉴权）
   */
  public async checkHealth(): Promise<HealthCheckResult> {
    const startAt: number = Date.now();
    try {
      const raw: RestRawResponse = await this.restClient.requestRaw('GET', '/global/health');
      if (raw.statusCode === 200) {
        let healthDto: GlobalHealthDto | undefined = undefined;
        const trimmed: string = raw.bodyText.trim();
        if (trimmed.length > 0) {
          try {
            healthDto = JSON.parse(trimmed) as GlobalHealthDto;
          } catch {
            healthDto = undefined;
          }
        }
        return {
          reachable: true,
          requiresAuth: false,
          statusCode: 200,
          rttMs: raw.rttMs,
          health: healthDto
        };
      }

      if (raw.statusCode === 401 || raw.statusCode === 403) {
        return {
          reachable: true,
          requiresAuth: true,
          statusCode: raw.statusCode,
          rttMs: raw.rttMs
        };
      }

      return {
        reachable: false,
        requiresAuth: false,
        statusCode: raw.statusCode,
        rttMs: raw.rttMs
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
   * API-02: GET /session 拉取会话列表，按 time.updated 倒序返回
   */
  public async listSessions(): Promise<SessionDto[]> {
    const sessions: SessionDto[] = await this.restClient.getJson<SessionDto[]>('/session');
    const copy: SessionDto[] = sessions.slice();
    copy.sort((a: SessionDto, b: SessionDto): number => {
      const timeA: number = a.time !== undefined ? a.time.updated : 0;
      const timeB: number = b.time !== undefined ? b.time.updated : 0;
      return timeB - timeA;
    });
    return copy;
  }

  /**
   * API-03: POST /session 创建新会话
   */
  public async createSession(request?: CreateSessionRequestDto): Promise<SessionDto> {
    const body: CreateSessionRequestDto = request ?? {};
    return await this.restClient.postJson<SessionDto>('/session', body);
  }

  /**
   * API-04: GET /session/status 批量获取各会话 idle / busy / retry 运行态
   */
  public async getSessionStatuses(): Promise<Record<string, SessionStatusDto>> {
    return await this.restClient.getJson<Record<string, SessionStatusDto>>('/session/status');
  }

  /**
   * API-05: GET /session/:id/message 拉取会话完整历史消息与 Parts 快照，并同步流式差分水位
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
   * API-06: POST /session/:id/prompt_async 异步发送指令（返回 204，杜绝长同步超时）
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
   * API-07: POST /session/:id/abort 中断正在生成的会话任务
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
   * API-08: GET /session/:id/diff 获取会话代码变更列表（兼容 file/path、diff/patch 与 before/after）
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
   * API-09: GET /permission 拉取服务端所有待处理权限请求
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
   * API-10: POST /permission/:requestID/reply 提交权限决策（once | always | reject）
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
   * 将单帧原始 SSE 事件归一化为 0..N 条 NormalizedSseEvent（兼容 /event 与 /global/event 及双增量通道）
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
    let props: SseWirePropertiesDto | undefined = envelope.properties;
    const directory: string | undefined = envelope.directory;

    // 兼容 /global/event 包裹格式：{ directory, payload: { type, properties } }
    if (envelope.payload !== undefined && envelope.payload.type !== undefined && envelope.payload.type.length > 0) {
      rawType = envelope.payload.type;
      props = envelope.payload.properties;
    } else if (envelope.type !== undefined && envelope.type.length > 0) {
      // /event 直接格式：{ type, properties }
      rawType = envelope.type;
      props = envelope.properties;
    }

    const out: NormalizedSseEvent[] = [];

    if (rawType === 'server.connected') {
      out.push({
        kind: 'server.connected',
        rawType: rawType,
        directory: directory,
        lastEventId: frame.id
      });
      return out;
    }

    if (rawType === 'server.heartbeat') {
      out.push({
        kind: 'server.heartbeat',
        rawType: rawType,
        directory: directory,
        lastEventId: frame.id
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
          lastEventId: frame.id,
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
      const part: MessagePartDto | undefined = props?.part;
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
            lastEventId: frame.id,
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
        lastEventId: frame.id,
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
        lastEventId: frame.id,
        sessionId: props?.sessionID,
        messageId: messageId,
        partId: partId
      });
      return out;
    }

    if (rawType === 'message.updated') {
      const msgInfo: MessageInfoDto | undefined =
        props?.info !== undefined ? (props.info as MessageInfoDto) : undefined;
      out.push({
        kind: 'message.updated',
        rawType: rawType,
        directory: directory,
        lastEventId: frame.id,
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
        lastEventId: frame.id,
        sessionId: props?.sessionID,
        messageId: props?.messageID
      });
      return out;
    }

    if (rawType === 'session.created' || rawType === 'session.updated') {
      const sessionInfo: SessionDto | undefined =
        props?.info !== undefined ? (props.info as SessionDto) : undefined;
      out.push({
        kind: 'session.updated',
        rawType: rawType,
        directory: directory,
        lastEventId: frame.id,
        sessionId: sessionInfo?.id ?? props?.sessionID,
        session: sessionInfo
      });
      return out;
    }

    if (rawType === 'session.deleted') {
      const sessionInfo: SessionDto | undefined =
        props?.info !== undefined ? (props.info as SessionDto) : undefined;
      out.push({
        kind: 'session.deleted',
        rawType: rawType,
        directory: directory,
        lastEventId: frame.id,
        sessionId: sessionInfo?.id ?? props?.sessionID,
        session: sessionInfo
      });
      return out;
    }

    if (rawType === 'session.status') {
      out.push({
        kind: 'session.status',
        rawType: rawType,
        directory: directory,
        lastEventId: frame.id,
        sessionId: props?.sessionID,
        sessionStatus: props?.status
      });
      return out;
    }

    if (rawType === 'session.idle') {
      const idleStatus: SessionStatusDto = { type: 'idle' };
      out.push({
        kind: 'session.status',
        rawType: rawType,
        directory: directory,
        lastEventId: frame.id,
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
        lastEventId: frame.id,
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
        lastEventId: frame.id,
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
          lastEventId: frame.id,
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
        lastEventId: frame.id,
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
      lastEventId: frame.id,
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
      tool: props.tool,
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
