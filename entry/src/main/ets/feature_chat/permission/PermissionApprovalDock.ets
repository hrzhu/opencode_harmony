import { curves } from '@kit.ArkUI';
import {
  FormFieldDto,
  FormFieldOptionDto,
  PermissionDecision
} from 'core_model';
import { copyPlainTextToClipboard } from '../ui/MarkdownBlockView';
import {
  ApprovalQueueItem,
  PermissionQueueStore
} from './PermissionQueueStore';

const PREVIEW_SURFACE_BG: string = '#141820';
const PREVIEW_TEXT_COLOR: string = '#E6EDF3';

/**
 * 统一审批与交互表单底部停靠卡（PRD 第 5.5 & 6 节）
 *
 * - 停靠在 ChatPage 输入栏正上方，严禁使用全屏模态弹窗遮挡上方对话与代码上下文
 * - 支持 `1 / N` 前后翻页器与跨会话“来自其他会话 · 点击查看”直达跳转标签
 * - 双形态渲染：
 *   1. OpenCode v2 交互表单（`kind === 'form'`）：展示标题、说明、选项列表（`label` + `description`）、
 *      `field.custom === true` 可展开自定义输入框，支持单字段快速点选提交与多字段统一提交
 *   2. 底层工具权限审批（`kind === 'permission'`）：高风险工具（shell/bash/external_directory）警示色、
 *      限高可滚动等宽预览区支持一键复制、“始终允许”轻二次确认防误触
 * - 严守异步状态真实性：提交时立即锁定防连点并展示“提交中...”，仅服务端确认后出队，失败原地保留并展示内联错误
 */
@ComponentV2
export struct PermissionApprovalDock {
  @Param @Require store: PermissionQueueStore;
  @Param currentSessionId: string = '';

  @Event onSubmitForm: (itemId: string, answer: Record<string, string>) => void = () => {};
  @Event onSubmitPermission: (itemId: string, decision: PermissionDecision) => void = () => {};
  @Event onJumpToSession: (sessionId: string) => void = () => {};

  @Local draftAnswers: Record<string, string> = {};
  @Local customExpandedMap: Record<string, boolean> = {};
  @Local customInputMap: Record<string, string> = {};
  @Local confirmAlwaysItemId: string = '';
  @Local localValidationError: string = '';
  @Local copyingPreview: boolean = false;
  @Local previewCopyState: 'idle' | 'copied' | 'failed' = 'idle';

  private lastTrackedItemId: string = '';
  private copyResetTimerId: number = -1;

  aboutToAppear(): void {
    this.syncDraftForCurrentItem();
  }

  aboutToDisappear(): void {
    if (this.copyResetTimerId !== -1) {
      clearTimeout(this.copyResetTimerId);
      this.copyResetTimerId = -1;
    }
  }

  @Monitor('store.activeIndex', 'store.totalCount', 'store.items')
  onQueueCursorChanged(): void {
    this.syncDraftForCurrentItem();
  }

  private getFormFields(item: ApprovalQueueItem): FormFieldDto[] {
    return item.formRequest !== undefined ? item.formRequest.fields : [];
  }

  private syncDraftForCurrentItem(): void {
    const current: ApprovalQueueItem | undefined = this.store.getCurrentItem();
    const currentId: string = current !== undefined ? current.id : '';
    if (currentId === this.lastTrackedItemId) {
      return;
    }

    this.lastTrackedItemId = currentId;
    this.confirmAlwaysItemId = '';
    this.localValidationError = '';
    this.previewCopyState = 'idle';

    const initialAnswers: Record<string, string> = {};
    const initialExpanded: Record<string, boolean> = {};
    const initialCustomInputs: Record<string, string> = {};

    if (current !== undefined && current.kind === 'form' && current.formRequest !== undefined) {
      const fields: FormFieldDto[] = current.formRequest.fields;
      for (let i: number = 0; i < fields.length; i++) {
        const f: FormFieldDto = fields[i];
        if (f.defaultValue !== undefined && f.defaultValue.length > 0) {
          initialAnswers[f.key] = f.defaultValue;
        }
        initialExpanded[f.key] = false;
        initialCustomInputs[f.key] = '';
      }
    }

    this.draftAnswers = initialAnswers;
    this.customExpandedMap = initialExpanded;
    this.customInputMap = initialCustomInputs;
  }

