import { FileDiffDto } from 'core_model';
import { LanOpenCodeClient } from 'core_net';
import { appSessionHost } from '../app/AppSessionHost';
import { copyPlainTextToClipboard } from '../feature_chat/ui/MarkdownBlockView';
import {
  DiffRowItem,
  ParsedDiffDocument,
  UnifiedDiffParser
} from '../feature_diff/parser/UnifiedDiffParser';
import { DiffListDataSource } from '../feature_diff/ui/DiffListDataSource';
import { DiffViewer } from '../feature_diff/ui/DiffViewer';
import { DiffRouteParam } from '../navigation/RouteNames';

@Builder
export function DiffPageBuilder(): void {
  DiffPage();
}

/**
 * 行级 Unified Diff 代码变更审查页（PRD 第 5.6 & 6 节）
 *
 * - 数据源融合：优先尝试拉取 `GET /api/session/:id/diff`，若返回 404/400 或不可达则优雅降级为基于会话已水合 ToolCard（edit/write/patch）的补丁汇总，严禁阻断页面打开
 * - 顶部提供统计胶囊（N 文件 · +X -Y）、全部展开/折叠切换与横滚/自动换行切换
 * - 主体区域施加 `constraintSize({ maxWidth: 640 })` 居中约束适配宽屏与折叠屏
 */
@ComponentV2
export struct DiffPage {
  @Local sessionId: string = '';
  @Local sessionTitle: string = '代码变更审查';
  @Local loadingServerDiff: boolean = false;
  @Local sourceHint: string = '';
  @Local totalFiles: number = 0;
  @Local totalAdditions: number = 0;
  @Local totalDeletions: number = 0;
  @Local allCollapsed: boolean = false;
  @Local wordWrap: boolean = false;
  @Local horizontalWidthVp: number = 640;

  @Local copyingFileKey: string = '';
  @Local copiedFileKey: string = '';
  @Local copyFailedFileKey: string = '';

  private navStack: NavPathStack = new NavPathStack();
  private readonly dataSource: DiffListDataSource = new DiffListDataSource();
  private parsedDoc: ParsedDiffDocument = {
    files: [],
    totalFiles: 0,
    totalAdditions: 0,
    totalDeletions: 0
  };
  private collapsedFiles: Set<string> = new Set<string>();
  private expandedLargeFiles: Set<string> = new Set<string>();
  private loadSeq: number = 0;
  private copyFeedbackTimerId: number = -1;
  private hasLoadedOnce: boolean = false;

  aboutToDisappear(): void {
    this.clearCopyTimer();
    this.dataSource.dispose();
  }

  private clearCopyTimer(): void {
    if (this.copyFeedbackTimerId !== -1) {
      clearTimeout(this.copyFeedbackTimerId);
      this.copyFeedbackTimerId = -1;
    }
  }

  private showToastSafe(message: string): void {
    try {
      this.getUIContext().getPromptAction().showToast({
        message: message,
        duration: 1800
      });
    } catch {
      // 忽略页面销毁瞬间的提示异常
    }
  }

  private async loadSessionDiffs(): Promise<void> {
    const currentSeq: number = ++this.loadSeq;
    const toolCardDiffs: FileDiffDto[] = UnifiedDiffParser.extractDiffsFromTranscriptBlocks(
      appSessionHost.markdownEngine.blocks
    );

    // 若本地已水合的 ToolCard 中已有补丁，立即渲染首屏避免白屏等待
    if (toolCardDiffs.length > 0) {
      this.applyDiffDtos(toolCardDiffs);
      this.sourceHint = '来自当前会话工具变更记录';
    }

    const client: LanOpenCodeClient | undefined = appSessionHost.getActiveClient();
    if (client === undefined || this.sessionId.trim().length === 0) {
      if (toolCardDiffs.length === 0) {
        this.applyDiffDtos([]);
        this.sourceHint = '';
      }
      return;
    }

    this.loadingServerDiff = true;
    try {
      const serverDiffs: FileDiffDto[] = await client.getSessionDiff(this.sessionId);
      if (currentSeq !== this.loadSeq) {
        return;
      }
      const merged: FileDiffDto[] = UnifiedDiffParser.mergeDiffSources(serverDiffs, toolCardDiffs);
      this.applyDiffDtos(merged);
      if (serverDiffs.length > 0 && toolCardDiffs.length > 0) {
        this.sourceHint = '已融合服务端 diff 与会话工具补丁';
      } else if (serverDiffs.length > 0) {
        this.sourceHint = '来自服务端 /diff 接口';
      } else if (toolCardDiffs.length > 0) {
        this.sourceHint = '来自当前会话工具变更记录';
      } else {
        this.sourceHint = '';
      }
    } catch {
      // 服务端 404/400 或暂不可用时优雅降级为本地会话 ToolCard 补丁汇总，绝不阻断页面打开
      if (currentSeq !== this.loadSeq) {
        return;
      }
      this.applyDiffDtos(toolCardDiffs);
      this.sourceHint = toolCardDiffs.length > 0
        ? '已降级使用当前会话工具变更补丁'
        : '';
    } finally {
      if (currentSeq === this.loadSeq) {
        this.loadingServerDiff = false;
      }
    }
  }

