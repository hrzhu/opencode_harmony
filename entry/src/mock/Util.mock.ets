/**
 * Local Unit Test 专用 @ohos.util Mock（仅在 PC 本地单测 / Previewer 生效，不参与真机构建）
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
  public static create(_encoding?: string, _options?: MockTextDecoderOptions): MockTextDecoder {
    return new MockTextDecoder();
  }

  public decodeToString(input: Uint8Array, _options?: MockDecodeToStringOptions): string {
    let out: string = '';
    for (let i: number = 0; i < input.byteLength; i++) {
      out += String.fromCharCode(input[i]);
    }
    return out;
  }
}

export class MockBase64Helper {
  public encodeToStringSync(input: Uint8Array, _type?: number): string {
    let raw: string = '';
    for (let i: number = 0; i < input.byteLength; i++) {
      raw += String.fromCharCode(input[i]);
    }
    return raw;
  }
}

const mockUtil: Record<string, Object> = {
  'TextEncoder': MockTextEncoder,
  'TextDecoder': MockTextDecoder,
  'Base64Helper': MockBase64Helper,
  'Type': {
    'BASIC': 0
  } as Record<string, number>
};

export default mockUtil;
