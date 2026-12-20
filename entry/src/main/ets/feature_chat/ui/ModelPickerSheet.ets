import { ModelInfoDto } from 'core_model';
import { AppSessionHost } from '../../app/AppSessionHost';

/**
 * 按提供商分组后的模型列表结构
 */
export interface ModelProviderGroup {
  providerId: string;
  displayName: string;
  models: ModelInfoDto[];
}

/**
 * 将模型上下文 Token 长度格式化为简洁可读标签（如 200K / 128K / 1M）
 */
export function formatModelContextLimit(contextTokens?: number): string {
  if (contextTokens === undefined || contextTokens <= 0) {
    return '';
  }
  if (contextTokens >= 1000000) {
    if (contextTokens % 1048576 === 0) {
      return `${Math.floor(contextTokens / 1048576)}M`;
    }
    const millions: number = Math.round((contextTokens / 1000000) * 10) / 10;
    if (millions === Math.floor(millions)) {
      return `${Math.floor(millions)}M`;
    }
    return `${millions}M`;
  }
  if (contextTokens >= 1000) {
    if (contextTokens >= 8192 && contextTokens % 1024 === 0) {
      return `${Math.floor(contextTokens / 1024)}K`;
    }
    return `${Math.round(contextTokens / 1000)}K`;
  }
  return `${contextTokens}`;
}

/**
 * 按 providerID 稳定分组（保持服务端首次返回顺序）
 */
export function groupModelsByProvider(models: ModelInfoDto[]): ModelProviderGroup[] {
  const groups: ModelProviderGroup[] = [];
  const indexByProvider: Map<string, number> = new Map<string, number>();

  for (let i: number = 0; i < models.length; i++) {
    const model: ModelInfoDto = models[i];
    const providerKey: string = model.providerID.trim();
    const existingIdx: number | undefined = indexByProvider.get(providerKey);
    if (existingIdx !== undefined) {
      groups[existingIdx].models.push(model);
    } else {
      indexByProvider.set(providerKey, groups.length);
      groups.push({
        providerId: providerKey,
        displayName: providerKey.length > 0 ? providerKey : '默认提供商',
        models: [model]
      });
    }
  }
  return groups;
}

/**
 * 会话级模型选择半模态面板（由 ChatPage 通过 bindSheet 呈现）
 *
 * - 严格 ArkUI V2（@ComponentV2 / @Param / @Event），零 any、零 V1 装饰器
 * - 按 providerID 分组展示模型名称、上下文长度（如 200K / 1M）、beta 轻标签与 variants 摘要
 * - 严守异步状态真实性：点击其他模型立即进入“切换中...”禁用防连点态，失败保留原选中态并在面板内展示内联错误
 * - 完整兼容深浅色系统语义色、宽屏 640vp 限宽居中与图标按钮无障碍 accessibilityText
 */
@ComponentV2
export struct ModelPickerSheet {
  @Param models: ModelInfoDto[] = [];
  @Param selectedModelId: string = '';
  @Param selectedProviderId: string = '';
  @Param selectedModelName: string = '';
  @Param loading: boolean = false;
  @Param switching: boolean = false;
  @Param switchingTargetKey: string = '';
  @Param loadError: string = '';
  @Param switchError: string = '';

  @Event onSelectModel: (model: ModelInfoDto) => void = () => {};
  @Event onRefresh: () => void = () => {};
  @Event onClose: () => void = () => {};
  @Event onDismissSwitchError: () => void = () => {};

  private isModelCurrentlySelected(model: ModelInfoDto): boolean {
    if (this.selectedModelId.length === 0) {
      return false;
    }
    const idMatched: boolean =
      model.id === this.selectedModelId || model.modelID === this.selectedModelId;
    if (!idMatched) {
      return false;
    }
    if (this.selectedProviderId.length > 0 && model.providerID.length > 0) {
      return model.providerID === this.selectedProviderId;
    }
    return true;
  }

  private isRowSwitching(model: ModelInfoDto): boolean {
    if (!this.switching) {
      return false;
    }
    const rowKey: string = AppSessionHost.buildModelSelectionKey(model.providerID, model.id);
    return rowKey === this.switchingTargetKey;
  }

  private isBetaModel(model: ModelInfoDto): boolean {
    return model.status !== undefined && model.status.trim().toLowerCase() === 'beta';
  }

