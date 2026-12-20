import {
  MessagePartDto,
  SessionMessageEnvelopeDto,
  ToolFileSummaryDto,
  ToolRunStatus,
  ToolStateDto
} from 'core_model';
import {
  InlineSpanKind,
  InlineTextSpan,
  MarkdownBlockItem,
  MarkdownBlockType,
  ToolCardFileSummary,
  TranscriptStructureEvent,
  TranscriptStructureListener,
  UserDeliveryState
} from './MarkdownModel';
import { appPreferencesStore } from '../../storage/AppPreferencesStore';

interface CodeFenceOpenInfo {
  markerChar: string;
  markerLength: number;
  language: string;
}

interface HeadingMatchInfo {
  level: number;
  content: string;
}

interface ListItemMatchInfo {
  indent: number;
  marker: string;
  content: string;
}

interface ReasoningStreamState {
  partKey: string;
  messageId: string;
  ordinal: number;
  block: MarkdownBlockItem | undefined;
  pendingWhitespaceBuffer: string;
  finalized: boolean;
}

interface TextStreamState {
  partKey: string;
  messageId: string;
  ordinal: number;
  ownedBlocks: MarkdownBlockItem[];
  activeBlock: MarkdownBlockItem | undefined;
  /**
   * 当前非代码活跃块中所有已换行确认的文本，用于配合 lineBuffer 实现 O(tail) 原地更新
   */
  activeBlockCommittedText: string;
  inCodeFence: boolean;
  codeFenceChar: string;
  codeFenceLength: number;
  lineBuffer: string;
  trailingCarriageReturn: boolean;
  totalAppendedText: string;
  finalized: boolean;
}

/**
 * 块级增量 Markdown 解析与对话转录引擎（PRD 第 5.4 节）
 *
 * 核心不变量：
 * 1. 历史闭合块设置 `finalized = true` 后彻底冻结，后续流式追加仅原地修改末尾活跃块的 @Trace 字段，复杂度 O(tail)
 * 2. 思考流（`${messageId}:reasoning:${ordinal}`）与正文流（`${messageId}:text:${ordinal}`）完全独立建键，
 *    即使 `session.reasoning.ended` 晚于 `session.text.started` 和多条 `session.text.delta` 到达，也绝不覆盖正文块
 * 3. 代码块使用 `committedCode` + `previewLine` 承接未换行尾行防止重排与重复拼接
 * 4. 行内语法支持粗体 `**...**`、斜体 `*...*`、行内代码 `` `...` ``，未闭合标记流式降级为纯文本防闪烁
 * 5. 暴露 `streamTick`（供 Phase 3B 智能贴底滚动监听）与结构变更订阅（供 TranscriptDataSource 细粒度通知）
 */
@ObservedV2
export class IncrementalMarkdownEngine {
  @Trace public blocks: MarkdownBlockItem[] = [];
  @Trace public blockCount: number = 0;
  @Trace public streamTick: number = 0;
  /**
   * 强制锚定到底部信号（会话历史水合完成或本端用户主动发送消息时递增）
   */
  @Trace public anchorBottomTick: number = 0;

  private readonly reasoningStreams: Map<string, ReasoningStreamState> = new Map<string, ReasoningStreamState>();
  private readonly textStreams: Map<string, TextStreamState> = new Map<string, TextStreamState>();
  private readonly toolCardByCallId: Map<string, MarkdownBlockItem> = new Map<string, MarkdownBlockItem>();
  private readonly userBlockByInboxId: Map<string, MarkdownBlockItem> = new Map<string, MarkdownBlockItem>();
  private readonly structureListeners: Set<TranscriptStructureListener> = new Set<TranscriptStructureListener>();

  private blockSequence: number = 0;
  private suppressNotifications: boolean = false;

  /**
   * 订阅块列表结构变更（供 Phase 3B TranscriptDataSource 触发 onDataAdd / onDataDelete / onDataReloaded）
   */
  public subscribeStructureChanges(listener: TranscriptStructureListener): () => void {
    this.structureListeners.add(listener);
    return (): void => {
      this.structureListeners.delete(listener);
    };
  }

  /**
   * 清空全部块与流式上下文（切换会话或断连时调用）
   */
  public reset(): void {
    this.blocks = [];
    this.blockCount = 0;
    this.reasoningStreams.clear();
    this.textStreams.clear();
    this.toolCardByCallId.clear();
    this.userBlockByInboxId.clear();
    this.blockSequence = 0;
    this.emitStructureChange({ kind: 'reset', index: 0, count: 0 });
    this.bumpStreamTick();
  }

  /**
   * 从已按 time.created 升序排列的历史消息快照水合完整转录列表
   * @param anchorBottom 是否在本次水合完成后强制锚定到底部（首次打开/切会话为 true，后台断线对账为 false）
   */
  public hydrateFromMessages(messages: SessionMessageEnvelopeDto[], anchorBottom: boolean = true): void {
    this.suppressNotifications = true;
    try {
      this.blocks = [];
      this.blockCount = 0;
      this.reasoningStreams.clear();
      this.textStreams.clear();
      this.toolCardByCallId.clear();
      this.userBlockByInboxId.clear();
      this.blockSequence = 0;

      for (let i: number = 0; i < messages.length; i++) {
        const msg: SessionMessageEnvelopeDto = messages[i];
        const msgId: string = msg.info.id;
        const createdAt: number = msg.info.time?.created ?? Date.now();

        if (msg.info.role === 'user') {
          const textSegments: string[] = [];
          for (let j: number = 0; j < msg.parts.length; j++) {
            const p: MessagePartDto = msg.parts[j];
            if (p.type === 'text' && typeof p.text === 'string' && p.text.length > 0) {
              textSegments.push(p.text);
            }
          }
          const userText: string = textSegments.join('\n');
          if (userText.length > 0) {
            this.appendUserMessage(msgId, userText, msgId, 'confirmed', createdAt);
          }
          continue;
        }

        let reasoningOrd: number = 0;
        let textOrd: number = 0;
        for (let j: number = 0; j < msg.parts.length; j++) {
          const part: MessagePartDto = msg.parts[j];
          if (part.type === 'reasoning') {
            const rText: string = typeof part.text === 'string' ? part.text : '';
            if (rText.trim().length === 0) {
              continue;
            }
            const ord: number = part.ordinal !== undefined ? part.ordinal : reasoningOrd;
            reasoningOrd = Math.max(reasoningOrd + 1, ord + 1);
            this.endReasoning(msgId, ord, rText);
          } else if (part.type === 'text') {
            const tText: string = typeof part.text === 'string' ? part.text : '';
            const ord: number = part.ordinal !== undefined ? part.ordinal : textOrd;
            textOrd = Math.max(textOrd + 1, ord + 1);
            if (tText.length > 0) {
              this.appendTextDelta(msgId, ord, tText);
            }
            this.endText(msgId, ord);
          } else if (part.type === 'tool') {
            this.upsertToolFromPart(part);
          }
        }

        if (msg.info.interrupted === true) {
          if (this.blocks.length > 0) {
            const tailBlock: MarkdownBlockItem = this.blocks[this.blocks.length - 1];
            if (tailBlock.messageId === msgId && tailBlock.blockType === 'REASONING_BLOCK') {
              tailBlock.interrupted = true;
              tailBlock.streaming = false;
              tailBlock.finalized = true;
            }
          }
          this.appendTurnInterruptedMarker(msgId, createdAt);
        }
      }
      this.blockCount = this.blocks.length;
    } finally {
      this.suppressNotifications = false;
    }

    this.emitStructureChange({ kind: 'reset', index: 0, count: this.blocks.length });
    if (anchorBottom) {
      this.anchorBottomTick++;
    }
    this.bumpStreamTick();
  }

