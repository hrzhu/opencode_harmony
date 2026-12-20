import { FileDiffStatus } from 'core_model';
import { DiffRowItem } from '../parser/UnifiedDiffParser';
import { DiffListDataSource } from './DiffListDataSource';

/**
 * 一维扁平化虚拟化 Diff 查看器（PRD 第 5.6 & 6 节）
 *
 * - 使用单层 `List` + `LazyForEach`（`cachedCount(16)`），严禁双层嵌套列表
 * - 横向滚动模式通过单层外置 `Scroll(Horizontal)` 包裹定高 `List` 实现整页联动平移，禁止每行内嵌横向 Scroll
 * - 双列定宽行号槽（旧行号 | 新行号）+ 等宽代码文本，完整兼容深浅色语义配色与无障碍热区要求
 */
@ComponentV2
export struct DiffViewer {
  @Param @Require dataSource: DiffListDataSource;
  @Param wordWrap: boolean = false;
  @Param horizontalWidthVp: number = 640;
  @Param copyingFileKey: string = '';
  @Param copiedFileKey: string = '';
  @Param copyFailedFileKey: string = '';

  @Event onToggleFile: (fileKey: string) => void = () => {};
  @Event onCopyFilePatch: (fileKey: string, rawPatch: string, filePath: string) => void = () => {};
  @Event onExpandLargeFile: (fileKey: string) => void = () => {};

  @Local viewportWidthVp: number = 360;

  private resolveEffectiveHorizontalListWidth(): number {
    return Math.max(this.viewportWidthVp, this.horizontalWidthVp);
  }

  private resolveVisibleHeaderWidth(): number {
    return Math.max(280, this.viewportWidthVp - 24);
  }

  private formatStatusLabel(status?: FileDiffStatus): string {
    if (status === 'added') {
      return '新建';
    }
    if (status === 'deleted') {
      return '删除';
    }
    if (status === 'renamed') {
      return '重命名';
    }
    return '修改';
  }

  private resolveStatusTextColor(status?: FileDiffStatus): Resource {
    if (status === 'added') {
      return $r('app.color.diff_add_text');
    }
    if (status === 'deleted') {
      return $r('app.color.diff_del_text');
    }
    if (status === 'renamed') {
      return $r('app.color.diff_hunk_text');
    }
    return $r('sys.color.brand');
  }

  private resolveStatusBgColor(status?: FileDiffStatus): Resource {
    if (status === 'added') {
      return $r('app.color.diff_add_bg');
    }
    if (status === 'deleted') {
      return $r('app.color.diff_del_bg');
    }
    if (status === 'renamed') {
      return $r('app.color.diff_hunk_bg');
    }
    return $r('sys.color.comp_background_tertiary');
  }

  private resolveLineBgColor(kind: string): Resource {
    if (kind === 'ADD') {
      return $r('app.color.diff_add_bg');
    }
    if (kind === 'DEL') {
      return $r('app.color.diff_del_bg');
    }
    return $r('app.color.diff_surface_bg');
  }

  private resolveGutterBgColor(kind: string): Resource {
    if (kind === 'ADD') {
      return $r('app.color.diff_add_gutter_bg');
    }
    if (kind === 'DEL') {
      return $r('app.color.diff_del_gutter_bg');
    }
    return $r('app.color.diff_gutter_bg');
  }

  private resolveCodeTextColor(kind: string): Resource {
    if (kind === 'ADD') {
      return $r('app.color.diff_add_text');
    }
    if (kind === 'DEL') {
      return $r('app.color.diff_del_text');
    }
    return $r('sys.color.font_primary');
  }

  private formatLineNum(num?: number): string {
    return num !== undefined && num > 0 ? `${num}` : '';
  }

  private resolveCopyButtonLabel(fileKey: string): string {
    if (this.copyingFileKey === fileKey) {
      return '复制中';
    }
    if (this.copiedFileKey === fileKey) {
      return '已复制';
    }
    if (this.copyFailedFileKey === fileKey) {
      return '失败';
    }
    return '复制';
  }

