/**
 * 流式增量通道类型（思考与正文严格隔离）
 */
export type DeltaStreamKind = 'reasoning' | 'text';

/**
 * 33ms 合帧后的单通道增量批次
 */
export interface BatchedDeltaChunk {
  key: string;
  sessionId: string;
  messageId: string;
  kind: DeltaStreamKind;
  ordinal: number;
  partId: string;
  deltaText: string;
}

/**
 * 合帧刷出回调
 */
export type DeltaBatchFlushCallback = (chunks: BatchedDeltaChunk[]) => void;

/**
 * 可选定时器调度器（默认使用系统 setTimeout / clearTimeout，单测可注入虚拟时钟）
 */
export interface DeltaBatcherScheduler {
  schedule: (callback: () => void, delayMs: number) => number;
  cancel: (timerId: number) => void;
}

/**
 * DeltaBatcher 构造配置
 */
export interface DeltaBatcherOptions {
  /**
   * 合帧间隔（毫秒），默认 33ms（约 30fps，符合 PRD 第 5.4 节）
   */
  intervalMs?: number;
  scheduler?: DeltaBatcherScheduler;
}

const DEFAULT_BATCH_INTERVAL_MS: number = 33;

/**
 * 高频 Token 33ms 合帧器（PRD 第 5.4 节）
 *
 * - 将高频 `session.reasoning.delta` 与 `session.text.delta` 按 `messageId:kind:ordinal` 在纯 Map 中原地拼接
 * - 每 33ms 批量刷入增量 Markdown 引擎，控制 UI 刷新频率在 ~30fps
 * - 遇到控制事件（tool.* / form.created / permission.asked / step.ended / execution.succeeded 等）前必须调用 flushNow()，
 *   确保“文本说明先于工具卡与审批卡”的严格因果顺序
 */
export class DeltaBatcher {
  private readonly onFlush: DeltaBatchFlushCallback;
  private readonly intervalMs: number;
  private readonly scheduler?: DeltaBatcherScheduler;

  private readonly pendingMap: Map<string, BatchedDeltaChunk> = new Map<string, BatchedDeltaChunk>();
  private timerId: number = -1;

  constructor(onFlush: DeltaBatchFlushCallback, options?: DeltaBatcherOptions) {
    this.onFlush = onFlush;
    const rawInterval: number = options?.intervalMs ?? DEFAULT_BATCH_INTERVAL_MS;
    this.intervalMs = rawInterval > 0 ? rawInterval : DEFAULT_BATCH_INTERVAL_MS;
    this.scheduler = options?.scheduler;
  }

  /**
   * 构造通道聚合唯一键：`messageId:kind:ordinal`
   */
  public static buildKey(messageId: string, kind: DeltaStreamKind, ordinal: number): string {
    return `${messageId}:${kind}:${ordinal}`;
  }

  /**
   * 入队单条流式增量，按 `messageId:kind:ordinal` 在 Map 中原地合并
   */
  public enqueue(
    sessionId: string,
    messageId: string,
    kind: DeltaStreamKind,
    ordinal: number,
    deltaText: string,
    partId?: string
  ): void {
    if (deltaText.length === 0 || messageId.length === 0) {
      return;
    }

    const key: string = DeltaBatcher.buildKey(messageId, kind, ordinal);
    const existing: BatchedDeltaChunk | undefined = this.pendingMap.get(key);
    if (existing !== undefined) {
      existing.deltaText += deltaText;
    } else {
      const resolvedPartId: string = (partId !== undefined && partId.length > 0) ? partId : key;
      this.pendingMap.set(key, {
        key: key,
        sessionId: sessionId,
        messageId: messageId,
        kind: kind,
        ordinal: ordinal,
        partId: resolvedPartId,
        deltaText: deltaText
      });
    }

    this.ensureTimerScheduled();
  }

  /**
   * 立即同步刷出所有待合帧增量（控制事件前强制调用以保障因果顺序）
   */
  public flushNow(): BatchedDeltaChunk[] {
    this.cancelScheduledTimer();

    if (this.pendingMap.size === 0) {
      return [];
    }

    const batch: BatchedDeltaChunk[] = [];
    this.pendingMap.forEach((chunk: BatchedDeltaChunk): void => {
      batch.push({
        key: chunk.key,
        sessionId: chunk.sessionId,
        messageId: chunk.messageId,
        kind: chunk.kind,
        ordinal: chunk.ordinal,
        partId: chunk.partId,
        deltaText: chunk.deltaText
      });
    });
    this.pendingMap.clear();

    this.onFlush(batch);
    return batch;
  }

  /**
   * 清空队列并取消定时器（不触发刷出回调，用于切换会话或断开连接）
   */
  public clear(): void {
    this.cancelScheduledTimer();
    this.pendingMap.clear();
  }

  /**
   * 当前是否存在待刷出的缓冲增量
   */
  public hasPending(): boolean {
    return this.pendingMap.size > 0;
  }

  /**
   * 当前待刷出通道数
   */
  public getPendingCount(): number {
    return this.pendingMap.size;
  }

  /**
   * 获取当前配置的合帧间隔（毫秒）
   */
  public getIntervalMs(): number {
    return this.intervalMs;
  }

  private ensureTimerScheduled(): void {
    if (this.timerId !== -1) {
      return;
    }
    const tick = (): void => {
      this.timerId = -1;
      this.flushNow();
    };
    if (this.scheduler !== undefined) {
      this.timerId = this.scheduler.schedule(tick, this.intervalMs);
    } else {
      this.timerId = setTimeout(tick, this.intervalMs);
    }
  }

  private cancelScheduledTimer(): void {
    if (this.timerId === -1) {
      return;
    }
    const idToCancel: number = this.timerId;
    this.timerId = -1;
    if (this.scheduler !== undefined) {
      this.scheduler.cancel(idToCancel);
    } else {
      clearTimeout(idToCancel);
    }
  }
}