  private applyDiffDtos(dtos: FileDiffDto[]): void {
    const doc: ParsedDiffDocument = UnifiedDiffParser.parseFileDiffs(dtos);
    this.parsedDoc = doc;
    this.totalFiles = doc.totalFiles;
    this.totalAdditions = doc.totalAdditions;
    this.totalDeletions = doc.totalDeletions;

    const nextCollapsed: Set<string> = new Set<string>();
    for (let i: number = 0; i < doc.files.length; i++) {
      if (doc.files[i].defaultCollapsed) {
        nextCollapsed.add(doc.files[i].fileKey);
      }
    }
    this.collapsedFiles = nextCollapsed;
    this.expandedLargeFiles = new Set<string>();
    this.syncAllCollapsedFlag();
    this.rebuildFlatRows();
  }

  private rebuildFlatRows(): void {
    const rows: DiffRowItem[] = UnifiedDiffParser.buildFlatRows(
      this.parsedDoc,
      this.collapsedFiles,
      this.expandedLargeFiles
    );
    const maxChars: number = UnifiedDiffParser.estimateMaxCodeLineChars(rows);
    // 左行号槽 + 前缀符号约 96vp，等宽 12fp 单字符约 7.4vp，下限 640vp 保证宽屏无留白断层
    const computedWidth: number = Math.max(640, Math.min(2200, Math.round(120 + maxChars * 7.6)));
    this.horizontalWidthVp = computedWidth;
    this.dataSource.replaceRows(rows);
  }

  private syncAllCollapsedFlag(): void {
    if (this.parsedDoc.files.length === 0) {
      this.allCollapsed = false;
      return;
    }
    this.allCollapsed = this.collapsedFiles.size >= this.parsedDoc.files.length;
  }

  private handleToggleSingleFile(fileKey: string): void {
    const next: Set<string> = new Set<string>(this.collapsedFiles);
    if (next.has(fileKey)) {
      next.delete(fileKey);
    } else {
      next.add(fileKey);
    }
    this.collapsedFiles = next;
    this.syncAllCollapsedFlag();
    this.rebuildFlatRows();
  }

  private handleToggleAllFiles(): void {
    if (this.parsedDoc.files.length === 0) {
      return;
    }
    const next: Set<string> = new Set<string>();
    if (!this.allCollapsed) {
      for (let i: number = 0; i < this.parsedDoc.files.length; i++) {
        next.add(this.parsedDoc.files[i].fileKey);
      }
    }
    this.collapsedFiles = next;
    this.syncAllCollapsedFlag();
    this.rebuildFlatRows();
  }

  private handleExpandLargeFile(fileKey: string): void {
    const next: Set<string> = new Set<string>(this.expandedLargeFiles);
    next.add(fileKey);
    this.expandedLargeFiles = next;
    this.rebuildFlatRows();
  }

