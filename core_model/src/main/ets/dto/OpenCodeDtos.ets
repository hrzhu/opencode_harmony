/**
 * OpenCode 服务端 REST 与 SSE 严格类型 DTO（零系统 Kit 依赖，禁止 any/unknown）
 */

/**
 * 会话运行态枚举值（API-04 GET /session/status & SSE session.status）
 */
export type SessionRunState = 'idle' | 'busy' | 'retry';

/**
 * 消息角色
 */
export type MessageRole = 'user' | 'assistant' | 'system';

/**
 * 工具调用执行状态
 */
export type ToolRunStatus = 'pending' | 'running' | 'completed' | 'error';

/**
 * 权限审批决策值（API-10 POST /permission/:requestID/reply）
 */
export type PermissionDecision = 'once' | 'always' | 'reject';

/**
 * 代码变更文件状态
 */
export type FileDiffStatus = 'added' | 'modified' | 'deleted' | 'renamed';

/**
 * API-01: 连通性与鉴权探测结果（通过 GET /api/session 探测）
 */
export interface GlobalHealthDto {
  healthy: boolean;
  version: string;
}

/**
 * 连通性探测与鉴权检查封装结果
 */
export interface HealthCheckResult {
  reachable: boolean;
  requiresAuth: boolean;
  statusCode: number;
  rttMs: number;
  contentType?: string;
  health?: GlobalHealthDto;
}

/**
 * 会话工作区位置元数据（GET /api/session -> location.directory）
 */
export interface SessionLocationDto {
  directory?: string;
}

/**
 * 会话列表分页游标元数据（GET /api/session -> cursor）
 */
export interface SessionCursorDto {
  previous?: string | null;
  next?: string | null;
}

/**
 * 会话时间戳信息（v2 额外提供 busy / idle 时间戳维护会话运行态）
 */
export interface SessionTimeDto {
  created: number;
  updated: number;
  busy?: number;
  idle?: number;
  compacting?: number;
  archived?: number;
}

/**
 * 会话代码变更统计摘要
 */
export interface SessionSummaryDto {
  additions: number;
  deletions: number;
  files: number;
  diffs?: FileDiffDto[];
}

/**
 * 会话分享链接元数据
 */
export interface SessionShareDto {
  url: string;
}

/**
 * 会话回滚点元数据
 */
export interface SessionRevertDto {
  messageID: string;
  partID?: string;
  snapshot?: string;
  diff?: string;
}

/**
 * 会话模型轻量引用（SessionDto.model 兼容字段）
 */
export interface SessionModelRefDto {
  id?: string;
  modelID?: string;
  providerID?: string;
  name?: string;
}

/**
 * API-02 / API-03: 会话实体 DTO（GET /api/session, POST /api/session）
 */
export interface SessionDto {
  id: string;
  projectID?: string;
  directory?: string;
  location?: SessionLocationDto;
  parentID?: string;
  title: string;
  version?: string;
  time: SessionTimeDto;
  summary?: SessionSummaryDto;
  share?: SessionShareDto;
  revert?: SessionRevertDto;
  model?: SessionModelRefDto;
}

/**
 * API-02: GET /api/session 分页包裹响应体
 */
export interface SessionListPageDto {
  data?: SessionDto[];
  cursor?: SessionCursorDto;
}

/**
 * API-03: POST /session 创建会话请求体
 */
export interface CreateSessionRequestDto {
  title?: string;
  parentID?: string;
}

/**
 * API-04: GET /session/status 单会话运行状态 DTO
 */
export interface SessionStatusDto {
  type: SessionRunState;
  attempt?: number;
  message?: string;
  next?: number;
}

/**
 * 消息时间戳信息
 */
export interface MessageTimeDto {
  created: number;
  completed?: number;
}

/**
 * Token 缓存统计
 */
export interface TokenCacheDto {
  read: number;
  write: number;
}

/**
 * 消息 Token 消耗统计
 */
export interface MessageTokensDto {
  input: number;
  output: number;
  reasoning: number;
  cache?: TokenCacheDto;
}

/**
 * 消息错误详情数据
 */
export interface MessageErrorDataDto {
  message?: string;
  statusCode?: number;
  isRetryable?: boolean;
}

/**
 * 消息/会话错误结构
 */
export interface MessageErrorDto {
  name: string;
  message?: string;
  data?: MessageErrorDataDto;
}

/**
 * 消息元信息 DTO
 */
export interface MessageInfoDto {
  id: string;
  sessionID: string;
  role: MessageRole;
  time?: MessageTimeDto;
  parentID?: string;
  modelID?: string;
  providerID?: string;
  mode?: string;
  agent?: string;
  cost?: number;
  tokens?: MessageTokensDto;
  error?: MessageErrorDto;
  /**
   * 所属回合结束原因（如 OpenCode v2 idle.outcome: succeeded / interrupted / aborted / failed）
   */
  outcome?: string;
  /**
   * 该助手回复是否被用户中断
   */
  interrupted?: boolean;
}

