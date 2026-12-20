import { IncrementalMarkdownEngine } from '../markdown/IncrementalMarkdownEngine';
import {
  MarkdownBlockItem,
  TranscriptStructureEvent
} from '../markdown/MarkdownModel';

/**
 * 对话转录虚拟化数据源（PRD 第 5.4 节）
 *
 * - 实现 ArkUI `IDataSource`，零拷贝直读 `IncrementalMarkdownEngine.blocks`
 * - 订阅引擎结构变更事件，细粒度触发 `onDataAdd` / `onDataDelete` / `onDataChange` / `onDataReloaded`
 * - 提供不可变 Key 生成器 `getBlockKey`，严格仅返回 `item.blockId`，严禁拼接 `rawText` 或 `revision`
 */
export class TranscriptDataSource implements IDataSource {
  private readonly engine: IncrementalMarkdownEngine;
  private readonly listeners: DataChangeListener[] = [];
  private unsubscribeEngine: (() => void) | undefined = undefined;

  constructor(engine: IncrementalMarkdownEngine) {
    this.engine = engine;
    this.unsubscribeEngine = this.engine.subscribeStructureChanges((event: TranscriptStructureEvent): void => {
      this.handleStructureEvent(event);
    });
  }

  /**
   * 不可变 LazyForEach Key：严格仅使用 `blockId`，防止流式吐字每帧销毁重建 ListItem
   */
  public static getBlockKey(item: MarkdownBlockItem): string {
    return item.blockId;
  }

  public totalCount(): number {
    return this.engine.blocks.length;
  }

  public getData(index: number): MarkdownBlockItem {
    return this.engine.blocks[index];
  }

  public registerDataChangeListener(listener: DataChangeListener): void {
    if (this.listeners.indexOf(listener) < 0) {
      this.listeners.push(listener);
    }
  }

  public unregisterDataChangeListener(listener: DataChangeListener): void {
    const idx: number = this.listeners.indexOf(listener);
    if (idx >= 0) {
      this.listeners.splice(idx, 1);
    }
  }

  /**
   * 释放引擎结构变更订阅与监听器引用（在视图 aboutToDisappear 时调用）
   */
  public dispose(): void {
    if (this.unsubscribeEngine !== undefined) {
      this.unsubscribeEngine();
      this.unsubscribeEngine = undefined;
    }
    this.listeners.splice(0, this.listeners.length);
  }

  private handleStructureEvent(event: TranscriptStructureEvent): void {
    if (this.listeners.length === 0) {
      return;
    }

    if (event.kind === 'reset') {
      for (let i: number = 0; i < this.listeners.length; i++) {
        this.listeners[i].onDataReloaded();
      }
      return;
    }

    if (event.kind === 'insert') {
      const insertCount: number = Math.max(1, event.count);
      for (let offset: number = 0; offset < insertCount; offset++) {
        const targetIndex: number = event.index + offset;
        for (let i: number = 0; i < this.listeners.length; i++) {
          this.listeners[i].onDataAdd(targetIndex);
        }
      }
      return;
    }

    if (event.kind === 'delete') {
      const deleteCount: number = Math.max(1, event.count);
      for (let offset: number = 0; offset < deleteCount; offset++) {
        for (let i: number = 0; i < this.listeners.length; i++) {
          this.listeners[i].onDataDelete(event.index);
        }
      }
      return;
    }

    if (event.kind === 'update') {
      for (let i: number = 0; i < this.listeners.length; i++) {
        this.listeners[i].onDataChange(event.index);
      }
    }
  }
}
