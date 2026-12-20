import { DiffRowItem } from '../parser/UnifiedDiffParser';

/**
 * 一维扁平化 Diff 虚拟化数据源（PRD 第 5.6 节）
 *
 * - 实现 ArkUI `IDataSource`，供 `List` + `LazyForEach`（`cachedCount(16)`）流畅渲染数百行代码变更
 * - 行 Key 严格由不可变 `rowKey` + 折叠态标识构成，避免整表抖动重建
 */
export class DiffListDataSource implements IDataSource {
  private rows: DiffRowItem[] = [];
  private readonly listeners: DataChangeListener[] = [];

  public static getRowKey(row: DiffRowItem): string {
    if (row.kind === 'FILE_HEADER') {
      return `${row.rowKey}_${row.collapsed ? 'c' : 'e'}`;
    }
    return row.rowKey;
  }

  public replaceRows(nextRows: DiffRowItem[]): void {
    this.rows = nextRows;
    for (let i: number = 0; i < this.listeners.length; i++) {
      this.listeners[i].onDataReloaded();
    }
  }

  public totalCount(): number {
    return this.rows.length;
  }

  public getData(index: number): DiffRowItem {
    return this.rows[index];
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

  public dispose(): void {
    this.listeners.splice(0, this.listeners.length);
  }
}