  private async handleCopyFilePatch(fileKey: string, rawPatch: string, filePath: string): Promise<void> {
    if (this.copyingFileKey.length > 0 || rawPatch.trim().length === 0) {
      return;
    }
    this.copyingFileKey = fileKey;
    this.copiedFileKey = '';
    this.copyFailedFileKey = '';
    this.clearCopyTimer();

    try {
      const ok: boolean = await copyPlainTextToClipboard(rawPatch);
      if (ok) {
        this.copiedFileKey = fileKey;
        this.showToastSafe(`已复制 ${filePath} 的 Diff 补丁`);
      } else {
        this.copyFailedFileKey = fileKey;
        this.showToastSafe('剪贴板写入失败，请重试');
      }
      this.copyFeedbackTimerId = setTimeout((): void => {
        this.copyFeedbackTimerId = -1;
        this.copiedFileKey = '';
        this.copyFailedFileKey = '';
      }, 2000);
    } finally {
      this.copyingFileKey = '';
    }
  }

  @Builder
  private buildTopActionMenus(): void {
    Row({ space: 6 }) {
      if (this.totalFiles > 0) {
        Button(this.allCollapsed ? '全部展开' : '全部折叠', { type: ButtonType.Capsule, stateEffect: true })
          .constraintSize({ minHeight: 40 })
          .fontSize(12)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('sys.color.font_primary'))
          .backgroundColor($r('sys.color.comp_background_tertiary'))
          .accessibilityText(this.allCollapsed ? '展开全部文件变更' : '折叠全部文件变更')
          .onClick(() => {
            this.handleToggleAllFiles();
          })
      }

      Button({ type: ButtonType.Circle, stateEffect: true }) {
        if (this.loadingServerDiff) {
          LoadingProgress()
            .width(16)
            .height(16)
            .color($r('sys.color.font_primary'))
        } else {
          SymbolGlyph($r('sys.symbol.arrow_clockwise'))
            .fontSize(18)
            .fontColor([$r('sys.color.font_primary')])
        }
      }
      .width(40)
      .height(40)
      .backgroundColor($r('sys.color.comp_background_tertiary'))
      .enabled(!this.loadingServerDiff)
      .accessibilityText(this.loadingServerDiff ? '正在刷新代码变更' : '刷新代码变更')
      .onClick(() => {
        this.loadSessionDiffs();
      })
    }
    .height('100%')
    .padding({ right: 12 })
    .alignItems(VerticalAlign.Center)
  }

  @Builder
  private buildSummaryControlBar(): void {
    Column({ space: 6 }) {
      Row({ space: 8 }) {
        // 变更统计胶囊（N 文件 · +X -Y）
        Row({ space: 6 }) {
          Text(`${this.totalFiles} 文件`)
            .fontSize(12)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('sys.color.font_primary'))

          Text('·')
            .fontSize(12)
            .fontColor($r('sys.color.font_tertiary'))

          Text(`+${this.totalAdditions}`)
            .fontSize(12)
            .fontWeight(FontWeight.Medium)
            .fontFamily('monospace')
            .fontColor($r('app.color.diff_add_text'))

          Text(`-${this.totalDeletions}`)
            .fontSize(12)
            .fontWeight(FontWeight.Medium)
            .fontFamily('monospace')
            .fontColor($r('app.color.diff_del_text'))
        }
        .padding({ left: 10, right: 10, top: 6, bottom: 6 })
        .borderRadius(12)
        .backgroundColor($r('sys.color.comp_background_list_card'))
        .borderWidth(1)
        .borderColor($r('sys.color.comp_divider'))
        .accessibilityGroup(true)
        .accessibilityText(`共 ${this.totalFiles} 个变更文件，新增 ${this.totalAdditions} 行，删除 ${this.totalDeletions} 行`)

        Blank()

        // 横向同步滚动 / 自动换行切换按钮
        Button(this.wordWrap ? '自动换行' : '横向滚动', { type: ButtonType.Capsule, stateEffect: true })
          .constraintSize({ minHeight: 40 })
          .fontSize(12)
          .fontColor($r('sys.color.brand'))
          .backgroundColor($r('sys.color.comp_background_list_card'))
          .borderWidth(1)
          .borderColor($r('sys.color.comp_divider'))
          .accessibilityText(this.wordWrap ? '当前自动换行，点击切换为横向滚动' : '当前横向滚动，点击切换为自动换行')
          .onClick(() => {
            this.wordWrap = !this.wordWrap;
          })
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      if (this.sourceHint.length > 0) {
        Text(this.sourceHint)
          .fontSize(11)
          .fontColor($r('sys.color.font_tertiary'))
          .width('100%')
      }
    }
    .width('100%')
    .constraintSize({ maxWidth: 640 })
    .padding({ left: 12, right: 12, top: 8, bottom: 4 })
  }

  @Builder
  private buildEmptyOrLoadingState(): void {
    Column({ space: 12 }) {
      if (this.loadingServerDiff) {
        LoadingProgress()
          .width(28)
          .height(28)
          .color($r('sys.color.brand'))
        Text('正在拉取会话代码变更...')
          .fontSize(14)
          .fontColor($r('sys.color.font_secondary'))
      } else {
        Column() {
          SymbolGlyph($r('sys.symbol.doc_plaintext'))
            .fontSize(26)
            .fontColor([$r('sys.color.font_secondary')])
        }
        .width(52)
        .height(52)
        .borderRadius(16)
        .justifyContent(FlexAlign.Center)
        .alignItems(HorizontalAlign.Center)
        .backgroundColor($r('sys.color.comp_background_tertiary'))

        Text('当前会话暂无代码变更')
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('sys.color.font_primary'))

        Text('当 OpenCode 在当前会话执行文件编辑（edit / write）或生成补丁后，可在此逐行审查新增与删除内容并一键复制补丁。')
          .fontSize(13)
          .lineHeight(20)
          .fontColor($r('sys.color.font_secondary'))
          .textAlign(TextAlign.Center)

        Button('返回对话页', { type: ButtonType.Capsule, stateEffect: true })
          .constraintSize({ minWidth: 160, minHeight: 44 })
          .margin({ top: 6 })
          .fontSize(14)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('sys.color.font_on_primary'))
          .backgroundColor($r('sys.color.brand'))
          .onClick(() => {
            if (this.navStack.size() > 0) {
              this.navStack.pop(true);
            }
          })
      }
    }
    .width('100%')
    .constraintSize({ maxWidth: 480 })
    .padding(24)
    .margin({ left: 16, right: 16 })
    .borderRadius(16)
    .backgroundColor($r('sys.color.comp_background_list_card'))
    .alignItems(HorizontalAlign.Center)
  }

  build() {
    NavDestination() {
      Column() {
        if (this.totalFiles > 0) {
          this.buildSummaryControlBar()

          Column() {
            DiffViewer({
              dataSource: this.dataSource,
              wordWrap: this.wordWrap,
              horizontalWidthVp: this.horizontalWidthVp,
              copyingFileKey: this.copyingFileKey,
              copiedFileKey: this.copiedFileKey,
              copyFailedFileKey: this.copyFailedFileKey,
              onToggleFile: (fileKey: string): void => {
                this.handleToggleSingleFile(fileKey);
              },
              onCopyFilePatch: (fileKey: string, rawPatch: string, filePath: string): void => {
                this.handleCopyFilePatch(fileKey, rawPatch, filePath);
              },
              onExpandLargeFile: (fileKey: string): void => {
                this.handleExpandLargeFile(fileKey);
              }
            })
          }
          .width('100%')
          .constraintSize({ maxWidth: 640 })
          .layoutWeight(1)
        } else {
          Column() {
            this.buildEmptyOrLoadingState()
          }
          .width('100%')
          .layoutWeight(1)
          .justifyContent(FlexAlign.Center)
          .alignItems(HorizontalAlign.Center)
        }
      }
      .width('100%')
      .height('100%')
      .alignItems(HorizontalAlign.Center)
      .backgroundColor($r('sys.color.background_secondary'))
    }
    .title(this.sessionTitle)
    .menus(this.buildTopActionMenus())
    .onReady((context: NavDestinationContext) => {
      this.navStack = context.pathStack;
      const paramObj: Object | undefined = context.pathInfo.param as Object | undefined;
      if (paramObj !== undefined) {
        const routeParam: DiffRouteParam = paramObj as DiffRouteParam;
        this.sessionId = routeParam.sessionId ?? '';
        if (routeParam.title !== undefined && routeParam.title.trim().length > 0) {
          this.sessionTitle = `${routeParam.title.trim()} · 变更`;
        }
      }
      if (!this.hasLoadedOnce) {
        this.hasLoadedOnce = true;
        this.loadSessionDiffs();
      }
    })
  }
}