  private isFieldCustomSupported(field: FormFieldDto): boolean {
    return field.custom === true || field.allowCustom === true;
  }

  private isSingleQuickSelectForm(fields: FormFieldDto[]): boolean {
    if (fields.length !== 1) {
      return false;
    }
    const only: FormFieldDto = fields[0];
    return !only.multiple && only.options !== undefined && only.options.length > 0;
  }

  private setDraftAnswer(key: string, value: string): void {
    const next: Record<string, string> = {};
    const keys: string[] = Object.keys(this.draftAnswers);
    for (let i: number = 0; i < keys.length; i++) {
      next[keys[i]] = this.draftAnswers[keys[i]];
    }
    next[key] = value;
    this.draftAnswers = next;
    this.localValidationError = '';
  }

  private toggleMultiOption(key: string, optionValue: string): void {
    const currentRaw: string = this.draftAnswers[key] ?? '';
    const parts: string[] = currentRaw.length > 0 ? currentRaw.split(',') : [];
    const idx: number = parts.indexOf(optionValue);
    if (idx >= 0) {
      parts.splice(idx, 1);
    } else {
      parts.push(optionValue);
    }
    this.setDraftAnswer(key, parts.join(','));
  }

  private isOptionSelected(field: FormFieldDto, optionValue: string): boolean {
    const currentRaw: string = this.draftAnswers[field.key] ?? '';
    if (currentRaw.length === 0) {
      return false;
    }
    if (field.multiple) {
      return currentRaw.split(',').indexOf(optionValue) >= 0;
    }
    return currentRaw === optionValue;
  }

  private toggleCustomExpanded(key: string): void {
    const nextVal: boolean = !(this.customExpandedMap[key] === true);
    const apply = (): void => {
      const next: Record<string, boolean> = {};
      const keys: string[] = Object.keys(this.customExpandedMap);
      for (let i: number = 0; i < keys.length; i++) {
        next[keys[i]] = this.customExpandedMap[keys[i]];
      }
      next[key] = nextVal;
      this.customExpandedMap = next;
      this.localValidationError = '';
    };
    try {
      this.getUIContext().animateTo({
        duration: 200,
        curve: curves.initCurve(Curve.FastOutSlowIn)
      }, apply);
    } catch {
      apply();
    }
  }

  private updateCustomInput(key: string, value: string): void {
    const nextInputs: Record<string, string> = {};
    const keys: string[] = Object.keys(this.customInputMap);
    for (let i: number = 0; i < keys.length; i++) {
      nextInputs[keys[i]] = this.customInputMap[keys[i]];
    }
    nextInputs[key] = value;
    this.customInputMap = nextInputs;
    this.setDraftAnswer(key, value);
  }

  private handleOptionClick(item: ApprovalQueueItem, fields: FormFieldDto[], field: FormFieldDto, option: FormFieldOptionDto): void {
    if (this.store.isSubmitting()) {
      return;
    }

    if (field.multiple) {
      this.toggleMultiOption(field.key, option.value);
      return;
    }

    // 单字段快速点选立即提交
    if (this.isSingleQuickSelectForm(fields)) {
      const answer: Record<string, string> = {};
      answer[field.key] = option.value;
      this.localValidationError = '';
      this.onSubmitForm(item.id, answer);
      return;
    }

    this.setDraftAnswer(field.key, option.value);
  }

  private handleSubmitFormAll(item: ApprovalQueueItem): void {
    if (this.store.isSubmitting()) {
      return;
    }
    const fields: FormFieldDto[] = item.formRequest !== undefined ? item.formRequest.fields : [];
    const payload: Record<string, string> = {};

    for (let i: number = 0; i < fields.length; i++) {
      const f: FormFieldDto = fields[i];
      const useCustom: boolean = this.customExpandedMap[f.key] === true;
      const rawVal: string = useCustom
        ? (this.customInputMap[f.key] ?? '').trim()
        : (this.draftAnswers[f.key] ?? '').trim();

      if (f.required === true && rawVal.length === 0) {
        this.localValidationError = `请先选择或填写「${f.label}」`;
        return;
      }
      if (rawVal.length > 0) {
        payload[f.key] = rawVal;
      }
    }

    // 当表单存在字段但全部未选且未标 required，提示用户至少填写一项
    if (fields.length > 0 && Object.keys(payload).length === 0) {
      this.localValidationError = '请先选择选项或填写自定义内容后再提交';
      return;
    }

    this.localValidationError = '';
    this.onSubmitForm(item.id, payload);
  }

