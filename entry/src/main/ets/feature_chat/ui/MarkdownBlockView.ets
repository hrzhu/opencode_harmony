import { pasteboard } from '@kit.BasicServicesKit';
import { curves } from '@kit.ArkUI';
import { ToolRunStatus } from 'core_model';
import {
  InlineTextSpan,
  MarkdownBlockItem,
  ToolCardFileSummary
} from '../markdown/MarkdownModel';
import { appPreferencesStore } from '../../storage/AppPreferencesStore';

// 代码块高对比度暗色语法高亮配色（兼容系统浅色/深色主题）
const CODE_SURFACE_BG: string = '#141820';
const CODE_HEADER_BG: string = '#1E2430';
const CODE_BORDER_COLOR: string = '#2C3444';
const CODE_TEXT_DEFAULT: string = '#E6EDF3';
const CODE_HEADER_TEXT: string = '#9BA7B4';

const STYLE_KEYWORD: TextStyle = new TextStyle({
  fontColor: '#79C0FF',
  fontWeight: FontWeight.Medium
});
const STYLE_STRING: TextStyle = new TextStyle({
  fontColor: '#A5D6FF'
});
const STYLE_COMMENT: TextStyle = new TextStyle({
  fontColor: '#8B949E',
  fontStyle: FontStyle.Italic
});
const STYLE_NUMBER: TextStyle = new TextStyle({
  fontColor: '#FFA657'
});
const STYLE_TYPE: TextStyle = new TextStyle({
  fontColor: '#D2A8FF'
});
const STYLE_DECORATOR: TextStyle = new TextStyle({
  fontColor: '#7EE787'
});

const CODE_KEYWORDS: Set<string> = new Set<string>([
  'const', 'let', 'var', 'function', 'class', 'interface', 'type', 'enum', 'struct',
  'import', 'export', 'from', 'default', 'return', 'if', 'else', 'for', 'while', 'do',
  'switch', 'case', 'break', 'continue', 'try', 'catch', 'finally', 'throw', 'new',
  'async', 'await', 'public', 'private', 'protected', 'readonly', 'static', 'extends',
  'implements', 'void', 'true', 'false', 'null', 'undefined', 'this', 'super', 'in', 'of',
  'typeof', 'instanceof', 'as', 'def', 'elif', 'pass', 'lambda', 'with', 'yield', 'None',
  'True', 'False', 'fn', 'mut', 'pub', 'use', 'mod', 'match', 'impl', 'trait', 'where',
  'func', 'package', 'go', 'defer', 'chan', 'select', 'range', 'struct', 'map',
  'echo', 'fi', 'then', 'done', 'esac', 'local', 'set', 'unset', 'cd', 'ls', 'git', 'npm', 'hvigorw'
]);

const MAX_HIGHLIGHT_CHARS: number = 12000;

/**
 * 剪贴板写入工具（严格异步真实性：仅当 SystemPasteboard.setData 成功后才返回 true）
 */
export async function copyPlainTextToClipboard(text: string): Promise<boolean> {
  if (text.length === 0) {
    return false;
  }
  try {
    const pasteData: pasteboard.PasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text);
    const systemPasteboard: pasteboard.SystemPasteboard = pasteboard.getSystemPasteboard();
    await systemPasteboard.setData(pasteData);
    return true;
  } catch {
    return false;
  }
}

function isIdentStart(ch: string): boolean {
  const code: number = ch.charCodeAt(0);
  return (
    (code >= 65 && code <= 90) ||
    (code >= 97 && code <= 122) ||
    code === 95 ||
    code === 36
  );
}

function isIdentPart(ch: string): boolean {
  const code: number = ch.charCodeAt(0);
  return isIdentStart(ch) || (code >= 48 && code <= 57);
}

function isDigit(ch: string): boolean {
  const code: number = ch.charCodeAt(0);
  return code >= 48 && code <= 57;
}

function isUppercaseStart(word: string): boolean {
  if (word.length < 2) {
    return false;
  }
  const first: number = word.charCodeAt(0);
  const second: number = word.charCodeAt(1);
  return first >= 65 && first <= 90 && second >= 97 && second <= 122;
}

function usesHashComments(language: string): boolean {
  const lower: string = language.trim().toLowerCase();
  return (
    lower === 'sh' ||
    lower === 'bash' ||
    lower === 'zsh' ||
    lower === 'shell' ||
    lower === 'py' ||
    lower === 'python' ||
    lower === 'yaml' ||
    lower === 'yml' ||
    lower === 'toml' ||
    lower === 'rb' ||
    lower === 'ruby'
  );
}

/**
 * O(n) 单趟轻量代码高亮器，生成单一 MutableStyledString（严禁为每个 Token 创建独立 Span）
 */
