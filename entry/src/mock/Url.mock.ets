/**
 * Local Unit Test 专用 @ohos.url Mock（仅在 PC 本地单测 / Previewer 生效，不参与真机构建）
 */
export class MockURL {
  public readonly href: string;

  constructor(input: string) {
    this.href = input;
  }

  public static parseURL(input: string): MockURL {
    const trimmed: string = input.trim();
    if (trimmed.length === 0) {
      throw new Error('Invalid URL: empty');
    }
    const schemeIdx: number = trimmed.indexOf('://');
    if (schemeIdx <= 0) {
      throw new Error('Invalid URL: missing scheme');
    }
    for (let i: number = 0; i < trimmed.length; i++) {
      const code: number = trimmed.charCodeAt(i);
      if (code <= 0x20 || code === 0x7F) {
        throw new Error('Invalid URL: control or whitespace character');
      }
    }
    return new MockURL(trimmed);
  }
}

const mockUrl: Record<string, Object> = {
  'URL': MockURL
};

export default mockUrl;