  private async handleCopyPreview(previewText: string): Promise<void> {
    if (this.copyingPreview || previewText.trim().length === 0) {
      return;
    }
    this.copyingPreview = true;
    try {
      const ok: boolean = await copyPlainTextToClipboard(previewText);
      this.previewCopyState = ok ? 'copied' : 'failed';
      if (this.copyResetTimerId !== -1) {
        clearTimeout(this.copyResetTimerId);
      }
      this.copyResetTimerId = setTimeout((): void => {
        this.copyResetTimerId = -1;
        this.previewCopyState = 'idle';
      }, 2000);
    } finally {
      this.copyingPreview = false;
    }
  }

  private getPreviewCopyLabel(): string {
    if (this.copyingPreview) {
      return '复制中';
    }
    if (this.previewCopyState === 'copied') {
      return '已复制';
    }
    if (this.previewCopyState === 'failed') {
      return '复制失败';
    }
    return '复制';
  }

  private shouldShowFormMetadataPreview(item: ApprovalQueueItem): boolean {
    if (item.previewText.trim().length === 0) {
      return false;
    }
    if (item.description.trim() === item.previewText.trim()) {
      return false;
    }
    return item.formRequest?.metadata !== undefined;
  }

  @Builder
  private buildMonospacePreviewBox(previewText: string, label: string): void {
    Column({ space: 4 }) {
      Row({ space: 8 }) {
        Text(label)
          .fontSize(11)
          .fontColor($r('sys.color.font_secondary'))

        Blank()

        Button(this.getPreviewCopyLabel(), { type: ButtonType.Normal, stateEffect: true })
          .constraintSize({ minWidth: 40, minHeight: 40 })
          .fontSize(11)
          .fontColor(
            this.previewCopyState === 'copied'
              ? $r('sys.color.confirm')
              : (this.previewCopyState === 'failed' ? $r('sys.color.alert') : $r('sys.color.brand'))
          )
          .backgroundColor(Color.Transparent)
          .enabled(!this.copyingPreview)
          .accessibilityText(`复制${label}`)
          .onClick(() => {
            this.handleCopyPreview(previewText);
          })
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      Scroll() {
        Text(previewText)
          .fontSize(12)
          .lineHeight(18)
          .fontFamily('monospace')
          .fontColor(PREVIEW_TEXT_COLOR)
          .copyOption(CopyOptions.LocalDevice)
          .width('100%')
          .padding(10)
      }
      .width('100%')
      .constraintSize({ maxHeight: 108 })
      .borderRadius(8)
      .backgroundColor(PREVIEW_SURFACE_BG)
      .scrollBar(BarState.Auto)
    }
    .width('100%')
  }

  @Builder
  private buildFormFieldItem(
    item: ApprovalQueueItem,
    fields: FormFieldDto[],
    field: FormFieldDto,
    submitting: boolean
  ): void {
    Column({ space: 6 }) {
      Row({ space: 4 }) {
        Text(field.label)
          .fontSize(13)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('sys.color.font_primary'))
          .layoutWeight(1)

        if (field.required === true) {
          Text('必填')
            .fontSize(11)
            .fontColor($r('sys.color.alert'))
        }
      }
      .width('100%')

      if (field.description !== undefined && field.description.trim().length > 0) {
        Text(field.description.trim())
          .fontSize(12)
          .lineHeight(18)
          .fontColor($r('sys.color.font_secondary'))
          .width('100%')
      }

      // 选项列表（支持 label + description）
      if (field.options !== undefined && field.options.length > 0) {
        Column({ space: 6 }) {
          ForEach(
            field.options,
            (opt: FormFieldOptionDto, optIdx: number) => {
              Button({ type: ButtonType.Normal, stateEffect: true }) {
                Row({ space: 10 }) {
                  Column({ space: 2 }) {
                    Text(opt.label)
                      .fontSize(14)
                      .fontWeight(FontWeight.Medium)
                      .fontColor($r('sys.color.font_primary'))
                      .width('100%')
                      .textAlign(TextAlign.Start)

                    if (opt.description !== undefined && opt.description.trim().length > 0) {
                      Text(opt.description.trim())
                        .fontSize(12)
                        .lineHeight(17)
                        .fontColor($r('sys.color.font_secondary'))
                        .width('100%')
                        .textAlign(TextAlign.Start)
                    }
                  }
                  .layoutWeight(1)
                  .alignItems(HorizontalAlign.Start)

                  if (this.isOptionSelected(field, opt.value)) {
                    SymbolGlyph($r('sys.symbol.checkmark_circle'))
                      .fontSize(18)
                      .fontColor([$r('sys.color.brand')])
                  } else if (this.isSingleQuickSelectForm(fields)) {
                    SymbolGlyph($r('sys.symbol.chevron_right'))
                      .fontSize(15)
                      .fontColor([$r('sys.color.font_tertiary')])
                  }
                }
                .width('100%')
                .padding({ left: 12, right: 12, top: 8, bottom: 8 })
                .alignItems(VerticalAlign.Center)
              }
              .width('100%')
              .constraintSize({ minHeight: 44 })
              .borderRadius(10)
              .backgroundColor($r('sys.color.comp_background_tertiary'))
              .borderWidth(this.isOptionSelected(field, opt.value) ? 1.5 : 1)
              .borderColor(
                this.isOptionSelected(field, opt.value)
                  ? $r('sys.color.brand')
                  : $r('sys.color.comp_divider')
              )
              .enabled(!submitting)
              .accessibilityText(
                `${opt.label}${opt.description !== undefined && opt.description.trim().length > 0 ? '，' + opt.description.trim() : ''}，${
                  this.isOptionSelected(field, opt.value)
                    ? '已选中'
                    : (this.isSingleQuickSelectForm(fields) ? '点击直接提交' : '点击选择')
                }`
              )
              .onClick(() => {
                this.handleOptionClick(item, fields, field, opt);
              })
            },
            (opt: FormFieldOptionDto, optIdx: number): string => `${field.key}_${opt.value}_${optIdx}`
          )
        }
        .width('100%')
      }

      // field.custom === true（或 allowCustom === true）：提供可展开的自定义文本输入框
      if (this.isFieldCustomSupported(field)) {
        Column({ space: 6 }) {
          Button({ type: ButtonType.Normal, stateEffect: true }) {
            Row({ space: 6 }) {
              SymbolGlyph($r('sys.symbol.ai_edit'))
                .fontSize(15)
                .fontColor([$r('sys.color.brand')])
              Text(this.customExpandedMap[field.key] === true ? '收起自定义输入' : '输入自定义回复...')
                .fontSize(13)
                .fontColor($r('sys.color.brand'))
              Blank()
              SymbolGlyph(
                this.customExpandedMap[field.key] === true
                  ? $r('sys.symbol.chevron_up')
                  : $r('sys.symbol.chevron_down')
              )
                .fontSize(15)
                .fontColor([$r('sys.color.brand')])
            }
            .width('100%')
            .padding({ left: 10, right: 10 })
          }
          .width('100%')
          .constraintSize({ minHeight: 40 })
          .borderRadius(10)
          .backgroundColor($r('sys.color.comp_background_tertiary'))
          .enabled(!submitting)
          .accessibilityText(
            this.customExpandedMap[field.key] === true
              ? `收起${field.label}自定义输入框`
              : `展开${field.label}自定义输入框`
          )
          .onClick(() => {
            this.toggleCustomExpanded(field.key);
          })

          if (this.customExpandedMap[field.key] === true) {
            Row({ space: 8 }) {
              TextInput({
                placeholder: field.placeholder ?? '输入自定义内容...',
                text: this.customInputMap[field.key] ?? ''
              })
                .layoutWeight(1)
                .constraintSize({ minHeight: 40 })
                .fontSize(14)
                .enabled(!submitting)
                .onChange((val: string) => {
                  this.updateCustomInput(field.key, val);
                })

              if (this.isSingleQuickSelectForm(fields)) {
                Button(submitting ? '提交中...' : '发送', { type: ButtonType.Capsule, stateEffect: true })
                  .constraintSize({ minWidth: 64, minHeight: 40 })
                  .fontSize(13)
                  .fontColor($r('sys.color.brand_font_contrary'))
                  .backgroundColor($r('sys.color.brand'))
                  .enabled(!submitting && (this.customInputMap[field.key] ?? '').trim().length > 0)
                  .onClick(() => {
                    this.handleSubmitFormAll(item);
                  })
              }
            }
            .width('100%')
            .alignItems(VerticalAlign.Center)
          }
        }
        .width('100%')
      } else if (field.options === undefined || field.options.length === 0) {
        // 无预设选项时直接提供自由文本输入框
        TextInput({
          placeholder: field.placeholder ?? `请输入${field.label}...`,
          text: this.draftAnswers[field.key] ?? ''
        })
          .width('100%')
          .constraintSize({ minHeight: 40 })
          .fontSize(14)
          .enabled(!submitting)
          .onChange((val: string) => {
            this.setDraftAnswer(field.key, val);
          })
      }
    }
    .width('100%')
  }