function buildHighlightedCodeStyledString(code: string, language: string): MutableStyledString {
  if (code.length === 0) {
    return new MutableStyledString(' ');
  }
  if (code.length > MAX_HIGHLIGHT_CHARS) {
    // 超长代码块保护主线程帧率：保持单节点等宽渲染
    return new MutableStyledString(code);
  }

  const styles: StyleOptions[] = [];
  const len: number = code.length;
  const hashComment: boolean = usesHashComments(language);
  let i: number = 0;

  while (i < len) {
    const ch: string = code.charAt(i);
    const next: string = i + 1 < len ? code.charAt(i + 1) : '';

    // 1. 单行注释 // 或 #
    if ((ch === '/' && next === '/') || (hashComment && ch === '#')) {
      const start: number = i;
      let end: number = code.indexOf('\n', i);
      if (end < 0) {
        end = len;
      }
      styles.push({
        start: start,
        length: end - start,
        styledKey: StyledStringKey.FONT,
        styledValue: STYLE_COMMENT
      });
      i = end;
      continue;
    }

    // 2. 块级注释 /* ... */
    if (ch === '/' && next === '*') {
      const start: number = i;
      const closeIdx: number = code.indexOf('*/', i + 2);
      const end: number = closeIdx >= 0 ? closeIdx + 2 : len;
      styles.push({
        start: start,
        length: end - start,
        styledKey: StyledStringKey.FONT,
        styledValue: STYLE_COMMENT
      });
      i = end;
      continue;
    }

    // 3. 字符串字面量 '...', "...", `...`
    if (ch === '\'' || ch === '"' || ch === '`') {
      const quote: string = ch;
      const start: number = i;
      i++;
      while (i < len) {
        const cur: string = code.charAt(i);
        if (cur === '\\' && i + 1 < len) {
          i += 2;
          continue;
        }
        if (cur === quote) {
          i++;
          break;
        }
        if (quote !== '`' && cur === '\n') {
          break;
        }
        i++;
      }
      styles.push({
        start: start,
        length: i - start,
        styledKey: StyledStringKey.FONT,
        styledValue: STYLE_STRING
      });
      continue;
    }

    // 4. 装饰器 @ComponentV2 / @Trace / @Param
    if (ch === '@' && i + 1 < len && isIdentStart(code.charAt(i + 1))) {
      const start: number = i;
      i++;
      while (i < len && isIdentPart(code.charAt(i))) {
        i++;
      }
      styles.push({
        start: start,
        length: i - start,
        styledKey: StyledStringKey.FONT,
        styledValue: STYLE_DECORATOR
      });
      continue;
    }

    // 5. 数字字面量
    if (isDigit(ch)) {
      const start: number = i;
      i++;
      while (i < len) {
        const c: string = code.charAt(i);
        if (isDigit(c) || c === '.' || c === 'x' || c === 'X' || c === '_' ||
          (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F')) {
          i++;
        } else {
          break;
        }
      }
      styles.push({
        start: start,
        length: i - start,
        styledKey: StyledStringKey.FONT,
        styledValue: STYLE_NUMBER
      });
      continue;
    }

    // 6. 标识符 / 关键字 / 类型名
    if (isIdentStart(ch)) {
      const start: number = i;
      i++;
      while (i < len && isIdentPart(code.charAt(i))) {
        i++;
      }
      const word: string = code.slice(start, i);
      if (CODE_KEYWORDS.has(word)) {
        styles.push({
          start: start,
          length: i - start,
          styledKey: StyledStringKey.FONT,
          styledValue: STYLE_KEYWORD
        });
      } else if (isUppercaseStart(word)) {
        styles.push({
          start: start,
          length: i - start,
          styledKey: StyledStringKey.FONT,
          styledValue: STYLE_TYPE
        });
      }
      continue;
    }

    i++;
  }

  return new MutableStyledString(code, styles);
}

/**
 * 单节点语法高亮代码块组件（PRD 第 5.4 节）
 *
 * - 使用 `TextController` + `MutableStyledString` 实现单节点高亮，禁止为每个词法 Token 创建独立 `Span`
 * - 顶部栏展示语言名、流式生成中态及一键复制按钮（异步写入 `@kit.BasicServicesKit` `pasteboard`）
 * - 代码内容区支持横向滚动，高对比度暗色表面兼顾浅色/深色主题可读性
 */
@ComponentV2
export struct CodeBlockView {
  @Param @Require block: MarkdownBlockItem;

  @Local copying: boolean = false;
  @Local copyState: 'idle' | 'copied' | 'failed' = 'idle';

  // 按属性字符串规范定义为普通成员变量，不使用状态装饰器，避免退后台被销毁
  private textController: TextController = new TextController();
  private styledString: MutableStyledString = new MutableStyledString('');
  private lastRenderedCode: string = '';
  private lastRenderedLanguage: string = '';
  private textMounted: boolean = false;
  private copyResetTimerId: number = -1;

  aboutToDisappear(): void {
    this.clearCopyTimer();
    this.textMounted = false;
  }

  @Monitor('block.revision', 'block.committedCode', 'block.previewLine', 'block.language')
  onCodeBlockMutated(): void {
    this.syncStyledStringIfNeeded();
  }

  private clearCopyTimer(): void {
    if (this.copyResetTimerId !== -1) {
      clearTimeout(this.copyResetTimerId);
      this.copyResetTimerId = -1;
    }
  }

  private getDisplayCode(): string {
    const raw: string = this.block.getFullCodeText();
    if (raw.endsWith('\n') && raw.length > 1) {
      return raw.slice(0, raw.length - 1);
    }
    return raw;
  }

  private syncStyledStringIfNeeded(forceApply: boolean = false): void {
    if (!this.textMounted) {
      return;
    }
    const codeText: string = this.getDisplayCode();
    const lang: string = this.block.language;
    if (!forceApply && codeText === this.lastRenderedCode && lang === this.lastRenderedLanguage && this.styledString.length > 0) {
      return;
    }
    this.lastRenderedCode = codeText;
    this.lastRenderedLanguage = lang;
    this.styledString = buildHighlightedCodeStyledString(codeText, lang);
    try {
      this.textController.setStyledString(this.styledString);
    } catch {
      // 忽略视图销毁瞬间控制器未绑定异常
    }
  }

  private async handleCopyCode(): Promise<void> {
    if (this.copying) {
      return;
    }
    const codeText: string = this.getDisplayCode();
    if (codeText.trim().length === 0) {
      return;
    }

    this.copying = true;
    this.clearCopyTimer();
    try {
      const ok: boolean = await copyPlainTextToClipboard(codeText);
      this.copyState = ok ? 'copied' : 'failed';
      this.copyResetTimerId = setTimeout((): void => {
        this.copyResetTimerId = -1;
        this.copyState = 'idle';
      }, 2000);
    } finally {
      this.copying = false;
    }
  }

  private getLanguageLabel(): string {
    const trimmed: string = this.block.language.trim();
    return trimmed.length > 0 ? trimmed.toUpperCase() : 'CODE';
  }

  private getCopyButtonText(): string {
    if (this.copying) {
      return '复制中';
    }
    if (this.copyState === 'copied') {
      return '已复制';
    }
    if (this.copyState === 'failed') {
      return '复制失败';
    }
    return '复制';
  }

  build() {
    Column() {
      // 顶部语言栏与一键复制操作
      Row({ space: 8 }) {
        Text(this.getLanguageLabel())
          .fontSize(11)
          .fontWeight(FontWeight.Medium)
          .fontFamily('monospace')
          .fontColor(CODE_HEADER_TEXT)

        if (!this.block.codeClosed && !this.block.finalized) {
          Row({ space: 4 }) {
            LoadingProgress()
              .width(12)
              .height(12)
              .color('#79C0FF')
            Text('生成中...')
              .fontSize(11)
              .fontColor('#79C0FF')
          }
        }

        Blank()

        Button({ type: ButtonType.Normal, stateEffect: true }) {
          Row({ space: 4 }) {
            SymbolGlyph(
              this.copyState === 'copied'
                ? $r('sys.symbol.checkmark')
                : $r('sys.symbol.plus_square_on_square')
            )
              .fontSize(14)
              .fontColor([this.copyState === 'copied' ? '#7EE787' : CODE_HEADER_TEXT])

            Text(this.getCopyButtonText())
              .fontSize(12)
              .fontColor(
                this.copyState === 'copied'
                  ? '#7EE787'
                  : (this.copyState === 'failed' ? '#FF7B72' : CODE_HEADER_TEXT)
              )
          }
          .padding({ left: 8, right: 8 })
        }
        .constraintSize({ minWidth: 40, minHeight: 40 })
        .borderRadius(8)
        .backgroundColor(Color.Transparent)
        .enabled(!this.copying && this.getDisplayCode().trim().length > 0)
        .accessibilityText(
          this.copyState === 'copied'
            ? '代码已复制到剪贴板'
            : `复制 ${this.getLanguageLabel()} 代码块`
        )
        .onClick(() => {
          this.handleCopyCode();
        })
      }
      .width('100%')
      .padding({ left: 12, right: 6, top: 2, bottom: 2 })
      .backgroundColor(CODE_HEADER_BG)
      .alignItems(VerticalAlign.Center)

      // 根据本地显示偏好切换自动换行或横向滚动（单节点高亮渲染）
      if (appPreferencesStore.codeBlockWordWrap) {
        Text(undefined, { controller: this.textController })
          .width('100%')
          .fontSize(13)
          .lineHeight(20)
          .fontFamily('monospace')
          .fontColor(CODE_TEXT_DEFAULT)
          .copyOption(CopyOptions.LocalDevice)
          .padding({ left: 12, right: 14, top: 10, bottom: 12 })
          .onAppear(() => {
            this.textMounted = true;
            this.syncStyledStringIfNeeded(true);
          })
          .onAreaChange(() => {
            if (!this.textMounted) {
              this.textMounted = true;
            }
            this.syncStyledStringIfNeeded();
          })
      } else {
        Scroll() {
          Text(undefined, { controller: this.textController })
            .fontSize(13)
            .lineHeight(20)
            .fontFamily('monospace')
            .fontColor(CODE_TEXT_DEFAULT)
            .copyOption(CopyOptions.LocalDevice)
            .padding({ left: 12, right: 14, top: 10, bottom: 12 })
            .onAppear(() => {
              this.textMounted = true;
              this.syncStyledStringIfNeeded();
            })
            .onAreaChange(() => {
              if (!this.textMounted) {
                this.textMounted = true;
              }
              this.syncStyledStringIfNeeded();
            })
        }
        .width('100%')
        .scrollable(ScrollDirection.Horizontal)
        .scrollBar(BarState.Auto)
        .edgeEffect(EdgeEffect.Spring)
      }
    }
    .width('100%')
    .borderRadius(12)
    .clip(true)
    .backgroundColor(CODE_SURFACE_BG)
    .borderWidth(1)
    .borderColor(CODE_BORDER_COLOR)
  }
}

/**
 * 可折叠思考过程卡片（OpenCode v2 REASONING_BLOCK）
 *
 * - 默认折叠，空文本不渲染
 * - 点击采用 200ms 标准曲线可打断平滑展开/收起
 */
@ComponentV2
export struct ReasoningCard {
  @Param @Require block: MarkdownBlockItem;

  private toggleExpanded(): void {
    try {
      this.getUIContext().animateTo({
        duration: 200,
        curve: curves.initCurve(Curve.FastOutSlowIn)
      }, () => {
        this.block.expanded = !this.block.expanded;
      });
    } catch {
      this.block.expanded = !this.block.expanded;
    }
  }

  build() {
    Column() {
      if (this.block.rawText.trim().length > 0) {
        Column({ space: 0 }) {
          Row({ space: 8 }) {
            if (this.block.streaming) {
              LoadingProgress()
                .width(14)
                .height(14)
                .color($r('sys.color.brand'))
            } else if (this.block.interrupted) {
              SymbolGlyph($r('sys.symbol.exclamationmark_circle'))
                .fontSize(15)
                .fontColor([$r('sys.color.warning')])
            } else {
              SymbolGlyph($r('sys.symbol.ellipsis_bubble'))
                .fontSize(15)
                .fontColor([$r('sys.color.font_secondary')])
            }

            Text('思考过程')
              .fontSize(13)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('sys.color.font_primary'))

            Text(this.block.streaming ? '思考中...' : (this.block.interrupted ? '已中断' : '已完成'))
              .fontSize(11)
              .fontWeight(FontWeight.Medium)
              .fontColor(
                this.block.streaming
                  ? $r('sys.color.brand')
                  : (this.block.interrupted ? $r('sys.color.warning') : $r('sys.color.font_secondary'))
              )
              .padding({ left: 7, right: 7, top: 2, bottom: 2 })
              .borderRadius(8)
              .backgroundColor($r('sys.color.comp_background_tertiary'))

            Blank()

            SymbolGlyph(
              this.block.expanded
                ? $r('sys.symbol.chevron_up')
                : $r('sys.symbol.chevron_down')
            )
              .fontSize(16)
              .fontColor([$r('sys.color.font_secondary')])
          }
          .width('100%')
          .constraintSize({ minHeight: 44 })
          .padding({ left: 12, right: 12, top: 8, bottom: 8 })
          .borderRadius(12)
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
            `思考过程，${this.block.streaming ? '思考中' : (this.block.interrupted ? '已中断' : '已完成')}，${this.block.expanded ? '点击收起' : '点击展开'}`
          )
          .onClick(() => {
            this.toggleExpanded();
          })

          if (this.block.expanded) {
            Divider()
              .color($r('sys.color.comp_divider'))
              .padding({ left: 12, right: 12 })

            Text(this.block.rawText)
              .fontSize(13)
              .lineHeight(20)
              .fontColor($r('sys.color.font_secondary'))
              .copyOption(CopyOptions.LocalDevice)
              .width('100%')
              .padding({ left: 12, right: 12, top: 10, bottom: 12 })
          }
        }
        .width('100%')
        .borderRadius(12)
        .backgroundColor($r('sys.color.comp_background_list_card'))
        .borderWidth(1)
        .borderColor($r('sys.color.comp_divider'))
      }
    }
    .width('100%')
  }
}