  /**
   * 插入用户消息（支持乐观插入与已确认态）
   */
  public appendUserMessage(
    messageId: string,
    text: string,
    inboxId?: string,
    deliveryState: UserDeliveryState = 'confirmed',
    createdAt: number = Date.now()
  ): MarkdownBlockItem {
    const resolvedInboxId: string = (inboxId !== undefined && inboxId.length > 0) ? inboxId : messageId;
    const existing: MarkdownBlockItem | undefined = this.userBlockByInboxId.get(resolvedInboxId);
    if (existing !== undefined) {
      if (text.length > 0 && existing.rawText !== text) {
        existing.rawText = text;
        existing.revision++;
      }
      if (deliveryState === 'confirmed' && existing.deliveryState !== 'confirmed') {
        existing.deliveryState = 'confirmed';
        existing.revision++;
      }
      this.bumpStreamTick();
      return existing;
    }

    const partKey: string = `${messageId}:user`;
    const block: MarkdownBlockItem = new MarkdownBlockItem(
      this.nextBlockId('user'),
      messageId,
      partKey,
      'USER_MESSAGE',
      createdAt
    );
    block.rawText = text;
    block.inboxId = resolvedInboxId;
    block.deliveryState = deliveryState;
    block.finalized = true;

    this.userBlockByInboxId.set(resolvedInboxId, block);
    this.appendBlockToList(block);
    if (deliveryState === 'optimistic' && !this.suppressNotifications) {
      this.anchorBottomTick++;
    }
    this.bumpStreamTick();
    return block;
  }

  /**
   * 处理 `session.inbox.enqueued`：按 `inboxID` 与乐观用户消息幂等合并（若来自电脑端则自动插入新用户气泡）
   */
  public reconcileInboxUserMessage(inboxId: string, text: string): MarkdownBlockItem {
    return this.appendUserMessage(inboxId, text, inboxId, 'confirmed');
  }

  /**
   * 标记思考块开始（仅登记独立思考流，不提前创建空块以防止加密空思考占位）
   */
  public startReasoning(messageId: string, ordinal: number): void {
    const partKey: string = `${messageId}:reasoning:${ordinal}`;
    if (!this.reasoningStreams.has(partKey)) {
      this.reasoningStreams.set(partKey, {
        partKey: partKey,
        messageId: messageId,
        ordinal: ordinal,
        block: undefined,
        pendingWhitespaceBuffer: '',
        finalized: false
      });
    }
  }

  /**
   * 追加思考块流式增量（严格按 `${messageId}:reasoning:${ordinal}` 隔离）
   */
  public appendReasoningDelta(messageId: string, ordinal: number, delta: string): void {
    if (delta.length === 0) {
      return;
    }
    const state: ReasoningStreamState = this.ensureReasoningStream(messageId, ordinal);
    if (state.finalized) {
      return;
    }

    if (state.block === undefined) {
      const candidate: string = `${state.pendingWhitespaceBuffer}${delta}`;
      if (candidate.trim().length === 0) {
        state.pendingWhitespaceBuffer = candidate;
        return;
      }
      const block: MarkdownBlockItem = this.createReasoningBlock(messageId, state.partKey, candidate, true);
      state.block = block;
      state.pendingWhitespaceBuffer = '';
      this.insertReasoningBlockSafely(messageId, block);
      this.bumpStreamTick();
      return;
    }

    state.block.rawText += delta;
    state.block.streaming = true;
    state.block.revision++;
    this.bumpStreamTick();
  }

  /**
   * 结束思考块并校准终态（即使晚于 text.started/text.delta 到达，也仅更新与冻结对应思考块，绝不干扰正文块）
   */
  public endReasoning(messageId: string, ordinal: number, finalText?: string): void {
    const state: ReasoningStreamState = this.ensureReasoningStream(messageId, ordinal);
    state.finalized = true;

    const hasExplicitFinal: boolean = finalText !== undefined && finalText.trim().length > 0;

    if (state.block === undefined) {
      state.pendingWhitespaceBuffer = '';
      if (!hasExplicitFinal || finalText === undefined) {
        // 空思考 / 加密思考：直接跳过不生成思考块
        return;
      }
      const block: MarkdownBlockItem = this.createReasoningBlock(messageId, state.partKey, finalText, false);
      block.finalized = true;
      state.block = block;
      this.insertReasoningBlockSafely(messageId, block);
      this.bumpStreamTick();
      return;
    }

    if (hasExplicitFinal && finalText !== undefined && state.block.rawText !== finalText) {
      state.block.rawText = finalText;
    }
    state.block.streaming = false;
    state.block.finalized = true;
    state.block.revision++;
    this.bumpStreamTick();
  }

  /**
   * 标记正文流开始（独立键 `${messageId}:text:${ordinal}`）
   */
  public startText(messageId: string, ordinal: number): void {
    this.ensureTextStream(messageId, ordinal);
  }

  /**
   * 追加正文流式增量（仅解析增量尾部并原地更新末尾活跃块，历史闭合块零重排）
   */
  public appendTextDelta(messageId: string, ordinal: number, delta: string): void {
    if (delta.length === 0) {
      return;
    }
    const state: TextStreamState = this.ensureTextStream(messageId, ordinal);
    if (state.finalized) {
      return;
    }

    this.feedTextDeltaIntoStream(state, delta);
    this.bumpStreamTick();
  }

