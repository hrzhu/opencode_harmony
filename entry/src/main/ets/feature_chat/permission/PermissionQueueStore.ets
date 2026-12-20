import {
  FormFieldDto,
  FormRequestDto,
  PermissionDecision,
  PermissionRequestDto
} from 'core_model';

/**
 * 统一审批与交互队列条目类型
 * - form: OpenCode v2 交互表单（SSE form.created -> POST /api/session/:sessionID/form/:formID/reply）
 * - permission: 旧版底层工具权限请求（SSE permission.asked -> POST /api/permission/:requestID/reply）
 */
export type ApprovalItemKind = 'form' | 'permission';

/**
 * 提交 v2 交互表单回复的异步执行函数签名
 */
export type FormReplyExecutor = (
  sessionId: string,
  formId: string,
  answer: Record<string, string>
) => Promise<void>;

/**
 * 提交旧版权限审批回复的异步执行函数签名
 */
export type PermissionReplyExecutor = (
  requestId: string,
  decision: PermissionDecision,
  message?: string
) => Promise<void>;

/**
 * 审批队列单条可观测数据模型（ArkUI V2 @ObservedV2 + @Trace）
 */
@ObservedV2
export class ApprovalQueueItem {
  public readonly id: string;
  public readonly kind: ApprovalItemKind;
  public readonly sessionId: string;
  public readonly createdAt: number;

  @Trace public title: string;
  @Trace public description: string;
  @Trace public highRisk: boolean;
  @Trace public riskToolName: string;
  @Trace public previewText: string;
  @Trace public formRequest?: FormRequestDto;
  @Trace public permissionRequest?: PermissionRequestDto;
  @Trace public inlineError: string = '';

  constructor(
    id: string,
    kind: ApprovalItemKind,
    sessionId: string,
    title: string,
    description: string,
    highRisk: boolean,
    riskToolName: string,
    previewText: string,
    createdAt: number,
    formRequest?: FormRequestDto,
    permissionRequest?: PermissionRequestDto
  ) {
    this.id = id;
    this.kind = kind;
    this.sessionId = sessionId;
    this.title = title;
    this.description = description;
    this.highRisk = highRisk;
    this.riskToolName = riskToolName;
    this.previewText = previewText;
    this.createdAt = createdAt;
    this.formRequest = formRequest;
    this.permissionRequest = permissionRequest;
  }

  /**
   * 转换为首页跨会话提醒条兼容视图（保留既有 Index.ets 零破坏接入）
   */
  public toLegacyPermissionView(): PermissionRequestDto {
    if (this.permissionRequest !== undefined) {
      return this.permissionRequest;
    }
    return {
      id: this.id,
      sessionID: this.sessionId,
      permission: this.riskToolName.length > 0 ? this.riskToolName : 'form',
      type: 'form',
      title: this.title,
      patterns: this.previewText.length > 0 ? [this.previewText] : [],
      metadata: this.formRequest?.metadata,
      time: { created: this.createdAt }
    };
  }
}

/**
 * 统一并发审批与交互表单队列 Store（PRD 第 5.5 节 + OpenCode v2 form.created 对齐）
 *
 * - 统一承载 `kind: 'form'`（v2 交互表单）与 `kind: 'permission'`（旧版权限请求）
 * - 按 `id` 幂等入队（重复事件原地刷新，绝不产生重复卡片）
 * - 维护 `1 / N` 翻页游标与跨会话来源判定（`isFromOtherSession`）
 * - 对 `shell` / `bash` / `external_directory` 标记高风险警示状态
 * - 严守异步真实性：维护 `submittingId` 防连点，仅在服务端返回成功后出队；失败时保留该项并写入 `inlineError` 供原地重试
 * - 收到多端 `form.replied` / `permission.replied` 时自动消除并安全收敛游标
 */
@ObservedV2
export class PermissionQueueStore {
  @Trace public items: ApprovalQueueItem[] = [];
  @Trace public totalCount: number = 0;
  @Trace public activeIndex: number = 0;
  @Trace public submittingId: string = '';

  /**
   * 判定工具或权限名是否属于高风险操作（shell / bash / external_directory）
   */
  public static isHighRiskTool(toolOrPermission: string): boolean {
    const lower: string = toolOrPermission.trim().toLowerCase();
    if (lower.length === 0) {
      return false;
    }
    return (
      lower === 'shell' ||
      lower === 'bash' ||
      lower === 'external_directory' ||
      lower.indexOf('shell') >= 0 ||
      lower.indexOf('bash') >= 0 ||
      lower.indexOf('external_directory') >= 0
    );
  }

