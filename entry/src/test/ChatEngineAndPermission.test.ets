import { describe, it, expect } from '@ohos/hypium';
import {
  FormRequestDto,
  ModelInfoDto,
  PermissionRequestDto
} from 'core_model';
import { LanOpenCodeClient, RestRawResponse } from 'core_net';
import { AppSessionHost } from '../main/ets/app/AppSessionHost';
import { BatchedDeltaChunk, DeltaBatcher, DeltaBatcherScheduler } from '../main/ets/feature_chat/stream/DeltaBatcher';
import { IncrementalMarkdownEngine } from '../main/ets/feature_chat/markdown/IncrementalMarkdownEngine';
import { InlineTextSpan, MarkdownBlockItem, TranscriptStructureEvent } from '../main/ets/feature_chat/markdown/MarkdownModel';
import { ApprovalQueueItem, PermissionQueueStore } from '../main/ets/feature_chat/permission/PermissionQueueStore';
import {
  formatModelContextLimit,
  groupModelsByProvider,
  ModelProviderGroup
} from '../main/ets/feature_chat/ui/ModelPickerSheet';

interface ScheduledTimerEntry {
  id: number;
  delayMs: number;
  callback: () => void;
  cancelled: boolean;
}

class VirtualBatchScheduler implements DeltaBatcherScheduler {
  public nextId: number = 1;
  public entries: ScheduledTimerEntry[] = [];

  public schedule(callback: () => void, delayMs: number): number {
    const id: number = this.nextId++;
    this.entries.push({
      id: id,
      delayMs: delayMs,
      callback: callback,
      cancelled: false
    });
    return id;
  }

  public cancel(timerId: number): void {
    for (let i: number = 0; i < this.entries.length; i++) {
      if (this.entries[i].id === timerId) {
        this.entries[i].cancelled = true;
      }
    }
  }

  public fireAllActive(): void {
    const snapshot: ScheduledTimerEntry[] = this.entries.slice();
    this.entries = [];
    for (let i: number = 0; i < snapshot.length; i++) {
      if (!snapshot[i].cancelled) {
        snapshot[i].callback();
      }
    }
  }
}

