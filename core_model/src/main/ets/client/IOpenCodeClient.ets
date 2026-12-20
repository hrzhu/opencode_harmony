import {
  CreateSessionRequestDto,
  FileDiffDto,
  FormRequestDto,
  HealthCheckResult,
  MessageErrorDto,
  MessageInfoDto,
  MessagePartDto,
  ModelInfoDto,
  PermissionDecision,
  PermissionRequestDto,
  PromptAsyncOptionsDto,
  SessionDto,
  SessionMessageEnvelopeDto,
  SessionStatusDto
} from '../dto/OpenCodeDtos';

/**
 * SSE 长连接生命周期状态（遵循 PRD 第 4.2 节）
 */
export type SseConnectionState =
  | 'DISCONNECTED'
  | 'CONNECTING'
  | 'CONNECTED'
  | 'RECONNECTING'
  | 'SUSPENDED_BACKGROUND'
  | 'FATAL_AUTH_ERROR';

/**
 * 归一化 SSE 事件类型枚举值（完整覆盖 OpenCode v2 实测事件并保留旧版兼容）
 */
export type NormalizedSseEventKind =
  | 'server.connected'
  | 'server.heartbeat'
  | 'session.updated'
  | 'session.deleted'
  | 'session.status'
  | 'session.diff'
  | 'session.error'
  | 'session.inbox.enqueued'
  | 'session.model.selected'
  | 'session.step.started'
  | 'session.step.ended'
  | 'session.reasoning.started'
  | 'session.reasoning.delta'
  | 'session.reasoning.ended'
  | 'session.text.started'
  | 'session.text.delta'
  | 'session.text.ended'
  | 'session.tool.updated'
  | 'form.created'
  | 'form.replied'
  | 'message.updated'
  | 'message.removed'
  | 'message.text.delta'
  | 'message.part.updated'
  | 'message.part.removed'
  | 'permission.asked'
  | 'permission.replied'
  | 'raw.unknown';

/**
 * OpenCode v2 工具生命周期阶段标识
 */
export type ToolLifecyclePhase =
  | 'input_started'
  | 'called'
  | 'progress'
  | 'success'
  | 'error';

/**
 * 文本增量通道来源标识
 * - delta: 来自服务端 session.*.delta / message.part.delta 主通道
 * - updated_diff: 来自 message.part.updated 全量文本长度差分兜底通道
 */
export type TextDeltaChannelSource = 'delta' | 'updated_diff';

/**
 * 统一归一化后的 OpenCode 实时事件模型
 * 屏蔽 /api/event、/event 与 /global/event 包裹差异及 v2 / 旧版字段差异
 */
export interface NormalizedSseEvent {
  kind: NormalizedSseEventKind;
  rawType: string;
  directory?: string;
  lastEventId?: string;
  sessionId?: string;
  messageId?: string;
  partId?: string;
  partOrdinal?: number;

  // session.updated / session.deleted
  session?: SessionDto;

  // session.status / session.execution.*
  sessionStatus?: SessionStatusDto;
  executionOutcome?: string;

  // session.inbox.enqueued
  inboxId?: string;
  inboxText?: string;

  // session.step.started / session.step.ended / session.model.selected
  agent?: string;
  model?: string;
  modelId?: string;
  providerId?: string;
  modelName?: string;
  finish?: string;

  // session.diff
  diffs?: FileDiffDto[];

  // session.error
  error?: MessageErrorDto;

  // message.updated
  messageInfo?: MessageInfoDto;

  // session.reasoning.* / session.text.* / message.text.delta
  field?: string;
  deltaText?: string;
  finalText?: string;
  deltaSource?: TextDeltaChannelSource;

  // session.tool.updated / message.part.updated
  part?: MessagePartDto;
  toolLifecyclePhase?: ToolLifecyclePhase;
  toolCallId?: string;
  toolName?: string;

  // form.created / form.replied
  formRequest?: FormRequestDto;
  formId?: string;
  formAnswer?: Record<string, string>;

  // permission.asked
  permissionRequest?: PermissionRequestDto;

  // permission.replied
  permissionRequestId?: string;
  permissionReply?: PermissionDecision;
}