/**
 * 工具状态时间范围
 */
export interface ToolTimeDto {
  start?: number;
  end?: number;
  compacted?: number;
}

/**
 * OpenCode v2 工具输出分片项（state.content[] / session.tool.success content[]）
 */
export interface ToolOutputContentDto {
  type: string;
  text?: string;
}

/**
 * OpenCode v2 工具文件变更摘要（state.metadata.files[]）
 */
export interface ToolFileSummaryDto {
  path?: string;
  file?: string;
  patch?: string;
  diff?: string;
  additions?: number;
  deletions?: number;
  status?: FileDiffStatus;
}

/**
 * OpenCode v2 工具执行元数据摘要
 */
export interface ToolMetadataDto {
  exit?: number;
  truncated?: boolean;
  files?: ToolFileSummaryDto[];
  output?: string;
  title?: string;
  command?: string;
  path?: string;
}

/**
 * 工具执行状态 DTO
 */
export interface ToolStateDto {
  status: ToolRunStatus;
  input?: Record<string, Object>;
  raw?: string;
  content?: ToolOutputContentDto[];
  output?: string;
  title?: string;
  error?: string;
  metadata?: Record<string, Object>;
  exitCode?: number;
  truncated?: boolean;
  files?: ToolFileSummaryDto[];
  time?: ToolTimeDto;
}

/**
 * Part 时间范围
 */
export interface PartTimeDto {
  start?: number;
  end?: number;
}

/**
 * 消息分片（Part）DTO
 * 覆盖 text / reasoning / tool / patch / file / step-start / step-finish 等类型
 */
export interface MessagePartDto {
  id: string;
  sessionID: string;
  messageID: string;
  type: string;
  ordinal?: number;
  text?: string;
  tool?: string;
  name?: string;
  callID?: string;
  state?: ToolStateDto;
  files?: string[];
  hash?: string;
  reason?: string;
  snapshot?: string;
  time?: PartTimeDto;
}

/**
 * OpenCode v2 助手消息 content[] 原始分片结构
 */
export interface RawAssistantContentItemDto {
  id?: string;
  callID?: string;
  type?: string;
  ordinal?: number;
  text?: string;
  name?: string;
  tool?: string;
  state?: ToolStateDto;
  time?: PartTimeDto;
}

/**
 * OpenCode v2 用户消息 metadata 结构
 */
export interface RawUserMessageMetadataDto {
  displayText?: string;
  inboxID?: string;
}

/**
 * API-05: GET /session/:id/message 返回的单条消息包裹结构
 */
export interface SessionMessageEnvelopeDto {
  info: MessageInfoDto;
  parts: MessagePartDto[];
}

/**
 * API-05: GET /api/session/:id/message 解析后的分页/元信息结果
 */
export interface SessionMessagesResultDto {
  messages: SessionMessageEnvelopeDto[];
  cursor?: SessionCursorDto;
  endedWithIdle: boolean;
  latestIdleOutcome?: string;
}

/**
 * API-05 服务端兼容解析结构（兼容 v2 扁平 { type: 'user'|'assistant'|'idle', text, content[] } 与旧版 { info, parts }）
 */
export interface RawSessionMessageItemDto {
  info?: MessageInfoDto;
  parts?: MessagePartDto[];
  id?: string;
  sessionID?: string;
  role?: MessageRole;
  type?: string;
  text?: string;
  content?: RawAssistantContentItemDto[];
  metadata?: RawUserMessageMetadataDto;
  outcome?: string;
  finish?: string;
  inboxID?: string;
  time?: MessageTimeDto;
  parentID?: string;
  modelID?: string;
  providerID?: string;
  agent?: string;
  error?: MessageErrorDto;
}

/**
 * API-05: GET /api/session/:id/message 分页包裹响应体
 */
export interface SessionMessageListPageDto {
  data?: RawSessionMessageItemDto[];
  cursor?: SessionCursorDto;
}

/**
 * API-06 v2: POST /api/session/:id/prompt 扁平请求体
 */
export interface PromptV2RequestDto {
  text: string;
  id: string;
  agent?: string;
  model?: PromptModelSpecDto;
}

/**
 * API-07 v2: POST /api/session/:id/interrupt?resume=true 空 JSON 请求体
 */
export interface SessionInterruptRequestDto {
}

/**
 * API-06: POST /session/:id/prompt_async 输入分片
 */
export interface PromptTextPartInputDto {
  type: 'text';
  text: string;
}

/**
 * API-06: 指定模型参数
 */
export interface PromptModelSpecDto {
  providerID: string;
  modelID: string;
}