  /**
   * 结束正文流并冻结其所属块（如提供校准 finalText 则仅针对该 text part 补齐，绝不影响其他块）
   */
  public endText(messageId: string, ordinal: number, finalText?: string): void {
    const state: TextStreamState = this.ensureTextStream(messageId, ordinal);
    if (state.finalized) {
      return;
    }

    if (finalText !== undefined && finalText.length > 0) {
      if (state.totalAppendedText.length === 0) {
        this.feedTextDeltaIntoStream(state, finalText);
      } else if (finalText.length > state.totalAppendedText.length && finalText.startsWith(state.totalAppendedText)) {
        const missingSuffix: string = finalText.slice(state.totalAppendedText.length);
        this.feedTextDeltaIntoStream(state, missingSuffix);
      }
    }

    this.flushTextStreamTailAndFreeze(state);
    this.bumpStreamTick();
  }

  /**
   * 插入或原地更新工具执行状态卡（覆盖 input_started -> called -> progress -> success / error 全生命周期）
   */
  public upsertToolFromPart(part: MessagePartDto): MarkdownBlockItem {
    const callId: string =
      (part.callID !== undefined && part.callID.length > 0)
        ? part.callID
        : part.id;
    const toolName: string =
      (part.tool !== undefined && part.tool.length > 0)
        ? part.tool
        : ((part.name !== undefined && part.name.length > 0) ? part.name : 'tool');
    const state: ToolStateDto | undefined = part.state;
    const status: ToolRunStatus = state?.status ?? 'running';

    const existing: MarkdownBlockItem | undefined = this.toolCardByCallId.get(callId);
    if (existing !== undefined) {
      if (toolName.length > 0 && (existing.toolName.length === 0 || existing.toolName === 'tool')) {
        existing.toolName = toolName;
      }
      existing.toolStatus = status;
      this.applyToolStateToBlock(existing, existing.toolName, state);
      existing.finalized = status === 'completed' || status === 'error';
      existing.revision++;
      this.bumpStreamTick();
      return existing;
    }

    // 新工具卡插入前，冻结同一消息下处于活跃态的非代码正文块，保证文本先于工具卡
    this.freezeOpenTextStreamsForMessage(part.messageID);

    const partKey: string = `${part.messageID}:tool:${callId}`;
    const block: MarkdownBlockItem = new MarkdownBlockItem(
      this.nextBlockId('tool'),
      part.messageID,
      partKey,
      'TOOL_CARD',
      Date.now()
    );
    block.toolCallId = callId;
    block.toolName = toolName;
    block.toolStatus = status;
    this.applyToolStateToBlock(block, toolName, state);
    block.finalized = status === 'completed' || status === 'error';

    this.toolCardByCallId.set(callId, block);
    this.appendBlockToList(block);
    this.bumpStreamTick();
    return block;
  }

  /**
   * 冻结所有未闭合的流式块（在 session.execution.succeeded / aborted / failed / idle 时调用）
   * 若 `interrupted === true`，同步标记被中断的思考块并幂等追加回合中断提示块
   */
  public finalizeAllOpenStreams(interrupted: boolean = false): void {
    let changed: boolean = false;
    let interruptedMessageId: string = '';

    this.reasoningStreams.forEach((state: ReasoningStreamState): void => {
      if (!state.finalized) {
        state.finalized = true;
        if (state.block !== undefined) {
          state.block.streaming = false;
          state.block.finalized = true;
          if (interrupted) {
            state.block.interrupted = true;
            interruptedMessageId = state.messageId;
          }
          state.block.revision++;
          changed = true;
        }
      }
    });

    this.textStreams.forEach((state: TextStreamState): void => {
      if (!state.finalized) {
        if (interrupted) {
          interruptedMessageId = state.messageId;
        }
        this.flushTextStreamTailAndFreeze(state);
        changed = true;
      }
    });

    if (interrupted) {
      if (this.blocks.length > 0) {
        const tailBlock: MarkdownBlockItem = this.blocks[this.blocks.length - 1];
        if (tailBlock.blockType === 'REASONING_BLOCK' && !tailBlock.interrupted) {
          tailBlock.interrupted = true;
          tailBlock.streaming = false;
          tailBlock.finalized = true;
          tailBlock.revision++;
          changed = true;
        }
        if (interruptedMessageId.length === 0 && tailBlock.blockType !== 'USER_MESSAGE') {
          interruptedMessageId = tailBlock.messageId;
        }
      }
      const targetMsgId: string = interruptedMessageId.length > 0 ? interruptedMessageId : `interrupted_${this.blockSequence}`;
      if (this.appendTurnInterruptedMarker(targetMsgId)) {
        changed = true;
      }
    }

    if (changed) {
      this.bumpStreamTick();
    }
  }

  private appendTurnInterruptedMarker(messageId: string, createdAt: number = Date.now()): boolean {
    if (this.blocks.length > 0) {
      const tail: MarkdownBlockItem = this.blocks[this.blocks.length - 1];
      if (tail.blockType === 'TURN_INTERRUPTED') {
        return false;
      }
    }
    const block: MarkdownBlockItem = new MarkdownBlockItem(
      this.nextBlockId('interrupted'),
      messageId,
      `${messageId}:interrupted`,
      'TURN_INTERRUPTED',
      createdAt
    );
    block.rawText = '已由用户中断生成';
    block.interrupted = true;
    block.finalized = true;
    this.appendBlockToList(block);
    return true;
  }