/**
 * SSE 致命错误（如 401 / 403 / 404 鉴权或端点致命失败，停止退避重试）
 */
export interface SseFatalError {
  statusCode: number;
  message: string;
  isAuthError: boolean;
}

/**
 * OpenCode 客户端实时事件与重连对账回调契约
 */
export interface OpenCodeEventListener {
  onEvent: (event: NormalizedSseEvent) => void;
  onStateChanged?: (state: SseConnectionState) => void;
  onReconcileNeeded?: () => void;
  onFatalError?: (error: SseFatalError) => void;
}

/**
 * OpenCode 局域网服务端统一客户端抽象接口（覆盖 PRD 4.1 节 API-01 ~ API-10 及 4.2 节 SSE）
 */
export interface IOpenCodeClient {
  /**
   * 获取当前客户端绑定的归一化局域网 Base URL
   */
  getBaseUrl(): string;

  /**
   * 获取当前客户端绑定的可选工作区目录
   */
  getDirectory(): string | undefined;

  /**
   * 动态切换可选工作区目录（x-opencode-directory）
   */
  setDirectory(directory?: string): void;

  /**
   * API-01: GET /global/health 连通性与版本探测
   */
  checkHealth(): Promise<HealthCheckResult>;

  /**
   * API-02: GET /session 拉取会话列表（按 time.updated 倒序）
   */
  listSessions(): Promise<SessionDto[]>;

  /**
   * API-03: POST /session 创建新会话
   */
  createSession(request?: CreateSessionRequestDto): Promise<SessionDto>;

  /**
   * API-04: GET /session/status 批量获取各会话运行态
   */
  getSessionStatuses(): Promise<Record<string, SessionStatusDto>>;

  /**
   * API-05: GET /session/:id/message 拉取会话完整历史消息与 Parts 快照
   */
  getSessionMessages(sessionId: string): Promise<SessionMessageEnvelopeDto[]>;

  /**
   * API-06: POST /session/:id/prompt_async 异步发送用户文本或斜杠命令（返回 204）
   */
  promptAsync(sessionId: string, text: string, options?: PromptAsyncOptionsDto): Promise<void>;

  /**
   * API-07: POST /session/:id/abort 中断正在生成的会话任务
   */
  abortSession(sessionId: string): Promise<boolean>;

  /**
   * API-08: GET /session/:id/diff 获取会话代码变更列表
   */
  getSessionDiff(sessionId: string): Promise<FileDiffDto[]>;

  /**
   * API-09: GET /permission 拉取服务端所有待处理权限请求
   */
  listPendingPermissions(): Promise<PermissionRequestDto[]>;

  /**
   * API-10: POST /permission/:requestID/reply 提交权限审批决策（旧版兼容）
   */
  replyPermission(requestId: string, reply: PermissionDecision, message?: string): Promise<void>;

  /**
   * API-10 v2: POST /session/:sessionID/form/:formID/reply 提交交互表单回复
   */
  replyForm(sessionId: string, formId: string, answer: Record<string, string>): Promise<void>;

  /**
   * API-12: GET /model 拉取当前工作区可用模型列表（过滤 enabled === false）
   */
  listModels(workspaceDirectory?: string): Promise<ModelInfoDto[]>;

  /**
   * API-13: POST /session/:sessionID/model 切换当前会话模型
   */
  selectSessionModel(sessionId: string, modelId: string, providerId: string): Promise<void>;

  /**
   * 启动 SSE 实时事件监听（自动重连与对账回调）
   */
  connectSse(listener: OpenCodeEventListener): void;

  /**
   * 主动断开 SSE 连接
   */
  disconnectSse(): void;

  /**
   * 获取当前 SSE 连接状态
   */
  getSseState(): SseConnectionState;

  /**
   * 通知应用切回前台（取消 5 秒挂起计时或立即恢复重连）
   */
  notifyAppForeground(): void;

  /**
   * 通知应用切入后台（启动 5 秒宽限期后进入 SUSPENDED_BACKGROUND）
   */
  notifyAppBackground(): void;

  /**
   * 销毁客户端并释放底层 RCP Session 与网络监听资源
   */
  dispose(): void;
}
