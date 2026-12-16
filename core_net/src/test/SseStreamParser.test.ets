import { describe, it, expect } from '@ohos/hypium';
import { util } from '@kit.ArkTS';
import { NormalizedSseEvent, RawSseFrame } from 'core_model';
import { SseStreamParser } from '../main/ets/sse/SseStreamParser';
import { LanOpenCodeClient } from '../main/ets/client/LanOpenCodeClient';

function encodeUtf8Bytes(text: string): Uint8Array {
  const encoder: util.TextEncoder = util.TextEncoder.create('utf-8');
  if (text.length === 0) {
    return new Uint8Array(0);
  }
  return encoder.encodeInto(text);
}

export default function sseStreamParserTest(): void {
  describe('SseStreamParserTest', () => {
    it('decodes_multibyte_chinese_and_emoji_split_byte_by_byte_without_mojibake', 0, () => {
      const parser: SseStreamParser = new SseStreamParser();
      const payloadJson: string = '{"type":"message.part.delta","properties":{"delta":"你好，鸿蒙 NEXT 🚀👨‍💻 流式测试！"}}';
      const rawWire: string = `id: evt-utf8-1\nevent: message\ndata: ${payloadJson}\n\n`;
      const fullBytes: Uint8Array = encodeUtf8Bytes(rawWire);

      // 按 1 字节 -> 2 字节交替切碎所有多字节中文（3B）与 Emoji（4B）边界
      const collected: RawSseFrame[] = [];
      let offset: number = 0;
      let step: number = 1;
      while (offset < fullBytes.byteLength) {
        const end: number = Math.min(fullBytes.byteLength, offset + step);
        const slice: Uint8Array = fullBytes.slice(offset, end);
        const emitted: RawSseFrame[] = parser.pushChunk(slice);
        for (let i: number = 0; i < emitted.length; i++) {
          collected.push(emitted[i]);
        }
        offset = end;
        step = step === 1 ? 2 : 1;
      }

      expect(collected.length).assertEqual(1);
      expect(collected[0].id).assertEqual('evt-utf8-1');
      expect(collected[0].event).assertEqual('message');
      expect(collected[0].data).assertEqual(payloadJson);
      expect(parser.getLastEventId()).assertEqual('evt-utf8-1');
    });

    it('handles_crlf_split_across_tcp_chunks_without_premature_frame_dispatch', 0, () => {
      const parser: SseStreamParser = new SseStreamParser();

      // 分片 1 在 \r 处断开，分片 2 以配对的 \n 开头并继续下一行 data，分片 3/4 再次拆分闭合空行 \r\n
      const f1: RawSseFrame[] = parser.pushChunk(encodeUtf8Bytes('event: custom\r'));
      expect(f1.length).assertEqual(0);

      const f2: RawSseFrame[] = parser.pushChunk(encodeUtf8Bytes('\ndata: first line\r'));
      expect(f2.length).assertEqual(0);

      const f3: RawSseFrame[] = parser.pushChunk(encodeUtf8Bytes('\ndata:  second indented\r'));
      expect(f3.length).assertEqual(0);

      // 此处仅完成了第二行 data 自身的 \r\n，尚未出现空行，绝不能提前闭合
      const f4: RawSseFrame[] = parser.pushChunk(encodeUtf8Bytes('\n\r'));
      expect(f4.length).assertEqual(1);
      expect(f4[0].event).assertEqual('custom');
      expect(f4[0].data).assertEqual('first line\n second indented');

      // 吞掉前一个 \r 配对的尾随 \n，不应误发空帧
      const f5: RawSseFrame[] = parser.pushChunk(encodeUtf8Bytes('\n'));
      expect(f5.length).assertEqual(0);
    });

    it('parses_heartbeat_comments_multiline_data_persistent_id_and_retry', 0, () => {
      const parser: SseStreamParser = new SseStreamParser();
      const streamText: string =
        ': server keepalive 1\n' +
        '\n' +
        'id: 101\n' +
        'retry: 4500\n' +
        'data: alpha\n' +
        'data: beta\n' +
        '\n' +
        ': server keepalive 2\n' +
        'data: second-event-inherits-id\n' +
        '\n';

      const frames: RawSseFrame[] = parser.pushChunk(encodeUtf8Bytes(streamText));
      expect(parser.getCommentCount()).assertEqual(2);
      expect(parser.getRetryMs()).assertEqual(4500);
      expect(frames.length).assertEqual(2);

      expect(frames[0].id).assertEqual('101');
      expect(frames[0].retryMs).assertEqual(4500);
      expect(frames[0].data).assertEqual('alpha\nbeta');

      // SSE 规范：未重新下发 id: 时继承上一次 Last-Event-ID
      expect(frames[1].id).assertEqual('101');
      expect(frames[1].data).assertEqual('second-event-inherits-id');
    });

    it('normalizes_event_and_global_event_envelopes_with_dual_delta_deduplication', 0, () => {
      const client: LanOpenCodeClient = new LanOpenCodeClient({
        baseUrl: 'http://192.168.1.20:4096'
      });

      // 1. 主通道 /event message.part.delta
      const deltaEvents1: NormalizedSseEvent[] = client.normalizeSseFrame({
        event: 'message',
        data: '{"type":"message.part.delta","properties":{"sessionID":"s1","messageID":"m1","partID":"p1","field":"text","delta":"Hello "}}'
      });
      expect(deltaEvents1.length).assertEqual(1);
      expect(deltaEvents1[0].kind).assertEqual('message.text.delta');
      expect(deltaEvents1[0].deltaText).assertEqual('Hello ');
      expect(deltaEvents1[0].deltaSource).assertEqual('delta');

      // 2. /global/event 包裹下的 message.part.updated（含已覆盖前 6 字符 + 新增 5 字符尾部补齐）
      const updatedEvents: NormalizedSseEvent[] = client.normalizeSseFrame({
        event: 'message',
        data: '{"directory":"/workspace/app","payload":{"type":"message.part.updated","properties":{"part":{"id":"p1","sessionID":"s1","messageID":"m1","type":"text","text":"Hello World"}}}}'
      });
      expect(updatedEvents.length).assertEqual(2);
      expect(updatedEvents[0].kind).assertEqual('message.text.delta');
      expect(updatedEvents[0].deltaText).assertEqual('World');
      expect(updatedEvents[0].deltaSource).assertEqual('updated_diff');
      expect(updatedEvents[0].directory).assertEqual('/workspace/app');
      expect(updatedEvents[1].kind).assertEqual('message.part.updated');

      // 3. 重复等长 message.part.updated 不再产生重复文本增量
      const duplicateUpdate: NormalizedSseEvent[] = client.normalizeSseFrame({
        event: 'message',
        data: '{"type":"message.part.updated","properties":{"part":{"id":"p1","sessionID":"s1","messageID":"m1","type":"text","text":"Hello World"}}}'
      });
      expect(duplicateUpdate.length).assertEqual(1);
      expect(duplicateUpdate[0].kind).assertEqual('message.part.updated');

      // 4. permission.replied 归一化
      const repliedEvents: NormalizedSseEvent[] = client.normalizeSseFrame({
        event: 'message',
        data: '{"type":"permission.replied","properties":{"sessionID":"s1","requestID":"perm-9","reply":"once"}}'
      });
      expect(repliedEvents.length).assertEqual(1);
      expect(repliedEvents[0].kind).assertEqual('permission.replied');
      expect(repliedEvents[0].permissionRequestId).assertEqual('perm-9');
      expect(repliedEvents[0].permissionReply).assertEqual('once');

      client.dispose();
    });
  });
}
