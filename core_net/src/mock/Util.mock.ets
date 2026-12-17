/**
 * Local Unit Test 专用 @ohos.util Mock（仅在 PC 本地单测 / Previewer 生效，不参与真机构建）
 * 提供符合 UTF-8 流式分片规范的 TextEncoder / TextDecoder 实现，支持中文与 Emoji 跨分片解码。
 */

export interface MockTextDecoderOptions {
  fatal?: boolean;
  ignoreBOM?: boolean;
}

export interface MockDecodeToStringOptions {
  stream?: boolean;
}

export class MockTextEncoder {
  public static create(_encoding?: string): MockTextEncoder {
    return new MockTextEncoder();
  }

  public encodeInto(text: string): Uint8Array {
    const bytes: number[] = [];
    for (let i: number = 0; i < text.length; i++) {
      const code: number = text.charCodeAt(i);
      if (code >= 0xD800 && code <= 0xDBFF && i + 1 < text.length) {
        const next: number = text.charCodeAt(i + 1);
        if (next >= 0xDC00 && next <= 0xDFFF) {
          const cp: number = 0x10000 + ((code - 0xD800) << 10) + (next - 0xDC00);
          i++;
          bytes.push(0xF0 | (cp >> 18));
          bytes.push(0x80 | ((cp >> 12) & 0x3F));
          bytes.push(0x80 | ((cp >> 6) & 0x3F));
          bytes.push(0x80 | (cp & 0x3F));
          continue;
        }
      }
      if (code < 0x80) {
        bytes.push(code);
      } else if (code < 0x800) {
        bytes.push(0xC0 | (code >> 6));
        bytes.push(0x80 | (code & 0x3F));
      } else {
        bytes.push(0xE0 | (code >> 12));
        bytes.push(0x80 | ((code >> 6) & 0x3F));
        bytes.push(0x80 | (code & 0x3F));
      }
    }
    const result: Uint8Array = new Uint8Array(bytes.length);
    for (let i: number = 0; i < bytes.length; i++) {
      result[i] = bytes[i];
    }
    return result;
  }
}

export class MockTextDecoder {
  private readonly ignoreBOM: boolean;
  private pending: number[] = [];
  private seenOutput: boolean = false;

  constructor(options?: MockTextDecoderOptions) {
    this.ignoreBOM = options?.ignoreBOM ?? false;
  }

  public static create(_encoding?: string, options?: MockTextDecoderOptions): MockTextDecoder {
    return new MockTextDecoder(options);
  }

  public decodeToString(input: Uint8Array, options?: MockDecodeToStringOptions): string {
    const stream: boolean = options?.stream ?? false;
    const buf: number[] = [];
    for (let i: number = 0; i < this.pending.length; i++) {
      buf.push(this.pending[i]);
    }
    for (let i: number = 0; i < input.byteLength; i++) {
      buf.push(input[i]);
    }
    this.pending = [];

    let out: string = '';
    let i: number = 0;
    while (i < buf.length) {
      const b0: number = buf[i];
      if (b0 < 0x80) {
        out += String.fromCharCode(b0);
        i += 1;
      } else if ((b0 & 0xE0) === 0xC0) {
        if (i + 2 > buf.length) {
          if (stream) {
            this.pushPending(buf, i);
          } else {
            out += '\uFFFD';
          }
          break;
        }
        const cp: number = ((b0 & 0x1F) << 6) | (buf[i + 1] & 0x3F);
        out += String.fromCharCode(cp);
        i += 2;
      } else if ((b0 & 0xF0) === 0xE0) {
        if (i + 3 > buf.length) {
          if (stream) {
            this.pushPending(buf, i);
          } else {
            out += '\uFFFD';
          }
          break;
        }
        const cp: number = ((b0 & 0x0F) << 12) | ((buf[i + 1] & 0x3F) << 6) | (buf[i + 2] & 0x3F);
        out += String.fromCharCode(cp);
        i += 3;
      } else if ((b0 & 0xF8) === 0xF0) {
        if (i + 4 > buf.length) {
          if (stream) {
            this.pushPending(buf, i);
          } else {
            out += '\uFFFD';
          }
          break;
        }
        const cp: number =
          ((b0 & 0x07) << 18) |
          ((buf[i + 1] & 0x3F) << 12) |
          ((buf[i + 2] & 0x3F) << 6) |
          (buf[i + 3] & 0x3F);
        const offset: number = cp - 0x10000;
        out += String.fromCharCode(0xD800 + (offset >> 10), 0xDC00 + (offset & 0x3FF));
        i += 4;
      } else {
        out += '\uFFFD';
        i += 1;
      }
    }

    if (!this.seenOutput && out.length > 0) {
      this.seenOutput = true;
      if (!this.ignoreBOM && out.charCodeAt(0) === 0xFEFF) {
        out = out.slice(1);
      }
    }
    return out;
  }

  private pushPending(buf: number[], startIndex: number): void {
    for (let j: number = startIndex; j < buf.length; j++) {
      this.pending.push(buf[j]);
    }
  }
}

const mockUtil: Record<string, Object> = {
  'TextEncoder': MockTextEncoder,
  'TextDecoder': MockTextDecoder
};

export default mockUtil;
