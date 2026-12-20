import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import {
  CreateSessionRequestDto,
  FileDiffDto,
  FormFieldDto,
  FormFieldOptionDto,
  FormReplyRequestDto,
  FormRequestDto,
  HealthCheckResult,
  IOpenCodeClient,
  MessageErrorDto,
  MessageInfoDto,
  MessagePartDto,
  MessageRole,
  ModelInfoDto,
  ModelLimitDto,
  ModelListResponseDto,
  NormalizedSseEvent,
  OpenCodeEventListener,
  PermissionDecision,
  PermissionReplyRequestDto,
  PermissionRequestDto,
  PermissionToolRefDto,
  PromptAsyncOptionsDto,
  PromptAsyncRequestDto,
  PromptTextPartInputDto,
  PromptV2RequestDto,
  RawAssistantContentItemDto,
  RawFormFieldDto,
  RawFormRequestDto,
  RawModelInfoDto,
  RawPermissionRequestDto,
  RawSessionMessageItemDto,
  RawSseFrame,
  SelectSessionModelRequestDto,
  SessionCursorDto,
  SessionDto,
  SessionInterruptRequestDto,
  SessionListPageDto,
  SessionMessageEnvelopeDto,
  SessionMessageListPageDto,
  SessionMessagesResultDto,
  SessionRunState,
  SessionStatusDto,
  SessionTimeDto,
  SseConnectionState,
  SseDirectPayloadDto,
  SseFatalError,
  SseStepModelDto,
  SseWireEnvelopeDto,
  SseWirePropertiesDto,
  ToolFileSummaryDto,
  ToolLifecyclePhase,
  ToolMetadataDto,
  ToolOutputContentDto,
  ToolRunStatus,
  ToolStateDto
} from 'core_model';
import { LanGuardError } from '../guard/LanAddressGuard';
import { IAuthHeaderProvider } from '../security/CredentialVault';
import { SseConnectionManager } from '../sse/SseConnectionManager';
import { HttpHeaderUtils } from './HttpHeaderUtils';
import { OpenCodeHttpError, RcpRestClient, RestRawResponse } from './RcpRestClient';

const LOG_DOMAIN: number = 0x0001;
const LOG_TAG: string = 'LanOpenCodeClient';

interface FileDiffListWrapperDto {
  data?: FileDiffDto[];
  diffs?: FileDiffDto[];
  files?: FileDiffDto[];
}

interface CreatedSessionWrapperDto {
  data?: SessionDto;
  session?: SessionDto;
  info?: SessionDto;
}

interface SessionWithAltIdDto {
  sessionID?: string;
}

interface RawOptionObjectDto {
  label?: string;
  title?: string;
  value?: string;
  id?: string;
  description?: string;
}

interface RawVariantObjectDto {
  id?: string;
  name?: string;
  value?: string;
}

interface ExtractedModelIdentity {
  modelId?: string;
  providerId?: string;
  modelName?: string;
  displayLabel?: string;
}

interface IndexedRawMessageItem {
  item: RawSessionMessageItemDto;
  createdAt: number;
  orderIndex: number;
}

interface ToolCallTrackContext {
  sessionId: string;
  messageId: string;
  toolName: string;
}

const MAX_TRACKED_PART_WATERMARKS: number = 2048;
const MAX_TRACKED_TOOL_CONTEXTS: number = 512;
const MAX_TRACKED_ORDINALS: number = 512;

const SILENT_EXACT_SSE_EVENTS: string[] = [
  'project.updated',
  'shell.created',
  'shell.exited',
  'experimental.job.updated',
  'session.usage.updated',
  'session.viewed',
  'session.instructions.updated',
  'session.inbox.delivered',
  'session.step.first-token',
  'session.step.streamed',
  'session.tool.input.ended'
];

const SILENT_PREFIX_SSE_EVENTS: string[] = [
  'agent',
  'skill',
  'model',
  'provider',
  'command',
  'artifact',
  'plugin',
  'websearch',
  'reference',
  'models-dev'
];

/**
 * 可选底层 REST 请求覆盖回调（主要用于 Hypium 单元测试模拟服务端响应与 404 回退）
 */
export type RestRequestOverride = (
  method: string,
  path: string,
  jsonBody?: Object
) => Promise<RestRawResponse>;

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
  /**
   * 仅用于测试注入的 REST 传输桩（生产环境不传入，默认直连 RcpRestClient）
   */
  restRequestOverride?: RestRequestOverride;
}

/**
 * OpenCode 局域网客户端完整实现（PRD 第 4.1 & 4.2 节 + OpenCode v2 实测协议完整对齐）
 *
 * - 默认启用 apiPrefix = '/api'，对接 /api/session、/api/event 等全部核心端点
 * - 历史消息 GET /api/session/:id/message 兼容分页包裹 { data, cursor } 与倒序重排，支持 v2 扁平 user/assistant/idle 与旧版 { info, parts }
 * - 发送消息优先 POST /api/session/:id/prompt（404 回退 /prompt_async）；中断优先 POST /api/session/:id/interrupt?resume=true（404 回退 /abort）
 * - 支持 v2 交互表单回复 POST /api/session/:sessionID/form/:formID/reply 与旧版权限回复兼容
 * - 对 v2 废弃接口 GET /api/session/status (400) 与 GET /api/permission (404) 优雅静默降级
 * - SSE 完整归一化 v2 全量事件，使用独立键 `${assistantMessageID}:reasoning|text:${ordinal}` 严防 reasoning.ended 晚到串块
 */
export class LanOpenCodeClient implements IOpenCodeClient {
  private readonly restClient: RcpRestClient;
  private readonly sseEndpointPath: '/event' | '/global/event';
  private readonly sseManager: SseConnectionManager;
  private readonly restRequestOverride?: RestRequestOverride;

  private activeListener: OpenCodeEventListener | undefined = undefined;
  private clientMessageSeq: number = 0;

  /**
   * 记录每个 `${messageID}:${partID}:${field}` 已投递至上层的文本累计字符长度，
   * 用于旧版 message.part.delta 与 message.part.updated 双通道协同去重与差分补齐。
   */
  private readonly partTextLengths: Map<string, number> = new Map<string, number>();

  /**
   * v2 思考与正文独立序号跟踪表（当服务端未显式提供 ordinal 时按通道独立分配，严防 reasoning.ended 晚到覆盖正文）
   */
  private readonly activeReasoningOrdinals: Map<string, number> = new Map<string, number>();
  private readonly nextReasoningOrdinals: Map<string, number> = new Map<string, number>();
  private readonly activeTextOrdinals: Map<string, number> = new Map<string, number>();
  private readonly nextTextOrdinals: Map<string, number> = new Map<string, number>();

  /**
   * v2 工具调用上下文缓存（由 tool.input.started 建立，供后续 called/progress/success/error 回填 sessionId/messageId/toolName）
   */
  private readonly toolCallContexts: Map<string, ToolCallTrackContext> = new Map<string, ToolCallTrackContext>();