  /**
   * 块级行内 Markdown 纯解析器（O(n) 单趟扫描，无正则回溯）：
   * - 支持 `` `code` ``、`**bold**`、`*italic*`
   * - 未闭合标记在流式吐字阶段自动降级为 `plain` 纯文本，彻底避免闪烁
   */
  public static parseInlineMarkdown(text: string): InlineTextSpan[] {
    if (text.length === 0) {
      return [];
    }

    const spans: InlineTextSpan[] = [];
    let plainStart: number = 0;
    let i: number = 0;
    const len: number = text.length;

    const flushPlainRange = (endIdx: number): void => {
      if (endIdx > plainStart) {
        IncrementalMarkdownEngine.pushMergedSpan(spans, 'plain', text.slice(plainStart, endIdx));
      }
    };

    while (i < len) {
      const ch: string = text.charAt(i);

      // 1. 行内代码 `code`
      if (ch === '`') {
        const closeIdx: number = text.indexOf('`', i + 1);
        if (closeIdx > i + 1) {
          flushPlainRange(i);
          IncrementalMarkdownEngine.pushMergedSpan(spans, 'code', text.slice(i + 1, closeIdx));
          i = closeIdx + 1;
          plainStart = i;
          continue;
        }
        // 未闭合行内代码：流式降级为纯文本
        i++;
        continue;
      }

      // 2. 粗体 **bold**
      if (ch === '*' && i + 1 < len && text.charAt(i + 1) === '*') {
        const closeIdx: number = text.indexOf('**', i + 2);
        if (closeIdx > i + 2) {
          flushPlainRange(i);
          IncrementalMarkdownEngine.pushMergedSpan(spans, 'bold', text.slice(i + 2, closeIdx));
          i = closeIdx + 2;
          plainStart = i;
          continue;
        }
        // 未闭合粗体标记：直接跳过两个星号按纯文本输出
        i += 2;
        continue;
      }

      // 3. 斜体 *italic*（避开 **）
      if (ch === '*') {
        const closeIdx: number = IncrementalMarkdownEngine.findSingleAsteriskClose(text, i + 1);
        if (closeIdx > i + 1) {
          flushPlainRange(i);
          IncrementalMarkdownEngine.pushMergedSpan(spans, 'italic', text.slice(i + 1, closeIdx));
          i = closeIdx + 1;
          plainStart = i;
          continue;
        }
        // 未闭合斜体标记：流式降级为纯文本
        i++;
        continue;
      }

      i++;
    }

    flushPlainRange(len);
    return spans;
  }

  /**
   * 提取工具参数单行摘要（shell -> command, write/edit/read -> path, question -> question）
   */
  public static extractToolSummary(toolName: string, state?: ToolStateDto): string {
    if (state === undefined) {
      return '';
    }
    const input: Record<string, Object> | undefined = state.input;
    if (input !== undefined) {
      const lower: string = toolName.toLowerCase();
      if (lower === 'shell' || lower === 'bash') {
        const cmd: string = IncrementalMarkdownEngine.pickStringField(input, ['command', 'cmd', 'script', 'description']);
        if (cmd.length > 0) {
          return cmd;
        }
      }
      if (lower === 'write' || lower === 'edit' || lower === 'read' || lower === 'patch') {
        const filePath: string = IncrementalMarkdownEngine.pickStringField(
          input,
          ['path', 'filePath', 'file_path', 'file', 'target']
        );
        if (filePath.length > 0) {
          return filePath;
        }
      }
      if (lower === 'question' || lower === 'form') {
        const prompt: string = IncrementalMarkdownEngine.pickStringField(input, ['question', 'prompt', 'title', 'text']);
        if (prompt.length > 0) {
          return prompt;
        }
      }

      const fallbackVal: string = IncrementalMarkdownEngine.pickStringField(
        input,
        ['command', 'path', 'filePath', 'file_path', 'pattern', 'query', 'url', 'description', 'title']
      );
      if (fallbackVal.length > 0) {
        return fallbackVal;
      }
    }

    if (typeof state.title === 'string' && state.title.trim().length > 0) {
      return state.title.trim();
    }
    return '';
  }

  private ensureReasoningStream(messageId: string, ordinal: number): ReasoningStreamState {
    const partKey: string = `${messageId}:reasoning:${ordinal}`;
    const existing: ReasoningStreamState | undefined = this.reasoningStreams.get(partKey);
    if (existing !== undefined) {
      return existing;
    }
    const created: ReasoningStreamState = {
      partKey: partKey,
      messageId: messageId,
      ordinal: ordinal,
      block: undefined,
      pendingWhitespaceBuffer: '',
      finalized: false
    };
    this.reasoningStreams.set(partKey, created);
    return created;
  }

  private ensureTextStream(messageId: string, ordinal: number): TextStreamState {
    const partKey: string = `${messageId}:text:${ordinal}`;
    const existing: TextStreamState | undefined = this.textStreams.get(partKey);
    if (existing !== undefined) {
      return existing;
    }
    const created: TextStreamState = {
      partKey: partKey,
      messageId: messageId,
      ordinal: ordinal,
      ownedBlocks: [],
      activeBlock: undefined,
      activeBlockCommittedText: '',
      inCodeFence: false,
      codeFenceChar: '`',
      codeFenceLength: 3,
      lineBuffer: '',
      trailingCarriageReturn: false,
      totalAppendedText: '',
      finalized: false
    };
    this.textStreams.set(partKey, created);
    return created;
  }

  private createReasoningBlock(
    messageId: string,
    partKey: string,
    text: string,
    streaming: boolean
  ): MarkdownBlockItem {
    const block: MarkdownBlockItem = new MarkdownBlockItem(
      this.nextBlockId('reasoning'),
      messageId,
      partKey,
      'REASONING_BLOCK',
      Date.now()
    );
    block.rawText = text;
    block.expanded = appPreferencesStore.reasoningDefaultExpanded;
    block.streaming = streaming;
    block.finalized = !streaming;
    return block;
  }

  /**
   * 若同消息下已先生成正文块，则将思考块安全插在首个正文块之前；否则追加到末尾，绝不破坏正文块引用
   */
  private insertReasoningBlockSafely(messageId: string, block: MarkdownBlockItem): void {
    let insertIdx: number = -1;
    for (let i: number = 0; i < this.blocks.length; i++) {
      const existing: MarkdownBlockItem = this.blocks[i];
      if (
        existing.messageId === messageId &&
        existing.blockType !== 'REASONING_BLOCK' &&
        existing.blockType !== 'USER_MESSAGE'
      ) {
        insertIdx = i;
        break;
      }
    }

    if (insertIdx < 0) {
      this.appendBlockToList(block);
      return;
    }

    this.blocks.splice(insertIdx, 0, block);
    this.blockCount = this.blocks.length;
    this.emitStructureChange({
      kind: 'insert',
      index: insertIdx,
      count: 1,
      blockId: block.blockId
    });
  }