/**
 * API-06: POST /session/:id/prompt_async 可选扩展项
 */
export interface PromptAsyncOptionsDto {
  messageID?: string;
  model?: PromptModelSpecDto;
  agent?: string;
  noReply?: boolean;
  system?: string;
}

/**
 * API-06: POST /session/:id/prompt_async 完整请求体
 */
export interface PromptAsyncRequestDto {
  messageID?: string;
  model?: PromptModelSpecDto;
  agent?: string;
  noReply?: boolean;
  system?: string;
  parts: PromptTextPartInputDto[];
}

/**
 * API-08: GET /session/:id/diff 单文件变更 DTO
 * 同时兼容 diff / patch 统一补丁字段与 before / after 全文降级字段
 */
export interface FileDiffDto {
  file: string;
  path?: string;
  status?: FileDiffStatus;
  additions?: number;
  deletions?: number;
  diff?: string;
  patch?: string;
  before?: string;
  after?: string;
}

/**
 * 权限请求关联的工具调用引用
 */
export interface PermissionToolRefDto {
  messageID: string;
  callID: string;
}

/**
 * 权限请求时间戳
 */
export interface PermissionTimeDto {
  created: number;
}

/**
 * API-09 & SSE permission.asked: 待审批权限请求 DTO
 * 兼容新版 { id, sessionID, permission, patterns } 与旧版 { id, sessionID, type, pattern, title }
 */
export interface PermissionRequestDto {
  id: string;
  sessionID: string;
  permission: string;
  type?: string;
  title?: string;
  patterns: string[];
  metadata?: Record<string, Object>;
  always?: string[];
  tool?: PermissionToolRefDto;
  time?: PermissionTimeDto;
}

/**
 * 服务端权限请求原始线格式（用于安全反序列化归一化）
 */
export interface RawPermissionRequestDto {
  id?: string;
  requestID?: string;
  sessionID?: string;
  permission?: string;
  type?: string;
  title?: string;
  patterns?: string[];
  pattern?: string;
  metadata?: Record<string, Object>;
  always?: string[];
  tool?: PermissionToolRefDto;
  time?: PermissionTimeDto;
}

/**
 * API-10: POST /permission/:requestID/reply 请求体
 */
export interface PermissionReplyRequestDto {
  reply: PermissionDecision;
  message?: string;
}

/**
 * OpenCode v2 交互表单选项 DTO（form.created -> fields[].options[]）
 */
export interface FormFieldOptionDto {
  label: string;
  value: string;
  description?: string;
}

/**
 * OpenCode v2 交互表单字段 DTO
 */
export interface FormFieldDto {
  key: string;
  label: string;
  description?: string;
  type?: string;
  required?: boolean;
  placeholder?: string;
  defaultValue?: string;
  multiple?: boolean;
  custom?: boolean;
  allowCustom?: boolean;
  options?: FormFieldOptionDto[];
}

/**
 * OpenCode v2 交互表单原始字段线格式（兼容 key/name/id、label/title、string/object options）
 */
export interface RawFormFieldDto {
  key?: string;
  name?: string;
  id?: string;
  label?: string;
  title?: string;
  description?: string;
  type?: string;
  required?: boolean;
  placeholder?: string;
  defaultValue?: string;
  multiple?: boolean;
  custom?: boolean;
  allowCustom?: boolean;
  options?: Object[];
}

/**
 * OpenCode v2 交互表单请求 DTO（SSE form.created）
 */
export interface FormRequestDto {
  id: string;
  sessionID: string;
  title: string;
  description?: string;
  metadata?: Record<string, Object>;
  fields: FormFieldDto[];
  time?: PermissionTimeDto;
}

/**
 * OpenCode v2 交互表单原始线格式
 */
export interface RawFormRequestDto {
  id?: string;
  formID?: string;
  sessionID?: string;
  title?: string;
  description?: string;
  metadata?: Record<string, Object>;
  fields?: RawFormFieldDto[];
  time?: PermissionTimeDto;
}

/**
 * OpenCode v2 模型上下文与输出上限元数据（GET /api/model -> limit）
 */
export interface ModelLimitDto {
  context?: number;
  output?: number;
  input?: number;
}

/**
 * API-12: OpenCode v2 可用模型项归一化 DTO（GET /api/model）
 */
export interface ModelInfoDto {
  id: string;
  modelID: string;
  providerID: string;
  name: string;
  enabled: boolean;
  status?: string;
  limit?: ModelLimitDto;
  variants?: string[];
}

/**
 * API-12: GET /api/model 原始模型项线格式
 */
export interface RawModelInfoDto {
  id?: string;
  modelID?: string;
  providerID?: string;
  name?: string;
  enabled?: boolean;
  status?: string;
  limit?: ModelLimitDto;
  variants?: Object;
}

/**
 * API-12: GET /api/model 包裹响应体（兼容 data[] / models[]）
 */