  /**
   * 幂等入队 OpenCode v2 交互表单（来自 SSE form.created）
   */
  public enqueueForm(form: FormRequestDto): ApprovalQueueItem {
    const riskTool: string = PermissionQueueStore.extractFormToolName(form);
    const highRisk: boolean =
      PermissionQueueStore.isHighRiskTool(riskTool) ||
      PermissionQueueStore.isHighRiskTool(form.title);
    const preview: string = PermissionQueueStore.buildFormPreviewText(form);
    const description: string = form.description ?? PermissionQueueStore.buildFormFieldSummary(form.fields);
    const createdAt: number = form.time?.created ?? Date.now();

    const existingIdx: number = this.findIndexById(form.id);
    if (existingIdx >= 0) {
      const existing: ApprovalQueueItem = this.items[existingIdx];
      existing.title = form.title;
      existing.description = description;
      existing.highRisk = highRisk;
      existing.riskToolName = riskTool;
      existing.previewText = preview;
      existing.formRequest = form;
      return existing;
    }

    const item: ApprovalQueueItem = new ApprovalQueueItem(
      form.id,
      'form',
      form.sessionID,
      form.title,
      description,
      highRisk,
      riskTool,
      preview,
      createdAt,
      form,
      undefined
    );

    const nextItems: ApprovalQueueItem[] = this.items.slice();
    nextItems.push(item);
    this.items = nextItems;
    this.totalCount = nextItems.length;
    this.clampActiveIndex();
    return item;
  }

  /**
   * 幂等入队旧版权限审批请求（来自 SSE permission.asked 或 GET /api/permission）
   */
  public enqueuePermission(perm: PermissionRequestDto): ApprovalQueueItem {
    const toolName: string = perm.permission.length > 0 ? perm.permission : (perm.type ?? 'permission');
    const highRisk: boolean = PermissionQueueStore.isHighRiskTool(toolName);
    const title: string =
      (perm.title !== undefined && perm.title.trim().length > 0)
        ? perm.title.trim()
        : `请求执行 ${toolName}`;
    const preview: string = PermissionQueueStore.buildPermissionPreviewText(perm);
    const description: string = perm.patterns.length > 0 ? perm.patterns.join('\n') : '';
    const createdAt: number = perm.time?.created ?? Date.now();

    const existingIdx: number = this.findIndexById(perm.id);
    if (existingIdx >= 0) {
      const existing: ApprovalQueueItem = this.items[existingIdx];
      existing.title = title;
      existing.description = description;
      existing.highRisk = highRisk;
      existing.riskToolName = toolName;
      existing.previewText = preview;
      existing.permissionRequest = perm;
      return existing;
    }

    const item: ApprovalQueueItem = new ApprovalQueueItem(
      perm.id,
      'permission',
      perm.sessionID,
      title,
      description,
      highRisk,
      toolName,
      preview,
      createdAt,
      undefined,
      perm
    );

    const nextItems: ApprovalQueueItem[] = this.items.slice();
    nextItems.push(item);
    this.items = nextItems;
    this.totalCount = nextItems.length;
    this.clampActiveIndex();
    return item;
  }

  /**
   * 同步旧版 GET /api/permission 返回的待处理权限集合（保留当前活跃的 v2 form 项不被误清）
   */
  public syncLegacyPermissions(perms: PermissionRequestDto[]): void {
    const keptForms: ApprovalQueueItem[] = [];
    const existingPermMap: Map<string, ApprovalQueueItem> = new Map<string, ApprovalQueueItem>();

    for (let i: number = 0; i < this.items.length; i++) {
      const item: ApprovalQueueItem = this.items[i];
      if (item.kind === 'form') {
        keptForms.push(item);
      } else {
        existingPermMap.set(item.id, item);
      }
    }

    const nextItems: ApprovalQueueItem[] = keptForms.slice();
    const seenIds: Set<string> = new Set<string>();
    for (let i: number = 0; i < keptForms.length; i++) {
      seenIds.add(keptForms[i].id);
    }

    for (let i: number = 0; i < perms.length; i++) {
      const perm: PermissionRequestDto = perms[i];
      if (seenIds.has(perm.id)) {
        continue;
      }
      seenIds.add(perm.id);

      const prev: ApprovalQueueItem | undefined = existingPermMap.get(perm.id);
      if (prev !== undefined) {
        prev.permissionRequest = perm;
        nextItems.push(prev);
      } else {
        const toolName: string = perm.permission.length > 0 ? perm.permission : (perm.type ?? 'permission');
        const highRisk: boolean = PermissionQueueStore.isHighRiskTool(toolName);
        const title: string =
          (perm.title !== undefined && perm.title.trim().length > 0)
            ? perm.title.trim()
            : `请求执行 ${toolName}`;
        nextItems.push(new ApprovalQueueItem(
          perm.id,
          'permission',
          perm.sessionID,
          title,
          perm.patterns.join('\n'),
          highRisk,
          toolName,
          PermissionQueueStore.buildPermissionPreviewText(perm),
          perm.time?.created ?? Date.now(),
          undefined,
          perm
        ));
      }
    }

    this.items = nextItems;
    this.totalCount = nextItems.length;
    this.clampActiveIndex();
  }