  @Builder
  private buildFileHeaderRow(row: DiffRowItem): void {
    Row() {
      Row({ space: 8 }) {
        Row({ space: 8 }) {
          SymbolGlyph(
            row.collapsed === true
              ? $r('sys.symbol.chevron_right')
              : $r('sys.symbol.chevron_down')
          )
            .fontSize(15)
            .fontColor([$r('sys.color.font_secondary')])

          Text(this.formatStatusLabel(row.fileStatus))
            .fontSize(11)
            .fontWeight(FontWeight.Medium)
            .fontColor(this.resolveStatusTextColor(row.fileStatus))
            .padding({ left: 6, right: 6, top: 2, bottom: 2 })
            .borderRadius(6)
            .backgroundColor(this.resolveStatusBgColor(row.fileStatus))

          Column({ space: 2 }) {
            Text(row.filePath)
              .fontSize(13)
              .fontWeight(FontWeight.Medium)
              .fontFamily('monospace')
              .fontColor($r('sys.color.font_primary'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })

            Row({ space: 8 }) {
              Text(`+${row.fileAdditions ?? 0}`)
                .fontSize(11)
                .fontWeight(FontWeight.Medium)
                .fontFamily('monospace')
                .fontColor($r('app.color.diff_add_text'))

              Text(`-${row.fileDeletions ?? 0}`)
                .fontSize(11)
                .fontWeight(FontWeight.Medium)
                .fontFamily('monospace')
                .fontColor($r('app.color.diff_del_text'))

              Text(row.collapsed === true ? '已折叠' : `${row.fileLineCount ?? 0} 行`)
                .fontSize(11)
                .fontColor($r('sys.color.font_tertiary'))
            }
          }
          .layoutWeight(1)
          .alignItems(HorizontalAlign.Start)
        }
        .layoutWeight(1)
        .constraintSize({ minHeight: 44 })
        .alignItems(VerticalAlign.Center)
        .stateStyles({
          normal: {
            .opacity(1)
          },
          pressed: {
            .opacity(0.72)
          }
        })
        .accessibilityGroup(true)
        .accessibilityText(
          `文件 ${row.filePath}，${this.formatStatusLabel(row.fileStatus)}，新增 ${row.fileAdditions ?? 0} 行，删除 ${row.fileDeletions ?? 0} 行，${row.collapsed === true ? '点击展开' : '点击折叠'}`
        )
        .onClick(() => {
          this.onToggleFile(row.fileKey);
        })

        Button({ type: ButtonType.Normal, stateEffect: true }) {
          Row({ space: 4 }) {
            SymbolGlyph(
              this.copiedFileKey === row.fileKey
                ? $r('sys.symbol.checkmark')
                : $r('sys.symbol.plus_square_on_square')
            )
              .fontSize(13)
              .fontColor([
                this.copiedFileKey === row.fileKey
                  ? $r('app.color.diff_add_text')
                  : $r('sys.color.font_secondary')
              ])

            Text(this.resolveCopyButtonLabel(row.fileKey))
              .fontSize(11)
              .fontColor(
                this.copiedFileKey === row.fileKey
                  ? $r('app.color.diff_add_text')
                  : (this.copyFailedFileKey === row.fileKey
                    ? $r('app.color.diff_del_text')
                    : $r('sys.color.font_secondary'))
              )
          }
          .padding({ left: 8, right: 8 })
        }
        .constraintSize({ minWidth: 40, minHeight: 40 })
        .borderRadius(8)
        .backgroundColor($r('sys.color.comp_background_tertiary'))
        .enabled(
          this.copyingFileKey !== row.fileKey &&
          row.rawPatch !== undefined &&
          row.rawPatch.trim().length > 0
        )
        .accessibilityText(`复制 ${row.filePath} 的 Diff 补丁`)
        .onClick(() => {
          this.onCopyFilePatch(row.fileKey, row.rawPatch ?? '', row.filePath);
        })
      }
      .width(this.wordWrap ? '100%' : this.resolveVisibleHeaderWidth())
      .alignItems(VerticalAlign.Center)
    }
    .width('100%')
    .padding({ left: 10, right: 8, top: 8, bottom: 8 })
    .margin({ top: 8 })
    .borderRadius({ topLeft: 12, topRight: 12, bottomLeft: row.collapsed === true ? 12 : 0, bottomRight: row.collapsed === true ? 12 : 0 })
    .backgroundColor($r('sys.color.comp_background_list_card'))
    .borderWidth(1)
    .borderColor($r('sys.color.comp_divider'))
    .alignItems(VerticalAlign.Center)
  }