/**
 * 工具执行状态卡（OpenCode v2 TOOL_CARD）
 *
 * - 展示工具名、双通道运行态胶囊（图标+文案）、输入摘要及退出码 / 改动行数（exit 0 / +2 -2）
 * - 点击平滑展开/折叠完整输出预览、输入参数与文件变更摘要
 */
@ComponentV2
export struct ToolCard {
  @Param @Require block: MarkdownBlockItem;

  @Local expanded: boolean = false;
  @Local copyingOutput: boolean = false;
  @Local outputCopyState: 'idle' | 'copied' | 'failed' = 'idle';

  private copyResetTimerId: number = -1;

  aboutToDisappear(): void {
    if (this.copyResetTimerId !== -1) {
      clearTimeout(this.copyResetTimerId);
      this.copyResetTimerId = -1;
    }
  }

  private toggleExpanded(): void {
    try {
      this.getUIContext().animateTo({
        duration: 200,
        curve: curves.initCurve(Curve.FastOutSlowIn)
      }, () => {
        this.expanded = !this.expanded;
      });
    } catch {
      this.expanded = !this.expanded;
    }
  }

  private getTotalAdditions(): number {
    let total: number = 0;
    const files: ToolCardFileSummary[] = this.block.toolFiles;
    for (let i: number = 0; i < files.length; i++) {
      const add: number | undefined = files[i].additions;
      if (add !== undefined && add > 0) {
        total += add;
      }
    }
    return total;
  }