export interface ModelListResponseDto {
  data?: RawModelInfoDto[];
  models?: RawModelInfoDto[];
}

/**
 * API-13: POST /api/session/:sessionID/model 请求体 model 字段
 */
export interface SelectSessionModelPayloadDto {
  id: string;
  providerID: string;
}

/**
 * API-13: POST /api/session/:sessionID/model 请求体
 */
export interface SelectSessionModelRequestDto {
  model: SelectSessionModelPayloadDto;
}

/**
 * OpenCode v2 交互表单回复请求体（POST /api/session/:sessionID/form/:formID/reply）
 */
export interface FormReplyRequestDto {
  answer: Record<string, string>;
}

/**
 * OpenCode v2 SSE durable 游标元数据
 */
export interface SseDurableMetaDto {
  aggregateID?: string;
  seq?: number;
  version?: number;
}

/**
 * OpenCode v2 session.inbox.enqueued 载荷项
 */
export interface SseInboxItemPayloadDto {
  text?: string;
}

export interface SseInboxItemDto {
  id?: string;
  sessionID?: string;
  payload?: SseInboxItemPayloadDto;
}

/**
 * OpenCode v2 session.step.* 模型对象兼容格式
 */
export interface SseStepModelDto {
  providerID?: string;
  modelID?: string;
  id?: string;
  name?: string;
}

/**
 * 扫码配对 JSON 载荷 DTO（opencode pair）
 */
export interface PairingQrPayloadDto {
  code?: string;
  urls?: string[];
  url?: string;
  directory?: string;
}

/**
 * SSE 原始帧（由 SseStreamParser 解析输出）
 */
export interface RawSseFrame {
  event: string;
  data: string;
  id?: string;
  retryMs?: number;
}

/**
 * SSE 事件属性并集线格式（覆盖 data / properties / payload 内层属性）
 * 采用显式可选字段避免动态索引访问与运行时反射
 */
export interface SseWirePropertiesDto {
  // 通用与会话标识
  sessionID?: string;
  messageID?: string;
  assistantMessageID?: string;
  partID?: string;
  ordinal?: number;
  index?: number;

  // message.updated / session.created / session.updated / session.deleted
  info?: Object;
  role?: MessageRole;
  location?: SessionLocationDto;
  directory?: string;

  // session.inbox.enqueued
  inboxID?: string;
  item?: SseInboxItemDto;

  // session.step.started / session.step.ended / session.execution.* / session.model.selected
  agent?: string;
  model?: string | SseStepModelDto;
  modelID?: string;
  providerID?: string;
  finish?: string;
  reason?: string;
  outcome?: string;

  // message.part.delta / session.reasoning.delta / session.text.delta
  field?: string;
  delta?: string;

  // message.part.updated / session.tool.*（兼容嵌套 part 与扁平字段）
  part?: MessagePartDto;
  text?: string;
  name?: string;
  tool?: Object | string;
  callID?: string;
  state?: ToolStateDto;
  input?: Record<string, Object>;
  content?: ToolOutputContentDto[];
  output?: string;

  // session.status
  status?: SessionStatusDto;

  // session.diff
  diff?: FileDiffDto[];

  // session.error / session.tool.error
  error?: MessageErrorDto | string;

  // form.created / form.replied
  form?: RawFormRequestDto;
  formID?: string;
  answer?: Record<string, string>;
  fields?: RawFormFieldDto[];
  description?: string;

  // permission.asked（扁平属性兼容）
  id?: string;
  permission?: string;
  type?: string;
  title?: string;
  patterns?: string[];
  pattern?: string;
  metadata?: Record<string, Object>;
  always?: string[];
  toolRef?: PermissionToolRefDto;
  time?: PermissionTimeDto;

  // permission.replied
  requestID?: string;
  permissionID?: string;
  reply?: PermissionDecision;
  response?: string;
}

/**
 * SSE 内层 payload 兼容结构：
 * 既可能是嵌套事件 { id?, type, data?, properties? }，也可能是直接属性表
 */
export interface SseDirectPayloadDto extends SseWirePropertiesDto {
  data?: SseWirePropertiesDto;
  properties?: SseWirePropertiesDto;
}

/**
 * SSE 顶层兼容包裹格式：
 * - /api/event v2 实测格式: { id, created, type, location?, data, durable? }
 * - 旧版 /event 格式: { type, properties }
 * - /api/global/event 格式: { directory, payload: { type, data | properties } }
 */
export interface SseWireEnvelopeDto {
  id?: string;
  created?: number;
  type?: string;
  location?: SessionLocationDto;
  durable?: SseDurableMetaDto;
  data?: SseWirePropertiesDto;
  properties?: SseWirePropertiesDto;
  directory?: string;
  payload?: SseDirectPayloadDto;
}