  @Builder
  private buildHunkHeaderRow(row: DiffRowItem): void {
    Row() {
      Text(row.content)
        .fontSize(11.5)
        .lineHeight(18)
        .fontFamily('monospace')
        .fontColor($r('app.color.diff_hunk_text'))
        .maxLines(this.wordWrap ? 4 : 1)
        .width('100%')
    }
    .width('100%')
    .padding({ left: 10, right: 10, top: 4, bottom: 4 })
    .backgroundColor($r('app.color.diff_hunk_bg'))
    .border({
      width: { left: 1, right: 1 },
      color: $r('sys.color.comp_divider')
    })
    .accessibilityGroup(true)
    .accessibilityText(
      `${row.kind === 'ADD' ? '新增行' : (row.kind === 'DEL' ? '删除行' : '上下文行')} ${row.newLineNumber ?? row.oldLineNumber ?? ''} ${row.content}`
    )
  }

  @Builder
  private buildCodeLineRow(row: DiffRowItem): void {
    Row({ space: 0 }) {
      // 双列定宽行号槽（旧行号 | 新行号）
      Row({ space: 0 }) {
        Text(this.formatLineNum(row.oldLineNumber))
          .width(34)
          .fontSize(11)
          .lineHeight(19)
          .fontFamily('monospace')
          .fontColor($r('app.color.diff_gutter_text'))
          .textAlign(TextAlign.End)
          .padding({ right: 4 })
          .maxLines(1)

        Text(this.formatLineNum(row.newLineNumber))
          .width(34)
          .fontSize(11)
          .lineHeight(19)
          .fontFamily('monospace')
          .fontColor($r('app.color.diff_gutter_text'))
          .textAlign(TextAlign.End)
          .padding({ right: 5 })
          .maxLines(1)
      }
      .backgroundColor(this.resolveGutterBgColor(row.kind))
      .padding({ top: 1, bottom: 1 })

      // 变更前缀符号（+ / - / 空格）
      Text(row.prefix)
        .width(16)
        .fontSize(12)
        .lineHeight(19)
        .fontWeight(row.kind === 'CONTEXT' ? FontWeight.Normal : FontWeight.Bold)
        .fontFamily('monospace')
        .fontColor(this.resolveCodeTextColor(row.kind))
        .textAlign(TextAlign.Center)
        .padding({ top: 1, bottom: 1 })

      // 代码正文
      Text(row.content.length > 0 ? row.content : ' ')
        .fontSize(12)
        .lineHeight(19)
        .fontFamily('monospace')
        .fontColor(this.resolveCodeTextColor(row.kind))
        .copyOption(CopyOptions.LocalDevice)
        .maxLines(this.wordWrap ? 20 : 1)
        .layoutWeight(1)
        .padding({ left: 2, right: 12, top: 1, bottom: 1 })
    }
    .width('100%')
    .alignItems(VerticalAlign.Top)
    .backgroundColor(this.resolveLineBgColor(row.kind))
    .border({
      width: { left: 1, right: 1 },
      color: $r('sys.color.comp_divider')
    })
    .accessibilityGroup(true)
    .accessibilityText(
      `${row.kind === 'ADD' ? '新增行' : (row.kind === 'DEL' ? '删除行' : '上下文行')} ${row.newLineNumber ?? row.oldLineNumber ?? ''} ${row.content}`
    )
  }