  private getTotalDeletions(): number {
    let total: number = 0;
    const files: ToolCardFileSummary[] = this.block.toolFiles;
    for (let i: number = 0; i < files.length; i++) {
      const del: number | undefined = files[i].deletions;
      if (del !== undefined && del > 0) {
        total += del;
      }
    }
    return total;
  }

  private formatStatusLabel(status: ToolRunStatus): string {
    if (status === 'completed') {
      return '已完成';
    }
    if (status === 'error') {
      return '失败';
    }
    if (status === 'pending') {
      return '等待中';
    }
    return '运行中';
  }

  private resolveStatusColor(status: ToolRunStatus): Resource {
    if (status === 'completed') {
      return $r('sys.color.confirm');
    }
    if (status === 'error') {
      return $r('sys.color.alert');
    }
    return $r('sys.color.brand');
  }

  private hasExpandableDetails(): boolean {
    return (
      this.block.toolOutput.length > 0 ||
      this.block.toolError.length > 0 ||
      this.block.toolInputJson.length > 0 ||
      this.block.toolFiles.length > 0
    );
  }

  private async handleCopyOutput(): Promise<void> {
    const content: string = this.block.toolError.length > 0
      ? this.block.toolError
      : this.block.toolOutput;
    if (this.copyingOutput || content.trim().length === 0) {
      return;
    }
    this.copyingOutput = true;
    try {
      const ok: boolean = await copyPlainTextToClipboard(content);
      this.outputCopyState = ok ? 'copied' : 'failed';
      if (this.copyResetTimerId !== -1) {
        clearTimeout(this.copyResetTimerId);
      }
      this.copyResetTimerId = setTimeout((): void => {
        this.copyResetTimerId = -1;
        this.outputCopyState = 'idle';
      }, 2000);
    } finally {
      this.copyingOutput = false;
    }
  }

