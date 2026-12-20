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
  @Param sessionLoadEpoch: number = 0;

  @Local stickToBottom: boolean = true;
  @Local showJumpToBottom: boolean = false;

  private readonly listScroller: Scroller = new Scroller();
  private dataSource: TranscriptDataSource | undefined = undefined;
  private lastVisibleIndex: number = 0;
  private lastObservedBlockCount: number = 0;
  private isListAttached: boolean = false;
  private isUserScrolling: boolean = false;
  private isProgrammaticSmoothScrolling: boolean = false;
  private pendingBottomAlign: boolean = false;
  private settleBottomTimerId: number = -1;
  private lateSettleBottomTimerId: number = -1;
  private lastListHeight: number = 0;

  aboutToAppear(): void {
    this.dataSource = new TranscriptDataSource(this.engine);
    this.lastObservedBlockCount = this.engine.blocks.length;
    if (this.lastObservedBlockCount > 0) {
      this.stickToBottom = true;
      this.showJumpToBottom = false;
      this.pendingBottomAlign = true;
    }
  }

  aboutToDisappear(): void {
    this.clearSettleBottomTimer();
    this.isListAttached = false;
    if (this.dataSource !== undefined) {
      this.dataSource.dispose();
      this.dataSource = undefined;
    }
  }

  @Monitor('sessionLoadEpoch')
  onSessionLoadEpochChanged(): void {
    this.stickToBottom = true;
    this.showJumpToBottom = false;
    this.isUserScrolling = false;
    this.isProgrammaticSmoothScrolling = false;
    this.lastListHeight = 0;
    this.clearSettleBottomTimer();

    const count: number = this.engine.blocks.length;
    this.lastObservedBlockCount = count;
    if (count > 0) {
      this.pendingBottomAlign = true;
      if (this.isListAttached) {
        this.scheduleInitialBottomSettle();
      }
    } else {
      this.pendingBottomAlign = true;
    }
  }

  @Monitor('loadingMessages')
  onLoadingMessagesChanged(): void {
    if (!this.loadingMessages && this.stickToBottom && !this.isUserScrolling) {
      const count: number = this.engine.blocks.length;
      if (count > 0) {
        this.pendingBottomAlign = true;
        if (this.isListAttached) {
          this.scheduleInitialBottomSettle();
        }
      }
    }
  }

  @Monitor('engine.anchorBottomTick')
  onEngineAnchorBottomTick(): void {
    const count: number = this.engine.blocks.length;
    this.lastObservedBlockCount = count;
    this.stickToBottom = true;
    this.showJumpToBottom = false;
    this.isUserScrolling = false;
    this.isProgrammaticSmoothScrolling = false;

    if (count <= 0) {
      this.pendingBottomAlign = false;
      this.clearSettleBottomTimer();
      return;
    }

    this.pendingBottomAlign = true;
    if (this.isListAttached) {
      this.scheduleInitialBottomSettle();
    }
  }

  @Monitor('engine.streamTick')
  onEngineStreamTick(): void {
    const count: number = this.engine.blocks.length;
    if (count === 0) {
      this.lastObservedBlockCount = 0;
      this.stickToBottom = true;
      this.showJumpToBottom = false;
      this.isUserScrolling = false;
      this.isProgrammaticSmoothScrolling = false;
      this.pendingBottomAlign = false;
      this.clearSettleBottomTimer();
      return;
    }

    const grewOrReset: boolean = count !== this.lastObservedBlockCount;
    this.lastObservedBlockCount = count;

    if (this.stickToBottom && !this.isProgrammaticSmoothScrolling && !this.isUserScrolling) {
      if (this.isListAttached) {
        this.scrollToBottomImmediate(count);
        if (grewOrReset) {
          this.scheduleBottomSettle();
        }
      } else {
        this.pendingBottomAlign = true;
      }
    }
  }

  private clearSettleBottomTimer(): void {
    if (this.settleBottomTimerId >= 0) {
      clearTimeout(this.settleBottomTimerId);
      this.settleBottomTimerId = -1;
    }
    if (this.lateSettleBottomTimerId >= 0) {
      clearTimeout(this.lateSettleBottomTimerId);
      this.lateSettleBottomTimerId = -1;
    }
  }

  private scheduleInitialBottomSettle(): void {
    this.clearSettleBottomTimer();
    this.settleBottomTimerId = setTimeout((): void => {
      this.settleBottomTimerId = -1;
      if (!this.stickToBottom || this.isUserScrolling || this.isProgrammaticSmoothScrolling || !this.isListAttached) {
        return;
      }
      const count: number = this.engine.blocks.length;
      if (count > 0) {
        this.scrollToBottomImmediate(count);
      }
    }, 24);
    this.lateSettleBottomTimerId = setTimeout((): void => {
      this.lateSettleBottomTimerId = -1;
      if (!this.stickToBottom || this.isUserScrolling || this.isProgrammaticSmoothScrolling || !this.isListAttached) {
        return;
      }
      const count: number = this.engine.blocks.length;
      if (count > 0) {
        this.scrollToBottomImmediate(count);
      }
    }, 120);
  }

  private scheduleBottomSettle(): void {
    if (this.settleBottomTimerId >= 0) {
      clearTimeout(this.settleBottomTimerId);
      this.settleBottomTimerId = -1;
    }
    this.settleBottomTimerId = setTimeout((): void => {
      this.settleBottomTimerId = -1;
      if (!this.stickToBottom || this.isUserScrolling || this.isProgrammaticSmoothScrolling || !this.isListAttached) {
        return;
      }
      const count: number = this.engine.blocks.length;
      if (count > 0) {
        this.scrollToBottomImmediate(count);
      }
    }, 48);
  }

  private scrollToBottomImmediate(totalCount: number): void {
    if (totalCount <= 0) {
      return;
    }
    if (!this.isListAttached) {
      this.pendingBottomAlign = true;
      return;
    }
    try {
      // 严格仅调用无动画 scrollToIndex(..., ScrollAlign.END)，避免同帧紧接 scrollEdge(Edge.Bottom) 覆盖目标或触发未测量列表跳顶
      this.listScroller.scrollToIndex(totalCount - 1, false, ScrollAlign.END);
      this.pendingBottomAlign = false;
    } catch {
      // 列表尚未完成绑定时记录待贴底标记，待 onAreaChange / 延迟校准接力执行
      this.pendingBottomAlign = true;
    }
  }

  private handleJumpToBottomClick(): void {
    const count: number = this.engine.blocks.length;
    this.stickToBottom = true;
    this.showJumpToBottom = false;
    this.isUserScrolling = false;
    this.clearSettleBottomTimer();
    if (count <= 0) {
      return;
    }

    if (this.isAtListBottomSafe()) {
      this.isProgrammaticSmoothScrolling = false;
      this.scrollToBottomImmediate(count);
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

    // 仅在用户主动滚动离开最后 2 块时才解锁贴底，避免首帧加载、历史水合、流式加块或键盘弹出误判
    if (endIndex < total - 2) {
      if (this.isUserScrolling) {
        if (this.stickToBottom) {
          this.stickToBottom = false;
        }
        if (!this.showJumpToBottom) {
          this.showJumpToBottom = true;
        }
      } else if (!this.stickToBottom && !this.isProgrammaticSmoothScrolling) {
        if (!this.showJumpToBottom) {
          this.showJumpToBottom = true;
        }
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
        List({
          space: 10,
          initialIndex: Math.max(0, this.engine.blockCount - 1),
          scroller: this.listScroller
        }) {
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
        .onAttach(() => {
          this.isListAttached = true;
          const count: number = this.engine.blocks.length;
          if (count > 0 && (this.stickToBottom || this.pendingBottomAlign)) {
            this.pendingBottomAlign = true;
          }
        })
        .onAppear(() => {
          const count: number = this.engine.blocks.length;
          if (count > 0 && this.stickToBottom && !this.isUserScrolling && !this.isProgrammaticSmoothScrolling) {
            this.scheduleInitialBottomSettle();
          }
        })
        .onDetach(() => {
          this.isListAttached = false;
          this.lastListHeight = 0;
          this.clearSettleBottomTimer();
        })
        .onAreaChange((_oldValue: Area, newValue: Area) => {
          const nextHeight: number = typeof newValue.height === 'number' ? newValue.height : 0;
          const heightChanged: boolean = nextHeight > 0 && nextHeight !== this.lastListHeight;
          this.lastListHeight = nextHeight;
          const shouldAlign: boolean = (heightChanged || this.pendingBottomAlign) && nextHeight > 0;
          if (
            shouldAlign &&
            this.stickToBottom &&
            !this.isUserScrolling &&
            !this.isProgrammaticSmoothScrolling &&
            this.engine.blocks.length > 0
          ) {
            const wasPending: boolean = this.pendingBottomAlign;
            this.scrollToBottomImmediate(this.engine.blocks.length);
            if (wasPending) {
              this.scheduleInitialBottomSettle();
            }
          }
        })
        .onWillScroll((scrollOffset: number, _scrollState: ScrollState, scrollSource: ScrollSource) => {
          const isUserInitiated: boolean =
            scrollSource === ScrollSource.DRAG ||
            scrollSource === ScrollSource.FLING ||
            scrollSource === ScrollSource.OTHER_USER_INPUT ||
            scrollSource === ScrollSource.SCROLL_BAR ||
            scrollSource === ScrollSource.SCROLL_BAR_FLING;

          if (isUserInitiated) {
            this.isUserScrolling = true;
            this.isProgrammaticSmoothScrolling = false;
            this.pendingBottomAlign = false;
            this.clearSettleBottomTimer();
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
          this.isUserScrolling = false;
          this.isProgrammaticSmoothScrolling = false;
          if (this.isAtListBottomSafe()) {
            this.stickToBottom = true;
            this.showJumpToBottom = false;
          }
        })
      }

      // “回到底部”悬浮箭头按钮（仅解锁贴底时显现，简洁圆角图标风格）
      if (this.showJumpToBottom && this.engine.blockCount > 0) {
        Button({ type: ButtonType.Normal, stateEffect: true }) {
          SymbolGlyph($r('sys.symbol.arrow_down'))
            .fontSize(19)
            .fontColor([$r('sys.color.font_primary')])
        }
        .width(40)
        .height(40)
        .borderRadius(12)
        .backgroundColor($r('sys.color.comp_background_list_card'))
        .borderWidth(1)
        .borderColor($r('sys.color.comp_divider'))
        .shadow({
          radius: 12,
          color: '#33000000',
          offsetX: 0,
          offsetY: 4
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
