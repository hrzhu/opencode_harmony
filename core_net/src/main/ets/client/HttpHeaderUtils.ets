import { rcp } from '@kit.RemoteCommunicationKit';
import { DEFAULT_API_PREFIX } from 'core_model';

/**
 * HTTP 响应头类型别名（兼容 rcp.ResponseHeaders 与单测纯字典构造）
 */
export type HeaderDictionary = Record<string, string | string[] | undefined>;

/**
 * 协议层公共头部解析与 API 路由前缀归一化工具
 */
export class HttpHeaderUtils {
  /**
   * 归一化 API 路由前缀：
   * - 未传（undefined）时默认使用 '/api'（遵循实测 opencode serve 规范，避开根路径 Web SPA）
   * - 显式传入 '' 或 '/' 时返回 ''（保留无前缀兼容开关）
   * - 其余值统一补齐前导 '/' 并移除尾部 '/'
   */
  public static resolveApiPrefix(prefix?: string): string {
    if (prefix === undefined) {
      return DEFAULT_API_PREFIX;
    }
    let clean: string = prefix.trim();
    if (clean.length === 0 || clean === '/') {
      return '';
    }
    if (!clean.startsWith('/')) {
      clean = `/${clean}`;
    }
    while (clean.length > 1 && clean.endsWith('/')) {
      clean = clean.slice(0, clean.length - 1);
    }
    return clean === '/' ? '' : clean;
  }

  /**
   * 大小写不敏感提取响应头中的 Content-Type（统一转为小写）
   */
  public static extractContentType(headers?: rcp.ResponseHeaders | HeaderDictionary): string {
    if (headers === undefined) {
      return '';
    }
    const keys: string[] = Object.keys(headers);
    const dict: HeaderDictionary = headers as Object as HeaderDictionary;
    for (let i: number = 0; i < keys.length; i++) {
      const key: string = keys[i];
      if (key.toLowerCase() === 'content-type') {
        const rawVal: string | string[] | undefined = dict[key];
        if (typeof rawVal === 'string') {
          return rawVal.trim().toLowerCase();
        }
        if (Array.isArray(rawVal) && rawVal.length > 0) {
          return rawVal.join(',').trim().toLowerCase();
        }
      }
    }
    return '';
  }

  /**
   * 判断 Content-Type 是否为 JSON 响应（application/json 或 *+json）
   */
  public static isJsonContentType(contentType: string): boolean {
    const lower: string = contentType.trim().toLowerCase();
    return lower.indexOf('application/json') >= 0 || lower.indexOf('+json') >= 0;
  }

  /**
   * 判断 Content-Type 是否为标准 SSE 事件流（text/event-stream）
   */
  public static isEventStreamContentType(contentType: string): boolean {
    const lower: string = contentType.trim().toLowerCase();
    return lower.indexOf('text/event-stream') >= 0;
  }

  /**
   * 判断 Content-Type 是否为 Web HTML 页面（text/html）
   */
  public static isHtmlContentType(contentType: string): boolean {
    const lower: string = contentType.trim().toLowerCase();
    return lower.indexOf('text/html') >= 0;
  }
}