  @Builder
  private buildMetaRow(row: DiffRowItem): void {
    Row() {
      Text(row.content)
        .fontSize(12)
        .lineHeight(18)
        .fontFamily('monospace')
        .fontColor($r('app.color.diff_meta_text'))
        .width('100%')
    }
    .width('100%')
    .padding({ left: 12, right: 12, top: 6, bottom: 6 })
    .backgroundColor($r('app.color.diff_meta_bg'))
    .border({
      width: { left: 1, right: 1, bottom: 1 },
      color: $r('sys.color.comp_divider')
    })
  }

  @Builder
  private buildTruncateExpandRow(row: DiffRowItem): void {
    Row({ space: 6 }) {
      SymbolGlyph($r('sys.symbol.chevron_down'))
        .fontSize(14)
        .fontColor([$r('sys.color.brand')])

      Text(row.content)
        .fontSize(12)
        .fontWeight(FontWeight.Medium)
        .fontColor($r('sys.color.brand'))
    }
    .width('100%')
    .constraintSize({ minHeight: 44 })
    .justifyContent(FlexAlign.Center)
    .alignItems(VerticalAlign.Center)
    .backgroundColor($r('sys.color.comp_background_list_card'))
    .border({
      width: { left: 1, right: 1, bottom: 1 },
      color: $r('sys.color.comp_divider')
    })
    .stateStyles({
      normal: {
        .opacity(1)
      },
      pressed: {
        .opacity(0.72)
      }
    })
    .accessibilityGroup(true)
    .accessibilityText(`${row.filePath}，${row.content}`)
    .onClick(() => {
      this.onExpandLargeFile(row.fileKey);
    })
  }

  @Builder
  private buildVirtualizedList(listWidth: Length): void {
    List({ space: 0 }) {
      LazyForEach(
        this.dataSource,
        (row: DiffRowItem) => {
          ListItem() {
            if (row.kind === 'FILE_HEADER') {
              this.buildFileHeaderRow(row)
            } else if (row.kind === 'HUNK_HEADER') {
              this.buildHunkHeaderRow(row)
            } else if (row.kind === 'META') {
              this.buildMetaRow(row)
            } else if (row.kind === 'TRUNCATE_EXPAND') {
              this.buildTruncateExpandRow(row)
            } else {
              this.buildCodeLineRow(row)
            }
          }
          .width('100%')
        },
        (row: DiffRowItem): string => DiffListDataSource.getRowKey(row)
      )
    }
    .width(listWidth)
    .height('100%')
    .padding({ left: 12, right: 12, top: 4, bottom: 24 })
    .cachedCount(16)
    .scrollBar(BarState.Auto)
    .edgeEffect(EdgeEffect.Spring)
  }

  build() {
    Column() {
      if (this.wordWrap) {
        this.buildVirtualizedList('100%')
      } else {
        Scroll() {
          this.buildVirtualizedList(this.resolveEffectiveHorizontalListWidth())
        }
        .width('100%')
        .height('100%')
        .scrollable(ScrollDirection.Horizontal)
        .scrollBar(BarState.Auto)
        .edgeEffect(EdgeEffect.Spring)
      }
    }
    .width('100%')
    .height('100%')
    .onAreaChange((_oldArea: Area, newArea: Area) => {
      const nextWidth: number = typeof newArea.width === 'number' ? newArea.width : 0;
      if (nextWidth > 0 && Math.abs(nextWidth - this.viewportWidthVp) > 1) {
        this.viewportWidthVp = nextWidth;
      }
    })
  }
}
