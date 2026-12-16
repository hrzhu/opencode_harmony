import { util } from '@kit.ArkTS';
import { RawSseFrame } from 'core_model';

/**
 * SSE 增量流式解析器（PRD 第 4.2 节）
 *
 * 关键特性：
 * 1. 单连接复用同一个 util.TextDecoder.create('utf-8', { ignoreBOM: true })，
 *    每次分片调用 decodeToString(u8, { stream: true })，消除中文与 Emoji 跨 TCP 包乱码。
 * 2. 遵循 WHATWG Server-Sent Events 规范处理跨包 \r\n、\n、\r 换行，避免尾随 \r 误触发空行分发。
 * 3. 完整支持多行 data: 换行拼接、: 注释心跳行、event:、id:（持久化 Last-Event-ID）与 retry: 字段。
 */
export class SseStreamParser {
  private decoder: util.TextDecoder;
  private lineBuffer: string = '';
  private pendingCarriageReturn: boolean = false;
  private isFirstChunk: boolean = true;

  // 当前正在组装的帧字段
  private currentEventType: string = '';
  private currentDataLines: string[] = [];
  private hasDataField: boolean = false;

  // 跨帧持久状态
  private lastEventId: string = '';
  private retryMs: number | undefined = undefined;
  private commentCount: number = 0;

  constructor(initialLastEventId: string = '') {
    this.decoder = util.TextDecoder.create('utf-8', { ignoreBOM: true });
    this.lastEventId = initialLastEventId;
  }

  /**
   * 推入二进制分片（ArrayBuffer 或 Uint8Array），返回本次分片闭合的所有完整 SSE 帧
   */
  public pushChunk(chunk: ArrayBuffer | Uint8Array): RawSseFrame[] {
    const bytes: Uint8Array = chunk instanceof Uint8Array ? chunk : new Uint8Array(chunk);
    if (bytes.byteLength === 0) {
      return [];
    }
    const decodedText: string = this.decoder.decodeToString(bytes, { stream: true });
    if (decodedText.length === 0) {
      return [];
    }
    return this.consumeDecodedText(decodedText);
  }

  /**
   * 连接正常结束时冲刷解码器尾缓冲
   */
  public flush(): RawSseFrame[] {
    const tailText: string = this.decoder.decodeToString(new Uint8Array(0), { stream: false });
    if (tailText.length === 0) {
      return [];
    }
    return this.consumeDecodedText(tailText);
  }

  /**
   * 重置解析器缓冲状态（默认保留 Last-Event-ID 供断线续传请求头使用）
   */
  public reset(preserveLastEventId: boolean = true): void {
    this.decoder = util.TextDecoder.create('utf-8', { ignoreBOM: true });
    this.lineBuffer = '';
    this.pendingCarriageReturn = false;
    this.isFirstChunk = true;
    this.currentEventType = '';
    this.currentDataLines = [];
    this.hasDataField = false;
    if (!preserveLastEventId) {
      this.lastEventId = '';
      this.retryMs = undefined;
      this.commentCount = 0;
    }
  }

  /**
   * 获取最近一次收到的合法 id: 字段值（Last-Event-ID）
   */
  public getLastEventId(): string {
    return this.lastEventId;
  }

  /**
   * 获取服务端通过 retry: 下发的重连间隔毫秒数
   */
  public getRetryMs(): number | undefined {
    return this.retryMs;
  }

  /**
   * 获取累计收到的 : 注释心跳行数量
   */
  public getCommentCount(): number {
    return this.commentCount;
  }

  private consumeDecodedText(rawText: string): RawSseFrame[] {
    let text: string = rawText;
    if (this.isFirstChunk && text.length > 0) {
      this.isFirstChunk = false;
      if (text.charCodeAt(0) === 0xFEFF) {
        text = text.slice(1);
      }
    }

    const emittedFrames: RawSseFrame[] = [];
    let index: number = 0;

    // 若上一个分片末尾是 '\r'，而当前分片首字符恰好是 '\n'，则吞掉这个 '\n' 完成跨包 \r\n 配对
    if (this.pendingCarriageReturn) {
      this.pendingCarriageReturn = false;
      if (text.length > 0 && text.charCodeAt(0) === 10) {
        index = 1;
      }
    }

    let segmentStart: number = index;
    while (index < text.length) {
      const ch: number = text.charCodeAt(index);
      if (ch === 13 || ch === 10) {
        if (index > segmentStart) {
          this.lineBuffer += text.slice(segmentStart, index);
        }
        const completedLine: string = this.lineBuffer;
        this.lineBuffer = '';
        this.processLine(completedLine, emittedFrames);

        if (ch === 13) {
          if (index + 1 < text.length) {
            if (text.charCodeAt(index + 1) === 10) {
              index++;
            }
          } else {
            this.pendingCarriageReturn = true;
          }
        }
        index++;
        segmentStart = index;
      } else {
        index++;
      }
    }

    if (segmentStart < text.length) {
      this.lineBuffer += text.slice(segmentStart);
    }

    return emittedFrames;
  }

  private processLine(line: string, outFrames: RawSseFrame[]): void {
    // 空行触发当前事件帧闭合分发
    if (line.length === 0) {
      this.dispatchCurrentFrameIfReady(outFrames);
      return;
    }

    // ':' 开头为 SSE 注释或服务端保活心跳行
    if (line.charCodeAt(0) === 58) {
      this.commentCount++;
      return;
    }

    const colonIdx: number = line.indexOf(':');
    let fieldName: string = '';
    let fieldValue: string = '';
    if (colonIdx < 0) {
      fieldName = line;
      fieldValue = '';
    } else {
      fieldName = line.slice(0, colonIdx);
      fieldValue = line.slice(colonIdx + 1);
      // 按 SSE 规范仅剥离冒号后的第一个空格（U+0020）
      if (fieldValue.length > 0 && fieldValue.charCodeAt(0) === 32) {
        fieldValue = fieldValue.slice(1);
      }
    }

    if (fieldName === 'data') {
      this.currentDataLines.push(fieldValue);
      this.hasDataField = true;
    } else if (fieldName === 'event') {
      this.currentEventType = fieldValue;
    } else if (fieldName === 'id') {
      // 按规范忽略包含 NULL 字符的 id
      if (fieldValue.indexOf('\u0000') < 0) {
        this.lastEventId = fieldValue;
      }
    } else if (fieldName === 'retry') {
      const parsedRetry: number | undefined = SseStreamParser.parseAsciiDigits(fieldValue);
      if (parsedRetry !== undefined) {
        this.retryMs = parsedRetry;
      }
    }
  }

  private dispatchCurrentFrameIfReady(outFrames: RawSseFrame[]): void {
    if (this.hasDataField) {
      const eventName: string = this.currentEventType.length > 0 ? this.currentEventType : 'message';
      const joinedData: string = this.currentDataLines.join('\n');
      const frame: RawSseFrame = {
        event: eventName,
        data: joinedData,
        id: this.lastEventId.length > 0 ? this.lastEventId : undefined,
        retryMs: this.retryMs
      };
      outFrames.push(frame);
    }

    this.currentEventType = '';
    this.currentDataLines = [];
    this.hasDataField = false;
  }

  private static parseAsciiDigits(raw: string): number | undefined {
    if (raw.length === 0 || raw.length > 10) {
      return undefined;
    }
    let val: number = 0;
    for (let i: number = 0; i < raw.length; i++) {
      const code: number = raw.charCodeAt(i);
      if (code < 48 || code > 57) {
        return undefined;
      }
      val = val * 10 + (code - 48);
    }
    return val;
  }
}
