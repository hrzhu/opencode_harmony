import { ToolRunStatus } from 'core_model';

/**
 * 扁平化对话转录块类型（PRD 第 5.4 节 + OpenCode v2 思考块扩展）
 */
export type MarkdownBlockType =
  | 'USER_MESSAGE'
  | 'REASONING_BLOCK'
  | 'TOOL_CARD'
  | 'TURN_INTERRUPTED'
  | 'HEADING'
  | 'PARAGRAPH'
  | 'QUOTE'
  | 'LIST_ITEM'
  | 'CODE_BLOCK';

/**
 * 行内 Markdown 片段类型
 */
export type InlineSpanKind = 'plain' | 'bold' | 'italic' | 'code';

/**
 * 行内 Markdown 词法片段（供 Phase 3B MarkdownBlockView 渲染 Span）
 */
export interface InlineTextSpan {
  kind: InlineSpanKind;
  text: string;
}

/**
 * 工具卡文件改动摘要（来自 OpenCode v2 state.metadata.files）
 */
export interface ToolCardFileSummary {
  path: string;
  additions?: number;
  deletions?: number;
  patch?: string;
}

/**
 * 用户消息送达状态（用于乐观插入与 session.inbox.enqueued 幂等对齐）
 */
export type UserDeliveryState = 'optimistic' | 'confirmed';

/**
 * 结构变更事件类型（供 Phase 3B TranscriptDataSource 细粒度通知 LazyForEach / Repeat）
 */
export type TranscriptStructureChangeKind = 'reset' | 'insert' | 'delete' | 'update';

/**
 * 块列表结构变更通知负载
 */
export interface TranscriptStructureEvent {
  kind: TranscriptStructureChangeKind;
  index: number;
  count: number;
  blockId?: string;
}

/**
 * 结构变更监听器签名
 */
export type TranscriptStructureListener = (event: TranscriptStructureEvent) => void;

/**
 * 扁平可观测对话块模型（严格 ArkUI V2 @ObservedV2 + @Trace）
 *
 * - `blockId` 严格不可变，作为虚拟化列表唯一 Key（严禁拼接 rawText 或 version 导致每帧重建 ListItem）
 * - 历史闭合块设置 `finalized = true` 彻底冻结，流式追加仅原地修改末尾活跃块的 @Trace 字段
 * - 代码块使用 `committedCode`（已换行稳定行）+ `previewLine`（未换行实时尾行）避免重复拼接与重排
 */
@ObservedV2
export class MarkdownBlockItem {
  public readonly blockId: string;
  public readonly messageId: string;
  public readonly partKey: string;
  public readonly blockType: MarkdownBlockType;
  public readonly createdAt: number;

  @Trace public rawText: string = '';
  @Trace public finalized: boolean = false;
  @Trace public revision: number = 0;

  // HEADING / LIST_ITEM / PARAGRAPH / QUOTE
  @Trace public headingLevel: number = 1;
  @Trace public listMarker: string = '•';
  @Trace public listIndent: number = 0;
  @Trace public inlineSpans: InlineTextSpan[] = [];

  // CODE_BLOCK
  @Trace public language: string = '';
  @Trace public committedCode: string = '';
  @Trace public previewLine: string = '';
  @Trace public codeClosed: boolean = false;

  // REASONING_BLOCK
  @Trace public expanded: boolean = false;
  @Trace public streaming: boolean = false;
  @Trace public interrupted: boolean = false;

  // TOOL_CARD
  @Trace public toolCallId: string = '';
  @Trace public toolName: string = '';
  @Trace public toolStatus: ToolRunStatus = 'running';
  @Trace public toolSummary: string = '';
  @Trace public toolInputJson: string = '';
  @Trace public toolOutput: string = '';
  @Trace public toolError: string = '';
  @Trace public toolExitCode: number | undefined = undefined;
  @Trace public toolTruncated: boolean = false;
  @Trace public toolFiles: ToolCardFileSummary[] = [];

  // USER_MESSAGE
  @Trace public inboxId: string = '';
  @Trace public deliveryState: UserDeliveryState = 'confirmed';

  constructor(
    blockId: string,
    messageId: string,
    partKey: string,
    blockType: MarkdownBlockType,
    createdAt: number = Date.now()
  ) {
    this.blockId = blockId;
    this.messageId = messageId;
    this.partKey = partKey;
    this.blockType = blockType;
    this.createdAt = createdAt;
  }

  /**
   * 获取代码块完整展示文本（已提交行 + 实时未换行尾行）
   */
  public getFullCodeText(): string {
    return `${this.committedCode}${this.previewLine}`;
  }
}