  private feedTextDeltaIntoStream(state: TextStreamState, rawDelta: string): void {
    let chunk: string = rawDelta;
    if (state.trailingCarriageReturn) {
      state.trailingCarriageReturn = false;
      if (chunk.startsWith('\n')) {
        chunk = chunk.slice(1);
      }
      this.commitCompletedLine(state, state.lineBuffer);
      state.lineBuffer = '';
    }

    state.totalAppendedText += rawDelta;

    let start: number = 0;
    const len: number = chunk.length;
    for (let i: number = 0; i < len; i++) {
      const ch: string = chunk.charAt(i);
      if (ch === '\n') {
        const segment: string = chunk.slice(start, i);
        const fullLine: string = `${state.lineBuffer}${segment}`;
        state.lineBuffer = '';
        this.commitCompletedLine(state, fullLine);
        start = i + 1;
      } else if (ch === '\r') {
        const segment: string = chunk.slice(start, i);
        const fullLine: string = `${state.lineBuffer}${segment}`;
        state.lineBuffer = '';
        if (i + 1 < len) {
          this.commitCompletedLine(state, fullLine);
          if (chunk.charAt(i + 1) === '\n') {
            i++;
          }
          start = i + 1;
        } else {
          // '\r' 落在分片末尾，待下一分片首字符确认是否为 '\r\n'
          state.lineBuffer = fullLine;
          state.trailingCarriageReturn = true;
          start = len;
        }
      }
    }

    if (start < len) {
      state.lineBuffer += chunk.slice(start);
    }

    this.updateActiveTailPreview(state);
  }

  private commitCompletedLine(state: TextStreamState, line: string): void {
    if (state.inCodeFence) {
      const codeBlock: MarkdownBlockItem | undefined = state.activeBlock;
      if (
        codeBlock !== undefined &&
        IncrementalMarkdownEngine.isClosingCodeFence(line, state.codeFenceChar, state.codeFenceLength)
      ) {
        codeBlock.previewLine = '';
        codeBlock.rawText = codeBlock.committedCode;
        codeBlock.codeClosed = true;
        codeBlock.finalized = true;
        codeBlock.revision++;
        state.activeBlock = undefined;
        state.activeBlockCommittedText = '';
        state.inCodeFence = false;
        return;
      }

      if (codeBlock !== undefined) {
        codeBlock.committedCode += `${line}\n`;
        codeBlock.previewLine = '';
        codeBlock.rawText = codeBlock.committedCode;
        codeBlock.revision++;
      }
      return;
    }

    // 检查是否开启围栏代码块（```lang 或 ~~~lang）
    const fenceOpen: CodeFenceOpenInfo | undefined = IncrementalMarkdownEngine.matchCodeFenceOpen(line);
    if (fenceOpen !== undefined) {
      this.finalizeActiveTextBlock(state);
      const codeBlock: MarkdownBlockItem = this.createAndAttachTextBlock(state, 'CODE_BLOCK');
      codeBlock.language = fenceOpen.language;
      codeBlock.committedCode = '';
      codeBlock.previewLine = '';
      codeBlock.codeClosed = false;
      codeBlock.finalized = false;
      state.activeBlock = codeBlock;
      state.activeBlockCommittedText = '';
      state.inCodeFence = true;
      state.codeFenceChar = fenceOpen.markerChar;
      state.codeFenceLength = fenceOpen.markerLength;
      return;
    }

    // 空行：闭合当前活跃块
    if (line.trim().length === 0) {
      this.finalizeActiveTextBlock(state);
      return;
    }

    // 标题行：# ~ ######
    const headingMatch: HeadingMatchInfo | undefined = IncrementalMarkdownEngine.matchHeading(line);
    if (headingMatch !== undefined) {
      if (state.activeBlock !== undefined && state.activeBlock.blockType === 'HEADING' && !state.activeBlock.finalized) {
        state.activeBlock.headingLevel = headingMatch.level;
        state.activeBlock.rawText = headingMatch.content;
        state.activeBlock.inlineSpans = IncrementalMarkdownEngine.parseInlineMarkdown(headingMatch.content);
        state.activeBlock.finalized = true;
        state.activeBlock.revision++;
        state.activeBlock = undefined;
        state.activeBlockCommittedText = '';
      } else {
        this.finalizeActiveTextBlock(state);
        const hBlock: MarkdownBlockItem = this.createAndAttachTextBlock(state, 'HEADING');
        hBlock.headingLevel = headingMatch.level;
        hBlock.rawText = headingMatch.content;
        hBlock.inlineSpans = IncrementalMarkdownEngine.parseInlineMarkdown(headingMatch.content);
        hBlock.finalized = true;
        hBlock.revision++;
      }
      return;
    }

    // 引用行：> ...
    const quoteContent: string | undefined = IncrementalMarkdownEngine.matchQuote(line);
    if (quoteContent !== undefined) {
      if (state.activeBlock !== undefined && state.activeBlock.blockType === 'QUOTE' && !state.activeBlock.finalized) {
        state.activeBlockCommittedText =
          state.activeBlockCommittedText.length > 0
            ? `${state.activeBlockCommittedText}\n${quoteContent}`
            : quoteContent;
        state.activeBlock.rawText = state.activeBlockCommittedText;
        state.activeBlock.inlineSpans = IncrementalMarkdownEngine.parseInlineMarkdown(state.activeBlockCommittedText);
        state.activeBlock.revision++;
      } else {
        this.finalizeActiveTextBlock(state);
        const qBlock: MarkdownBlockItem = this.createAndAttachTextBlock(state, 'QUOTE');
        qBlock.rawText = quoteContent;
        qBlock.inlineSpans = IncrementalMarkdownEngine.parseInlineMarkdown(quoteContent);
        qBlock.revision++;
        state.activeBlock = qBlock;
        state.activeBlockCommittedText = quoteContent;
      }
      return;
    }

    // 列表项行：- / * / + / 1.
    const listMatch: ListItemMatchInfo | undefined = IncrementalMarkdownEngine.matchListItem(line);
    if (listMatch !== undefined) {
      if (
        state.activeBlock !== undefined &&
        state.activeBlock.blockType === 'LIST_ITEM' &&
        !state.activeBlock.finalized &&
        state.activeBlockCommittedText.length === 0
      ) {
        // 正在实时预览中的当前列表项收到换行，原地转正并闭合
        state.activeBlock.listIndent = listMatch.indent;
        state.activeBlock.listMarker = listMatch.marker;
        state.activeBlock.rawText = listMatch.content;
        state.activeBlock.inlineSpans = IncrementalMarkdownEngine.parseInlineMarkdown(listMatch.content);
        state.activeBlock.finalized = true;
        state.activeBlock.revision++;
        state.activeBlock = undefined;
        state.activeBlockCommittedText = '';
      } else {
        this.finalizeActiveTextBlock(state);
        const liBlock: MarkdownBlockItem = this.createAndAttachTextBlock(state, 'LIST_ITEM');
        liBlock.listIndent = listMatch.indent;
        liBlock.listMarker = listMatch.marker;
        liBlock.rawText = listMatch.content;
        liBlock.inlineSpans = IncrementalMarkdownEngine.parseInlineMarkdown(listMatch.content);
        liBlock.finalized = true;
        liBlock.revision++;
      }
      return;
    }

    // 普通段落行
    if (state.activeBlock !== undefined && state.activeBlock.blockType === 'PARAGRAPH' && !state.activeBlock.finalized) {
      state.activeBlockCommittedText =
        state.activeBlockCommittedText.length > 0
          ? `${state.activeBlockCommittedText}\n${line}`
          : line;
      state.activeBlock.rawText = state.activeBlockCommittedText;
      state.activeBlock.inlineSpans = IncrementalMarkdownEngine.parseInlineMarkdown(state.activeBlockCommittedText);
      state.activeBlock.revision++;
    } else {
      this.finalizeActiveTextBlock(state);
      const pBlock: MarkdownBlockItem = this.createAndAttachTextBlock(state, 'PARAGRAPH');
      pBlock.rawText = line;
      pBlock.inlineSpans = IncrementalMarkdownEngine.parseInlineMarkdown(line);
      pBlock.revision++;
      state.activeBlock = pBlock;
      state.activeBlockCommittedText = line;
    }
  }