  constructor(options: LanOpenCodeClientOptions) {
    this.restRequestOverride = options.restRequestOverride;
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
   */
  public async checkHealth(): Promise<HealthCheckResult> {
    const startAt: number = Date.now();
    try {
      const raw: RestRawResponse = await this.executeRawRequest('GET', '/session');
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
    const rawPayload: Object = await this.executeGetJson<Object>('/session');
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
   * 根据 OpenCode v2 SessionDto 的 time.busy / time.idle 推导会话运行态
   */
  public static deriveSessionRunState(session: SessionDto): SessionRunState {
    if (session.time === undefined) {
      return 'idle';
    }
    const busyTs: number | undefined = session.time.busy;
    const idleTs: number | undefined = session.time.idle;
    if (busyTs !== undefined && busyTs > 0) {
      if (idleTs === undefined || idleTs <= 0 || busyTs > idleTs) {
        return 'busy';
      }
    }
    return 'idle';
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
   */
  public async createSession(request?: CreateSessionRequestDto): Promise<SessionDto> {
    const body: CreateSessionRequestDto = request ?? {};
    const rawPayload: Object = await this.executePostJson<Object>('/session', body);
    return LanOpenCodeClient.unwrapCreatedSession(rawPayload);
  }

  /**
   * 纯函数解包 POST /api/session 响应（兼容裸 SessionDto、{ data }、{ session }、{ info }）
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
   * API-04: GET /api/session/status 批量获取各会话运行态
   * OpenCode v2 已废弃该端点（返回 400/404），遇到 400/404 静默返回空映射不报错。
   */
  public async getSessionStatuses(): Promise<Record<string, SessionStatusDto>> {
    try {
      return await this.executeGetJson<Record<string, SessionStatusDto>>('/session/status');
    } catch (err) {
      if (err instanceof OpenCodeHttpError && (err.statusCode === 400 || err.statusCode === 404)) {
        const empty: Record<string, SessionStatusDto> = {};
        return empty;
      }
      if (err instanceof Error) {
        throw err;
      }
      throw new Error('获取会话运行态失败');
    }
  }

  /**
   * API-05: GET /api/session/:id/message 拉取会话历史消息（兼容 v2 分页倒序包裹与扁平结构）
   */
  public async getSessionMessages(sessionId: string): Promise<SessionMessageEnvelopeDto[]> {
    const result: SessionMessagesResultDto = await this.getSessionMessagesWithMeta(sessionId);
    return result.messages;
  }

  /**
   * API-05 扩展：拉取会话历史消息及回合结束 idle 元信息，并同步流式差分水位
   */
  public async getSessionMessagesWithMeta(sessionId: string): Promise<SessionMessagesResultDto> {
    const encodedId: string = encodeURIComponent(sessionId);
    const rawPayload: Object = await this.executeGetJson<Object>(`/session/${encodedId}/message`);
    const parsed: SessionMessagesResultDto = LanOpenCodeClient.normalizeSessionMessagesPayload(
      rawPayload,
      sessionId
    );
    for (let i: number = 0; i < parsed.messages.length; i++) {
      this.seedPartWatermarksFromMessage(parsed.messages[i]);
    }
    return parsed;
  }

  /**
   * 纯函数解析 GET /api/session/:id/message JSON 文本（供单元测试与上层复用）
   */
  public static parseSessionMessagesJson(jsonText: string, sessionId: string): SessionMessagesResultDto {
    const parsed: Object = JSON.parse(jsonText) as Object;
    return LanOpenCodeClient.normalizeSessionMessagesPayload(parsed, sessionId);
  }

  /**
   * 判断回合结束 outcome / finish / error 是否代表“被用户主动中断”
   */
  public static isInterruptedOutcome(outcome?: string): boolean {
    if (outcome === undefined || outcome.trim().length === 0) {
      return false;
    }
    const lower: string = outcome.trim().toLowerCase();
    return (
      lower === 'interrupted' ||
      lower === 'aborted' ||
      lower === 'cancelled' ||
      lower === 'canceled' ||
      lower === 'stopped' ||
      lower.indexOf('interrupt') >= 0 ||
      lower.indexOf('abort') >= 0 ||
      lower.indexOf('cancel') >= 0
    );
  }

  /**
   * 纯函数归一化 GET /api/session/:id/message 响应：
   * - 兼容数组与 { data, cursor } 分页包裹
   * - 将服务端倒序（desc）重排为按 time.created 升序（asc）
   * - 兼容 v2 扁平 user/assistant/idle 结构与旧版 { info, parts } 结构
   * - 过滤空/空白 reasoning（如加密摘要）
   * - 提取 tool 的 state.content[] 文本拼接、exit、truncated 与 files 摘要
   */
  public static normalizeSessionMessagesPayload(
    rawPayload: Object,
    fallbackSessionId: string
  ): SessionMessagesResultDto {
    let rawItems: RawSessionMessageItemDto[] = [];
    let cursor: SessionCursorDto | undefined = undefined;
    let isPaginatedWrapper: boolean = false;

    if (Array.isArray(rawPayload)) {
      rawItems = rawPayload as RawSessionMessageItemDto[];
    } else {
      const page: SessionMessageListPageDto = rawPayload as SessionMessageListPageDto;
      if (page.data !== undefined && Array.isArray(page.data)) {
        rawItems = page.data;
        cursor = page.cursor;
        isPaginatedWrapper = true;
      }
    }

    // 探测是否按时间倒序返回（v2 分页接口默认 desc）
    let firstTs: number = -1;
    let lastTs: number = -1;
    for (let i: number = 0; i < rawItems.length; i++) {
      const ts: number = LanOpenCodeClient.extractMessageCreatedAt(rawItems[i]);
      if (ts > 0) {
        if (firstTs < 0) {
          firstTs = ts;
        }
        lastTs = ts;
      }
    }
    const appearsDescending: boolean =
      (firstTs > 0 && lastTs > 0 && firstTs > lastTs) ||
      (isPaginatedWrapper && (firstTs <= 0 || firstTs >= lastTs));

    const orderedInput: RawSessionMessageItemDto[] = appearsDescending
      ? rawItems.slice().reverse()
      : rawItems.slice();

    const indexed: IndexedRawMessageItem[] = [];
    for (let i: number = 0; i < orderedInput.length; i++) {
      indexed.push({
        item: orderedInput[i],
        createdAt: LanOpenCodeClient.extractMessageCreatedAt(orderedInput[i]),
        orderIndex: i
      });
    }

    indexed.sort((a: IndexedRawMessageItem, b: IndexedRawMessageItem): number => {
      if (a.createdAt !== b.createdAt) {
        return a.createdAt - b.createdAt;
      }
      return a.orderIndex - b.orderIndex;
    });

    const messages: SessionMessageEnvelopeDto[] = [];
    let endedWithIdle: boolean = false;
    let latestIdleOutcome: string | undefined = undefined;

    for (let i: number = 0; i < indexed.length; i++) {
      const raw: RawSessionMessageItemDto = indexed[i].item;
      if (raw.type === 'idle') {
        endedWithIdle = true;
        if (typeof raw.outcome === 'string' && raw.outcome.length > 0) {
          latestIdleOutcome = raw.outcome;
          if (messages.length > 0) {
            const prevMsg: SessionMessageEnvelopeDto = messages[messages.length - 1];
            if (prevMsg.info.role === 'assistant') {
              prevMsg.info.outcome = raw.outcome;
              if (LanOpenCodeClient.isInterruptedOutcome(raw.outcome)) {
                prevMsg.info.interrupted = true;
              }
            }
          }
        }
        continue;
      }

      const normalized: SessionMessageEnvelopeDto | undefined = LanOpenCodeClient.normalizeMessageItem(
        raw,
        fallbackSessionId,
        i
      );
      if (normalized !== undefined) {
        messages.push(normalized);
        endedWithIdle = false;
      }
    }

    return {
      messages: messages,
      cursor: cursor,
      endedWithIdle: endedWithIdle,
      latestIdleOutcome: latestIdleOutcome
    };
  }

  /**
   * API-06: 发送用户指令
   * - OpenCode v2 优先调用 POST /api/session/:id/prompt，扁平请求体 {"text": "...", "id": "msg_..."}
   * - 仅当服务端返回 HTTP 404 时平滑回退旧版 POST /api/session/:id/prompt_async
   */
  public async promptAsync(sessionId: string, text: string, options?: PromptAsyncOptionsDto): Promise<void> {
    const encodedId: string = encodeURIComponent(sessionId);
    const clientMsgId: string = this.resolveClientMessageId(options?.messageID);
    const v2Payload: PromptV2RequestDto = {
      text: text,
      id: clientMsgId
    };
    if (options?.agent !== undefined && options.agent.length > 0) {
      v2Payload.agent = options.agent;
    }
    if (options?.model !== undefined) {
      v2Payload.model = options.model;
    }

    const v2Path: string = `/session/${encodedId}/prompt`;
    const rawResp: RestRawResponse = await this.executeRawRequest('POST', v2Path, v2Payload);
    if (rawResp.statusCode >= 200 && rawResp.statusCode < 300) {
      return;
    }

    if (rawResp.statusCode === 404) {
      const textPart: PromptTextPartInputDto = {
        type: 'text',
        text: text
      };
      const legacyPayload: PromptAsyncRequestDto = {
        messageID: clientMsgId,
        model: options?.model,
        agent: options?.agent,
        noReply: options?.noReply,
        system: options?.system,
        parts: [textPart]
      };
      await this.executePostVoid(`/session/${encodedId}/prompt_async`, legacyPayload);
      return;
    }

    throw new OpenCodeHttpError(
      rawResp.statusCode,
      'POST',
      v2Path,
      `发送消息失败 (HTTP ${rawResp.statusCode})`,
      rawResp.bodyText
    );
  }

  /**
   * API-07: 中断正在生成的会话任务
   * - OpenCode v2 真实中断端点为 POST /api/session/:id/interrupt?resume=true（Content-Type: application/json, body: {}）
   * - 仅当遇到 HTTP 404 时平滑回退旧版 POST /api/session/:id/abort
   */
  public async abortSession(sessionId: string): Promise<boolean> {
    const encodedId: string = encodeURIComponent(sessionId);
    const interruptPath: string = `/session/${encodedId}/interrupt?resume=true`;
    const emptyBody: SessionInterruptRequestDto = {};

    const interruptResp: RestRawResponse = await this.executeRawRequest('POST', interruptPath, emptyBody);
    if (interruptResp.statusCode >= 200 && interruptResp.statusCode < 300) {
      return interruptResp.bodyText.trim() !== 'false';
    }

    if (interruptResp.statusCode === 404) {
      const abortPath: string = `/session/${encodedId}/abort`;
      const abortResp: RestRawResponse = await this.executeRawRequest('POST', abortPath);
      if (abortResp.statusCode >= 200 && abortResp.statusCode < 300) {
        return abortResp.bodyText.trim() !== 'false';
      }
      throw new OpenCodeHttpError(
        abortResp.statusCode,
        'POST',
        abortPath,
        `中断会话任务失败 (HTTP ${abortResp.statusCode})`,
        abortResp.bodyText
      );
    }

    throw new OpenCodeHttpError(
      interruptResp.statusCode,
      'POST',
      interruptPath,
      `中断会话任务失败 (HTTP ${interruptResp.statusCode})`,
      interruptResp.bodyText
    );
  }

  /**
   * API-08: GET /api/session/:id/diff 获取会话代码变更列表
   * 兼容裸数组及 { data / diffs / files } 包裹结构
   */
  public async getSessionDiff(sessionId: string): Promise<FileDiffDto[]> {
    const encodedId: string = encodeURIComponent(sessionId);
    const rawPayload: Object = await this.executeGetJson<Object>(`/session/${encodedId}/diff`);
    let diffs: FileDiffDto[] = [];
    if (Array.isArray(rawPayload)) {
      diffs = rawPayload as FileDiffDto[];
    } else {
      const wrapper: FileDiffListWrapperDto = rawPayload as FileDiffListWrapperDto;
      if (wrapper.data !== undefined && Array.isArray(wrapper.data)) {
        diffs = wrapper.data;
      } else if (wrapper.diffs !== undefined && Array.isArray(wrapper.diffs)) {
        diffs = wrapper.diffs;
      } else if (wrapper.files !== undefined && Array.isArray(wrapper.files)) {
        diffs = wrapper.files;
      }
    }

    const normalized: FileDiffDto[] = [];
    for (let i: number = 0; i < diffs.length; i++) {
      const item: FileDiffDto = diffs[i];
      const fileName: string = (item.file !== undefined && item.file.length > 0)
        ? item.file
        : (item.path ?? '');
      if (fileName.trim().length === 0) {
        continue;
      }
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
   * OpenCode v2 已废弃该端点（返回 404/400），遇到 404/400 静默返回空数组不报错。
   */
  public async listPendingPermissions(): Promise<PermissionRequestDto[]> {
    try {
      const rawList: RawPermissionRequestDto[] =
        await this.executeGetJson<RawPermissionRequestDto[]>('/permission');
      const result: PermissionRequestDto[] = [];
      for (let i: number = 0; i < rawList.length; i++) {
        const norm: PermissionRequestDto | undefined = LanOpenCodeClient.normalizePermissionDto(rawList[i]);
        if (norm !== undefined) {
          result.push(norm);
        }
      }
      return result;
    } catch (err) {
      if (err instanceof OpenCodeHttpError && (err.statusCode === 400 || err.statusCode === 404)) {
        return [];
      }
      if (err instanceof Error) {
        throw err;
      }
      throw new Error('拉取待处理权限列表失败');
    }
  }

  /**
   * API-10 (旧版兼容): POST /api/permission/:requestID/reply 提交权限决策
   */
  public async replyPermission(requestId: string, reply: PermissionDecision, message?: string): Promise<void> {
    const encodedId: string = encodeURIComponent(requestId);
    const payload: PermissionReplyRequestDto = {
      reply: reply,
      message: message
    };
    await this.executePostVoid(`/permission/${encodedId}/reply`, payload);
  }

  /**
   * API-10 (OpenCode v2): POST /api/session/:sessionID/form/:formID/reply 提交交互表单回复
   */
  public async replyForm(sessionId: string, formId: string, answer: Record<string, string>): Promise<void> {
    const encodedSid: string = encodeURIComponent(sessionId);
    const encodedFid: string = encodeURIComponent(formId);
    const payload: FormReplyRequestDto = {
      answer: answer
    };
    await this.executePostVoid(`/session/${encodedSid}/form/${encodedFid}/reply`, payload);
  }

  /**
   * API-12 (OpenCode v2): GET /api/model 拉取当前工作区可用模型列表
   * - 有 workspaceDirectory 时附加 ?location[directory]=<encodeURIComponent(dir)>，无目录时不强传
   * - 兼容 data[] 包裹与裸数组，过滤 enabled === false
   */
  public async listModels(workspaceDirectory?: string): Promise<ModelInfoDto[]> {
    const trimmedInput: string = workspaceDirectory !== undefined ? workspaceDirectory.trim() : '';
    const effectiveDir: string | undefined = trimmedInput.length > 0 ? trimmedInput : this.restClient.getDirectory();
    const path: string = LanOpenCodeClient.buildListModelsPath(effectiveDir);
    const rawPayload: Object = await this.executeGetJson<Object>(path);
    return LanOpenCodeClient.normalizeModelCollection(rawPayload);
  }

  /**
   * API-13 (OpenCode v2): POST /api/session/:sessionID/model 切换当前会话模型
   * 请求体严格对齐：{"model": {"id": "<model.id>", "providerID": "<model.providerID>"}}
   */
  public async selectSessionModel(sessionId: string, modelId: string, providerId: string): Promise<void> {
    const encodedSid: string = encodeURIComponent(sessionId);
    const payload: SelectSessionModelRequestDto = {
      model: {
        id: modelId,
        providerID: providerId
      }
    };
    await this.executePostVoid(`/session/${encodedSid}/model`, payload);
  }

  /**
   * 构造 GET /model 请求路径（纯函数，供单测校验有无 workspaceDirectory 两种场景）
   */
  public static buildListModelsPath(workspaceDirectory?: string): string {
    if (workspaceDirectory !== undefined && workspaceDirectory.trim().length > 0) {
      return `/model?location[directory]=${encodeURIComponent(workspaceDirectory.trim())}`;
    }
    return '/model';
  }

  /**
   * 纯函数解析 GET /api/model 响应 JSON 文本（供单测与上层复用）
   */
  public static parseModelListJson(jsonText: string): ModelInfoDto[] {
    const parsed: Object = JSON.parse(jsonText) as Object;
    return LanOpenCodeClient.normalizeModelCollection(parsed);
  }

  /**
   * 纯函数归一化可用模型集合：兼容 data[] / models[] 包裹与裸数组，仅保留 enabled !== false
   */
  public static normalizeModelCollection(rawPayload: Object): ModelInfoDto[] {
    let rawList: RawModelInfoDto[] = [];
    if (Array.isArray(rawPayload)) {
      rawList = rawPayload as RawModelInfoDto[];
    } else {
      const wrapper: ModelListResponseDto = rawPayload as ModelListResponseDto;
      if (wrapper.data !== undefined && Array.isArray(wrapper.data)) {
        rawList = wrapper.data;
      } else if (wrapper.models !== undefined && Array.isArray(wrapper.models)) {
        rawList = wrapper.models;
      }
    }

    const result: ModelInfoDto[] = [];
    for (let i: number = 0; i < rawList.length; i++) {
      const normalized: ModelInfoDto | undefined = LanOpenCodeClient.normalizeModelItem(rawList[i]);
      if (normalized !== undefined) {
        result.push(normalized);
      }
    }
    return result;
  }

  public connectSse(listener: OpenCodeEventListener): void {
    this.activeListener = listener;
    this.sseManager.connect();
  }

  public disconnectSse(): void {
    this.sseManager.disconnect();
    this.activeListener = undefined;
    this.resetStreamTrackers();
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
    this.resetStreamTrackers();
  }

  /**
   * 判断事件类型是否属于 OpenCode v2 需静默忽略的后台/元数据事件
   */
  public static isSilentlyIgnoredEvent(rawType: string): boolean {
    if (rawType.length === 0) {
      return true;
    }
    for (let i: number = 0; i < SILENT_EXACT_SSE_EVENTS.length; i++) {
      if (rawType === SILENT_EXACT_SSE_EVENTS[i]) {
        return true;
      }
    }
    for (let i: number = 0; i < SILENT_PREFIX_SSE_EVENTS.length; i++) {
      const prefix: string = SILENT_PREFIX_SSE_EVENTS[i];
      if (rawType === prefix || rawType.startsWith(`${prefix}.`)) {
        return true;
      }
    }
    return false;
  }

  /**
   * 将单帧原始 SSE 事件归一化为 0..N 条 NormalizedSseEvent
   * 完整对齐 OpenCode v2 `/api/event` 实测事件，并保留旧版 `/event` 与 `/global/event` 兼容。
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
      // 情况 B: 顶层含 type（如实测 /api/event: { id, created, type, location?, data, durable? } 或旧版 { type, properties }）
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

    const directory: string | undefined =
      envelope.directory ??
      envelope.location?.directory ??
      props?.location?.directory ??
      props?.directory;

    // 1. 静默忽略后台与元数据事件（严禁打印噪声日志）
    if (LanOpenCodeClient.isSilentlyIgnoredEvent(rawType)) {
      return [];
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

    // 2. OpenCode v2: session.inbox.enqueued（乐观用户消息幂等合并 & 多端实时同步）
    if (rawType === 'session.inbox.enqueued') {
      const inboxId: string | undefined = props?.inboxID ?? props?.item?.id ?? props?.id;
      const sessionId: string | undefined = props?.sessionID ?? props?.item?.sessionID;
      const inboxText: string = props?.item?.payload?.text ?? props?.text ?? '';
      out.push({
        kind: 'session.inbox.enqueued',
        rawType: rawType,
        directory: directory,
        lastEventId: effectiveEventId,
        sessionId: sessionId,
        messageId: inboxId,
        inboxId: inboxId,
        inboxText: inboxText
      });
      return out;
    }

    // 3. OpenCode v2: session.execution.*（会话运行态维护）
    if (rawType === 'session.execution.started') {
      out.push({
        kind: 'session.status',
        rawType: rawType,
        directory: directory,
        lastEventId: effectiveEventId,
        sessionId: props?.sessionID,
        sessionStatus: { type: 'busy' }
      });
      return out;
    }

    if (
      rawType === 'session.execution.succeeded' ||
      rawType === 'session.execution.failed' ||
      rawType === 'session.execution.aborted' ||
      rawType === 'session.execution.interrupted'
    ) {
      const outcome: string =
        (typeof props?.outcome === 'string' && props.outcome.length > 0)
          ? props.outcome
          : rawType.slice('session.execution.'.length);
      const parsedError: MessageErrorDto | undefined = LanOpenCodeClient.normalizeErrorField(props?.error);
      out.push({
        kind: 'session.status',
        rawType: rawType,
        directory: directory,
        lastEventId: effectiveEventId,
        sessionId: props?.sessionID,
        sessionStatus: { type: 'idle' },
        executionOutcome: outcome,
        error: parsedError
      });
      return out;
    }

    // 4. OpenCode v2: session.model.selected（多端切换模型实时同步）
    if (rawType === 'session.model.selected') {
      const modelIdentity: ExtractedModelIdentity = LanOpenCodeClient.extractModelIdentity(props);
      out.push({
        kind: 'session.model.selected',
        rawType: rawType,
        directory: directory,
        lastEventId: effectiveEventId,
        sessionId: props?.sessionID,
        model: modelIdentity.displayLabel,
        modelId: modelIdentity.modelId,
        providerId: modelIdentity.providerId,
        modelName: modelIdentity.modelName
      });
      return out;
    }

    // 5. OpenCode v2: session.step.started / session.step.ended
    if (rawType === 'session.step.started' || rawType === 'session.step.ended') {
      const messageId: string | undefined = props?.assistantMessageID ?? props?.messageID;
      const modelIdentity: ExtractedModelIdentity = LanOpenCodeClient.extractModelIdentity(props);
      out.push({
        kind: rawType === 'session.step.started' ? 'session.step.started' : 'session.step.ended',
        rawType: rawType,
        directory: directory,
        lastEventId: effectiveEventId,
        sessionId: props?.sessionID,
        messageId: messageId,
        agent: props?.agent,
        model: LanOpenCodeClient.extractStepModelName(props?.model),
        modelId: modelIdentity.modelId,
        providerId: modelIdentity.providerId,
        modelName: modelIdentity.modelName,
        finish: props?.finish ?? props?.reason
      });
      return out;
    }

    // 5. OpenCode v2: session.reasoning.*（独立键 `${assistantMessageID}:reasoning:${ordinal}` 严防串块）
    if (
      rawType === 'session.reasoning.started' ||
      rawType === 'session.reasoning.delta' ||
      rawType === 'session.reasoning.ended'
    ) {
      const messageId: string = props?.assistantMessageID ?? props?.messageID ?? '';
      if (messageId.length === 0) {
        return out;
      }
      const ordinal: number = this.resolveChannelOrdinal(
        messageId,
        'reasoning',
        rawType === 'session.reasoning.started',
        props?.ordinal ?? props?.index
      );
      const partKey: string = `${messageId}:reasoning:${ordinal}`;

      if (rawType === 'session.reasoning.started') {
        out.push({
          kind: 'session.reasoning.started',
          rawType: rawType,
          directory: directory,
          lastEventId: effectiveEventId,
          sessionId: props?.sessionID,
          messageId: messageId,
          partId: partKey,
          partOrdinal: ordinal,
          field: 'reasoning'
        });
      } else if (rawType === 'session.reasoning.delta') {
        const deltaText: string = props?.delta ?? '';
        if (deltaText.length > 0) {
          out.push({
            kind: 'session.reasoning.delta',
            rawType: rawType,
            directory: directory,
            lastEventId: effectiveEventId,
            sessionId: props?.sessionID,
            messageId: messageId,
            partId: partKey,
            partOrdinal: ordinal,
            field: 'reasoning',
            deltaText: deltaText,
            deltaSource: 'delta'
          });
        }
      } else {
        out.push({
          kind: 'session.reasoning.ended',
          rawType: rawType,
          directory: directory,
          lastEventId: effectiveEventId,
          sessionId: props?.sessionID,
          messageId: messageId,
          partId: partKey,
          partOrdinal: ordinal,
          field: 'reasoning',
          finalText: props?.text
        });
      }
      return out;
    }

    // 6. OpenCode v2: session.text.*（独立键 `${assistantMessageID}:text:${ordinal}`）
    if (
      rawType === 'session.text.started' ||
      rawType === 'session.text.delta' ||
      rawType === 'session.text.ended'
    ) {
      const messageId: string = props?.assistantMessageID ?? props?.messageID ?? '';
      if (messageId.length === 0) {
        return out;
      }
      const ordinal: number = this.resolveChannelOrdinal(
        messageId,
        'text',
        rawType === 'session.text.started',
        props?.ordinal ?? props?.index
      );
      const partKey: string = `${messageId}:text:${ordinal}`;

      if (rawType === 'session.text.started') {
        out.push({
          kind: 'session.text.started',
          rawType: rawType,
          directory: directory,
          lastEventId: effectiveEventId,
          sessionId: props?.sessionID,
          messageId: messageId,
          partId: partKey,
          partOrdinal: ordinal,
          field: 'text'
        });
      } else if (rawType === 'session.text.delta') {
        const deltaText: string = props?.delta ?? '';
        if (deltaText.length > 0) {
          out.push({
            kind: 'session.text.delta',
            rawType: rawType,
            directory: directory,
            lastEventId: effectiveEventId,
            sessionId: props?.sessionID,
            messageId: messageId,
            partId: partKey,
            partOrdinal: ordinal,
            field: 'text',
            deltaText: deltaText,
            deltaSource: 'delta'
          });
        }
      } else {
        out.push({
          kind: 'session.text.ended',
          rawType: rawType,
          directory: directory,
          lastEventId: effectiveEventId,
          sessionId: props?.sessionID,
          messageId: messageId,
          partId: partKey,
          partOrdinal: ordinal,
          field: 'text',
          finalText: props?.text
        });
      }
      return out;
    }

    // 7. OpenCode v2: session.tool.* 全生命周期事件
    if (
      rawType === 'session.tool.input.started' ||
      rawType === 'session.tool.called' ||
      rawType === 'session.tool.progress' ||
      rawType === 'session.tool.success' ||
      rawType === 'session.tool.error' ||
      rawType === 'session.tool.failed'
    ) {
      const toolEvent: NormalizedSseEvent | undefined = this.normalizeV2ToolEvent(
        rawType,
        props,
        directory,
        effectiveEventId
      );
      if (toolEvent !== undefined) {
        out.push(toolEvent);
      }
      return out;
    }

    // 8. OpenCode v2: form.created / form.replied 交互表单事件
    if (rawType === 'form.created') {
      let rawForm: RawFormRequestDto | undefined = undefined;
      if (props !== undefined) {
        rawForm = props.form !== undefined ? props.form : (props as Object as RawFormRequestDto);
      }
      const formDto: FormRequestDto | undefined =
        rawForm !== undefined ? LanOpenCodeClient.normalizeFormRequestDto(rawForm, props?.sessionID) : undefined;
      if (formDto !== undefined) {
        out.push({
          kind: 'form.created',
          rawType: rawType,
          directory: directory,
          lastEventId: effectiveEventId,
          sessionId: formDto.sessionID,
          formId: formDto.id,
          formRequest: formDto
        });
      }
      return out;
    }

    if (rawType === 'form.replied') {
      const formId: string | undefined = props?.id ?? props?.formID ?? props?.form?.id;
      const sessionId: string | undefined = props?.sessionID ?? props?.form?.sessionID;
      out.push({
        kind: 'form.replied',
        rawType: rawType,
        directory: directory,
        lastEventId: effectiveEventId,
        sessionId: sessionId,
        formId: formId,
        formAnswer: props?.answer
      });
      return out;
    }

    // 9. 次级兼容通道：旧版 message.part.delta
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

    // 10. 次级兼容通道：旧版 message.part.updated（含长度差分兜底）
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
        error: LanOpenCodeClient.normalizeErrorField(props?.error)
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

    // 仅对真正未知的新事件类型在 hilog 输出简明 type 与顶层 keys 摘要（严禁打印任何凭据或字段值）
    const topKeys: string = props !== undefined ? Object.keys(props).join(',') : '';
    try {
      hilog.debug(LOG_DOMAIN, LOG_TAG, 'Unknown SSE event type=%{public}s keys=[%{public}s]', rawType, topKeys);
    } catch {
      // 本地单测环境无原生 HiLog 时静默忽略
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

  private async executeRawRequest(
    method: 'GET' | 'POST',
    path: string,
    jsonBody?: Object
  ): Promise<RestRawResponse> {
    if (this.restRequestOverride !== undefined) {
      return await this.restRequestOverride(method, path, jsonBody);
    }
    return await this.restClient.requestRaw(method, path, jsonBody);
  }

  private async executeGetJson<T>(path: string): Promise<T> {
    if (this.restRequestOverride === undefined) {
      return await this.restClient.getJson<T>(path);
    }
    const raw: RestRawResponse = await this.restRequestOverride('GET', path, undefined);
    if (raw.statusCode < 200 || raw.statusCode >= 300) {
      throw new OpenCodeHttpError(
        raw.statusCode,
        'GET',
        path,
        `服务端响应错误 HTTP ${raw.statusCode} (GET ${path})`,
        raw.bodyText
      );
    }
    return JSON.parse(raw.bodyText) as T;
  }

  private async executePostJson<T>(path: string, body?: Object): Promise<T> {
    if (this.restRequestOverride === undefined) {
      return await this.restClient.postJson<T>(path, body);
    }
    const raw: RestRawResponse = await this.restRequestOverride('POST', path, body);
    if (raw.statusCode < 200 || raw.statusCode >= 300) {
      throw new OpenCodeHttpError(
        raw.statusCode,
        'POST',
        path,
        `服务端响应错误 HTTP ${raw.statusCode} (POST ${path})`,
        raw.bodyText
      );
    }
    return JSON.parse(raw.bodyText) as T;
  }

  private async executePostVoid(path: string, body?: Object): Promise<void> {
    if (this.restRequestOverride === undefined) {
      await this.restClient.postVoid(path, body);
      return;
    }
    const raw: RestRawResponse = await this.restRequestOverride('POST', path, body);
    if (raw.statusCode < 200 || raw.statusCode >= 300) {
      throw new OpenCodeHttpError(
        raw.statusCode,
        'POST',
        path,
        `服务端响应错误 HTTP ${raw.statusCode} (POST ${path})`,
        raw.bodyText
      );
    }
  }

  private resolveClientMessageId(preferredId?: string): string {
    if (preferredId !== undefined && preferredId.trim().length > 0) {
      return preferredId.trim();
    }
    this.clientMessageSeq++;
    return `msg_${Date.now()}_${this.clientMessageSeq}`;
  }

  private resetStreamTrackers(): void {
    this.partTextLengths.clear();
    this.activeReasoningOrdinals.clear();
    this.nextReasoningOrdinals.clear();
    this.activeTextOrdinals.clear();
    this.nextTextOrdinals.clear();
    this.toolCallContexts.clear();
  }

  private resolveChannelOrdinal(
    messageId: string,
    channel: 'reasoning' | 'text',
    isStartEvent: boolean,
    explicitOrdinal?: number
  ): number {
    const activeMap: Map<string, number> =
      channel === 'reasoning' ? this.activeReasoningOrdinals : this.activeTextOrdinals;
    const nextMap: Map<string, number> =
      channel === 'reasoning' ? this.nextReasoningOrdinals : this.nextTextOrdinals;

    if (explicitOrdinal !== undefined && explicitOrdinal >= 0) {
      this.setBoundedNumber(activeMap, messageId, explicitOrdinal);
      const knownNext: number = nextMap.get(messageId) ?? 0;
      if (explicitOrdinal + 1 > knownNext) {
        this.setBoundedNumber(nextMap, messageId, explicitOrdinal + 1);
      }
      return explicitOrdinal;
    }

    if (isStartEvent) {
      const assigned: number = nextMap.get(messageId) ?? 0;
      this.setBoundedNumber(activeMap, messageId, assigned);
      this.setBoundedNumber(nextMap, messageId, assigned + 1);
      return assigned;
    }

    return activeMap.get(messageId) ?? 0;
  }

  private setBoundedNumber(map: Map<string, number>, key: string, value: number): void {
    if (!map.has(key) && map.size >= MAX_TRACKED_ORDINALS) {
      const oldest: IteratorResult<string> = map.keys().next();
      if (!oldest.done && oldest.value !== undefined) {
        map.delete(oldest.value);
      }
    }
    map.set(key, value);
  }

  private normalizeV2ToolEvent(
    rawType: string,
    props: SseWirePropertiesDto | undefined,
    directory: string | undefined,
    effectiveEventId: string | undefined
  ): NormalizedSseEvent | undefined {
    const toolCallId: string | undefined = props?.id ?? props?.callID;
    if (toolCallId === undefined || toolCallId.length === 0) {
      return undefined;
    }

    const cached: ToolCallTrackContext | undefined = this.toolCallContexts.get(toolCallId);
    const sessionId: string = props?.sessionID ?? cached?.sessionId ?? '';
    const messageId: string = props?.assistantMessageID ?? props?.messageID ?? cached?.messageId ?? '';
    const explicitToolName: string | undefined =
      props?.name ?? (typeof props?.tool === 'string' ? props.tool : undefined);
    const toolName: string =
      (explicitToolName !== undefined && explicitToolName.length > 0)
        ? explicitToolName
        : (cached?.toolName ?? 'tool');

    if (this.toolCallContexts.size >= MAX_TRACKED_TOOL_CONTEXTS && !this.toolCallContexts.has(toolCallId)) {
      const oldest: IteratorResult<string> = this.toolCallContexts.keys().next();
      if (!oldest.done && oldest.value !== undefined) {
        this.toolCallContexts.delete(oldest.value);
      }
    }
    this.toolCallContexts.set(toolCallId, {
      sessionId: sessionId,
      messageId: messageId,
      toolName: toolName
    });

    let phase: ToolLifecyclePhase = 'progress';
    let status: ToolRunStatus = 'running';
    if (rawType === 'session.tool.input.started') {
      phase = 'input_started';
      status = 'running';
    } else if (rawType === 'session.tool.called') {
      phase = 'called';
      status = 'running';
    } else if (rawType === 'session.tool.progress') {
      phase = 'progress';
      status = 'running';
    } else if (rawType === 'session.tool.success') {
      phase = 'success';
      status = 'completed';
    } else {
      phase = 'error';
      status = 'error';
    }

    const baseState: ToolStateDto = {
      status: status,
      input: props?.input ?? props?.state?.input,
      content: props?.content ?? props?.state?.content,
      output: props?.output ?? props?.state?.output,
      title: props?.title ?? props?.state?.title,
      error: LanOpenCodeClient.extractErrorMessageText(props?.error) ?? props?.state?.error,
      metadata: props?.metadata ?? props?.state?.metadata
    };
    const normalizedState: ToolStateDto = LanOpenCodeClient.normalizeToolState(baseState, status);

    const part: MessagePartDto = {
      id: toolCallId,
      sessionID: sessionId,
      messageID: messageId,
      type: 'tool',
      tool: toolName,
      name: toolName,
      callID: toolCallId,
      state: normalizedState
    };

    return {
      kind: 'session.tool.updated',
      rawType: rawType,
      directory: directory,
      lastEventId: effectiveEventId,
      sessionId: sessionId.length > 0 ? sessionId : undefined,
      messageId: messageId.length > 0 ? messageId : undefined,
      partId: toolCallId,
      toolLifecyclePhase: phase,
      toolCallId: toolCallId,
      toolName: toolName,
      part: part
    };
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

  private static extractMessageCreatedAt(raw: RawSessionMessageItemDto): number {
    if (raw.info !== undefined && raw.info.time !== undefined && typeof raw.info.time.created === 'number') {
      return raw.info.time.created;
    }
    if (raw.time !== undefined && typeof raw.time.created === 'number') {
      return raw.time.created;
    }
    return 0;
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
      revert: raw.revert,
      model: raw.model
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
        error: LanOpenCodeClient.normalizeErrorField(props.error)
      };
    }
    return undefined;
  }

  private static extractMessagePartFromProps(props?: SseWirePropertiesDto): MessagePartDto | undefined {
    if (props === undefined) {
      return undefined;
    }
    if (props.part !== undefined) {
      return LanOpenCodeClient.normalizeSingleLegacyPart(props.part);
    }
    if (
      props.id !== undefined &&
      props.sessionID !== undefined &&
      props.messageID !== undefined &&
      props.type !== undefined
    ) {
      return LanOpenCodeClient.normalizeSingleLegacyPart({
        id: props.id,
        sessionID: props.sessionID,
        messageID: props.messageID,
        type: props.type,
        text: props.text,
        tool: typeof props.tool === 'string' ? props.tool : props.name,
        name: props.name,
        callID: props.callID,
        state: props.state
      });
    }
    return undefined;
  }

  private static normalizeSingleLegacyPart(part: MessagePartDto): MessagePartDto {
    if (part.type === 'tool' && part.state !== undefined) {
      const normalizedState: ToolStateDto = LanOpenCodeClient.normalizeToolState(part.state);
      const resolvedTool: string = part.tool ?? part.name ?? 'tool';
      return {
        id: part.id,
        sessionID: part.sessionID,
        messageID: part.messageID,
        type: part.type,
        ordinal: part.ordinal,
        text: part.text,
        tool: resolvedTool,
        name: resolvedTool,
        callID: part.callID ?? part.id,
        state: normalizedState,
        files: part.files,
        hash: part.hash,
        reason: part.reason,
        snapshot: part.snapshot,
        time: part.time
      };
    }
    return part;
  }

  private static buildPartKey(messageId: string, partId: string, field: string): string {
    return `${messageId}:${partId}:${field}`;
  }

  private static normalizeMessageItem(
    raw: RawSessionMessageItemDto,
    fallbackSessionId: string,
    indexHint: number
  ): SessionMessageEnvelopeDto | undefined {
    const legacyInterrupted: boolean =
      raw.info !== undefined && (
        raw.info.interrupted === true ||
        LanOpenCodeClient.isInterruptedOutcome(raw.info.outcome) ||
        LanOpenCodeClient.isInterruptedOutcome(raw.info.error?.name) ||
        LanOpenCodeClient.isInterruptedOutcome(raw.outcome) ||
        LanOpenCodeClient.isInterruptedOutcome(raw.finish)
      );
    // 1. 兜底兼容旧版 { info, parts } 结构
    if (raw.info !== undefined) {
      const legacyParts: MessagePartDto[] = [];
      const rawParts: MessagePartDto[] = raw.parts ?? [];
      for (let i: number = 0; i < rawParts.length; i++) {
        const p: MessagePartDto = rawParts[i];
        if (p.type === 'reasoning') {
          const rText: string = typeof p.text === 'string' ? p.text : '';
          if (rText.trim().length === 0) {
            continue;
          }
        }
        legacyParts.push(LanOpenCodeClient.normalizeSingleLegacyPart(p));
      }
      const normalizedInfo: MessageInfoDto = legacyInterrupted
        ? {
          id: raw.info.id,
          sessionID: raw.info.sessionID,
          role: raw.info.role,
          time: raw.info.time,
          parentID: raw.info.parentID,
          modelID: raw.info.modelID,
          providerID: raw.info.providerID,
          mode: raw.info.mode,
          agent: raw.info.agent,
          cost: raw.info.cost,
          tokens: raw.info.tokens,
          error: raw.info.error,
          outcome: raw.info.outcome ?? raw.outcome ?? raw.finish,
          interrupted: true
        }
        : raw.info;
      return {
        info: normalizedInfo,
        parts: legacyParts
      };
    }

    // 2. OpenCode v2 扁平消息结构：{ type: 'user' | 'assistant', id, text, content[], metadata, time }
    const resolvedRole: MessageRole | undefined =
      raw.type === 'user' || raw.role === 'user'
        ? 'user'
        : (raw.type === 'assistant' || raw.role === 'assistant'
          ? 'assistant'
          : (raw.type === 'system' || raw.role === 'system' ? 'system' : undefined));

    if (resolvedRole === undefined) {
      return undefined;
    }

    const msgId: string =
      (typeof raw.id === 'string' && raw.id.length > 0)
        ? raw.id
        : `${resolvedRole}_${indexHint}`;
    const sid: string =
      (typeof raw.sessionID === 'string' && raw.sessionID.length > 0)
        ? raw.sessionID
        : fallbackSessionId;

    const resolvedOutcome: string | undefined = raw.outcome ?? raw.finish;
    const isSelfInterrupted: boolean =
      LanOpenCodeClient.isInterruptedOutcome(resolvedOutcome) ||
      LanOpenCodeClient.isInterruptedOutcome(raw.error?.name);

    const info: MessageInfoDto = {
      id: msgId,
      sessionID: sid,
      role: resolvedRole,
      time: raw.time,
      parentID: raw.parentID,
      modelID: raw.modelID,
      providerID: raw.providerID,
      agent: raw.agent,
      error: raw.error,
      outcome: resolvedOutcome,
      interrupted: isSelfInterrupted ? true : undefined
    };

    if (resolvedRole === 'user') {
      const userText: string = LanOpenCodeClient.resolveV2UserText(raw);
      const userParts: MessagePartDto[] = [];
      if (userText.length > 0) {
        userParts.push({
          id: `${msgId}:text:0`,
          sessionID: sid,
          messageID: msgId,
          type: 'text',
          ordinal: 0,
          text: userText
        });
      }
      return {
        info: info,
        parts: userParts
      };
    }

    // assistant / system：遍历 v2 content[]（兜底 parts[]）
    const normalizedParts: MessagePartDto[] = [];
    if (raw.content !== undefined && Array.isArray(raw.content)) {
      let reasoningOrd: number = 0;
      let textOrd: number = 0;
      let toolOrd: number = 0;

      for (let i: number = 0; i < raw.content.length; i++) {
        const item: RawAssistantContentItemDto = raw.content[i];
        const itemType: string = item.type ?? '';

        if (itemType === 'reasoning') {
          const rText: string = typeof item.text === 'string' ? item.text : '';
          if (rText.trim().length === 0) {
            // 空思考或加密摘要（如 reasoning.encrypted）直接跳过不生成思考块
            continue;
          }
          const ord: number = item.ordinal !== undefined ? item.ordinal : reasoningOrd;
          reasoningOrd = Math.max(reasoningOrd + 1, ord + 1);
          normalizedParts.push({
            id: item.id ?? `${msgId}:reasoning:${ord}`,
            sessionID: sid,
            messageID: msgId,
            type: 'reasoning',
            ordinal: ord,
            text: rText,
            time: item.time
          });
        } else if (itemType === 'text') {
          const tText: string = typeof item.text === 'string' ? item.text : '';
          const ord: number = item.ordinal !== undefined ? item.ordinal : textOrd;
          textOrd = Math.max(textOrd + 1, ord + 1);
          normalizedParts.push({
            id: item.id ?? `${msgId}:text:${ord}`,
            sessionID: sid,
            messageID: msgId,
            type: 'text',
            ordinal: ord,
            text: tText,
            time: item.time
          });
        } else if (itemType === 'tool') {
          const callId: string = item.id ?? item.callID ?? `${msgId}:tool:${toolOrd}`;
          toolOrd++;
          const toolName: string = item.name ?? item.tool ?? 'tool';
          const normalizedState: ToolStateDto = LanOpenCodeClient.normalizeToolState(item.state);
          normalizedParts.push({
            id: callId,
            sessionID: sid,
            messageID: msgId,
            type: 'tool',
            tool: toolName,
            name: toolName,
            callID: callId,
            state: normalizedState,
            time: item.time
          });
        }
      }
    } else if (raw.parts !== undefined && Array.isArray(raw.parts)) {
      for (let i: number = 0; i < raw.parts.length; i++) {
        const p: MessagePartDto = raw.parts[i];
        if (p.type === 'reasoning') {
          const rText: string = typeof p.text === 'string' ? p.text : '';
          if (rText.trim().length === 0) {
            continue;
          }
        }
        normalizedParts.push(LanOpenCodeClient.normalizeSingleLegacyPart(p));
      }
    } else if (typeof raw.text === 'string' && raw.text.length > 0) {
      normalizedParts.push({
        id: `${msgId}:text:0`,
        sessionID: sid,
        messageID: msgId,
        type: 'text',
        ordinal: 0,
        text: raw.text
      });
    }

    return {
      info: info,
      parts: normalizedParts
    };
  }

  private static resolveV2UserText(raw: RawSessionMessageItemDto): string {
    if (typeof raw.text === 'string' && raw.text.length > 0) {
      return raw.text;
    }
    if (raw.metadata !== undefined && typeof raw.metadata.displayText === 'string' && raw.metadata.displayText.length > 0) {
      return raw.metadata.displayText;
    }
    if (raw.parts !== undefined && Array.isArray(raw.parts)) {
      const segments: string[] = [];
      for (let i: number = 0; i < raw.parts.length; i++) {
        const p: MessagePartDto = raw.parts[i];
        if (p.type === 'text' && typeof p.text === 'string' && p.text.length > 0) {
          segments.push(p.text);
        }
      }
      if (segments.length > 0) {
        return segments.join('\n');
      }
    }
    return '';
  }

  /**
   * 归一化工具状态：拼接 state.content[] 中 type === 'text' 的文本（兜底 state.output），
   * 并提取 state.metadata.exit / truncated / files 摘要。
   */
  public static normalizeToolState(rawState?: ToolStateDto, fallbackStatus: ToolRunStatus = 'running'): ToolStateDto {
    const status: ToolRunStatus =
      rawState !== undefined &&
      (rawState.status === 'pending' ||
        rawState.status === 'running' ||
        rawState.status === 'completed' ||
        rawState.status === 'error')
        ? rawState.status
        : fallbackStatus;

    const joinedContentText: string = LanOpenCodeClient.extractToolContentText(rawState?.content);
    const resolvedOutput: string | undefined =
      joinedContentText.length > 0 ? joinedContentText : rawState?.output;

    let exitCode: number | undefined = rawState?.exitCode;
    let truncated: boolean | undefined = rawState?.truncated;
    let files: ToolFileSummaryDto[] | undefined = rawState?.files;

    if (rawState?.metadata !== undefined) {
      const metaObj: ToolMetadataDto = rawState.metadata as Object as ToolMetadataDto;
      if (exitCode === undefined && typeof metaObj.exit === 'number') {
        exitCode = metaObj.exit;
      }
      if (truncated === undefined && typeof metaObj.truncated === 'boolean') {
        truncated = metaObj.truncated;
      }
      if (files === undefined && metaObj.files !== undefined && Array.isArray(metaObj.files)) {
        const normalizedFiles: ToolFileSummaryDto[] = [];
        for (let i: number = 0; i < metaObj.files.length; i++) {
          const f: ToolFileSummaryDto = metaObj.files[i];
          const resolvedPath: string =
            (typeof f.path === 'string' && f.path.length > 0)
              ? f.path
              : (typeof f.file === 'string' ? f.file : '');
          normalizedFiles.push({
            path: resolvedPath,
            file: resolvedPath,
            patch: f.patch ?? f.diff,
            diff: f.diff ?? f.patch,
            additions: f.additions,
            deletions: f.deletions,
            status: f.status
          });
        }
        files = normalizedFiles;
      }
    }

    return {
      status: status,
      input: rawState?.input,
      raw: rawState?.raw,
      content: rawState?.content,
      output: resolvedOutput,
      title: rawState?.title,
      error: rawState?.error,
      metadata: rawState?.metadata,
      exitCode: exitCode,
      truncated: truncated,
      files: files,
      time: rawState?.time
    };
  }

  private static extractToolContentText(content?: ToolOutputContentDto[]): string {
    if (content === undefined || !Array.isArray(content) || content.length === 0) {
      return '';
    }
    const textChunks: string[] = [];
    for (let i: number = 0; i < content.length; i++) {
      const item: ToolOutputContentDto = content[i];
      if (item !== undefined && item.type === 'text' && typeof item.text === 'string') {
        textChunks.push(item.text);
      }
    }
    return textChunks.join('\n');
  }

  private static normalizeModelItem(raw?: RawModelInfoDto): ModelInfoDto | undefined {
    if (raw === undefined || raw.enabled === false) {
      return undefined;
    }

    const rawId: string = typeof raw.id === 'string' ? raw.id.trim() : '';
    const rawModelId: string = typeof raw.modelID === 'string' ? raw.modelID.trim() : '';
    const resolvedId: string = rawId.length > 0 ? rawId : rawModelId;
    if (resolvedId.length === 0) {
      return undefined;
    }

    const resolvedModelId: string = rawModelId.length > 0 ? rawModelId : resolvedId;
    const resolvedProviderId: string = typeof raw.providerID === 'string' ? raw.providerID.trim() : '';
    const rawName: string = typeof raw.name === 'string' ? raw.name.trim() : '';
    const resolvedName: string = rawName.length > 0 ? rawName : resolvedModelId;
    const resolvedStatus: string | undefined =
      (typeof raw.status === 'string' && raw.status.trim().length > 0) ? raw.status.trim() : undefined;

    let normalizedLimit: ModelLimitDto | undefined = undefined;
    if (raw.limit !== undefined && typeof raw.limit === 'object') {
      const hasContext: boolean = typeof raw.limit.context === 'number' && raw.limit.context > 0;
      const hasOutput: boolean = typeof raw.limit.output === 'number' && raw.limit.output > 0;
      const hasInput: boolean = typeof raw.limit.input === 'number' && raw.limit.input > 0;
      if (hasContext || hasOutput || hasInput) {
        normalizedLimit = {
          context: hasContext ? raw.limit.context : undefined,
          output: hasOutput ? raw.limit.output : undefined,
          input: hasInput ? raw.limit.input : undefined
        };
      }
    }

    const normalizedVariants: string[] | undefined = LanOpenCodeClient.normalizeModelVariants(raw.variants);

    return {
      id: resolvedId,
      modelID: resolvedModelId,
      providerID: resolvedProviderId,
      name: resolvedName,
      enabled: true,
      status: resolvedStatus,
      limit: normalizedLimit,
      variants: normalizedVariants
    };
  }

  private static normalizeModelVariants(rawVariants?: Object): string[] | undefined {
    if (rawVariants === undefined || rawVariants === null) {
      return undefined;
    }

    const out: string[] = [];
    if (Array.isArray(rawVariants)) {
      const arr: Object[] = rawVariants as Object[];
      for (let i: number = 0; i < arr.length; i++) {
        const entry: Object = arr[i];
        if (typeof entry === 'string') {
          const trimmed: string = entry.trim();
          if (trimmed.length > 0 && out.indexOf(trimmed) < 0) {
            out.push(trimmed);
          }
        } else if (entry !== undefined && entry !== null && typeof entry === 'object') {
          const obj: RawVariantObjectDto = entry as RawVariantObjectDto;
          const label: string = (obj.id ?? obj.name ?? obj.value ?? '').trim();
          if (label.length > 0 && out.indexOf(label) < 0) {
            out.push(label);
          }
        }
      }
      return out.length > 0 ? out : undefined;
    }

    if (typeof rawVariants === 'object') {
      const keys: string[] = Object.keys(rawVariants);
      for (let i: number = 0; i < keys.length; i++) {
        const k: string = keys[i].trim();
        if (k.length > 0 && out.indexOf(k) < 0) {
          out.push(k);
        }
      }
      return out.length > 0 ? out : undefined;
    }

    return undefined;
  }

  private static extractModelIdentity(props?: SseWirePropertiesDto): ExtractedModelIdentity {
    if (props === undefined) {
      return {};
    }

    let modelId: string | undefined = undefined;
    let providerId: string | undefined = undefined;
    let modelName: string | undefined = undefined;

    if (props.model !== undefined) {
      if (typeof props.model === 'string') {
        const trimmed: string = props.model.trim();
        if (trimmed.length > 0) {
          const slashIdx: number = trimmed.indexOf('/');
          if (slashIdx > 0 && slashIdx < trimmed.length - 1) {
            providerId = trimmed.slice(0, slashIdx).trim();
            modelId = trimmed.slice(slashIdx + 1).trim();
          } else {
            modelId = trimmed;
          }
        }
      } else {
        const modelObj: SseStepModelDto = props.model as SseStepModelDto;
        if (typeof modelObj.id === 'string' && modelObj.id.trim().length > 0) {
          modelId = modelObj.id.trim();
        } else if (typeof modelObj.modelID === 'string' && modelObj.modelID.trim().length > 0) {
          modelId = modelObj.modelID.trim();
        }
        if (typeof modelObj.providerID === 'string' && modelObj.providerID.trim().length > 0) {
          providerId = modelObj.providerID.trim();
        }
        if (typeof modelObj.name === 'string' && modelObj.name.trim().length > 0) {
          modelName = modelObj.name.trim();
        }
      }
    }

    if (modelId === undefined && typeof props.modelID === 'string' && props.modelID.trim().length > 0) {
      modelId = props.modelID.trim();
    }
    if (providerId === undefined && typeof props.providerID === 'string' && props.providerID.trim().length > 0) {
      providerId = props.providerID.trim();
    }
    if (modelName === undefined && typeof props.name === 'string' && props.name.trim().length > 0) {
      modelName = props.name.trim();
    }

    let displayLabel: string | undefined = modelName;
    if (displayLabel === undefined) {
      if (providerId !== undefined && modelId !== undefined) {
        displayLabel = `${providerId}/${modelId}`;
      } else {
        displayLabel = modelId;
      }
    }

    return {
      modelId: modelId,
      providerId: providerId,
      modelName: modelName,
      displayLabel: displayLabel
    };
  }

  private static extractStepModelName(model?: string | SseStepModelDto): string | undefined {
    if (model === undefined) {
      return undefined;
    }
    if (typeof model === 'string') {
      return model;
    }
    const provider: string = typeof model.providerID === 'string' ? model.providerID : '';
    const modelId: string = model.modelID ?? model.id ?? model.name ?? '';
    if (provider.length > 0 && modelId.length > 0) {
      return `${provider}/${modelId}`;
    }
    return modelId.length > 0 ? modelId : undefined;
  }

  private static normalizeErrorField(err?: MessageErrorDto | string): MessageErrorDto | undefined {
    if (err === undefined) {
      return undefined;
    }
    if (typeof err === 'string') {
      return {
        name: 'Error',
        message: err
      };
    }
    return err;
  }

  private static extractErrorMessageText(err?: MessageErrorDto | string): string | undefined {
    if (err === undefined) {
      return undefined;
    }
    if (typeof err === 'string') {
      return err;
    }
    if (typeof err.message === 'string' && err.message.length > 0) {
      return err.message;
    }
    if (err.data !== undefined && typeof err.data.message === 'string' && err.data.message.length > 0) {
      return err.data.message;
    }
    return err.name;
  }

  private static normalizeFormRequestDto(
    raw: RawFormRequestDto,
    fallbackSessionId?: string
  ): FormRequestDto | undefined {
    const id: string | undefined = raw.id ?? raw.formID;
    const sessionId: string | undefined = raw.sessionID ?? fallbackSessionId;
    if (id === undefined || id.length === 0 || sessionId === undefined || sessionId.length === 0) {
      return undefined;
    }

    const fields: FormFieldDto[] = [];
    if (raw.fields !== undefined && Array.isArray(raw.fields)) {
      for (let i: number = 0; i < raw.fields.length; i++) {
        const f: RawFormFieldDto = raw.fields[i];
        const key: string =
          (typeof f.key === 'string' && f.key.length > 0)
            ? f.key
            : ((typeof f.name === 'string' && f.name.length > 0)
              ? f.name
              : ((typeof f.id === 'string' && f.id.length > 0) ? f.id : `field_${i}`));
        const label: string =
          (typeof f.label === 'string' && f.label.length > 0)
            ? f.label
            : ((typeof f.title === 'string' && f.title.length > 0) ? f.title : key);

        let normalizedOptions: FormFieldOptionDto[] | undefined = undefined;
        if (f.options !== undefined && Array.isArray(f.options)) {
          normalizedOptions = [];
          for (let j: number = 0; j < f.options.length; j++) {
            const rawOpt: Object = f.options[j];
            if (typeof rawOpt === 'string') {
              normalizedOptions.push({ label: rawOpt, value: rawOpt });
            } else if (rawOpt !== undefined && typeof rawOpt === 'object') {
              const objOpt: RawOptionObjectDto = rawOpt as RawOptionObjectDto;
              const optValue: string = objOpt.value ?? objOpt.id ?? objOpt.label ?? objOpt.title ?? '';
              const optLabel: string = objOpt.label ?? objOpt.title ?? optValue;
              if (optValue.length > 0 || optLabel.length > 0) {
                normalizedOptions.push({
                  label: optLabel,
                  value: optValue.length > 0 ? optValue : optLabel,
                  description: objOpt.description
                });
              }
            }
          }
        }

        const supportsCustom: boolean | undefined = f.custom !== undefined ? f.custom : f.allowCustom;
        fields.push({
          key: key,
          label: label,
          description: f.description,
          type: f.type,
          required: f.required,
          placeholder: f.placeholder,
          defaultValue: f.defaultValue,
          multiple: f.multiple,
          custom: supportsCustom,
          allowCustom: supportsCustom,
          options: normalizedOptions
        });
      }
    }

    const title: string = (typeof raw.title === 'string' && raw.title.trim().length > 0)
      ? raw.title.trim()
      : '需要您确认或填写';

    return {
      id: id,
      sessionID: sessionId,
      title: title,
      description: raw.description,
      metadata: raw.metadata,
      fields: fields,
      time: raw.time
    };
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