  private getOutputCopyLabel(): string {
    if (this.copyingOutput) {
      return '复制中';
    }
    if (this.outputCopyState === 'copied') {
      return '已复制';
    }
    if (this.outputCopyState === 'failed') {
      return '复制失败';
    }
    return '复制输出';
  }

  build() {
    Column({ space: 0 }) {
      // 头部摘要行（左侧 FlexWrap 兼容大字体防截断，右侧固定折叠箭头）
      Column({ space: 6 }) {
        Row({ space: 8 }) {
          Flex({ wrap: FlexWrap.Wrap, alignItems: ItemAlign.Center }) {
            // 工具名徽章
            Text(this.block.toolName.length > 0 ? this.block.toolName : 'tool')
              .fontSize(12)
              .fontWeight(FontWeight.Medium)
              .fontFamily('monospace')
              .fontColor($r('sys.color.font_primary'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .padding({ left: 8, right: 8, top: 3, bottom: 3 })
              .margin({ right: 6, top: 2, bottom: 2 })
              .borderRadius(6)
              .backgroundColor($r('sys.color.comp_background_tertiary'))

            // 运行态胶囊（图标 + 文字双通道）
            Row({ space: 4 }) {
              if (this.block.toolStatus === 'running' || this.block.toolStatus === 'pending') {
                LoadingProgress()
                  .width(12)
                  .height(12)
                  .color(this.resolveStatusColor(this.block.toolStatus))
              } else if (this.block.toolStatus === 'completed') {
                SymbolGlyph($r('sys.symbol.checkmark_circle'))
                  .fontSize(13)
                  .fontColor([this.resolveStatusColor(this.block.toolStatus)])
              } else {
                SymbolGlyph($r('sys.symbol.exclamationmark_triangle'))
                  .fontSize(13)
                  .fontColor([this.resolveStatusColor(this.block.toolStatus)])
              }

              Text(this.formatStatusLabel(this.block.toolStatus))
                .fontSize(11)
                .fontWeight(FontWeight.Medium)
                .fontColor(this.resolveStatusColor(this.block.toolStatus))
            }
            .padding({ left: 7, right: 7, top: 3, bottom: 3 })
            .margin({ right: 6, top: 2, bottom: 2 })
            .borderRadius(10)
            .backgroundColor($r('sys.color.comp_background_tertiary'))

            // 退出码徽章（如 exit 0）
            if (this.block.toolExitCode !== undefined) {
              Text(`exit ${this.block.toolExitCode}`)
                .fontSize(11)
                .fontFamily('monospace')
                .fontColor(
                  this.block.toolExitCode === 0
                    ? $r('sys.color.confirm')
                    : $r('sys.color.alert')
                )
                .margin({ right: 6, top: 2, bottom: 2 })
            }

            // 文件改动行数摘要（如 +2 -2）
            if (this.getTotalAdditions() > 0 || this.getTotalDeletions() > 0) {
              Row({ space: 4 }) {
                if (this.getTotalAdditions() > 0) {
                  Text(`+${this.getTotalAdditions()}`)
                    .fontSize(11)
                    .fontFamily('monospace')
                    .fontColor($r('sys.color.confirm'))
                }
                if (this.getTotalDeletions() > 0) {
                  Text(`-${this.getTotalDeletions()}`)
                    .fontSize(11)
                    .fontFamily('monospace')
                    .fontColor($r('sys.color.alert'))
                }
              }
              .margin({ top: 2, bottom: 2 })
            }
          }
          .layoutWeight(1)

          if (this.hasExpandableDetails()) {
            SymbolGlyph(
              this.expanded
                ? $r('sys.symbol.chevron_up')
                : $r('sys.symbol.chevron_down')
            )
              .fontSize(16)
              .fontColor([$r('sys.color.font_secondary')])
          }
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)

        if (this.block.toolSummary.length > 0) {
          Text(this.block.toolSummary)
            .fontSize(12)
            .fontFamily('monospace')
            .fontColor($r('sys.color.font_secondary'))
            .maxLines(this.expanded ? 6 : 2)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .width('100%')
        }
      }
      .width('100%')
      .constraintSize({ minHeight: 48 })
      .padding({ left: 12, right: 12, top: 10, bottom: 10 })
      .borderRadius(12)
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
        `工具 ${this.block.toolName}，状态 ${this.formatStatusLabel(this.block.toolStatus)}，${this.block.toolSummary}，${this.expanded ? '点击收起详情' : '点击展开输出预览'}`
      )
      .onClick(() => {
        if (this.hasExpandableDetails()) {
          this.toggleExpanded();
        }
      })

      // 展开区：错误、文件清单与完整输出预览
      if (this.expanded && this.hasExpandableDetails()) {
        Divider()
          .color($r('sys.color.comp_divider'))
          .padding({ left: 12, right: 12 })

        Column({ space: 8 }) {
          if (this.block.toolError.length > 0) {
            Text(this.block.toolError)
              .fontSize(12)
              .lineHeight(18)
              .fontFamily('monospace')
              .fontColor($r('sys.color.alert'))
              .copyOption(CopyOptions.LocalDevice)
              .width('100%')
              .padding(10)
              .borderRadius(8)
              .backgroundColor($r('sys.color.comp_background_tertiary'))
          }

          if (this.block.toolFiles.length > 0) {
            Column({ space: 4 }) {
              ForEach(
                this.block.toolFiles,
                (file: ToolCardFileSummary, idx: number) => {
                  Row({ space: 8 }) {
                    Text(file.path)
                      .fontSize(12)
                      .fontFamily('monospace')
                      .fontColor($r('sys.color.font_primary'))
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                      .layoutWeight(1)

                    if (file.additions !== undefined && file.additions > 0) {
                      Text(`+${file.additions}`)
                        .fontSize(11)
                        .fontFamily('monospace')
                        .fontColor($r('sys.color.confirm'))
                    }
                    if (file.deletions !== undefined && file.deletions > 0) {
                      Text(`-${file.deletions}`)
                        .fontSize(11)
                        .fontFamily('monospace')
                        .fontColor($r('sys.color.alert'))
                    }
                  }
                  .width('100%')
                },
                (file: ToolCardFileSummary, idx: number): string => `${file.path}_${idx}`
              )
            }
            .width('100%')
          }

          if (this.block.toolOutput.length > 0) {
            Column({ space: 4 }) {
              Row({ space: 8 }) {
                Text(this.block.toolTruncated ? '输出预览（服务端已截断）' : '输出预览')
                  .fontSize(11)
                  .fontColor($r('sys.color.font_secondary'))
                Blank()
                Button(this.getOutputCopyLabel(), { type: ButtonType.Normal, stateEffect: true })
                  .constraintSize({ minWidth: 40, minHeight: 40 })
                  .fontSize(11)
                  .fontColor(
                    this.outputCopyState === 'copied'
                      ? $r('sys.color.confirm')
                      : (this.outputCopyState === 'failed' ? $r('sys.color.alert') : $r('sys.color.brand'))
                  )
                  .backgroundColor(Color.Transparent)
                  .enabled(!this.copyingOutput)
                  .accessibilityText('复制工具输出内容')
                  .onClick(() => {
                    this.handleCopyOutput();
                  })
              }
              .width('100%')
              .alignItems(VerticalAlign.Center)

              Scroll() {
                Text(this.block.toolOutput)
                  .fontSize(12)
                  .lineHeight(18)
                  .fontFamily('monospace')
                  .fontColor(CODE_TEXT_DEFAULT)
                  .copyOption(CopyOptions.LocalDevice)
                  .width('100%')
                  .padding(10)
              }
              .width('100%')
              .constraintSize({ maxHeight: 240 })
              .borderRadius(8)
              .backgroundColor(CODE_SURFACE_BG)
              .scrollBar(BarState.Auto)
            }
            .width('100%')
          } else if (this.block.toolInputJson.length > 0) {
            Scroll() {
              Text(this.block.toolInputJson)
                .fontSize(12)
                .lineHeight(18)
                .fontFamily('monospace')
                .fontColor($r('sys.color.font_secondary'))
                .copyOption(CopyOptions.LocalDevice)
                .width('100%')
                .padding(10)
            }
            .width('100%')
            .constraintSize({ maxHeight: 160 })
            .borderRadius(8)
            .backgroundColor($r('sys.color.comp_background_tertiary'))
            .scrollBar(BarState.Auto)
          }
        }
        .width('100%')
        .padding({ left: 12, right: 12, top: 8, bottom: 12 })
      }
    }
    .width('100%')
    .borderRadius(12)
    .backgroundColor($r('sys.color.comp_background_list_card'))
    .borderWidth(1)
    .borderColor(
      this.block.toolStatus === 'error'
        ? $r('sys.color.alert')
        : $r('sys.color.comp_divider')
    )
  }
}

/**
 * 统一块级 Markdown 渲染分发器（严格 ArkUI V2 @ComponentV2）
 *
 * 按 `block.blockType` 渲染：
 * - `USER_MESSAGE`：右对齐用户消息气泡（含乐观发送中提示）
 * - `REASONING_BLOCK`：`ReasoningCard`
 * - `TOOL_CARD`：`ToolCard`
 * - `CODE_BLOCK`：`CodeBlockView`
 * - `HEADING` / `PARAGRAPH` / `QUOTE` / `LIST_ITEM`：支持粗体、斜体、行内代码等行内片段
 */
@ComponentV2
export struct MarkdownBlockView {
  @Param @Require block: MarkdownBlockItem;

