import { IncrementalMarkdownEngine } from '../markdown/IncrementalMarkdownEngine';
import { MarkdownBlockItem } from '../markdown/MarkdownModel';
import { MarkdownBlockView } from './MarkdownBlockView';
import { TranscriptDataSource } from './TranscriptDataSource';

/**
 * 智能贴底虚拟化对话列表（PRD 第 5.4 & 6 节）
 *
 * - 使用 `List` + `LazyForEach` + `Scroller`，Key 严格锁定为不可变 `blockId`
 * - 智能贴底滚动：处于底部时随 `engine.streamTick` 无动画贴底；用户手指向上滑动离开最后 2 块立即解锁贴底，不再强行拉回
 * - 解锁贴底后右下角浮现“回到底部”悬浮按钮，点击平滑回底并重新锁底
 * - 兼容折叠屏展开态：内容施加 `constraintSize({ maxWidth: 640 })` 居中约束
 */
@ComponentV2
export struct TranscriptListView {
  @Param @Require engine: IncrementalMarkdownEngine;
  @Param loadingMessages: boolean = false;
  @Param sessionDirectory: string = '';

  @Local stickToBottom: boolean = true;
  @Local showJumpToBottom: boolean = false;

  private readonly listScroller: Scroller = new Scroller();
  private dataSource: TranscriptDataSource | undefined = undefined;
  private lastVisibleIndex: number = 0;
  private lastObservedBlockCount: number = 0;
  private isProgrammaticSmoothScrolling: boolean = false;

  aboutToAppear(): void {
    this.dataSource = new TranscriptDataSource(this.engine);
    this.lastObservedBlockCount = this.engine.blocks.length;
  }

  aboutToDisappear(): void {
    if (this.dataSource !== undefined) {
      this.dataSource.dispose();
      this.dataSource = undefined;
    }
  }

  @Monitor('engine.streamTick')
  onEngineStreamTick(): void {
    const count: number = this.engine.blocks.length;
    if (count === 0) {
      this.lastObservedBlockCount = 0;
      this.stickToBottom = true;
      this.showJumpToBottom = false;
      return;
    }

    const grewOrReset: boolean = count !== this.lastObservedBlockCount;
    this.lastObservedBlockCount = count;

    if (this.stickToBottom && !this.isProgrammaticSmoothScrolling) {
      this.scrollToBottomImmediate(count, grewOrReset);
    }
  }

  private scrollToBottomImmediate(totalCount: number, indexChanged: boolean): void {
    if (totalCount <= 0) {
      return;
    }
    try {
      if (indexChanged) {
        this.listScroller.scrollToIndex(totalCount - 1, false, ScrollAlign.END);
      }
      this.listScroller.scrollEdge(Edge.Bottom);
    } catch {
      // 忽略列表尚未挂载时的滚动调用
    }
  }

  private handleJumpToBottomClick(): void {
    const count: number = this.engine.blocks.length;
    this.stickToBottom = true;
    this.showJumpToBottom = false;
    if (count <= 0) {
      return;
    }

    this.isProgrammaticSmoothScrolling = true;
    try {
      // 距离较远时先无动画跳转至末屏附近再平滑滚至最底，避免 LazyForEach 沿途全量测量造成长帧
      if (count - 1 - this.lastVisibleIndex > 14) {
        this.listScroller.scrollToIndex(Math.max(0, count - 6), false, ScrollAlign.START);
      }
      this.listScroller.scrollToIndex(count - 1, true, ScrollAlign.END);
    } catch {
      this.isProgrammaticSmoothScrolling = false;
    }
  }

  private handleUserScrollIndex(endIndex: number): void {
    this.lastVisibleIndex = endIndex;
    const total: number = this.engine.blocks.length;
    if (total <= 0) {
      return;
    }

    // 离开最后 2 块时立即解锁贴底并浮现“回到底部”按钮
    if (endIndex < total - 2) {
      if (this.stickToBottom && !this.isProgrammaticSmoothScrolling) {
        this.stickToBottom = false;
      }
      if (!this.showJumpToBottom) {
        this.showJumpToBottom = true;
      }
    } else if (endIndex >= total - 1 && this.isAtListBottomSafe()) {
      this.stickToBottom = true;
      this.showJumpToBottom = false;
    }
  }

  private isAtListBottomSafe(): boolean {
    try {
      return this.listScroller.isAtEnd();
    } catch {
      return false;
    }
  }