export default function chatEngineAndPermissionTest(): void {
  describe('ChatEngineAndPermissionTest', () => {
    it('delta_batcher_coalesces_33ms_by_channel_and_flushes_synchronously_before_control_events', 0, () => {
      const scheduler: VirtualBatchScheduler = new VirtualBatchScheduler();
      const flushedBatches: BatchedDeltaChunk[][] = [];
      const batcher: DeltaBatcher = new DeltaBatcher(
        (chunks: BatchedDeltaChunk[]): void => {
          flushedBatches.push(chunks);
        },
        { scheduler: scheduler }
      );

      expect(batcher.getIntervalMs()).assertEqual(33);

      // 同一 33ms 窗口内连续入队思考与正文增量
      batcher.enqueue('ses_1', 'asst_1', 'reasoning', 0, '步骤一：');
      batcher.enqueue('ses_1', 'asst_1', 'text', 0, '你好');
      batcher.enqueue('ses_1', 'asst_1', 'reasoning', 0, '检查依赖');
      batcher.enqueue('ses_1', 'asst_1', 'text', 0, '，鸿蒙！');

      expect(scheduler.entries.length).assertEqual(1);
      expect(scheduler.entries[0].delayMs).assertEqual(33);
      expect(batcher.getPendingCount()).assertEqual(2);
      expect(flushedBatches.length).assertEqual(0);

      // 33ms 定时器触发，按通道合并后一次性刷出
      scheduler.fireAllActive();
      expect(flushedBatches.length).assertEqual(1);
      expect(flushedBatches[0].length).assertEqual(2);
      expect(flushedBatches[0][0].key).assertEqual('asst_1:reasoning:0');
      expect(flushedBatches[0][0].deltaText).assertEqual('步骤一：检查依赖');
      expect(flushedBatches[0][1].key).assertEqual('asst_1:text:0');
      expect(flushedBatches[0][1].deltaText).assertEqual('你好，鸿蒙！');
      expect(batcher.hasPending()).assertFalse();

      // 控制事件（如 tool.input.started / form.created）前强制 flushNow()
      batcher.enqueue('ses_1', 'asst_1', 'text', 0, '准备执行工具');
      expect(scheduler.entries.length).assertEqual(1);
      const immediate: BatchedDeltaChunk[] = batcher.flushNow();
      expect(immediate.length).assertEqual(1);
      expect(immediate[0].deltaText).assertEqual('准备执行工具');
      expect(flushedBatches.length).assertEqual(2);
      // 原定时器已被取消，不再重复触发
      expect(scheduler.entries[0].cancelled).assertTrue();
      scheduler.fireAllActive();
      expect(flushedBatches.length).assertEqual(2);
    });

    it('markdown_engine_freezes_historical_blocks_handles_code_preview_line_and_unclosed_inline_syntax', 0, () => {
      const engine: IncrementalMarkdownEngine = new IncrementalMarkdownEngine();
      const events: TranscriptStructureEvent[] = [];
      const unsubscribe: () => void = engine.subscribeStructureChanges((ev: TranscriptStructureEvent): void => {
        events.push(ev);
      });

      engine.startText('asst_1', 0);
      engine.appendTextDelta('asst_1', 0, '## 核心结论\n\n第一段含 **加粗** 与 `code`。\n\n```ts\nconst a = 1;\ncon');

      // 预期 3 个块：HEADING(已冻结) + PARAGRAPH(已冻结) + CODE_BLOCK(活跃流式态)
      expect(engine.blocks.length).assertEqual(3);
      const headingBlock: MarkdownBlockItem = engine.blocks[0];
      const paraBlock: MarkdownBlockItem = engine.blocks[1];
      const codeBlock: MarkdownBlockItem = engine.blocks[2];

      expect(headingBlock.blockType).assertEqual('HEADING');
      expect(headingBlock.headingLevel).assertEqual(2);
      expect(headingBlock.rawText).assertEqual('核心结论');
      expect(headingBlock.finalized).assertTrue();

      expect(paraBlock.blockType).assertEqual('PARAGRAPH');
      expect(paraBlock.finalized).assertTrue();
      expect(paraBlock.inlineSpans.length).assertEqual(5);
      expect(paraBlock.inlineSpans[1].kind).assertEqual('bold');
      expect(paraBlock.inlineSpans[1].text).assertEqual('加粗');
      expect(paraBlock.inlineSpans[3].kind).assertEqual('code');
      expect(paraBlock.inlineSpans[3].text).assertEqual('code');

      // 记录历史闭合块的 revision，验证后续代码流式吐字绝对不会改动历史块
      const headingRevBefore: number = headingBlock.revision;
      const paraRevBefore: number = paraBlock.revision;

      // 代码块未换行尾行进入 previewLine，committedCode 保持已换行稳定行
      expect(codeBlock.blockType).assertEqual('CODE_BLOCK');
      expect(codeBlock.language).assertEqual('ts');
      expect(codeBlock.committedCode).assertEqual('const a = 1;\n');
      expect(codeBlock.previewLine).assertEqual('con');
      expect(codeBlock.getFullCodeText()).assertEqual('const a = 1;\ncon');
      expect(codeBlock.codeClosed).assertFalse();
      expect(codeBlock.finalized).assertFalse();

      // 继续吐出尾行其余字符与换行
      engine.appendTextDelta('asst_1', 0, 'st b = 2;\n```');
      engine.endText('asst_1', 0);

      expect(headingBlock.revision).assertEqual(headingRevBefore);
      expect(paraBlock.revision).assertEqual(paraRevBefore);
      expect(codeBlock.committedCode).assertEqual('const a = 1;\nconst b = 2;\n');
      expect(codeBlock.previewLine).assertEqual('');
      expect(codeBlock.codeClosed).assertTrue();
      expect(codeBlock.finalized).assertTrue();
      expect(events.length).assertLargerOrEqual(3);

      // 未闭合行内语法在流式阶段降级为纯文本防闪烁
      const unclosedBold: InlineTextSpan[] = IncrementalMarkdownEngine.parseInlineMarkdown('正在输出 **未闭合重点');
      expect(unclosedBold.length).assertEqual(1);
      expect(unclosedBold[0].kind).assertEqual('plain');
      expect(unclosedBold[0].text).assertEqual('正在输出 **未闭合重点');

      const unclosedCode: InlineTextSpan[] = IncrementalMarkdownEngine.parseInlineMarkdown('行内 `未闭合代码');
      expect(unclosedCode.length).assertEqual(1);
      expect(unclosedCode[0].kind).assertEqual('plain');
      expect(unclosedCode[0].text).assertEqual('行内 `未闭合代码');

      const unclosedItalic: InlineTextSpan[] = IncrementalMarkdownEngine.parseInlineMarkdown('普通 *未闭合斜体');
      expect(unclosedItalic.length).assertEqual(1);
      expect(unclosedItalic[0].kind).assertEqual('plain');
      expect(unclosedItalic[0].text).assertEqual('普通 *未闭合斜体');

      // 闭合后立即恢复结构化高亮片段
      const closedMix: InlineTextSpan[] = IncrementalMarkdownEngine.parseInlineMarkdown('前 *斜体* 中 **粗体** 后 `fn()`');
      expect(closedMix.length).assertEqual(6);
      expect(closedMix[1].kind).assertEqual('italic');
      expect(closedMix[3].kind).assertEqual('bold');
      expect(closedMix[5].kind).assertEqual('code');

      unsubscribe();
    });

    it('markdown_engine_keeps_text_intact_when_reasoning_ended_arrives_late_and_skips_blank_reasoning', 0, () => {
      const engine: IncrementalMarkdownEngine = new IncrementalMarkdownEngine();

      // 1. 加密空思考：started + 空白 delta + ended("") 不生成思考块
      engine.startReasoning('asst_enc', 0);
      engine.appendReasoningDelta('asst_enc', 0, '   ');
      engine.endReasoning('asst_enc', 0, '  \n ');
      expect(engine.blocks.length).assertEqual(0);

      // 2. 真实时序交错：reasoning.started -> reasoning.delta -> text.started -> text.delta -> 晚到的 reasoning.ended
      engine.startReasoning('asst_mix', 0);
      engine.appendReasoningDelta('asst_mix', 0, '先分析目录');
      engine.startText('asst_mix', 0);
      engine.appendTextDelta('asst_mix', 0, '正文第一句');
      engine.appendTextDelta('asst_mix', 0, '，正文第二句。');

      // 晚到 reasoning.ended 仅校准与冻结思考块，绝不破坏已开始流式输出的正文块
      engine.endReasoning('asst_mix', 0, '先分析目录并确认依赖');

      expect(engine.blocks.length).assertEqual(2);
      expect(engine.blocks[0].blockType).assertEqual('REASONING_BLOCK');
      expect(engine.blocks[0].rawText).assertEqual('先分析目录并确认依赖');
      expect(engine.blocks[0].finalized).assertTrue();
      expect(engine.blocks[0].streaming).assertFalse();

      expect(engine.blocks[1].blockType).assertEqual('PARAGRAPH');
      expect(engine.blocks[1].rawText).assertEqual('正文第一句，正文第二句。');
      expect(engine.blocks[1].finalized).assertFalse();

      engine.appendTextDelta('asst_mix', 0, '继续输出。');
      engine.endText('asst_mix', 0);
      expect(engine.blocks[1].rawText).assertEqual('正文第一句，正文第二句。继续输出。');
      expect(engine.blocks[1].finalized).assertTrue();
    });

    it('permission_queue_store_supports_form_and_permission_idempotency_paging_retry_and_auto_clear', 0, async () => {
      const store: PermissionQueueStore = new PermissionQueueStore();
      const formMeta: Record<string, Object> = {};
      formMeta['tool'] = 'shell';
      formMeta['command'] = 'npm run build';

      const formReq: FormRequestDto = {
        id: 'form_01',
        sessionID: 'ses_bg',
        title: '执行终端命令确认',
        metadata: formMeta,
        fields: [
          {
            key: 'decision',
            label: '决策',
            options: [
              { label: '允许', value: 'allow' },
              { label: '拒绝', value: 'reject' }
            ]
          }
        ]
      };
      const permReq: PermissionRequestDto = {
        id: 'perm_02',
        sessionID: 'ses_cur',
        permission: 'edit',
        title: '编辑配置文件',
        patterns: ['entry/src/main/ets/pages/ChatPage.ets']
      };

      store.enqueueForm(formReq);
      // 重复 id 幂等入队不产生重复卡片
      store.enqueueForm(formReq);
      store.enqueuePermission(permReq);
      store.enqueuePermission(permReq);

      expect(store.totalCount).assertEqual(2);
      expect(store.getPageIndicatorText()).assertEqual('1 / 2');

      const first: ApprovalQueueItem | undefined = store.getCurrentItem();
      expect(first !== undefined).assertTrue();
      expect(first?.kind).assertEqual('form');
      expect(first?.highRisk).assertTrue();
      expect(store.isFromOtherSession(first as ApprovalQueueItem, 'ses_cur')).assertTrue();

      // 翻页至第 2 条
      store.nextItem();
      expect(store.getPageIndicatorText()).assertEqual('2 / 2');
      const second: ApprovalQueueItem | undefined = store.getCurrentItem();
      expect(second?.id).assertEqual('perm_02');
      expect(second?.kind).assertEqual('permission');
      expect(second?.highRisk).assertFalse();
      expect(store.isFromOtherSession(second as ApprovalQueueItem, 'ses_cur')).assertFalse();

      // 翻回第 1 条
      store.prevItem();
      expect(store.getPageIndicatorText()).assertEqual('1 / 2');

      // 提交失败时保留卡片并写入 inlineError，不提前出队
      const failAnswer: Record<string, string> = {};
      failAnswer['decision'] = 'allow';
      const failedOk: boolean = await store.submitFormReply(
        'form_01',
        failAnswer,
        async (_sid: string, _fid: string, _ans: Record<string, string>): Promise<void> => {
          throw new Error('局域网超时，请重试');
        }
      );
      expect(failedOk).assertFalse();
      expect(store.totalCount).assertEqual(2);
      expect(store.submittingId).assertEqual('');
      expect(store.items[0].inlineError).assertEqual('局域网超时，请重试');

      // 原地重试成功才出队
      const retryOk: boolean = await store.submitFormReply(
        'form_01',
        failAnswer,
        async (_sid: string, _fid: string, _ans: Record<string, string>): Promise<void> => {
          return;
        }
      );
      expect(retryOk).assertTrue();
      expect(store.totalCount).assertEqual(1);
      expect(store.getPageIndicatorText()).assertEqual('1 / 1');
      expect(store.getCurrentItem()?.id).assertEqual('perm_02');

      // 模拟电脑端已审批触发 permission.replied 自动消除
      const removed: boolean = store.removeById('perm_02');
      expect(removed).assertTrue();
      expect(store.totalCount).assertEqual(0);
      expect(store.getCurrentItem() === undefined).assertTrue();

      // 验证高风险工具判定覆盖 shell / bash / external_directory
      expect(PermissionQueueStore.isHighRiskTool('shell')).assertTrue();
      expect(PermissionQueueStore.isHighRiskTool('bash')).assertTrue();
      expect(PermissionQueueStore.isHighRiskTool('external_directory')).assertTrue();
      expect(PermissionQueueStore.isHighRiskTool('read')).assertFalse();
    });

    it('app_session_host_orchestrates_v2_reconcile_optimistic_inbox_dedup_and_causal_flush', 0, async () => {
      const host: AppSessionHost = new AppSessionHost();
      const client: LanOpenCodeClient = new LanOpenCodeClient({
        baseUrl: 'http://192.168.1.30:4096',
        restRequestOverride: async (method: string, path: string, _body?: Object): Promise<RestRawResponse> => {
          if (method === 'GET' && path === '/session') {
            return {
              statusCode: 200,
              contentType: 'application/json',
              bodyText: '{"data":[{"id":"ses_a","title":"会话 A","time":{"created":100,"updated":300,"busy":300,"idle":100}}]}',
              rttMs: 4
            };
          }
          if (method === 'GET' && path === '/session/status') {
            return { statusCode: 400, contentType: 'application/json', bodyText: '{"error":"deprecated"}', rttMs: 2 };
          }
          if (method === 'GET' && path === '/permission') {
            return { statusCode: 404, contentType: 'application/json', bodyText: '{"error":"deprecated"}', rttMs: 2 };
          }
          if (method === 'GET' && path === '/session/ses_a/message') {
            return {
              statusCode: 200,
              contentType: 'application/json',
              bodyText: '{"data":[{"id":"idle_0","type":"idle","outcome":"succeeded","time":{"created":200}},{"id":"u_0","type":"user","text":"历史提问","time":{"created":100}}],"cursor":{"previous":null,"next":null}}',
              rttMs: 5
            };
          }
          if (method === 'POST' && path === '/session/ses_a/prompt') {
            return { statusCode: 200, contentType: 'application/json', bodyText: '{}', rttMs: 4 };
          }
          if (method === 'POST' && path === '/session/ses_a/interrupt?resume=true') {
            return { statusCode: 200, contentType: 'application/json', bodyText: 'true', rttMs: 4 };
          }
          return { statusCode: 200, contentType: 'application/json', bodyText: '{}', rttMs: 3 };
        }
      });

      host.attachClientForTesting(client);

      // 1. 打开会话并水合历史（无视 /session/status 400 与 /permission 404）
      const opened: boolean = await host.openSession('ses_a', '会话 A');
      expect(opened).assertTrue();
      expect(host.markdownEngine.blocks.length).assertEqual(1);
      expect(host.markdownEngine.blocks[0].rawText).assertEqual('历史提问');
      expect(host.getSessionRunState('ses_a')).assertEqual('idle');

      // 2. 乐观发送消息 + session.inbox.enqueued 按 inboxID 幂等去重（不重复生成气泡）
      const sent: boolean = await host.sendPrompt('新指令', { messageID: 'msg_opt_1' });
      expect(sent).assertTrue();
      expect(host.markdownEngine.blocks.length).assertEqual(2);
      expect(host.markdownEngine.blocks[1].deliveryState).assertEqual('optimistic');

      host.handleSseEvent({
        kind: 'session.inbox.enqueued',
        rawType: 'session.inbox.enqueued',
        sessionId: 'ses_a',
        inboxId: 'msg_opt_1',
        inboxText: '新指令'
      });
      expect(host.markdownEngine.blocks.length).assertEqual(2);
      expect(host.markdownEngine.blocks[1].deliveryState).assertEqual('confirmed');

      // 3. 流式正文进入 33ms 缓冲后立即收到工具事件与表单事件：强制 flushNow() 保持“文本先于工具卡”
      host.handleSseEvent({
        kind: 'session.text.started',
        rawType: 'session.text.started',
        sessionId: 'ses_a',
        messageId: 'asst_live',
        partOrdinal: 0,
        partId: 'asst_live:text:0'
      });
      host.handleSseEvent({
        kind: 'session.text.delta',
        rawType: 'session.text.delta',
        sessionId: 'ses_a',
        messageId: 'asst_live',
        partOrdinal: 0,
        partId: 'asst_live:text:0',
        deltaText: '马上执行构建命令。'
      });
      const toolInput: Record<string, Object> = {};
      toolInput['command'] = 'hvigorw test';
      host.handleSseEvent({
        kind: 'session.tool.updated',
        rawType: 'session.tool.input.started',
        sessionId: 'ses_a',
        messageId: 'asst_live',
        toolCallId: 'tool_live_1',
        toolName: 'shell',
        toolLifecyclePhase: 'input_started',
        part: {
          id: 'tool_live_1',
          sessionID: 'ses_a',
          messageID: 'asst_live',
          type: 'tool',
          tool: 'shell',
          callID: 'tool_live_1',
          state: { status: 'running', input: toolInput }
        }
      });
      const liveFormMeta: Record<string, Object> = {};
      liveFormMeta['tool'] = 'shell';
      host.handleSseEvent({
        kind: 'form.created',
        rawType: 'form.created',
        sessionId: 'ses_a',
        formId: 'form_live_1',
        formRequest: {
          id: 'form_live_1',
          sessionID: 'ses_a',
          title: '确认执行',
          metadata: liveFormMeta,
          fields: []
        }
      });

      expect(host.markdownEngine.blocks.length).assertEqual(4);
      expect(host.markdownEngine.blocks[2].blockType).assertEqual('PARAGRAPH');
      expect(host.markdownEngine.blocks[2].rawText).assertEqual('马上执行构建命令。');
      expect(host.markdownEngine.blocks[3].blockType).assertEqual('TOOL_CARD');
      expect(host.markdownEngine.blocks[3].toolSummary).assertEqual('hvigorw test');
      expect(host.permissionQueue.totalCount).assertEqual(1);
      expect(host.pendingPermissionCount).assertEqual(1);

      // 4. 对账刷新（400/404 静默跳过，且不清除当前活跃的 v2 form 项）
      await host.refreshSessions();
      expect(host.sessions.length).assertEqual(1);
      expect(host.permissionQueue.totalCount).assertEqual(1);

      // 5. 停止生成
      const stopped: boolean = await host.stopActiveSession();
      expect(stopped).assertTrue();
      expect(host.stoppingSession).assertFalse();
      expect(host.getSessionRunState('ses_a')).assertEqual('idle');

      host.dispose();
    });

    it('markdown_engine_bumps_anchor_bottom_tick_on_hydrate_and_optimistic_send_only', 0, () => {
      const engine: IncrementalMarkdownEngine = new IncrementalMarkdownEngine();
      expect(engine.anchorBottomTick).assertEqual(0);

      // 1. 打开历史会话水合完成：触发 anchorBottomTick，驱动列表首帧停留在底部
      engine.hydrateFromMessages([
        {
          info: { id: 'msg_u1', sessionID: 'ses_1', role: 'user', time: { created: 1000 } },
          parts: [{ id: 'p_u1', sessionID: 'ses_1', messageID: 'msg_u1', type: 'text', text: '历史问题' }]
        },
        {
          info: { id: 'msg_a1', sessionID: 'ses_1', role: 'assistant', time: { created: 2000 } },
          parts: [{ id: 'p_a1', sessionID: 'ses_1', messageID: 'msg_a1', type: 'text', text: '历史回复' }]
        }
      ]);
      expect(engine.blocks.length).assertEqual(2);
      expect(engine.anchorBottomTick).assertEqual(1);

      // 2. 流式回复增量与远端消息合入：仅递增 streamTick，不强行触发 anchorBottomTick（尊重用户上滑阅读历史）
      engine.appendTextDelta('msg_a2', 0, '正在流式回复...');
      engine.endText('msg_a2', 0);
      engine.reconcileInboxUserMessage('remote_msg_1', '电脑端发来的消息');
      expect(engine.anchorBottomTick).assertEqual(1);

      // 3. 本端用户主动发送乐观消息：递增 anchorBottomTick，立即回到最底部
      engine.appendUserMessage('local_msg_1', '手机端刚发的新问题', 'local_msg_1', 'optimistic');
      expect(engine.anchorBottomTick).assertEqual(2);
    });

    it('marks_interrupted_reasoning_and_turn_on_history_hydrate_and_realtime_abort', 0, () => {
      const historyJson: string = '{' +
        '"data":[' +
          '{"id":"idle_int","type":"idle","outcome":"interrupted","time":{"created":3000}},' +
          '{"id":"asst_int","sessionID":"ses_int","type":"assistant","time":{"created":2000},"content":[' +
            '{"type":"reasoning","ordinal":0,"text":"正在规划 1500 字 Rust 异步教程结构..."}' +
          ']},' +
          '{"id":"user_int","sessionID":"ses_int","type":"user","time":{"created":1000},"text":"写一篇 Rust 异步编程教程"}' +
        ']' +
      '}';

      const parsed = LanOpenCodeClient.parseSessionMessagesJson(historyJson, 'ses_int');
      expect(parsed.messages.length).assertEqual(2);
      expect(parsed.messages[1].info.interrupted).assertTrue();

      const engine: IncrementalMarkdownEngine = new IncrementalMarkdownEngine();
      engine.hydrateFromMessages(parsed.messages);
      expect(engine.blocks.length).assertEqual(3);
      expect(engine.blocks[1].blockType).assertEqual('REASONING_BLOCK');
      expect(engine.blocks[1].interrupted).assertTrue();
      expect(engine.blocks[2].blockType).assertEqual('TURN_INTERRUPTED');

      // 实时思考途中被中断（幂等：重复触发不会插入两条中断提示）
      engine.reset();
      engine.appendReasoningDelta('asst_live_2', 0, '分析系统目录权限...');
      engine.finalizeAllOpenStreams(true);
      engine.finalizeAllOpenStreams(true);
      expect(engine.blocks.length).assertEqual(2);
      expect(engine.blocks[0].blockType).assertEqual('REASONING_BLOCK');
      expect(engine.blocks[0].interrupted).assertTrue();
      expect(engine.blocks[0].streaming).assertFalse();
      expect(engine.blocks[1].blockType).assertEqual('TURN_INTERRUPTED');
    });

    it('app_session_host_loads_models_switches_truthfully_preserves_on_error_and_syncs_sse_model_selected', 0, async () => {
      const host: AppSessionHost = new AppSessionHost();
      let failModelSwitch: boolean = false;
      let lastModelPostBody: string = '';

      const client: LanOpenCodeClient = new LanOpenCodeClient({
        baseUrl: 'http://192.168.1.30:4096',
        restRequestOverride: async (method: string, path: string, body?: Object): Promise<RestRawResponse> => {
          if (method === 'GET' && path === '/session/ses_m/message') {
            return {
              statusCode: 200,
              contentType: 'application/json',
              bodyText: '{"data":[{"id":"u_1","type":"user","text":"检查构建","time":{"created":100}}]}',
              rttMs: 3
            };
          }
          if (method === 'GET' && path.indexOf('/model') === 0) {
            return {
              statusCode: 200,
              contentType: 'application/json',
              bodyText: '{"data":[' +
                '{"id":"claude-sonnet-4","modelID":"claude-sonnet-4","providerID":"anthropic","name":"Claude Sonnet 4","enabled":true,"status":"active","limit":{"context":200000},"variants":["low","high"]},' +
                '{"id":"disabled-x","modelID":"disabled-x","providerID":"anthropic","name":"Hidden Model","enabled":false},' +
                '{"id":"gemini-2.5-pro","modelID":"gemini-2.5-pro","providerID":"google","name":"Gemini 2.5 Pro","enabled":true,"status":"beta","limit":{"context":1000000},"variants":["low","high","max"]}' +
              ']}',
              rttMs: 4
            };
          }
          if (method === 'POST' && path === '/session/ses_m/model') {
            lastModelPostBody = body !== undefined ? JSON.stringify(body) : '';
            if (failModelSwitch) {
              return {
                statusCode: 503,
                contentType: 'application/json',
                bodyText: '{"error":"upstream error"}',
                rttMs: 4
              };
            }
            return {
              statusCode: 200,
              contentType: 'application/json',
              bodyText: '{}',
              rttMs: 4
            };
          }
          return { statusCode: 200, contentType: 'application/json', bodyText: '{}', rttMs: 2 };
        }
      });

      host.attachClientForTesting(client);

      // 1. 打开会话并加载可用模型列表（enabled: false 自动过滤）
      const opened: boolean = await host.openSession('ses_m', '模型切换测试', '/repo/app');
      expect(opened).assertTrue();
      const models: ModelInfoDto[] = await host.loadAvailableModels();
      expect(models.length).assertEqual(2);
      expect(host.resolveActiveModelDisplayLabel()).assertEqual('选择模型');

      // 2. 切换至 Claude Sonnet 4：服务端确认成功后才更新已选模型
      const switchedFirst: boolean = await host.selectActiveSessionModel(models[0]);
      expect(switchedFirst).assertTrue();
      expect(lastModelPostBody).assertEqual('{"model":{"id":"claude-sonnet-4","providerID":"anthropic"}}');
      expect(host.activeSessionModelId).assertEqual('claude-sonnet-4');
      expect(host.activeSessionModelProviderId).assertEqual('anthropic');
      expect(host.activeSessionModelName).assertEqual('Claude Sonnet 4');
      expect(host.resolveActiveModelDisplayLabel()).assertEqual('Claude Sonnet 4');
      expect(host.isModelSelected(models[0])).assertTrue();
      expect(host.isModelSelected(models[1])).assertFalse();
      expect(host.switchingModel).assertFalse();

      // 3. 切换失败时严格保留原已选模型，并在面板内保留真实错误（严禁伪成功）
      failModelSwitch = true;
      const switchedFail: boolean = await host.selectActiveSessionModel(models[1]);
      expect(switchedFail).assertFalse();
      expect(host.activeSessionModelId).assertEqual('claude-sonnet-4');
      expect(host.activeSessionModelName).assertEqual('Claude Sonnet 4');
      expect(host.isModelSelected(models[0])).assertTrue();
      expect(host.isModelSelected(models[1])).assertFalse();
      expect(host.modelSwitchError.length > 0).assertTrue();
      expect(host.switchingModel).assertFalse();

      // 4. 模拟电脑端网页/TUI 切换模型推送 SSE session.model.selected（仅带 id + providerID 也能自动解析目录友好名）
      host.handleSseEvent({
        kind: 'session.model.selected',
        rawType: 'session.model.selected',
        sessionId: 'ses_m',
        modelId: 'gemini-2.5-pro',
        providerId: 'google'
      });
      expect(host.activeSessionModelId).assertEqual('gemini-2.5-pro');
      expect(host.activeSessionModelProviderId).assertEqual('google');
      expect(host.activeSessionModelName).assertEqual('Gemini 2.5 Pro');
      expect(host.resolveActiveModelDisplayLabel()).assertEqual('Gemini 2.5 Pro');
      expect(host.isModelSelected(models[1])).assertTrue();
      expect(host.modelSwitchError).assertEqual('');

      // 5. 校验上下文长度格式化与提供商分组工具函数
      expect(formatModelContextLimit(200000)).assertEqual('200K');
      expect(formatModelContextLimit(131072)).assertEqual('128K');
      expect(formatModelContextLimit(1000000)).assertEqual('1M');
      expect(formatModelContextLimit(1048576)).assertEqual('1M');
      const groups: ModelProviderGroup[] = groupModelsByProvider(models);
      expect(groups.length).assertEqual(2);
      expect(groups[0].providerId).assertEqual('anthropic');
      expect(groups[1].providerId).assertEqual('google');

      host.dispose();
    });
  });
}