  private getHeadingFontSize(level: number): number {
    if (level <= 1) {
      return 20;
    }
    if (level === 2) {
      return 18;
    }
    if (level === 3) {
      return 16;
    }
    return 15;
  }

  private getHeadingLineHeight(level: number): number {
    if (level <= 1) {
      return 28;
    }
    if (level === 2) {
      return 25;
    }
    return 23;
  }

  @Builder
  private buildRichInlineText(
    fontSize: number,
    lineHeight: number,
    baseWeight: FontWeight,
    baseColor: Resource
  ): void {
    if (this.block.inlineSpans.length > 0) {
      Text() {
        ForEach(
          this.block.inlineSpans,
          (span: InlineTextSpan, idx: number) => {
            if (span.kind === 'bold') {
              Span(span.text)
                .fontWeight(FontWeight.Bold)
                .fontColor(baseColor)
            } else if (span.kind === 'italic') {
              Span(span.text)
                .fontStyle(FontStyle.Italic)
                .fontColor(baseColor)
            } else if (span.kind === 'code') {
              Span(` ${span.text} `)
                .fontFamily('monospace')
                .fontSize(Math.max(12, fontSize - 1))
                .fontColor($r('sys.color.brand'))
                .textBackgroundStyle({
                  color: $r('sys.color.comp_background_tertiary'),
                  radius: 4
                })
            } else {
              Span(span.text)
                .fontWeight(baseWeight)
                .fontColor(baseColor)
            }
          },
          (span: InlineTextSpan, idx: number): string => `${idx}_${span.kind}_${span.text.length}`
        )
      }
      .fontSize(fontSize)
      .lineHeight(lineHeight)
      .fontWeight(baseWeight)
      .fontColor(baseColor)
      .copyOption(CopyOptions.LocalDevice)
      .width('100%')
    } else {
      Text(this.block.rawText)
        .fontSize(fontSize)
        .lineHeight(lineHeight)
        .fontWeight(baseWeight)
        .fontColor(baseColor)
        .copyOption(CopyOptions.LocalDevice)
        .width('100%')
    }
  }