  @Builder
  private buildEmptyOrLoadingState(): void {
    Column({ space: 12 }) {
      if (this.loadingMessages) {
        LoadingProgress()
          .width(28)
          .height(28)
          .color($r('sys.color.brand'))
        Text('正在加载会话历史消息...')
          .fontSize(14)
          .fontColor($r('sys.color.font_secondary'))
      } else {
        Column() {
          SymbolGlyph($r('sys.symbol.ellipsis_bubble'))
            .fontSize(26)
            .fontColor([$r('sys.color.brand')])
        }
        .width(52)
        .height(52)
        .borderRadius(16)
        .justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Center)
        .backgroundColor($r('sys.color.comp_background_tertiary'))

        Text('开始与 OpenCode 对话')
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('sys.color.font_primary'))

        Text('在下方输入任务描述或 `/` 命令，模型思考、代码高亮与工具执行将实时流式呈现。')
          .fontSize(13)
          .lineHeight(20)
          .fontColor($r('sys.color.font_secondary'))
          .textAlign(TextAlign.Center)

        if (this.sessionDirectory.length > 0) {
          Text(this.sessionDirectory)
            .fontSize(12)
            .fontFamily('monospace')
            .fontColor($r('sys.color.font_tertiary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .padding({ left: 10, right: 10, top: 4, bottom: 4 })
            .borderRadius(8)
            .backgroundColor($r('sys.color.comp_background_tertiary'))
        }
      }
    }
    .width('100%')
    .constraintSize({ maxWidth: 480 })
    .padding({ left: 24, right: 24, top: 48, bottom: 48 })
    .alignItems(HorizontalAlign.Center)
  }

  build() {
    Stack({ alignContent: Alignment.BottomEnd }) {
      if (this.engine.blockCount === 0) {
        Column() {
          this.buildEmptyOrLoadingState()
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Center)
      } else if (this.dataSource !== undefined) {
        List({ space: 10, scroller: this.listScroller }) {
          LazyForEach(
            this.dataSource,
            (block: MarkdownBlockItem) => {
              ListItem() {
                Column() {
                  Column() {
                    MarkdownBlockView({ block: block })
                  }
                  .width('100%')
                  .constraintSize({ maxWidth: 640 })
                }
                .width('100%')
                .alignItems(HorizontalAlign.Center)
              }
              .width('100%')
            },
            (block: MarkdownBlockItem): string => TranscriptDataSource.getBlockKey(block)
          )
        }
        .width('100%')
        .height('100%')
        .padding({ left: 16, right: 16, top: 12, bottom: 16 })
        .cachedCount(8)
        .scrollBar(BarState.Auto)
        .edgeEffect(EdgeEffect.Spring, { alwaysEnabled: true })
        .onWillScroll((scrollOffset: number, _scrollState: ScrollState, scrollSource: ScrollSource) => {
          const isUserInitiated: boolean =
            scrollSource === ScrollSource.DRAG ||
            scrollSource === ScrollSource.FLING ||
            scrollSource === ScrollSource.SCROLL_BAR ||
            scrollSource === ScrollSource.SCROLL_BAR_FLING;

          if (isUserInitiated) {
            this.isProgrammaticSmoothScrolling = false;
            // 用户向上翻看历史（内容向下偏移，scrollOffset < 0）立即解锁贴底，哪怕仍在超长末块内
            if (scrollOffset < -3 && this.stickToBottom) {
              this.stickToBottom = false;
              this.showJumpToBottom = true;
            }
          }
        })
        .onScrollIndex((_start: number, end: number, _center: number) => {
          this.handleUserScrollIndex(end);
        })
        .onReachEnd(() => {
          this.isProgrammaticSmoothScrolling = false;
          this.stickToBottom = true;
          this.showJumpToBottom = false;
        })
        .onScrollStop(() => {
          this.isProgrammaticSmoothScrolling = false;
          if (this.isAtListBottomSafe()) {
            this.stickToBottom = true;
            this.showJumpToBottom = false;
          }
        })
      }

      // “回到底部”悬浮按钮（仅解锁贴底时显现）
      if (this.showJumpToBottom && this.engine.blockCount > 0) {
        Button({ type: ButtonType.Capsule, stateEffect: true }) {
          Row({ space: 4 }) {
            SymbolGlyph($r('sys.symbol.chevron_down'))
              .fontSize(15)
              .fontColor([$r('sys.color.brand_font_contrary')])
            Text('回到底部')
              .fontSize(12)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('sys.color.brand_font_contrary'))
          }
          .padding({ left: 12, right: 14 })
        }
        .constraintSize({ minWidth: 40, minHeight: 40 })
        .backgroundColor($r('sys.color.brand'))
        .shadow({
          radius: 10,
          color: '#26000000',
          offsetX: 0,
          offsetY: 3
        })
        .margin({ right: 16, bottom: 14 })
        .accessibilityText('回到底部并锁定跟随最新回复')
        .transition(
          TransitionEffect.OPACITY.animation({
            duration: 150,
            curve: Curve.LinearOutSlowIn
          })
        )
        .onClick(() => {
          this.handleJumpToBottomClick();
        })
      }
    }
    .width('100%')
    .height('100%')
  }
}