  @Builder
  private buildFormModeBody(item: ApprovalQueueItem, submitting: boolean): void {
    Column({ space: 10 }) {
      if (item.description.length > 0 && !this.hasFieldDescriptions(item)) {
        Text(item.description)
          .fontSize(13)
          .lineHeight(19)
          .fontColor($r('sys.color.font_secondary'))
          .width('100%')
      }

      if (this.shouldShowFormMetadataPreview(item)) {
        this.buildMonospacePreviewBox(item.previewText, '请求详情')
      }

      if (item.formRequest !== undefined && item.formRequest.fields.length > 0) {
        Scroll() {
          Column({ space: 10 }) {
            ForEach(
              item.formRequest.fields,
              (field: FormFieldDto, idx: number) => {
                this.buildFormFieldItem(item, this.getFormFields(item), field, submitting)
              },
              (field: FormFieldDto, idx: number): string => `${item.id}_${field.key}_${idx}`
            )
          }
          .width('100%')
        }
        .width('100%')
        .constraintSize({ maxHeight: 220 })
        .scrollBar(BarState.Auto)

        // 多字段、多选或无预设选项时提供统一提交按钮
        if (!this.isSingleQuickSelectForm(item.formRequest.fields)) {
          Button(
            submitting ? '提交中...' : '提交回复',
            { type: ButtonType.Capsule, stateEffect: true }
          )
            .width('100%')
            .constraintSize({ minHeight: 42 })
            .fontSize(14)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('sys.color.brand_font_contrary'))
            .backgroundColor($r('sys.color.brand'))
            .enabled(!submitting)
            .onClick(() => {
              this.handleSubmitFormAll(item);
            })
        }
      } else {
        // 无字段的简单确认表单
        Button(
          submitting ? '提交中...' : '确认提交',
          { type: ButtonType.Capsule, stateEffect: true }
        )
          .width('100%')
          .constraintSize({ minHeight: 42 })
          .fontSize(14)
          .fontWeight(FontWeight.Medium)
          .fontColor($r('sys.color.brand_font_contrary'))
          .backgroundColor($r('sys.color.brand'))
          .enabled(!submitting)
          .onClick(() => {
            this.handleSubmitFormAll(item);
          })
      }
    }
    .width('100%')
  }

  private hasFieldDescriptions(item: ApprovalQueueItem): boolean {
    return item.formRequest !== undefined && item.formRequest.fields.length > 0 && item.formRequest.description === undefined;
  }

  @Builder
  private buildPermissionModeBody(item: ApprovalQueueItem, submitting: boolean): void {
    Column({ space: 10 }) {
      if (item.riskToolName.length > 0) {
        Row({ space: 6 }) {
          Text('请求工具')
            .fontSize(12)
            .fontColor($r('sys.color.font_secondary'))
          Text(item.riskToolName)
            .fontSize(12)
            .fontFamily('monospace')
            .fontWeight(FontWeight.Medium)
            .fontColor(item.highRisk ? $r('sys.color.alert') : $r('sys.color.font_primary'))
            .padding({ left: 8, right: 8, top: 2, bottom: 2 })
            .borderRadius(6)
            .backgroundColor($r('sys.color.comp_background_tertiary'))
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)
      }

      if (item.previewText.length > 0) {
        this.buildMonospacePreviewBox(
          item.previewText,
          item.highRisk ? '待执行命令 / 路径（高风险）' : '命令 / 路径预览'
        )
      }

      // “始终允许”轻二次确认条（防单手误触）
      if (this.confirmAlwaysItemId === item.id) {
        Column({ space: 8 }) {
          Text('确认“始终允许”？后续同类工具请求将自动放行，请确认命令安全。')
            .fontSize(12)
            .lineHeight(18)
            .fontColor($r('sys.color.warning'))
            .width('100%')

          Row({ space: 8 }) {
            Button('取消', { type: ButtonType.Capsule, stateEffect: true })
              .layoutWeight(1)
              .constraintSize({ minHeight: 40 })
              .fontSize(13)
              .fontColor($r('sys.color.font_primary'))
              .backgroundColor($r('sys.color.comp_background_tertiary'))
              .enabled(!submitting)
              .onClick(() => {
                this.confirmAlwaysItemId = '';
              })

            Button(
              submitting ? '提交中...' : '确认始终允许',
              { type: ButtonType.Capsule, stateEffect: true }
            )
              .layoutWeight(1)
              .constraintSize({ minHeight: 40 })
              .fontSize(13)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('sys.color.brand_font_contrary'))
              .backgroundColor(item.highRisk ? $r('sys.color.alert') : $r('sys.color.warning'))
              .enabled(!submitting)
              .onClick(() => {
                this.confirmAlwaysItemId = '';
                this.onSubmitPermission(item.id, 'always');
              })
          }
          .width('100%')
        }
        .width('100%')
        .padding(10)
        .borderRadius(10)
        .backgroundColor($r('sys.color.comp_background_tertiary'))
      } else {
        Row({ space: 6 }) {
          Button('拒绝', { type: ButtonType.Capsule, stateEffect: true })
            .layoutWeight(1)
            .constraintSize({ minHeight: 42 })
            .fontSize(13)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('sys.color.alert'))
            .backgroundColor($r('sys.color.comp_background_tertiary'))
            .enabled(!submitting)
            .onClick(() => {
              this.onSubmitPermission(item.id, 'reject');
            })

          Button('始终允许', { type: ButtonType.Capsule, stateEffect: true })
            .layoutWeight(1.1)
            .constraintSize({ minHeight: 42 })
            .fontSize(13)
            .fontColor($r('sys.color.font_primary'))
            .backgroundColor($r('sys.color.comp_background_tertiary'))
            .enabled(!submitting)
            .onClick(() => {
              this.confirmAlwaysItemId = item.id;
            })

          Button(
            submitting ? '提交中...' : '仅本次允许',
            { type: ButtonType.Capsule, stateEffect: true }
          )
            .layoutWeight(1.3)
            .constraintSize({ minHeight: 42 })
            .fontSize(13)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('sys.color.brand_font_contrary'))
            .backgroundColor($r('sys.color.brand'))
            .enabled(!submitting)
            .onClick(() => {
              this.onSubmitPermission(item.id, 'once');
            })
        }
        .width('100%')
      }
    }
    .width('100%')
  }

  @Builder
  private buildDockCard(item: ApprovalQueueItem): void {
    Column({ space: 10 }) {
      // 顶部风险徽章 + 1 / N 翻页器
      Row({ space: 8 }) {
        Row({ space: 6 }) {
          SymbolGlyph(
            item.highRisk
              ? $r('sys.symbol.exclamationmark_triangle')
              : (item.kind === 'form' ? $r('sys.symbol.ai_edit') : $r('sys.symbol.lock'))
          )
            .fontSize(15)
            .fontColor([
              item.highRisk
                ? $r('sys.color.alert')
                : (item.kind === 'form' ? $r('sys.color.brand') : $r('sys.color.warning'))
            ])

          Text(
            item.highRisk
              ? '高风险审批'
              : (item.kind === 'form' ? '交互表单' : '权限审批')
          )
            .fontSize(12)
            .fontWeight(FontWeight.Medium)
            .fontColor(
              item.highRisk
                ? $r('sys.color.alert')
                : (item.kind === 'form' ? $r('sys.color.brand') : $r('sys.color.warning'))
            )
        }
        .padding({ left: 8, right: 8, top: 4, bottom: 4 })
        .borderRadius(8)
        .backgroundColor($r('sys.color.comp_background_tertiary'))

        if (this.store.isSubmitting(item.id)) {
          Row({ space: 4 }) {
            LoadingProgress()
              .width(14)
              .height(14)
              .color($r('sys.color.brand'))
            Text('提交中...')
              .fontSize(12)
              .fontColor($r('sys.color.brand'))
          }
        }

        Blank()

        if (this.store.totalCount > 1) {
          Row({ space: 2 }) {
            Button({ type: ButtonType.Circle, stateEffect: true }) {
              SymbolGlyph($r('sys.symbol.chevron_left'))
                .fontSize(16)
                .fontColor([$r('sys.color.font_primary')])
            }
            .width(40)
            .height(40)
            .backgroundColor(Color.Transparent)
            .enabled(!this.store.isSubmitting())
            .accessibilityText('上一条待审批请求')
            .onClick(() => {
              this.store.prevItem();
            })

            Text(this.store.getPageIndicatorText())
              .fontSize(12)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('sys.color.font_secondary'))

            Button({ type: ButtonType.Circle, stateEffect: true }) {
              SymbolGlyph($r('sys.symbol.chevron_right'))
                .fontSize(16)
                .fontColor([$r('sys.color.font_primary')])
            }
            .width(40)
            .height(40)
            .backgroundColor(Color.Transparent)
            .enabled(!this.store.isSubmitting())
            .accessibilityText('下一条待审批请求')
            .onClick(() => {
              this.store.nextItem();
            })
          }
          .alignItems(VerticalAlign.Center)
        }
      }
      .width('100%')
      .alignItems(VerticalAlign.Center)

      // 跨会话来源直达跳转标签
      if (this.store.isFromOtherSession(item, this.currentSessionId)) {
        Button({ type: ButtonType.Normal, stateEffect: true }) {
          Row({ space: 6 }) {
            SymbolGlyph($r('sys.symbol.exclamationmark_triangle'))
              .fontSize(14)
              .fontColor([$r('sys.color.warning')])
            Text('来自其他会话 · 点击查看')
              .fontSize(12)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('sys.color.brand'))
              .layoutWeight(1)
              .textAlign(TextAlign.Start)
            SymbolGlyph($r('sys.symbol.chevron_right'))
              .fontSize(14)
              .fontColor([$r('sys.color.brand')])
          }
          .width('100%')
          .padding({ left: 10, right: 10 })
        }
        .width('100%')
        .constraintSize({ minHeight: 40 })
        .borderRadius(10)
        .backgroundColor($r('sys.color.comp_background_tertiary'))
        .accessibilityText('该请求来自其他会话，点击跳转查看对应会话')
        .onClick(() => {
          this.onJumpToSession(item.sessionId);
        })
      }

      // 标题
      Text(item.title)
        .fontSize(15)
        .fontWeight(FontWeight.Medium)
        .fontColor($r('sys.color.font_primary'))
        .width('100%')

      // 双形态正文与操作区
      if (item.kind === 'form') {
        this.buildFormModeBody(item, this.store.isSubmitting())
      } else {
        this.buildPermissionModeBody(item, this.store.isSubmitting())
      }

      // 内联错误提示（提交失败保留卡片，支持原地重试）
      if (item.inlineError.length > 0 || this.localValidationError.length > 0) {
        Row({ space: 6 }) {
          SymbolGlyph($r('sys.symbol.exclamationmark_triangle'))
            .fontSize(15)
            .fontColor([$r('sys.color.alert')])
          Text(item.inlineError.length > 0 ? item.inlineError : this.localValidationError)
            .fontSize(12)
            .lineHeight(18)
            .fontColor($r('sys.color.alert'))
            .layoutWeight(1)
        }
        .width('100%')
        .padding({ left: 10, right: 10, top: 8, bottom: 8 })
        .borderRadius(8)
        .backgroundColor($r('sys.color.comp_background_tertiary'))
      }
    }
    .width('100%')
    .constraintSize({ maxWidth: 640 })
    .padding({ left: 14, right: 14, top: 12, bottom: 12 })
    .borderRadius(16)
    .backgroundColor($r('sys.color.comp_background_list_card'))
    .borderWidth(item.highRisk ? 1.5 : 1)
    .borderColor(item.highRisk ? $r('sys.color.alert') : $r('sys.color.warning'))
    .shadow({
      radius: 12,
      color: '#1F000000',
      offsetX: 0,
      offsetY: -2
    })
  }

  build() {
    Column() {
      if (this.store.totalCount > 0 && this.store.getCurrentItem() !== undefined) {
        Column() {
          this.buildDockCard(this.store.getCurrentItem() as ApprovalQueueItem)
        }
        .width('100%')
        .padding({ left: 12, right: 12, top: 6, bottom: 6 })
        .alignItems(HorizontalAlign.Center)
        .transition(
          TransitionEffect.OPACITY.animation({
            duration: 180,
            curve: Curve.LinearOutSlowIn
          })
        )
      }
    }
    .width('100%')
  }
}