  /**
   * 按 ID 消除审批项（收到 SSE form.replied / permission.replied 或提交成功后调用）
   */
  public removeById(id: string): boolean {
    if (id.length === 0) {
      return false;
    }
    const idx: number = this.findIndexById(id);
    if (idx < 0) {
      return false;
    }
    const nextItems: ApprovalQueueItem[] = [];
    for (let i: number = 0; i < this.items.length; i++) {
      if (i !== idx) {
        nextItems.push(this.items[i]);
      }
    }
    this.items = nextItems;
    this.totalCount = nextItems.length;
    if (idx < this.activeIndex) {
      this.activeIndex = Math.max(0, this.activeIndex - 1);
    }
    this.clampActiveIndex();
    return true;
  }

  /**
   * 清空全部待处理项（切换主机或断连时调用）
   */
  public clear(): void {
    this.items = [];
    this.totalCount = 0;
    this.activeIndex = 0;
    this.submittingId = '';
  }

  /**
   * 获取当前游标指向的审批/表单项
   */
  public getCurrentItem(): ApprovalQueueItem | undefined {
    if (this.items.length === 0) {
      return undefined;
    }
    const safeIdx: number = this.getSafeActiveIndex();
    return this.items[safeIdx];
  }

  /**
   * 获取队列首项（供首页跨会话提醒条跳转）
   */
  public getTopItem(): ApprovalQueueItem | undefined {
    return this.items.length > 0 ? this.items[0] : undefined;
  }

  /**
   * 获取 `1 / N` 翻页指示文案
   */
  public getPageIndicatorText(): string {
    if (this.items.length === 0) {
      return '';
    }
    return `${this.getSafeActiveIndex() + 1} / ${this.items.length}`;
  }

  /**
   * 翻至下一条待审批项（循环或钳制）
   */
  public nextItem(): void {
    if (this.items.length <= 1) {
      return;
    }
    this.activeIndex = (this.getSafeActiveIndex() + 1) % this.items.length;
  }

  /**
   * 翻至上一条待审批项
   */
  public prevItem(): void {
    if (this.items.length <= 1) {
      return;
    }
    const cur: number = this.getSafeActiveIndex();
    this.activeIndex = (cur - 1 + this.items.length) % this.items.length;
  }

  /**
   * 将翻页游标定位至指定 ID 条目
   */
  public selectById(id: string): boolean {
    const idx: number = this.findIndexById(id);
    if (idx < 0) {
      return false;
    }
    this.activeIndex = idx;
    return true;
  }

  /**
   * 判断审批项是否来自其他会话（子 Agent 或后台会话）
   */
  public isFromOtherSession(item: ApprovalQueueItem, currentSessionId: string): boolean {
    if (currentSessionId.length === 0 || item.sessionId.length === 0) {
      return false;
    }
    return item.sessionId !== currentSessionId;
  }

  /**
   * 判断某条审批项当前是否正在提交中（防连点）
   */
  public isSubmitting(itemId?: string): boolean {
    if (this.submittingId.length === 0) {
      return false;
    }
    if (itemId === undefined) {
      return true;
    }
    return this.submittingId === itemId;
  }

  /**
   * 导出首页兼容的 PermissionRequestDto 数组（同时涵盖 v2 form 与旧版 permission）
   */
  public toLegacyPermissionList(): PermissionRequestDto[] {
    const list: PermissionRequestDto[] = [];
    for (let i: number = 0; i < this.items.length; i++) {
      list.push(this.items[i].toLegacyPermissionView());
    }
    return list;
  }