  /**
   * 处理未换行尾行（仅原地修改末尾活跃块，复杂度 O(tail)）
   */
  private updateActiveTailPreview(state: TextStreamState): void {
    const partial: string = state.lineBuffer;
    if (partial.length === 0) {
      if (state.inCodeFence && state.activeBlock !== undefined && state.activeBlock.previewLine.length > 0) {
        state.activeBlock.previewLine = '';
        state.activeBlock.rawText = state.activeBlock.committedCode;
        state.activeBlock.revision++;
      }
      return;
    }

    if (state.inCodeFence) {
      const codeBlock: MarkdownBlockItem | undefined = state.activeBlock;
      if (codeBlock !== undefined) {
        // 未换行代码尾行全部写入 previewLine，严禁提前并入 committedCode 防重排与重复拼接
        codeBlock.previewLine = partial;
        codeBlock.rawText = `${codeBlock.committedCode}${partial}`;
        codeBlock.revision++;
      }
      return;
    }

    // 若当前未换行首段可能是围栏代码起始行（如 ` / `` / ```ts），暂存等待换行避免闪出临时段落块
    if (IncrementalMarkdownEngine.isPotentialCodeFencePrefix(partial)) {
      return;
    }

    // 若当前活跃块为普通段落或引用，而新行前缀已明确转为标题/列表/围栏代码/不同块类型，立即冻结前块避免串行
    if (
      state.activeBlock !== undefined &&
      state.activeBlockCommittedText.length > 0 &&
      (state.activeBlock.blockType === 'PARAGRAPH' || state.activeBlock.blockType === 'QUOTE')
    ) {
      const startsHeading: boolean = IncrementalMarkdownEngine.matchHeading(partial) !== undefined;
      const startsList: boolean = IncrementalMarkdownEngine.matchListItem(partial) !== undefined;
      const startsQuote: boolean = IncrementalMarkdownEngine.matchQuote(partial) !== undefined;
      if (
        startsHeading ||
        startsList ||
        (state.activeBlock.blockType === 'PARAGRAPH' && startsQuote) ||
        (state.activeBlock.blockType === 'QUOTE' && !startsQuote && partial.trim().length > 0)
      ) {
        this.finalizeActiveTextBlock(state);
      }
    }

    // 若当前活跃块尚未建立，按前缀实时创建对应块类型
    if (state.activeBlock === undefined) {
      const headingMatch: HeadingMatchInfo | undefined = IncrementalMarkdownEngine.matchHeading(partial);
      if (headingMatch !== undefined) {
        const hBlock: MarkdownBlockItem = this.createAndAttachTextBlock(state, 'HEADING');
        hBlock.headingLevel = headingMatch.level;
        hBlock.rawText = headingMatch.content;
        hBlock.inlineSpans = IncrementalMarkdownEngine.parseInlineMarkdown(headingMatch.content);
        hBlock.revision++;
        state.activeBlock = hBlock;
        state.activeBlockCommittedText = '';
        return;
      }

      const quoteContent: string | undefined = IncrementalMarkdownEngine.matchQuote(partial);
      if (quoteContent !== undefined) {
        const qBlock: MarkdownBlockItem = this.createAndAttachTextBlock(state, 'QUOTE');
        qBlock.rawText = quoteContent;
        qBlock.inlineSpans = IncrementalMarkdownEngine.parseInlineMarkdown(quoteContent);
        qBlock.revision++;
        state.activeBlock = qBlock;
        state.activeBlockCommittedText = '';
        return;
      }

      const listMatch: ListItemMatchInfo | undefined = IncrementalMarkdownEngine.matchListItem(partial);
      if (listMatch !== undefined) {
        const liBlock: MarkdownBlockItem = this.createAndAttachTextBlock(state, 'LIST_ITEM');
        liBlock.listIndent = listMatch.indent;
        liBlock.listMarker = listMatch.marker;
        liBlock.rawText = listMatch.content;
        liBlock.inlineSpans = IncrementalMarkdownEngine.parseInlineMarkdown(listMatch.content);
        liBlock.revision++;
        state.activeBlock = liBlock;
        state.activeBlockCommittedText = '';
        return;
      }

      // 纯空白不提前创建段落块
      if (partial.trim().length === 0) {
        return;
      }

      const pBlock: MarkdownBlockItem = this.createAndAttachTextBlock(state, 'PARAGRAPH');
      pBlock.rawText = partial;
      pBlock.inlineSpans = IncrementalMarkdownEngine.parseInlineMarkdown(partial);
      pBlock.revision++;
      state.activeBlock = pBlock;
      state.activeBlockCommittedText = '';
      return;
    }

    // 已有活跃块：原地更新其 @Trace 字段
    const active: MarkdownBlockItem = state.activeBlock;
    if (active.blockType === 'HEADING') {
      const headingMatch: HeadingMatchInfo | undefined = IncrementalMarkdownEngine.matchHeading(partial);
      const display: string = headingMatch !== undefined ? headingMatch.content : partial;
      if (headingMatch !== undefined) {
        active.headingLevel = headingMatch.level;
      }
      active.rawText = display;
      active.inlineSpans = IncrementalMarkdownEngine.parseInlineMarkdown(display);
      active.revision++;
      return;
    }

    if (active.blockType === 'QUOTE') {
      const quoteContent: string | undefined = IncrementalMarkdownEngine.matchQuote(partial);
      const tailLine: string = quoteContent !== undefined ? quoteContent : partial;
      const combined: string =
        state.activeBlockCommittedText.length > 0
          ? `${state.activeBlockCommittedText}\n${tailLine}`
          : tailLine;
      active.rawText = combined;
      active.inlineSpans = IncrementalMarkdownEngine.parseInlineMarkdown(combined);
      active.revision++;
      return;
    }

    if (active.blockType === 'LIST_ITEM') {
      const listMatch: ListItemMatchInfo | undefined = IncrementalMarkdownEngine.matchListItem(partial);
      const display: string = listMatch !== undefined ? listMatch.content : partial;
      if (listMatch !== undefined) {
        active.listIndent = listMatch.indent;
        active.listMarker = listMatch.marker;
      }
      active.rawText = display;
      active.inlineSpans = IncrementalMarkdownEngine.parseInlineMarkdown(display);
      active.revision++;
      return;
    }

    // PARAGRAPH
    const combinedPara: string =
      state.activeBlockCommittedText.length > 0
        ? `${state.activeBlockCommittedText}\n${partial}`
        : partial;
    active.rawText = combinedPara;
    active.inlineSpans = IncrementalMarkdownEngine.parseInlineMarkdown(combinedPara);
    active.revision++;
  }