  @Builder
  private buildUserMessageBubble(): void {
    Column({ space: 4 }) {
      Row() {
        Blank()
        Column({ space: 4 }) {
          Text(this.block.rawText)
            .fontSize(15)
            .lineHeight(22)
            .fontColor($r('sys.color.font_primary'))
            .copyOption(CopyOptions.LocalDevice)
        }
        .constraintSize({ maxWidth: '86%' })
        .padding({ left: 14, right: 14, top: 10, bottom: 10 })
        .borderRadius({
          topLeft: 16,
          topRight: 16,
          bottomLeft: 16,
          bottomRight: 6
        })
        .backgroundColor($r('sys.color.comp_background_tertiary'))
      }
      .width('100%')

      if (this.block.deliveryState === 'optimistic') {
        Row({ space: 4 }) {
          Blank()
          Text('等待服务端确认入队')
            .fontSize(11)
            .fontColor($r('sys.color.font_tertiary'))
        }
        .width('100%')
      }
    }
    .width('100%')
    .padding({ top: 4, bottom: 2 })
  }

  build() {
    Column() {
      if (this.block.blockType === 'USER_MESSAGE') {
        this.buildUserMessageBubble()
      } else if (this.block.blockType === 'REASONING_BLOCK') {
        if (this.block.rawText.trim().length > 0) {
          ReasoningCard({ block: this.block })
        }
      } else if (this.block.blockType === 'TOOL_CARD') {
        ToolCard({ block: this.block })
      } else if (this.block.blockType === 'TURN_INTERRUPTED') {
        Row({ space: 6 }) {
          SymbolGlyph($r('sys.symbol.exclamationmark_circle'))
            .fontSize(14)
            .fontColor([$r('sys.color.warning')])
          Text(this.block.rawText.length > 0 ? this.block.rawText : '已由用户中断生成')
            .fontSize(12)
            .fontColor($r('sys.color.font_secondary'))
        }
        .width('100%')
        .padding({ left: 4, right: 4, top: 2, bottom: 4 })
        .alignItems(VerticalAlign.Center)
        .accessibilityGroup(true)
        .accessibilityText(this.block.rawText.length > 0 ? this.block.rawText : '已由用户中断生成')
      } else if (this.block.blockType === 'CODE_BLOCK') {
        CodeBlockView({ block: this.block })
      } else if (this.block.blockType === 'HEADING') {
        Column() {
          this.buildRichInlineText(
            this.getHeadingFontSize(this.block.headingLevel),
            this.getHeadingLineHeight(this.block.headingLevel),
            FontWeight.Bold,
            $r('sys.color.font_primary')
          )
        }
        .width('100%')
        .padding({ top: 6, bottom: 2 })
      } else if (this.block.blockType === 'QUOTE') {
        Row({ space: 10 }) {
          Column()
            .width(3)
            .borderRadius(2)
            .backgroundColor($r('sys.color.brand'))
            .alignSelf(ItemAlign.Stretch)

          Column() {
            this.buildRichInlineText(
              14,
              21,
              FontWeight.Normal,
              $r('sys.color.font_secondary')
            )
          }
          .layoutWeight(1)
        }
        .width('100%')
        .padding({ left: 10, right: 12, top: 8, bottom: 8 })
        .borderRadius(10)
        .backgroundColor($r('sys.color.comp_background_tertiary'))
      } else if (this.block.blockType === 'LIST_ITEM') {
        Row({ space: 8 }) {
          Text(this.block.listMarker)
            .fontSize(15)
            .lineHeight(22)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('sys.color.brand'))

          Column() {
            this.buildRichInlineText(
              15,
              22,
              FontWeight.Normal,
              $r('sys.color.font_primary')
            )
          }
          .layoutWeight(1)
        }
        .width('100%')
        .alignItems(VerticalAlign.Top)
        .padding({ left: Math.min(this.block.listIndent, 4) * 14 + 2 })
      } else {
        // PARAGRAPH 默认正文块
        Column() {
          this.buildRichInlineText(
            15,
            23,
            FontWeight.Normal,
            $r('sys.color.font_primary')
          )
        }
        .width('100%')
      }
    }
    .width('100%')
  }
}