  private buildModelAccessibilityText(model: ModelInfoDto, selected: boolean, rowSwitching: boolean): string {
    const parts: string[] = [model.name];
    if (model.providerID.length > 0) {
      parts.push(`提供商 ${model.providerID}`);
    }
    const ctxLabel: string = formatModelContextLimit(model.limit?.context);
    if (ctxLabel.length > 0) {
      parts.push(`上下文 ${ctxLabel}`);
    }
    if (this.isBetaModel(model)) {
      parts.push('测试版');
    }
    if (rowSwitching) {
      parts.push('正在切换');
    } else if (selected) {
      parts.push('当前已选中');
    } else {
      parts.push('点击切换');
    }
    return parts.join('，');
  }

  @Builder
  private buildHeader(): void {
    Row({ space: 8 }) {
      Column({ space: 2 }) {
        Text('选择模型')
          .fontSize(18)
          .fontWeight(FontWeight.Bold)
          .fontColor($r('sys.color.font_primary'))

        Text(
          this.selectedModelName.length > 0
            ? `当前：${this.selectedModelName}`
            : (this.models.length > 0 ? `共 ${this.models.length} 个可用模型` : '切换当前会话使用的模型')
        )
          .fontSize(12)
          .fontColor($r('sys.color.font_secondary'))
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)

      Button({ type: ButtonType.Circle, stateEffect: true }) {
        if (this.loading) {
          LoadingProgress()
            .width(18)
            .height(18)
            .color($r('sys.color.brand'))
        } else {
          SymbolGlyph($r('sys.symbol.arrow_clockwise'))
            .fontSize(18)
            .fontColor([$r('sys.color.font_primary')])
        }
      }
      .width(40)
      .height(40)
      .backgroundColor($r('sys.color.comp_background_tertiary'))
      .enabled(!this.loading && !this.switching)
      .accessibilityText(this.loading ? '正在刷新可用模型列表' : '刷新可用模型列表')
      .onClick(() => {
        this.onRefresh();
      })

      Button({ type: ButtonType.Circle, stateEffect: true }) {
        SymbolGlyph($r('sys.symbol.xmark'))
          .fontSize(16)
          .fontColor([$r('sys.color.font_primary')])
      }
      .width(40)
      .height(40)
      .backgroundColor($r('sys.color.comp_background_tertiary'))
      .accessibilityText('关闭模型选择面板')
      .onClick(() => {
        this.onClose();
      })
    }
    .width('100%')
    .padding({ left: 16, right: 16, top: 8, bottom: 10 })
    .alignItems(VerticalAlign.Center)
  }