  private flushTextStreamTailAndFreeze(state: TextStreamState): void {
    if (state.lineBuffer.length > 0) {
      const leftover: string = state.lineBuffer;
      state.lineBuffer = '';
      state.trailingCarriageReturn = false;

      if (state.inCodeFence && state.activeBlock !== undefined) {
        if (IncrementalMarkdownEngine.isClosingCodeFence(leftover, state.codeFenceChar, state.codeFenceLength)) {
          state.activeBlock.previewLine = '';
          state.activeBlock.rawText = state.activeBlock.committedCode;
          state.activeBlock.codeClosed = true;
          state.activeBlock.finalized = true;
          state.activeBlock.revision++;
          state.inCodeFence = false;
          state.activeBlock = undefined;
          state.activeBlockCommittedText = '';
        } else {
          state.activeBlock.committedCode += leftover;
          state.activeBlock.previewLine = '';
          state.activeBlock.rawText = state.activeBlock.committedCode;
          state.activeBlock.codeClosed = true;
          state.activeBlock.finalized = true;
          state.activeBlock.revision++;
          state.inCodeFence = false;
          state.activeBlock = undefined;
          state.activeBlockCommittedText = '';
        }
      } else {
        this.commitCompletedLine(state, leftover);
      }
    }

    this.finalizeActiveTextBlock(state);
    for (let i: number = 0; i < state.ownedBlocks.length; i++) {
      const b: MarkdownBlockItem = state.ownedBlocks[i];
      if (!b.finalized) {
        if (b.blockType === 'CODE_BLOCK') {
          if (b.previewLine.length > 0) {
            b.committedCode += b.previewLine;
            b.previewLine = '';
          }
          b.rawText = b.committedCode;
          b.codeClosed = true;
        }
        b.finalized = true;
        b.revision++;
      }
    }
    state.inCodeFence = false;
    state.finalized = true;
  }

  private finalizeActiveTextBlock(state: TextStreamState): void {
    if (state.activeBlock !== undefined) {
      if (state.activeBlock.blockType === 'CODE_BLOCK') {
        if (state.activeBlock.previewLine.length > 0) {
          state.activeBlock.committedCode += state.activeBlock.previewLine;
          state.activeBlock.previewLine = '';
        }
        state.activeBlock.rawText = state.activeBlock.committedCode;
        state.activeBlock.codeClosed = true;
      } else if (
        (state.activeBlock.blockType === 'PARAGRAPH' || state.activeBlock.blockType === 'QUOTE') &&
        state.activeBlockCommittedText.length > 0 &&
        state.activeBlock.rawText !== state.activeBlockCommittedText
      ) {
        state.activeBlock.rawText = state.activeBlockCommittedText;
        state.activeBlock.inlineSpans = IncrementalMarkdownEngine.parseInlineMarkdown(state.activeBlockCommittedText);
      }
      state.activeBlock.finalized = true;
      state.activeBlock.revision++;
      state.activeBlock = undefined;
      state.activeBlockCommittedText = '';
    }
  }

  private freezeOpenTextStreamsForMessage(messageId: string): void {
    if (messageId.length === 0) {
      return;
    }
    this.textStreams.forEach((state: TextStreamState): void => {
      if (state.messageId === messageId && !state.finalized && !state.inCodeFence) {
        this.finalizeActiveTextBlock(state);
      }
    });
  }

  private createAndAttachTextBlock(state: TextStreamState, blockType: MarkdownBlockType): MarkdownBlockItem {
    const block: MarkdownBlockItem = new MarkdownBlockItem(
      this.nextBlockId(blockType.toLowerCase()),
      state.messageId,
      state.partKey,
      blockType,
      Date.now()
    );
    state.ownedBlocks.push(block);
    this.appendBlockToList(block);
    return block;
  }

  private applyToolStateToBlock(block: MarkdownBlockItem, toolName: string, state?: ToolStateDto): void {
    if (state === undefined) {
      return;
    }
    const summary: string = IncrementalMarkdownEngine.extractToolSummary(toolName, state);
    if (summary.length > 0) {
      block.toolSummary = summary;
    }
    if (state.input !== undefined) {
      try {
        block.toolInputJson = JSON.stringify(state.input);
      } catch {
        // 忽略不可序列化参数
      }
    }
    if (typeof state.output === 'string' && state.output.length > 0) {
      block.toolOutput = state.output;
      block.rawText = state.output;
    }
    if (typeof state.error === 'string' && state.error.length > 0) {
      block.toolError = state.error;
    }
    if (state.exitCode !== undefined) {
      block.toolExitCode = state.exitCode;
    }
    if (state.truncated !== undefined) {
      block.toolTruncated = state.truncated;
    }
    if (state.files !== undefined && state.files.length > 0) {
      const summaries: ToolCardFileSummary[] = [];
      for (let i: number = 0; i < state.files.length; i++) {
        const f: ToolFileSummaryDto = state.files[i];
        const path: string = (typeof f.path === 'string' && f.path.length > 0) ? f.path : (f.file ?? '');
        summaries.push({
          path: path,
          additions: f.additions,
          deletions: f.deletions,
          patch: f.patch ?? f.diff
        });
      }
      block.toolFiles = summaries;
    }
  }