  /**
   * 提交 OpenCode v2 交互表单回复（严格异步真实性：仅服务端确认后出队，失败保留卡片并写入 inlineError）
   */
  public async submitFormReply(
    itemId: string,
    answer: Record<string, string>,
    executor: FormReplyExecutor
  ): Promise<boolean> {
    if (this.submittingId.length > 0) {
      return false;
    }
    const idx: number = this.findIndexById(itemId);
    if (idx < 0) {
      return false;
    }
    const target: ApprovalQueueItem = this.items[idx];
    if (target.kind !== 'form') {
      return false;
    }

    this.submittingId = itemId;
    target.inlineError = '';
    try {
      await executor(target.sessionId, target.id, answer);
      this.removeById(itemId);
      return true;
    } catch (err) {
      const msg: string = err instanceof Error ? err.message : '提交表单回复失败，请重试';
      target.inlineError = msg;
      return false;
    } finally {
      this.submittingId = '';
    }
  }

  /**
   * 提交旧版权限审批决策（严格异步真实性：仅服务端确认后出队，失败保留卡片并写入 inlineError）
   */
  public async submitPermissionReply(
    itemId: string,
    decision: PermissionDecision,
    message: string | undefined,
    executor: PermissionReplyExecutor
  ): Promise<boolean> {
    if (this.submittingId.length > 0) {
      return false;
    }
    const idx: number = this.findIndexById(itemId);
    if (idx < 0) {
      return false;
    }
    const target: ApprovalQueueItem = this.items[idx];
    if (target.kind !== 'permission') {
      return false;
    }

    this.submittingId = itemId;
    target.inlineError = '';
    try {
      await executor(target.id, decision, message);
      this.removeById(itemId);
      return true;
    } catch (err) {
      const msg: string = err instanceof Error ? err.message : '提交权限审批失败，请重试';
      target.inlineError = msg;
      return false;
    } finally {
      this.submittingId = '';
    }
  }

  private findIndexById(id: string): number {
    for (let i: number = 0; i < this.items.length; i++) {
      if (this.items[i].id === id) {
        return i;
      }
    }
    return -1;
  }

  private getSafeActiveIndex(): number {
    if (this.items.length === 0) {
      return 0;
    }
    if (this.activeIndex < 0) {
      return 0;
    }
    if (this.activeIndex >= this.items.length) {
      return this.items.length - 1;
    }
    return this.activeIndex;
  }

  private clampActiveIndex(): void {
    this.activeIndex = this.getSafeActiveIndex();
  }

  private static extractFormToolName(form: FormRequestDto): string {
    if (form.metadata !== undefined) {
      const keys: string[] = ['tool', 'toolName', 'permission', 'kind', 'type'];
      for (let i: number = 0; i < keys.length; i++) {
        const val: Object | undefined = form.metadata[keys[i]];
        if (typeof val === 'string' && val.trim().length > 0) {
          return val.trim();
        }
      }
    }
    return '';
  }

  private static buildFormPreviewText(form: FormRequestDto): string {
    if (form.metadata !== undefined) {
      const previewKeys: string[] = ['command', 'cmd', 'path', 'filePath', 'directory', 'pattern'];
      for (let i: number = 0; i < previewKeys.length; i++) {
        const val: Object | undefined = form.metadata[previewKeys[i]];
        if (typeof val === 'string' && val.trim().length > 0) {
          return val.trim();
        }
      }
    }
    return PermissionQueueStore.buildFormFieldSummary(form.fields);
  }

  private static buildFormFieldSummary(fields: FormFieldDto[]): string {
    if (fields.length === 0) {
      return '';
    }
    const lines: string[] = [];
    for (let i: number = 0; i < fields.length; i++) {
      const f: FormFieldDto = fields[i];
      if (f.description !== undefined && f.description.trim().length > 0) {
        lines.push(`${f.label}: ${f.description.trim()}`);
      } else {
        lines.push(f.label);
      }
    }
    return lines.join('\n');
  }

  private static buildPermissionPreviewText(perm: PermissionRequestDto): string {
    if (perm.metadata !== undefined) {
      const keys: string[] = ['command', 'cmd', 'path', 'filePath', 'directory'];
      for (let i: number = 0; i < keys.length; i++) {
        const val: Object | undefined = perm.metadata[keys[i]];
        if (typeof val === 'string' && val.trim().length > 0) {
          return val.trim();
        }
      }
    }
    if (perm.patterns.length > 0) {
      return perm.patterns.join('\n');
    }
    return perm.title ?? perm.permission;
  }
}
