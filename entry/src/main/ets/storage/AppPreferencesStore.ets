import { common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { hilog } from '@kit.PerformanceAnalysisKit';

const LOG_DOMAIN: number = 0x0D12;
const LOG_TAG: string = 'AppPreferencesStore';
const PREF_STORE_NAME: string = 'opencode_remote_prefs_v1';
const KEY_CODE_BLOCK_WORD_WRAP: string = 'code_block_word_wrap';
const KEY_REASONING_DEFAULT_EXPANDED: string = 'reasoning_default_expanded';

/**
 * 本地对话与显示偏好持久化仓库（PRD 第 5.7 节）
 *
 * - 基于 @kit.ArkData preferences 持久化最小必要显示偏好，严禁存放任何鉴权凭据
 * - 严格使用 ArkUI V2 @ObservedV2 + @Trace，UI 开关变更后待真实落盘确认再完成反馈
 */
@ObservedV2
export class AppPreferencesStore {
  @Trace public initialized: boolean = false;
  @Trace public saving: boolean = false;
  /**
   * 代码块是否自动换行（false = 横向滚动，true = 自动换行）
   */
  @Trace public codeBlockWordWrap: boolean = false;
  /**
   * 思考过程卡片（ReasoningCard）新建/水合时是否默认展开（false = 默认折叠，true = 默认展开）
   */
  @Trace public reasoningDefaultExpanded: boolean = false;

  private pref: preferences.Preferences | undefined = undefined;
  private initTask: Promise<void> | undefined = undefined;

  public async init(context: common.Context): Promise<void> {
    if (this.pref !== undefined) {
      this.initialized = true;
      return;
    }
    if (this.initTask !== undefined) {
      await this.initTask;
      return;
    }

    const loadTask = async (): Promise<void> => {
      try {
        const opts: preferences.Options = { name: PREF_STORE_NAME };
        const store: preferences.Preferences = await preferences.getPreferences(context, opts);
        this.pref = store;
        const wrapVal: preferences.ValueType = await store.get(KEY_CODE_BLOCK_WORD_WRAP, false);
        const expandVal: preferences.ValueType = await store.get(KEY_REASONING_DEFAULT_EXPANDED, false);
        this.codeBlockWordWrap = typeof wrapVal === 'boolean' ? wrapVal : false;
        this.reasoningDefaultExpanded = typeof expandVal === 'boolean' ? expandVal : false;
        this.initialized = true;
      } catch (err) {
        this.initialized = true;
        const msg: string = err instanceof Error ? err.message : 'unknown';
        hilog.warn(LOG_DOMAIN, LOG_TAG, 'Failed to initialize preferences store: %{public}s', msg);
      }
    };

    this.initTask = loadTask();
    await this.initTask;
  }

  public async setCodeBlockWordWrap(enabled: boolean): Promise<boolean> {
    if (this.pref === undefined) {
      this.codeBlockWordWrap = enabled;
      return true;
    }
    this.saving = true;
    try {
      await this.pref.put(KEY_CODE_BLOCK_WORD_WRAP, enabled);
      await this.pref.flush();
      this.codeBlockWordWrap = enabled;
      return true;
    } catch (err) {
      const msg: string = err instanceof Error ? err.message : 'unknown';
      hilog.error(LOG_DOMAIN, LOG_TAG, 'Failed to persist codeBlockWordWrap: %{public}s', msg);
      return false;
    } finally {
      this.saving = false;
    }
  }

  public async setReasoningDefaultExpanded(enabled: boolean): Promise<boolean> {
    if (this.pref === undefined) {
      this.reasoningDefaultExpanded = enabled;
      return true;
    }
    this.saving = true;
    try {
      await this.pref.put(KEY_REASONING_DEFAULT_EXPANDED, enabled);
      await this.pref.flush();
      this.reasoningDefaultExpanded = enabled;
      return true;
    } catch (err) {
      const msg: string = err instanceof Error ? err.message : 'unknown';
      hilog.error(LOG_DOMAIN, LOG_TAG, 'Failed to persist reasoningDefaultExpanded: %{public}s', msg);
      return false;
    } finally {
      this.saving = false;
    }
  }
}

export const appPreferencesStore: AppPreferencesStore = new AppPreferencesStore();