  private appendBlockToList(block: MarkdownBlockItem): void {
    const idx: number = this.blocks.length;
    this.blocks.push(block);
    this.blockCount = this.blocks.length;
    this.emitStructureChange({
      kind: 'insert',
      index: idx,
      count: 1,
      blockId: block.blockId
    });
  }

  private nextBlockId(prefix: string): string {
    this.blockSequence++;
    return `blk_${prefix}_${this.blockSequence}`;
  }

  private bumpStreamTick(): void {
    if (!this.suppressNotifications) {
      this.streamTick++;
    }
  }

  private emitStructureChange(event: TranscriptStructureEvent): void {
    if (this.suppressNotifications) {
      return;
    }
    this.structureListeners.forEach((listener: TranscriptStructureListener): void => {
      listener(event);
    });
  }

  private static pushMergedSpan(spans: InlineTextSpan[], kind: InlineSpanKind, text: string): void {
    if (text.length === 0) {
      return;
    }
    if (kind === 'plain' && spans.length > 0 && spans[spans.length - 1].kind === 'plain') {
      spans[spans.length - 1].text += text;
      return;
    }
    spans.push({ kind: kind, text: text });
  }

  private static findSingleAsteriskClose(text: string, fromIndex: number): number {
    const len: number = text.length;
    for (let i: number = fromIndex; i < len; i++) {
      if (text.charAt(i) === '*') {
        const prevIsStar: boolean = i > fromIndex && text.charAt(i - 1) === '*';
        const nextIsStar: boolean = i + 1 < len && text.charAt(i + 1) === '*';
        if (!prevIsStar && !nextIsStar) {
          return i;
        }
        if (nextIsStar) {
          i++;
        }
      }
    }
    return -1;
  }

  private static isPotentialCodeFencePrefix(partial: string): boolean {
    const trimmedLeft: string = partial.trimStart();
    if (trimmedLeft.length === 0) {
      return false;
    }
    const first: string = trimmedLeft.charAt(0);
    if (first !== '`' && first !== '~') {
      return false;
    }
    let count: number = 0;
    while (count < trimmedLeft.length && trimmedLeft.charAt(count) === first) {
      count++;
    }
    // 1~2 个反引号/波浪线且尚未出现其他字符（等待第 3 个），或已满 3 个且后接语言名不含反引号
    if (count < 3) {
      return count === trimmedLeft.length;
    }
    const rest: string = trimmedLeft.slice(count);
    return rest.indexOf(first) < 0;
  }

  private static matchCodeFenceOpen(line: string): CodeFenceOpenInfo | undefined {
    const trimmed: string = line.trimStart();
    if (trimmed.length < 3) {
      return undefined;
    }
    const ch: string = trimmed.charAt(0);
    if (ch !== '`' && ch !== '~') {
      return undefined;
    }
    let count: number = 0;
    while (count < trimmed.length && trimmed.charAt(count) === ch) {
      count++;
    }
    if (count < 3) {
      return undefined;
    }
    const rest: string = trimmed.slice(count).trim();
    if (ch === '`' && rest.indexOf('`') >= 0) {
      return undefined;
    }
    const spaceIdx: number = rest.indexOf(' ');
    const language: string = spaceIdx >= 0 ? rest.slice(0, spaceIdx) : rest;
    return {
      markerChar: ch,
      markerLength: count,
      language: language
    };
  }

  private static isClosingCodeFence(line: string, markerChar: string, minLength: number): boolean {
    const trimmed: string = line.trim();
    if (trimmed.length < minLength) {
      return false;
    }
    for (let i: number = 0; i < trimmed.length; i++) {
      if (trimmed.charAt(i) !== markerChar) {
        return false;
      }
    }
    return true;
  }

  private static matchHeading(line: string): HeadingMatchInfo | undefined {
    const trimmedLeft: string = line.trimStart();
    if (!trimmedLeft.startsWith('#')) {
      return undefined;
    }
    let level: number = 0;
    while (level < trimmedLeft.length && level < 6 && trimmedLeft.charAt(level) === '#') {
      level++;
    }
    if (level === 0 || level >= trimmedLeft.length || trimmedLeft.charAt(level) !== ' ') {
      return undefined;
    }
    return {
      level: level,
      content: trimmedLeft.slice(level + 1).trim()
    };
  }

  private static matchQuote(line: string): string | undefined {
    const trimmedLeft: string = line.trimStart();
    if (!trimmedLeft.startsWith('>')) {
      return undefined;
    }
    const rest: string = trimmedLeft.slice(1);
    return rest.startsWith(' ') ? rest.slice(1) : rest;
  }

  private static matchListItem(line: string): ListItemMatchInfo | undefined {
    let indent: number = 0;
    while (indent < line.length && (line.charAt(indent) === ' ' || line.charAt(indent) === '\t')) {
      indent++;
    }
    const rest: string = line.slice(indent);
    if (rest.length < 2) {
      return undefined;
    }

    // 无序列表: -, *, + 后接空格
    const first: string = rest.charAt(0);
    if ((first === '-' || first === '*' || first === '+') && rest.charAt(1) === ' ') {
      return {
        indent: indent,
        marker: '•',
        content: rest.slice(2)
      };
    }

    // 有序列表: 1. 后接空格
    let digitEnd: number = 0;
    while (digitEnd < rest.length) {
      const code: number = rest.charCodeAt(digitEnd);
      if (code >= 48 && code <= 57) {
        digitEnd++;
      } else {
        break;
      }
    }
    if (digitEnd > 0 && digitEnd + 1 < rest.length && rest.charAt(digitEnd) === '.' && rest.charAt(digitEnd + 1) === ' ') {
      return {
        indent: indent,
        marker: rest.slice(0, digitEnd + 1),
        content: rest.slice(digitEnd + 2)
      };
    }

    return undefined;
  }

  private static pickStringField(obj: Record<string, Object>, keys: string[]): string {
    for (let i: number = 0; i < keys.length; i++) {
      const val: Object | undefined = obj[keys[i]];
      if (typeof val === 'string' && val.trim().length > 0) {
        return val.trim();
      }
    }
    return '';
  }
}