  @Builder
  private buildErrorAndStatusBanners(): void {
    Column({ space: 8 }) {
      if (this.switchError.length > 0) {
        Row({ space: 8 }) {
          SymbolGlyph($r('sys.symbol.exclamationmark_triangle'))
            .fontSize(16)
            .fontColor([$r('sys.color.alert')])

          Text(this.switchError)
            .fontSize(12)
            .lineHeight(18)
            .fontColor($r('sys.color.alert'))
            .layoutWeight(1)

          Button({ type: ButtonType.Circle, stateEffect: true }) {
            SymbolGlyph($r('sys.symbol.xmark'))
              .fontSize(14)
              .fontColor([$r('sys.color.font_secondary')])
          }
          .width(40)
          .height(40)
          .backgroundColor(Color.Transparent)
          .accessibilityText('关闭切换失败提示')
          .onClick(() => {
            this.onDismissSwitchError();
          })
        }
        .width('100%')
        .padding({ left: 12, right: 6, top: 6, bottom: 6 })
        .borderRadius(12)
        .backgroundColor($r('sys.color.comp_background_list_card'))
        .borderWidth(1)
        .borderColor($r('sys.color.alert'))
        .alignItems(VerticalAlign.Center)
      }

      if (this.loadError.length > 0) {
        Row({ space: 8 }) {
          SymbolGlyph($r('sys.symbol.exclamationmark_triangle'))
            .fontSize(16)
            .fontColor([$r('sys.color.alert')])

          Text(this.loadError)
            .fontSize(12)
            .lineHeight(18)
            .fontColor($r('sys.color.alert'))
            .layoutWeight(1)

          Button('重试', { type: ButtonType.Capsule, stateEffect: true })
            .constraintSize({ minHeight: 40 })
            .fontSize(12)
            .fontColor($r('sys.color.brand'))
            .backgroundColor($r('sys.color.comp_background_tertiary'))
            .enabled(!this.loading)
            .accessibilityText('重新加载可用模型列表')
            .onClick(() => {
              this.onRefresh();
            })
        }
        .width('100%')
        .padding({ left: 12, right: 8, top: 6, bottom: 6 })
        .borderRadius(12)
        .backgroundColor($r('sys.color.comp_background_list_card'))
        .borderWidth(1)
        .borderColor($r('sys.color.alert'))
        .alignItems(VerticalAlign.Center)
      }

      if (this.switching) {
        Row({ space: 8 }) {
          LoadingProgress()
            .width(15)
            .height(15)
            .color($r('sys.color.brand'))

          Text('正在向服务端确认切换模型...')
            .fontSize(12)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('sys.color.font_primary'))
            .layoutWeight(1)
        }
        .width('100%')
        .padding({ left: 12, right: 12, top: 8, bottom: 8 })
        .borderRadius(10)
        .backgroundColor($r('sys.color.comp_background_list_card'))
        .alignItems(VerticalAlign.Center)
      }
    }
    .width('100%')
    .padding({ left: 16, right: 16, bottom: 8 })
  }

  @Builder
  private buildModelRow(model: ModelInfoDto): void {
    Row({ space: 12 }) {
      Column({ space: 4 }) {
        Row({ space: 6 }) {
          Text(model.name)
            .fontSize(15)
            .fontWeight(this.isModelCurrentlySelected(model) ? FontWeight.Bold : FontWeight.Medium)
            .fontColor($r('sys.color.font_primary'))
            .maxLines(1)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .constraintSize({ maxWidth: '78%' })

          if (this.isBetaModel(model)) {
            Text('beta')
              .fontSize(10)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('sys.color.warning'))
              .padding({ left: 6, right: 6, top: 2, bottom: 2 })
              .borderRadius(6)
              .backgroundColor($r('sys.color.comp_background_tertiary'))
              .borderWidth(1)
              .borderColor($r('sys.color.warning'))
          }
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)

        Row({ space: 8 }) {
          if (formatModelContextLimit(model.limit?.context).length > 0) {
            Text(`上下文 ${formatModelContextLimit(model.limit?.context)}`)
              .fontSize(11)
              .fontFamily('monospace')
              .fontColor($r('sys.color.font_secondary'))
              .padding({ left: 6, right: 6, top: 2, bottom: 2 })
              .borderRadius(6)
              .backgroundColor($r('sys.color.comp_background_tertiary'))
          }

          if (model.variants !== undefined && model.variants.length > 0) {
            Text(model.variants.join(' · '))
              .fontSize(11)
              .fontColor($r('sys.color.font_tertiary'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .layoutWeight(1)
          } else if (model.modelID !== model.name) {
            Text(model.modelID)
              .fontSize(11)
              .fontFamily('monospace')
              .fontColor($r('sys.color.font_tertiary'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .layoutWeight(1)
          }
        }
        .width('100%')
        .alignItems(VerticalAlign.Center)
      }
      .layoutWeight(1)
      .alignItems(HorizontalAlign.Start)

      if (this.isRowSwitching(model)) {
        Row({ space: 6 }) {
          LoadingProgress()
            .width(16)
            .height(16)
            .color($r('sys.color.brand'))

          Text('切换中')
            .fontSize(12)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('sys.color.brand'))
        }
        .alignItems(VerticalAlign.Center)
      } else if (this.isModelCurrentlySelected(model)) {
        SymbolGlyph($r('sys.symbol.checkmark'))
          .fontSize(20)
          .fontColor([$r('sys.color.brand')])
      }
    }
    .width('100%')
    .constraintSize({ minHeight: 58 })
    .padding({ left: 14, right: 14, top: 10, bottom: 10 })
    .borderRadius(12)
    .borderWidth(this.isModelCurrentlySelected(model) ? 1.5 : 1)
    .borderColor(
      this.isModelCurrentlySelected(model)
        ? $r('sys.color.brand')
        : $r('sys.color.comp_divider')
    )
    .opacity(this.switching && !this.isRowSwitching(model) ? 0.55 : 1)
    .enabled(!this.switching)
    .stateStyles({
      normal: {
        .backgroundColor(
          this.isModelCurrentlySelected(model)
            ? $r('sys.color.comp_background_tertiary')
            : $r('sys.color.comp_background_list_card')
        )
      },
      pressed: {
        .backgroundColor($r('sys.color.comp_background_tertiary'))
      }
    })
    .alignItems(VerticalAlign.Center)
    .accessibilityGroup(true)
    .accessibilityText(
      this.buildModelAccessibilityText(
        model,
        this.isModelCurrentlySelected(model),
        this.isRowSwitching(model)
      )
    )
    .onClick(() => {
      if (this.switching) {
        return;
      }
      this.onSelectModel(model);
    })
  }

  build() {
    Column() {
      Column() {
        this.buildHeader()

        if (this.switchError.length > 0 || this.loadError.length > 0 || this.switching) {
          this.buildErrorAndStatusBanners()
        }

        if (this.loading && this.models.length === 0) {
          Column({ space: 12 }) {
            LoadingProgress()
              .width(32)
              .height(32)
              .color($r('sys.color.brand'))

            Text('正在获取可用模型列表...')
              .fontSize(14)
              .fontColor($r('sys.color.font_secondary'))
          }
          .width('100%')
          .layoutWeight(1)
          .justifyContent(FlexAlign.Center)
          .alignItems(HorizontalAlign.Center)
          .padding({ left: 24, right: 24, bottom: 32 })
        } else if (this.models.length === 0) {
          Column({ space: 12 }) {
            SymbolGlyph($r('sys.symbol.ai_edit'))
              .fontSize(32)
              .fontColor([$r('sys.color.font_tertiary')])

            Text('暂无可用模型')
              .fontSize(15)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('sys.color.font_primary'))

            Text('请确认电脑端 OpenCode 已配置并启用模型提供商，然后刷新重试。')
              .fontSize(13)
              .lineHeight(19)
              .fontColor($r('sys.color.font_secondary'))
              .textAlign(TextAlign.Center)

            Button('重新加载', { type: ButtonType.Capsule, stateEffect: true })
              .constraintSize({ minHeight: 40 })
              .fontSize(14)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('sys.color.font_on_primary'))
              .backgroundColor($r('sys.color.brand'))
              .padding({ left: 20, right: 20 })
              .enabled(!this.loading)
              .accessibilityText('重新加载可用模型列表')
              .onClick(() => {
                this.onRefresh();
              })
          }
          .width('100%')
          .layoutWeight(1)
          .justifyContent(FlexAlign.Center)
          .alignItems(HorizontalAlign.Center)
          .padding({ left: 28, right: 28, bottom: 32 })
        } else {
          List({ space: 14 }) {
            ForEach(
              groupModelsByProvider(this.models),
              (group: ModelProviderGroup) => {
                ListItem() {
                  Column({ space: 8 }) {
                    Row({ space: 6 }) {
                      Text(group.displayName)
                        .fontSize(12)
                        .fontWeight(FontWeight.Bold)
                        .fontColor($r('sys.color.font_secondary'))
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                        .layoutWeight(1)

                      Text(`${group.models.length}`)
                        .fontSize(11)
                        .fontFamily('monospace')
                        .fontColor($r('sys.color.font_tertiary'))
                    }
                    .width('100%')
                    .padding({ left: 4, right: 4 })

                    Column({ space: 8 }) {
                      ForEach(
                        group.models,
                        (model: ModelInfoDto) => {
                          this.buildModelRow(model)
                        },
                        (model: ModelInfoDto): string => AppSessionHost.buildModelSelectionKey(model.providerID, model.id)
                      )
                    }
                    .width('100%')
                  }
                  .width('100%')
                }
              },
              (group: ModelProviderGroup): string => `provider:${group.providerId}`
            )
          }
          .width('100%')
          .layoutWeight(1)
          .padding({ left: 16, right: 16, top: 4, bottom: 20 })
          .scrollBar(BarState.Auto)
          .edgeEffect(EdgeEffect.Spring)
        }
      }
      .width('100%')
      .height('100%')
      .constraintSize({ maxWidth: 640 })
    }
    .width('100%')
    .height('100%')
    .alignItems(HorizontalAlign.Center)
    .backgroundColor($r('sys.color.background_secondary'))
  }
}
