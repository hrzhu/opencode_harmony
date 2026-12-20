import { describe, it, expect } from '@ohos/hypium';
import {
  ModelInfoDto,
  NormalizedSseEvent,
  PermissionRequestDto,
  SessionDto,
  SessionMessagesResultDto,
  SessionStatusDto
} from 'core_model';
import { LanOpenCodeClient } from '../main/ets/client/LanOpenCodeClient';
import { OpenCodeHttpError, RestRawResponse } from '../main/ets/client/RcpRestClient';

interface RecordedRestCall {
  method: string;
  path: string;
  bodyText: string;
}

export default function openCodeV2ProtocolTest(): void {
  describe('OpenCodeV2ProtocolTest', () => {
    it('parses_v2_paginated_desc_history_filters_empty_reasoning_maps_tools_and_idle', 0, () => {
      const historyJson: string = '{' +
        '"data":[' +
          '{"id":"idle_1","type":"idle","outcome":"succeeded","time":{"created":4000}},' +
          '{' +
            '"id":"asst_1","sessionID":"ses_v2_1","type":"assistant","time":{"created":3000,"completed":3500},' +
            '"content":[' +
              '{"type":"reasoning","text":"   \\n\\t  "},' +
              '{"type":"reasoning","text":"先检查配置文件再执行命令"},' +
              '{' +
                '"type":"tool","id":"call_shell_1","name":"shell",' +
                '"state":{' +
                  '"status":"completed",' +
                  '"input":{"command":"git status --short"},' +
                  '"content":[' +
                    '{"type":"text","text":"M entry/src/main/ets/app/AppSessionHost.ets"},' +
                    '{"type":"text","text":"A core_net/src/test/OpenCodeV2Protocol.test.ets"}' +
                  '],' +
                  '"metadata":{' +
                    '"exit":0,' +
                    '"truncated":false,' +
                    '"files":[{"path":"entry/src/main/ets/app/AppSessionHost.ets","patch":"@@ -1,2 +1,3 @@","additions":12,"deletions":2}]' +
                  '}' +
                '}' +
              '},' +
              '{"type":"text","text":"已完成检查，共发现 2 处改动。"}' +
            ']' +
          '},' +
          '{"id":"user_2","sessionID":"ses_v2_1","type":"user","metadata":{"displayText":"查看当前仓库改动"},"time":{"created":2000}},' +
          '{"id":"user_1","sessionID":"ses_v2_1","type":"user","text":"你好 OpenCode v2","time":{"created":1000}}' +
        '],' +
        '"cursor":{"previous":null,"next":"cursor_prev_page"}' +
      '}';

      const parsed: SessionMessagesResultDto = LanOpenCodeClient.parseSessionMessagesJson(historyJson, 'ses_v2_1');

      // idle 不生成对话消息块，但同步 endedWithIdle 与 outcome
      expect(parsed.endedWithIdle).assertTrue();
      expect(parsed.latestIdleOutcome).assertEqual('succeeded');
      expect(parsed.cursor?.next).assertEqual('cursor_prev_page');

      // 按 time.created 升序排列：user_1 -> user_2 -> asst_1
      expect(parsed.messages.length).assertEqual(3);
      expect(parsed.messages[0].info.id).assertEqual('user_1');
      expect(parsed.messages[0].info.role).assertEqual('user');
      expect(parsed.messages[0].parts[0].text).assertEqual('你好 OpenCode v2');

      expect(parsed.messages[1].info.id).assertEqual('user_2');
      expect(parsed.messages[1].parts[0].text).assertEqual('查看当前仓库改动');

      // 助手消息：空思考被跳过，剩余 3 个分片（reasoning / tool / text）
      const asstParts = parsed.messages[2].parts;
      expect(parsed.messages[2].info.id).assertEqual('asst_1');
      expect(asstParts.length).assertEqual(3);
      expect(asstParts[0].type).assertEqual('reasoning');
      expect(asstParts[0].text).assertEqual('先检查配置文件再执行命令');

      expect(asstParts[1].type).assertEqual('tool');
      expect(asstParts[1].tool).assertEqual('shell');
      expect(asstParts[1].callID).assertEqual('call_shell_1');
      expect(asstParts[1].state?.status).assertEqual('completed');
      expect(asstParts[1].state?.output).assertEqual(
        'M entry/src/main/ets/app/AppSessionHost.ets\nA core_net/src/test/OpenCodeV2Protocol.test.ets'
      );
      expect(asstParts[1].state?.exitCode).assertEqual(0);
      expect(asstParts[1].state?.truncated).assertFalse();
      expect(asstParts[1].state?.files?.length).assertEqual(1);
      expect(asstParts[1].state?.files?.[0].path).assertEqual('entry/src/main/ets/app/AppSessionHost.ets');
      expect(asstParts[1].state?.files?.[0].additions).assertEqual(12);
      expect(asstParts[1].state?.files?.[0].deletions).assertEqual(2);

      expect(asstParts[2].type).assertEqual('text');
      expect(asstParts[2].text).assertEqual('已完成检查，共发现 2 处改动。');
    });

    it('sends_v2_prompt_and_falls_back_to_prompt_async_only_on_404', 0, async () => {
      const callsV2: RecordedRestCall[] = [];
      const clientV2: LanOpenCodeClient = new LanOpenCodeClient({
        baseUrl: 'http://192.168.1.20:4096',
        restRequestOverride: async (method: string, path: string, body?: Object): Promise<RestRawResponse> => {
          callsV2.push({
            method: method,
            path: path,
            bodyText: body !== undefined ? JSON.stringify(body) : ''
          });
          return {
            statusCode: 200,
            contentType: 'application/json',
            bodyText: '{}',
            rttMs: 5
          };
        }
      });

      await clientV2.promptAsync('ses_1', '写一个单测', { messageID: 'msg_client_101' });
      expect(callsV2.length).assertEqual(1);
      expect(callsV2[0].method).assertEqual('POST');
      expect(callsV2[0].path).assertEqual('/session/ses_1/prompt');
      expect(callsV2[0].bodyText).assertContain('"text":"写一个单测"');
      expect(callsV2[0].bodyText).assertContain('"id":"msg_client_101"');
      clientV2.dispose();

      // 404 时平滑回退 /prompt_async
      const callsFallback: RecordedRestCall[] = [];
      const clientFallback: LanOpenCodeClient = new LanOpenCodeClient({
        baseUrl: 'http://192.168.1.20:4096',
        restRequestOverride: async (method: string, path: string, body?: Object): Promise<RestRawResponse> => {
          callsFallback.push({
            method: method,
            path: path,
            bodyText: body !== undefined ? JSON.stringify(body) : ''
          });
          if (path === '/session/ses_2/prompt') {
            return {
              statusCode: 404,
              contentType: 'application/json',
              bodyText: '{"error":"not found"}',
              rttMs: 4
            };
          }
          return {
            statusCode: 204,
            contentType: 'application/json',
            bodyText: '',
            rttMs: 6
          };
        }
      });

      await clientFallback.promptAsync('ses_2', '旧版回退测试', { messageID: 'msg_legacy_1' });
      expect(callsFallback.length).assertEqual(2);
      expect(callsFallback[0].path).assertEqual('/session/ses_2/prompt');
      expect(callsFallback[1].path).assertEqual('/session/ses_2/prompt_async');
      expect(callsFallback[1].bodyText).assertContain('"parts":[{"type":"text","text":"旧版回退测试"}]');
      clientFallback.dispose();

      // 非 404（如 500）不回退直接抛错
      const calls500: RecordedRestCall[] = [];
      const client500: LanOpenCodeClient = new LanOpenCodeClient({
        baseUrl: 'http://192.168.1.20:4096',
        restRequestOverride: async (method: string, path: string, body?: Object): Promise<RestRawResponse> => {
          calls500.push({
            method: method,
            path: path,
            bodyText: body !== undefined ? JSON.stringify(body) : ''
          });
          return {
            statusCode: 500,
            contentType: 'application/json',
            bodyText: '{"error":"internal"}',
            rttMs: 3
          };
        }
      });

      let threw500: boolean = false;
      try {
        await client500.promptAsync('ses_3', '不应回退');
      } catch (err) {
        threw500 = err instanceof OpenCodeHttpError && err.statusCode === 500;
      }
      expect(threw500).assertTrue();
      expect(calls500.length).assertEqual(1);
      client500.dispose();
    });

    it('interrupts_v2_session_with_resume_true_and_falls_back_to_abort_on_404', 0, async () => {
      const v2Calls: RecordedRestCall[] = [];
      const clientV2: LanOpenCodeClient = new LanOpenCodeClient({
        baseUrl: 'http://192.168.1.20:4096',
        restRequestOverride: async (method: string, path: string, body?: Object): Promise<RestRawResponse> => {
          v2Calls.push({
            method: method,
            path: path,
            bodyText: body !== undefined ? JSON.stringify(body) : ''
          });
          return {
            statusCode: 200,
            contentType: 'application/json',
            bodyText: 'true',
            rttMs: 5
          };
        }
      });

      const okV2: boolean = await clientV2.abortSession('ses_stop_1');
      expect(okV2).assertTrue();
      expect(v2Calls.length).assertEqual(1);
      expect(v2Calls[0].method).assertEqual('POST');
      expect(v2Calls[0].path).assertEqual('/session/ses_stop_1/interrupt?resume=true');
      expect(v2Calls[0].bodyText).assertEqual('{}');
      clientV2.dispose();

      // 404 平滑回退旧版 /abort
      const fallbackCalls: RecordedRestCall[] = [];
      const clientLegacy: LanOpenCodeClient = new LanOpenCodeClient({
        baseUrl: 'http://192.168.1.20:4096',
        restRequestOverride: async (method: string, path: string, body?: Object): Promise<RestRawResponse> => {
          fallbackCalls.push({
            method: method,
            path: path,
            bodyText: body !== undefined ? JSON.stringify(body) : ''
          });
          if (path.indexOf('/interrupt') >= 0) {
            return {
              statusCode: 404,
              contentType: 'application/json',
              bodyText: '',
              rttMs: 3
            };
          }
          return {
            statusCode: 200,
            contentType: 'application/json',
            bodyText: 'true',
            rttMs: 4
          };
        }
      });

      const okLegacy: boolean = await clientLegacy.abortSession('ses_stop_2');
      expect(okLegacy).assertTrue();
      expect(fallbackCalls.length).assertEqual(2);
      expect(fallbackCalls[0].path).assertEqual('/session/ses_stop_2/interrupt?resume=true');
      expect(fallbackCalls[1].path).assertEqual('/session/ses_stop_2/abort');
      clientLegacy.dispose();
    });

    it('replies_v2_form_and_silently_degrades_deprecated_status_and_permission_endpoints', 0, async () => {
      const recorded: RecordedRestCall[] = [];
      const client: LanOpenCodeClient = new LanOpenCodeClient({
        baseUrl: 'http://192.168.1.20:4096',
        restRequestOverride: async (method: string, path: string, body?: Object): Promise<RestRawResponse> => {
          recorded.push({
            method: method,
            path: path,
            bodyText: body !== undefined ? JSON.stringify(body) : ''
          });
          if (path === '/session/status') {
            return { statusCode: 400, contentType: 'application/json', bodyText: '{"error":"bad request"}', rttMs: 2 };
          }
          if (path === '/permission') {
            return { statusCode: 404, contentType: 'application/json', bodyText: '{"error":"not found"}', rttMs: 2 };
          }
          return { statusCode: 200, contentType: 'application/json', bodyText: '{}', rttMs: 3 };
        }
      });

      const statuses: Record<string, SessionStatusDto> = await client.getSessionStatuses();
      expect(Object.keys(statuses).length).assertEqual(0);

      const perms: PermissionRequestDto[] = await client.listPendingPermissions();
      expect(perms.length).assertEqual(0);

      const answer: Record<string, string> = {};
      answer['action'] = 'allow_once';
      await client.replyForm('ses_form_1', 'form_42', answer);
      expect(recorded.length).assertEqual(3);
      expect(recorded[2].method).assertEqual('POST');
      expect(recorded[2].path).assertEqual('/session/ses_form_1/form/form_42/reply');
      expect(recorded[2].bodyText).assertEqual('{"answer":{"action":"allow_once"}}');

      // 校验基于 time.busy / time.idle 推导会话运行态
      const busySession: SessionDto = {
        id: 's_busy',
        title: 'Busy',
        time: { created: 100, updated: 200, busy: 200, idle: 150 }
      };
      const idleSession: SessionDto = {
        id: 's_idle',
        title: 'Idle',
        time: { created: 100, updated: 250, busy: 200, idle: 250 }
      };
      expect(LanOpenCodeClient.deriveSessionRunState(busySession)).assertEqual('busy');
      expect(LanOpenCodeClient.deriveSessionRunState(idleSession)).assertEqual('idle');

      client.dispose();
    });

    it('normalizes_v2_sse_out_of_order_reasoning_ended_after_text_started_and_deltas_without_collision', 0, () => {
      const client: LanOpenCodeClient = new LanOpenCodeClient({
        baseUrl: 'http://192.168.1.20:4096'
      });

      const execStarted: NormalizedSseEvent[] = client.normalizeSseFrame({
        event: 'message',
        data: '{"id":"ev_1","created":1001,"type":"session.execution.started","location":{"directory":"/repo/harmony"},"data":{"sessionID":"ses_1"},"durable":{"aggregateID":"ses_1","seq":1,"version":2}}'
      });
      expect(execStarted.length).assertEqual(1);
      expect(execStarted[0].kind).assertEqual('session.status');
      expect(execStarted[0].sessionStatus?.type).assertEqual('busy');
      expect(execStarted[0].directory).assertEqual('/repo/harmony');

      const inboxEnqueued: NormalizedSseEvent[] = client.normalizeSseFrame({
        event: 'message',
        data: '{"id":"ev_2","type":"session.inbox.enqueued","data":{"inboxID":"msg_client_9","sessionID":"ses_1","item":{"id":"msg_client_9","payload":{"text":"帮我分析崩溃日志"}}}}'
      });
      expect(inboxEnqueued.length).assertEqual(1);
      expect(inboxEnqueued[0].kind).assertEqual('session.inbox.enqueued');
      expect(inboxEnqueued[0].inboxId).assertEqual('msg_client_9');
      expect(inboxEnqueued[0].inboxText).assertEqual('帮我分析崩溃日志');

      const rStart: NormalizedSseEvent[] = client.normalizeSseFrame({
        event: 'message',
        data: '{"id":"ev_3","type":"session.reasoning.started","data":{"sessionID":"ses_1","assistantMessageID":"asst_9"}}'
      });
      const rDelta: NormalizedSseEvent[] = client.normalizeSseFrame({
        event: 'message',
        data: '{"id":"ev_4","type":"session.reasoning.delta","data":{"sessionID":"ses_1","assistantMessageID":"asst_9","delta":"排查空指针"}}'
      });
      const tStart: NormalizedSseEvent[] = client.normalizeSseFrame({
        event: 'message',
        data: '{"id":"ev_5","type":"session.text.started","data":{"sessionID":"ses_1","assistantMessageID":"asst_9"}}'
      });
      const tDelta1: NormalizedSseEvent[] = client.normalizeSseFrame({
        event: 'message',
        data: '{"id":"ev_6","type":"session.text.delta","data":{"sessionID":"ses_1","assistantMessageID":"asst_9","delta":"问题原因："}}'
      });
      const tDelta2: NormalizedSseEvent[] = client.normalizeSseFrame({
        event: 'message',
        data: '{"id":"ev_7","type":"session.text.delta","data":{"sessionID":"ses_1","assistantMessageID":"asst_9","delta":"未判空。"}}'
      });
      // 关键场景：session.reasoning.ended 在 session.text.started 与多条 text.delta 之后才到达
      const rLateEnd: NormalizedSseEvent[] = client.normalizeSseFrame({
        event: 'message',
        data: '{"id":"ev_8","type":"session.reasoning.ended","data":{"sessionID":"ses_1","assistantMessageID":"asst_9","text":"排查空指针并定位行号"}}'
      });
      const tEnd: NormalizedSseEvent[] = client.normalizeSseFrame({
        event: 'message',
        data: '{"id":"ev_9","type":"session.text.ended","data":{"sessionID":"ses_1","assistantMessageID":"asst_9","text":"问题原因：未判空。"}}'
      });

      expect(rStart[0].partId).assertEqual('asst_9:reasoning:0');
      expect(rDelta[0].partId).assertEqual('asst_9:reasoning:0');
      expect(tStart[0].partId).assertEqual('asst_9:text:0');
      expect(tDelta1[0].partId).assertEqual('asst_9:text:0');
      expect(tDelta2[0].partId).assertEqual('asst_9:text:0');
      expect(rLateEnd[0].kind).assertEqual('session.reasoning.ended');
      expect(rLateEnd[0].partId).assertEqual('asst_9:reasoning:0');
      expect(rLateEnd[0].finalText).assertEqual('排查空指针并定位行号');
      expect(tEnd[0].partId).assertEqual('asst_9:text:0');

      const execDone: NormalizedSseEvent[] = client.normalizeSseFrame({
        event: 'message',
        data: '{"id":"ev_10","type":"session.execution.succeeded","data":{"sessionID":"ses_1","outcome":"succeeded"}}'
      });
      expect(execDone[0].kind).assertEqual('session.status');
      expect(execDone[0].sessionStatus?.type).assertEqual('idle');
      expect(execDone[0].executionOutcome).assertEqual('succeeded');

      client.dispose();
    });

    it('normalizes_v2_tool_lifecycle_forms_and_silently_ignores_background_events', 0, () => {
      const client: LanOpenCodeClient = new LanOpenCodeClient({
        baseUrl: 'http://192.168.1.20:4096'
      });

      // 工具全生命周期：input.started -> called -> progress -> success
      const tStarted: NormalizedSseEvent[] = client.normalizeSseFrame({
        event: 'message',
        data: '{"id":"t1","type":"session.tool.input.started","data":{"sessionID":"ses_1","assistantMessageID":"asst_2","id":"tool_77","name":"shell"}}'
      });
      expect(tStarted[0].kind).assertEqual('session.tool.updated');
      expect(tStarted[0].toolLifecyclePhase).assertEqual('input_started');
      expect(tStarted[0].part?.tool).assertEqual('shell');
      expect(tStarted[0].part?.state?.status).assertEqual('running');

      const tCalled: NormalizedSseEvent[] = client.normalizeSseFrame({
        event: 'message',
        data: '{"id":"t2","type":"session.tool.called","data":{"id":"tool_77","input":{"command":"hvigorw assembleHap"}}}'
      });
      expect(tCalled[0].toolLifecyclePhase).assertEqual('called');
      // 上下文自动回填 sessionId 与 toolName
      expect(tCalled[0].sessionId).assertEqual('ses_1');
      expect(tCalled[0].toolName).assertEqual('shell');
      expect(tCalled[0].part?.state?.input?.['command']).assertEqual('hvigorw assembleHap');

      const tSuccess: NormalizedSseEvent[] = client.normalizeSseFrame({
        event: 'message',
        data: '{"id":"t3","type":"session.tool.success","data":{"id":"tool_77","content":[{"type":"text","text":"BUILD SUCCESSFUL"}],"metadata":{"exit":0,"truncated":false}}}'
      });
      expect(tSuccess[0].toolLifecyclePhase).assertEqual('success');
      expect(tSuccess[0].part?.state?.status).assertEqual('completed');
      expect(tSuccess[0].part?.state?.output).assertEqual('BUILD SUCCESSFUL');
      expect(tSuccess[0].part?.state?.exitCode).assertEqual(0);

      // 交互表单 form.created 与 form.replied
      const fCreated: NormalizedSseEvent[] = client.normalizeSseFrame({
        event: 'message',
        data: '{"id":"f1","type":"form.created","data":{"form":{"id":"form_100","sessionID":"ses_1","title":"确认执行 Shell 命令","metadata":{"tool":"shell","command":"rm -rf build"},"fields":[{"key":"decision","label":"是否允许","options":[{"label":"仅本次允许","value":"once"},{"label":"拒绝","value":"reject"}]}]}}}'
      });
      expect(fCreated.length).assertEqual(1);
      expect(fCreated[0].kind).assertEqual('form.created');
      expect(fCreated[0].formId).assertEqual('form_100');
      expect(fCreated[0].formRequest?.fields.length).assertEqual(1);
      expect(fCreated[0].formRequest?.fields[0].options?.length).assertEqual(2);

      const fReplied: NormalizedSseEvent[] = client.normalizeSseFrame({
        event: 'message',
        data: '{"id":"f2","type":"form.replied","data":{"id":"form_100","sessionID":"ses_1","answer":{"decision":"once"}}}'
      });
      expect(fReplied.length).assertEqual(1);
      expect(fReplied[0].kind).assertEqual('form.replied');
      expect(fReplied[0].formId).assertEqual('form_100');
      expect(fReplied[0].formAnswer?.['decision']).assertEqual('once');

      // 静默忽略后台与元数据事件
      const silentTypes: string[] = [
        'project.updated',
        'shell.created',
        'shell.exited',
        'experimental.job.updated',
        'session.usage.updated',
        'session.viewed',
        'session.instructions.updated',
        'session.inbox.delivered',
        'session.step.first-token',
        'session.step.streamed',
        'session.tool.input.ended',
        'agent.updated',
        'skill.loaded',
        'model.updated',
        'provider.synced',
        'command.registered',
        'artifact.created',
        'plugin.ready',
        'websearch.config',
        'reference.indexed',
        'models-dev.synced'
      ];
      for (let i: number = 0; i < silentTypes.length; i++) {
        const res: NormalizedSseEvent[] = client.normalizeSseFrame({
          event: 'message',
          data: `{"id":"s_${i}","type":"${silentTypes[i]}","data":{"sessionID":"ses_1"}}`
        });
        expect(res.length).assertEqual(0);
      }

      // 真正未知的新事件类型返回 raw.unknown
      const unknownRes: NormalizedSseEvent[] = client.normalizeSseFrame({
        event: 'message',
        data: '{"id":"u1","type":"future.experimental.event","data":{"foo":1,"bar":2}}'
      });
      expect(unknownRes.length).assertEqual(1);
      expect(unknownRes[0].kind).assertEqual('raw.unknown');

      client.dispose();
    });

    it('parses_v2_model_list_filters_disabled_maps_limits_and_variants_and_builds_directory_query', 0, async () => {
      const recordedPaths: string[] = [];
      const modelPayload: string = '{' +
        '"data":[' +
          '{' +
            '"id":"claude-sonnet-4",' +
            '"modelID":"claude-sonnet-4",' +
            '"providerID":"anthropic",' +
            '"name":"Claude Sonnet 4",' +
            '"enabled":true,' +
            '"status":"active",' +
            '"limit":{"context":200000,"output":16384},' +
            '"variants":["low","high","max"]' +
          '},' +
          '{' +
            '"id":"legacy-disabled",' +
            '"modelID":"legacy-disabled",' +
            '"providerID":"anthropic",' +
            '"name":"Disabled Model",' +
            '"enabled":false,' +
            '"status":"active"' +
          '},' +
          '{' +
            '"id":"gemini-2.5-pro",' +
            '"providerID":"google",' +
            '"name":"Gemini 2.5 Pro",' +
            '"status":"beta",' +
            '"limit":{"context":1000000},' +
            '"variants":{"low":{"thinkingBudget":1024},"high":{"thinkingBudget":8192}}' +
          '}' +
        ']' +
      '}';

      const client: LanOpenCodeClient = new LanOpenCodeClient({
        baseUrl: 'http://192.168.1.20:4096',
        restRequestOverride: async (_method: string, path: string, _body?: Object): Promise<RestRawResponse> => {
          recordedPaths.push(path);
          return {
            statusCode: 200,
            contentType: 'application/json',
            bodyText: modelPayload,
            rttMs: 5
          };
        }
      });

      // 1. 传入 workspaceDirectory 时携带 location[directory] 查询参数
      const withDirModels: ModelInfoDto[] = await client.listModels('/repo/opencode harmony');
      expect(recordedPaths.length).assertEqual(1);
      expect(recordedPaths[0]).assertEqual('/model?location[directory]=%2Frepo%2Fopencode%20harmony');

      // enabled: false 被过滤，仅保留 2 个可用模型
      expect(withDirModels.length).assertEqual(2);
      expect(withDirModels[0].id).assertEqual('claude-sonnet-4');
      expect(withDirModels[0].modelID).assertEqual('claude-sonnet-4');
      expect(withDirModels[0].providerID).assertEqual('anthropic');
      expect(withDirModels[0].name).assertEqual('Claude Sonnet 4');
      expect(withDirModels[0].enabled).assertTrue();
      expect(withDirModels[0].status).assertEqual('active');
      expect(withDirModels[0].limit?.context).assertEqual(200000);
      expect(withDirModels[0].variants?.length).assertEqual(3);
      expect(withDirModels[0].variants?.[2]).assertEqual('max');

      expect(withDirModels[1].id).assertEqual('gemini-2.5-pro');
      expect(withDirModels[1].modelID).assertEqual('gemini-2.5-pro');
      expect(withDirModels[1].providerID).assertEqual('google');
      expect(withDirModels[1].status).assertEqual('beta');
      expect(withDirModels[1].limit?.context).assertEqual(1000000);
      expect(withDirModels[1].variants?.length).assertEqual(2);
      expect(withDirModels[1].variants?.[0]).assertEqual('low');
      expect(withDirModels[1].variants?.[1]).assertEqual('high');

      // 2. 无 workspaceDirectory 且客户端未绑定默认目录时不强传 query 参数
      const noDirModels: ModelInfoDto[] = await client.listModels();
      expect(noDirModels.length).assertEqual(2);
      expect(recordedPaths[1]).assertEqual('/model');

      client.dispose();
    });

    it('selects_session_model_with_exact_payload_and_normalizes_sse_session_model_selected', 0, async () => {
      const recordedCalls: RecordedRestCall[] = [];
      let failNext: boolean = false;
      const client: LanOpenCodeClient = new LanOpenCodeClient({
        baseUrl: 'http://192.168.1.20:4096',
        restRequestOverride: async (method: string, path: string, body?: Object): Promise<RestRawResponse> => {
          recordedCalls.push({
            method: method,
            path: path,
            bodyText: body !== undefined ? JSON.stringify(body) : ''
          });
          if (failNext) {
            return {
              statusCode: 500,
              contentType: 'application/json',
              bodyText: '{"error":"provider unavailable"}',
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
      });

      await client.selectSessionModel('ses_model_1', 'claude-sonnet-4', 'anthropic');
      expect(recordedCalls.length).assertEqual(1);
      expect(recordedCalls[0].method).assertEqual('POST');
      expect(recordedCalls[0].path).assertEqual('/session/ses_model_1/model');
      expect(recordedCalls[0].bodyText).assertEqual('{"model":{"id":"claude-sonnet-4","providerID":"anthropic"}}');

      // 服务端失败时向上抛错，不伪成功
      failNext = true;
      let threwOnFail: boolean = false;
      try {
        await client.selectSessionModel('ses_model_1', 'bad-model', 'openai');
      } catch (err) {
        threwOnFail = err instanceof OpenCodeHttpError && err.statusCode === 500;
      }
      expect(threwOnFail).assertTrue();

      // SSE session.model.selected 归一化：完整 model 对象
      const evFull: NormalizedSseEvent[] = client.normalizeSseFrame({
        event: 'message',
        data: '{"id":"m_ev_1","type":"session.model.selected","data":{"sessionID":"ses_model_1","model":{"id":"claude-sonnet-4","modelID":"claude-sonnet-4","providerID":"anthropic","name":"Claude Sonnet 4"}}}'
      });
      expect(evFull.length).assertEqual(1);
      expect(evFull[0].kind).assertEqual('session.model.selected');
      expect(evFull[0].sessionId).assertEqual('ses_model_1');
      expect(evFull[0].modelId).assertEqual('claude-sonnet-4');
      expect(evFull[0].providerId).assertEqual('anthropic');
      expect(evFull[0].modelName).assertEqual('Claude Sonnet 4');

      // SSE session.model.selected 归一化：精简对象 { id, providerID }
      const evMinimal: NormalizedSseEvent[] = client.normalizeSseFrame({
        event: 'message',
        data: '{"id":"m_ev_2","type":"session.model.selected","data":{"sessionID":"ses_model_1","model":{"id":"gpt-5","providerID":"openai"}}}'
      });
      expect(evMinimal.length).assertEqual(1);
      expect(evMinimal[0].kind).assertEqual('session.model.selected');
      expect(evMinimal[0].modelId).assertEqual('gpt-5');
      expect(evMinimal[0].providerId).assertEqual('openai');

      // SSE session.model.selected 归一化：扁平字段 { providerID, modelID }
      const evFlat: NormalizedSseEvent[] = client.normalizeSseFrame({
        event: 'message',
        data: '{"id":"m_ev_3","type":"session.model.selected","data":{"sessionID":"ses_model_1","providerID":"google","modelID":"gemini-2.5-pro"}}'
      });
      expect(evFlat.length).assertEqual(1);
      expect(evFlat[0].kind).assertEqual('session.model.selected');
      expect(evFlat[0].modelId).assertEqual('gemini-2.5-pro');
      expect(evFlat[0].providerId).assertEqual('google');

      client.dispose();
    });
  });
}
