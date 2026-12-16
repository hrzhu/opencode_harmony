import { url } from '@kit.ArkTS';

/**
 * 局域网主机地址分类
 */
export type LanHostKind =
  | 'ipv4_private'
  | 'ipv4_loopback'
  | 'ipv6_ula'
  | 'ipv6_link_local'
  | 'ipv6_loopback'
  | 'localhost'
  | 'mdns_local'
  | 'public_or_invalid';

/**
 * 地址拦截原因枚举值
 */
export type LanRejectReason =
  | 'NONE'
  | 'EMPTY_URL'
  | 'UNSUPPORTED_SCHEME'
  | 'INVALID_URL_SYNTAX'
  | 'USERINFO_NOT_ALLOWED'
  | 'LOOPBACK_DISALLOWED'
  | 'PUBLIC_ADDRESS_BLOCKED';

/**
 * 局域网校验配置项
 */
export interface LanGuardOptions {
  /**
   * 是否放行回环地址（127.0.0.0/8、::1、localhost）。
   * 默认 true；扫码配对场景可设为 false 以拦截电脑端误绑 127.0.0.1 的二维码。
   */
  allowLoopback?: boolean;
}

/**
 * 解析并归一化后的安全局域网端点信息
 */
export interface ParsedLanEndpoint {
  scheme: 'http' | 'https';
  host: string;
  bracketedHost: string;
  port: number;
  hasExplicitPort: boolean;
  pathname: string;
  search: string;
  normalizedOrigin: string;
  normalizedBaseUrl: string;
  normalizedFullUrl: string;
  hostKind: LanHostKind;
  isLoopback: boolean;
}

/**
 * 局域网地址校验结果
 */
export interface LanValidationResult {
  allowed: boolean;
  reason: LanRejectReason;
  message: string;
  endpoint?: ParsedLanEndpoint;
}

/**
 * 主机分类内部结果
 */
export interface HostClassification {
  kind: LanHostKind;
  normalizedHost: string;
  isIpv6: boolean;
  isLoopback: boolean;
  allowedInLan: boolean;
}

/**
 * 局域网安全拦截异常
 */
export class LanGuardError extends Error {
  public readonly reason: LanRejectReason;
  public readonly rawInput: string;

  constructor(reason: LanRejectReason, message: string, rawInput: string) {
    super(message);
    this.name = 'LanGuardError';
    this.reason = reason;
    this.rawInput = rawInput;
  }
}

interface AuthoritySplitResult {
  hostPart: string;
  port: number;
  hasExplicitPort: boolean;
  isIpv6Bracketed: boolean;
}

/**
 * 纯局域网私网地址强白名单守卫（PRD 第 2.2 节）
 *
 * 严格仅放行：
 * - IPv4: 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 127.0.0.0/8
 * - IPv6: ::1, fe80::/10, fc00::/7
 * - 主机名: localhost, *.local
 * 任何公网 IP、公网域名、隧道域名或非 HTTP(S) 协议一律在本地拦截。
 */
export class LanAddressGuard {
  /**
   * 校验完整 HTTP/HTTPS URL 是否符合纯局域网私网白名单
   */
  public static validateUrl(rawUrl: string, options?: LanGuardOptions): LanValidationResult {
    const trimmed: string = rawUrl.trim();
    if (trimmed.length === 0) {
      return {
        allowed: false,
        reason: 'EMPTY_URL',
        message: '地址不能为空'
      };
    }

    const allowLoopback: boolean = options?.allowLoopback ?? true;
    const schemeSepIdx: number = trimmed.indexOf('://');
    if (schemeSepIdx <= 0) {
      return {
        allowed: false,
        reason: 'UNSUPPORTED_SCHEME',
        message: '仅支持 http:// 或 https:// 局域网协议地址'
      };
    }

    const rawScheme: string = trimmed.slice(0, schemeSepIdx).toLowerCase();
    if (rawScheme !== 'http' && rawScheme !== 'https') {
      return {
        allowed: false,
        reason: 'UNSUPPORTED_SCHEME',
        message: `不支持的协议 "${rawScheme}"，仅允许 http 或 https`
      };
    }
    const scheme: 'http' | 'https' = rawScheme === 'https' ? 'https' : 'http';

    const remainder: string = trimmed.slice(schemeSepIdx + 3);
    if (remainder.length === 0) {
      return {
        allowed: false,
        reason: 'INVALID_URL_SYNTAX',
        message: 'URL 缺少主机地址'
      };
    }

    // 切分 authority 与 path/query/fragment
    let authorityEnd: number = remainder.length;
    const slashIdx: number = remainder.indexOf('/');
    const queryIdx: number = remainder.indexOf('?');
    const hashIdx: number = remainder.indexOf('#');
    if (slashIdx >= 0 && slashIdx < authorityEnd) {
      authorityEnd = slashIdx;
    }
    if (queryIdx >= 0 && queryIdx < authorityEnd) {
      authorityEnd = queryIdx;
    }
    if (hashIdx >= 0 && hashIdx < authorityEnd) {
      authorityEnd = hashIdx;
    }

    const authority: string = remainder.slice(0, authorityEnd);
    const tail: string = remainder.slice(authorityEnd);
    if (authority.length === 0) {
      return {
        allowed: false,
        reason: 'INVALID_URL_SYNTAX',
        message: 'URL 主机部分为空'
      };
    }

    // 禁止 URL 内嵌 user:pass@host，防止 authority 欺骗与凭据明文泄露
    if (authority.indexOf('@') >= 0) {
      return {
        allowed: false,
        reason: 'USERINFO_NOT_ALLOWED',
        message: '禁止在 URL 中内嵌账号密码，请在鉴权表单中配置凭据'
      };
    }

    const authorityParsed: AuthoritySplitResult | undefined = LanAddressGuard.parseAuthority(authority, scheme);
    if (authorityParsed === undefined) {
      return {
        allowed: false,
        reason: 'INVALID_URL_SYNTAX',
        message: 'URL 主机名或端口号格式非法'
      };
    }

    const hostClass: HostClassification = LanAddressGuard.classifyHost(authorityParsed.hostPart);
    if (hostClass.isIpv6 && !authorityParsed.isIpv6Bracketed) {
      return {
        allowed: false,
        reason: 'INVALID_URL_SYNTAX',
        message: 'URL 中的 IPv6 地址必须使用方括号包裹，例如 http://[fd00::1]:4096'
      };
    }

    if (!hostClass.allowedInLan) {
      return {
        allowed: false,
        reason: 'PUBLIC_ADDRESS_BLOCKED',
        message: '当前版本仅支持局域网私网连接，已拦截公网或非法主机地址'
      };
    }

    if (hostClass.isLoopback && !allowLoopback) {
      return {
        allowed: false,
        reason: 'LOOPBACK_DISALLOWED',
        message: '检测到电脑端仅监听本地回环地址（127.0.0.1 / localhost），请在电脑端改用 0.0.0.0 启动服务'
      };
    }

    // 提取 pathname 与 search（忽略 #hash 片段）
    let tailWithoutHash: string = tail;
    const tailHashIdx: number = tail.indexOf('#');
    if (tailHashIdx >= 0) {
      tailWithoutHash = tail.slice(0, tailHashIdx);
    }

    let pathname: string = '/';
    let search: string = '';
    if (tailWithoutHash.length > 0) {
      const qIdx: number = tailWithoutHash.indexOf('?');
      if (qIdx >= 0) {
        const rawPath: string = tailWithoutHash.slice(0, qIdx);
        pathname = rawPath.length > 0 ? rawPath : '/';
        search = tailWithoutHash.slice(qIdx);
      } else {
        pathname = tailWithoutHash;
      }
    }

    if (!pathname.startsWith('/')) {
      return {
        allowed: false,
        reason: 'INVALID_URL_SYNTAX',
        message: 'URL 路径格式非法'
      };
    }

    const bracketedHost: string = hostClass.isIpv6 ? `[${hostClass.normalizedHost}]` : hostClass.normalizedHost;

    // 对于不含 IPv6 Zone ID (%) 的常规地址，同步使用 @kit.ArkTS url.URL.parseURL 做二次语法校验
    if (hostClass.normalizedHost.indexOf('%') < 0) {
      const candidateForSystemUrl: string = `${scheme}://${bracketedHost}:${authorityParsed.port}${pathname}${search}`;
      try {
        url.URL.parseURL(candidateForSystemUrl);
      } catch {
        return {
          allowed: false,
          reason: 'INVALID_URL_SYNTAX',
          message: 'URL 语法解析失败'
        };
      }
    }

    const isDefaultPort: boolean =
      (scheme === 'http' && authorityParsed.port === 80) ||
      (scheme === 'https' && authorityParsed.port === 443);
    const portSegment: string = (authorityParsed.hasExplicitPort || !isDefaultPort)
      ? `:${authorityParsed.port}`
      : '';
    const normalizedOrigin: string = `${scheme}://${bracketedHost}${portSegment}`;

    let trimmedPath: string = pathname;
    while (trimmedPath.length > 1 && trimmedPath.endsWith('/')) {
      trimmedPath = trimmedPath.slice(0, trimmedPath.length - 1);
    }
    const normalizedBaseUrl: string = trimmedPath === '/'
      ? normalizedOrigin
      : `${normalizedOrigin}${trimmedPath}`;
    const normalizedFullUrl: string = `${normalizedOrigin}${pathname}${search}`;

    const endpoint: ParsedLanEndpoint = {
      scheme: scheme,
      host: hostClass.normalizedHost,
      bracketedHost: bracketedHost,
      port: authorityParsed.port,
      hasExplicitPort: authorityParsed.hasExplicitPort,
      pathname: pathname,
      search: search,
      normalizedOrigin: normalizedOrigin,
      normalizedBaseUrl: normalizedBaseUrl,
      normalizedFullUrl: normalizedFullUrl,
      hostKind: hostClass.kind,
      isLoopback: hostClass.isLoopback
    };

    return {
      allowed: true,
      reason: 'NONE',
      message: 'OK',
      endpoint: endpoint
    };
  }

  /**
   * 断言 URL 为受信任的局域网地址；校验失败时抛出 LanGuardError
   */
  public static assertSafeUrl(rawUrl: string, options?: LanGuardOptions): ParsedLanEndpoint {
    const result: LanValidationResult = LanAddressGuard.validateUrl(rawUrl, options);
    if (!result.allowed || result.endpoint === undefined) {
      throw new LanGuardError(result.reason, result.message, rawUrl);
    }
    return result.endpoint;
  }

  /**
   * 归一化用户输入或发现的局域网 Base URL（缺省协议自动补全 http://，去除末尾斜杠）
   */
  public static normalizeBaseUrl(rawInput: string, options?: LanGuardOptions): string {
    const trimmed: string = rawInput.trim();
    if (trimmed.length === 0) {
      throw new LanGuardError('EMPTY_URL', '地址不能为空', rawInput);
    }
    const withScheme: string = trimmed.indexOf('://') >= 0 ? trimmed : `http://${trimmed}`;
    const endpoint: ParsedLanEndpoint = LanAddressGuard.assertSafeUrl(withScheme, options);
    return endpoint.normalizedBaseUrl;
  }

  /**
   * 判断裸主机名或 IP 字面量（可带外层方括号）是否属于私网白名单
   */
  public static isAllowedHost(rawHost: string, allowLoopback: boolean = true): boolean {
    const trimmed: string = rawHost.trim();
    if (trimmed.length === 0) {
      return false;
    }
    const unwrapped: string = (trimmed.startsWith('[') && trimmed.endsWith(']'))
      ? trimmed.slice(1, trimmed.length - 1)
      : trimmed;
    const classified: HostClassification = LanAddressGuard.classifyHost(unwrapped);
    if (!classified.allowedInLan) {
      return false;
    }
    if (classified.isLoopback && !allowLoopback) {
      return false;
    }
    return true;
  }

  /**
   * 对主机字符串进行精确分类（IPv4 / IPv6 / localhost / *.local / 公网或非法）
   */
  public static classifyHost(rawHost: string): HostClassification {
    const host: string = rawHost.trim().toLowerCase();
    if (host.length === 0) {
      return {
        kind: 'public_or_invalid',
        normalizedHost: '',
        isIpv6: false,
        isLoopback: false,
        allowedInLan: false
      };
    }

    // 1. 检查是否包含冒号（IPv6 字面量）
    if (host.indexOf(':') >= 0) {
      let ipv6Core: string = host;
      let zoneSuffix: string = '';
      const pctIdx: number = host.indexOf('%');
      if (pctIdx >= 0) {
        ipv6Core = host.slice(0, pctIdx);
        let rawZone: string = host.slice(pctIdx + 1);
        if (rawZone.startsWith('25') && rawZone.length > 2) {
          rawZone = rawZone.slice(2);
        }
        if (!LanAddressGuard.isValidZoneId(rawZone)) {
          return {
            kind: 'public_or_invalid',
            normalizedHost: host,
            isIpv6: true,
            isLoopback: false,
            allowedInLan: false
          };
        }
        zoneSuffix = `%25${rawZone}`;
      }

      const hextets: number[] | undefined = LanAddressGuard.parseIpv6Hextets(ipv6Core);
      if (hextets === undefined) {
        return {
          kind: 'public_or_invalid',
          normalizedHost: host,
          isIpv6: true,
          isLoopback: false,
          allowedInLan: false
        };
      }

      const normalizedHost: string = `${ipv6Core}${zoneSuffix}`;

      // ::1 (0:0:0:0:0:0:0:1)
      const isIpv6Loopback: boolean =
        hextets[0] === 0 &&
        hextets[1] === 0 &&
        hextets[2] === 0 &&
        hextets[3] === 0 &&
        hextets[4] === 0 &&
        hextets[5] === 0 &&
        hextets[6] === 0 &&
        hextets[7] === 1;
      if (isIpv6Loopback) {
        return {
          kind: 'ipv6_loopback',
          normalizedHost: normalizedHost,
          isIpv6: true,
          isLoopback: true,
          allowedInLan: zoneSuffix.length === 0
        };
      }

      // fe80::/10 -> 首 16 位掩码 0xffc0 === 0xfe80 (fe80..febf)
      if ((hextets[0] & 0xffc0) === 0xfe80) {
        return {
          kind: 'ipv6_link_local',
          normalizedHost: normalizedHost,
          isIpv6: true,
          isLoopback: false,
          allowedInLan: true
        };
      }

      // fc00::/7 -> 首 16 位掩码 0xfe00 === 0xfc00 (fc00..fdff)
      if ((hextets[0] & 0xfe00) === 0xfc00) {
        return {
          kind: 'ipv6_ula',
          normalizedHost: normalizedHost,
          isIpv6: true,
          isLoopback: false,
          allowedInLan: zoneSuffix.length === 0
        };
      }

      return {
        kind: 'public_or_invalid',
        normalizedHost: normalizedHost,
        isIpv6: true,
        isLoopback: false,
        allowedInLan: false
      };
    }

    // 2. 检查标准点分十进制 IPv4
    const octets: number[] | undefined = LanAddressGuard.parseIpv4Octets(host);
    if (octets !== undefined) {
      const a: number = octets[0];
      const b: number = octets[1];

      // 127.0.0.0/8
      if (a === 127) {
        return {
          kind: 'ipv4_loopback',
          normalizedHost: host,
          isIpv6: false,
          isLoopback: true,
          allowedInLan: true
        };
      }

      // 10.0.0.0/8 | 172.16.0.0/12 | 192.168.0.0/16
      const isPrivateV4: boolean =
        a === 10 ||
        (a === 172 && b >= 16 && b <= 31) ||
        (a === 192 && b === 168);

      if (isPrivateV4) {
        return {
          kind: 'ipv4_private',
          normalizedHost: host,
          isIpv6: false,
          isLoopback: false,
          allowedInLan: true
        };
      }

      return {
        kind: 'public_or_invalid',
        normalizedHost: host,
        isIpv6: false,
        isLoopback: false,
        allowedInLan: false
      };
    }

    // 3. 检查 localhost
    if (host === 'localhost') {
      return {
        kind: 'localhost',
        normalizedHost: 'localhost',
        isIpv6: false,
        isLoopback: true,
        allowedInLan: true
      };
    }

    // 4. 检查 *.local mDNS 局域网主机名
    if (LanAddressGuard.isValidMdnsLocalHostname(host)) {
      return {
        kind: 'mdns_local',
        normalizedHost: host,
        isIpv6: false,
        isLoopback: false,
        allowedInLan: true
      };
    }

    return {
      kind: 'public_or_invalid',
      normalizedHost: host,
      isIpv6: false,
      isLoopback: false,
      allowedInLan: false
    };
  }

  /**
   * 严格解析标准四段点分十进制 IPv4（拒绝八进制前导零、十六进制与单整数绕过）
   */
  public static parseIpv4Octets(host: string): number[] | undefined {
    const parts: string[] = host.split('.');
    if (parts.length !== 4) {
      return undefined;
    }
    const octets: number[] = [];
    for (let i: number = 0; i < 4; i++) {
      const part: string = parts[i];
      if (part.length === 0 || part.length > 3) {
        return undefined;
      }
      if (part.length > 1 && part.charAt(0) === '0') {
        return undefined;
      }
      let value: number = 0;
      for (let j: number = 0; j < part.length; j++) {
        const code: number = part.charCodeAt(j);
        if (code < 48 || code > 57) {
          return undefined;
        }
        value = value * 10 + (code - 48);
      }
      if (value < 0 || value > 255) {
        return undefined;
      }
      octets.push(value);
    }
    return octets;
  }

  /**
   * 严格解析 RFC 4291 IPv6 地址为 8 个 16-bit 整数数组
   */
  public static parseIpv6Hextets(ipv6: string): number[] | undefined {
    if (ipv6.length < 2 || ipv6.indexOf(':') < 0) {
      return undefined;
    }

    // 检查 '::' 最多只能出现一次，且不能出现 ':::'
    const doubleColonIdx: number = ipv6.indexOf('::');
    if (doubleColonIdx >= 0) {
      if (ipv6.indexOf('::', doubleColonIdx + 1) >= 0 || ipv6.indexOf(':::') >= 0) {
        return undefined;
      }
    } else {
      if (ipv6.startsWith(':') || ipv6.endsWith(':')) {
        return undefined;
      }
    }

    let leftRaw: string[] = [];
    let rightRaw: string[] = [];
    if (doubleColonIdx >= 0) {
      const leftStr: string = ipv6.slice(0, doubleColonIdx);
      const rightStr: string = ipv6.slice(doubleColonIdx + 2);
      if (leftStr.startsWith(':') || rightStr.endsWith(':')) {
        return undefined;
      }
      leftRaw = leftStr.length > 0 ? leftStr.split(':') : [];
      rightRaw = rightStr.length > 0 ? rightStr.split(':') : [];
    } else {
      leftRaw = ipv6.split(':');
    }

    // 处理末尾可能内嵌的 IPv4（例如 ::ffff:192.168.1.1）
    const targetTail: string[] = doubleColonIdx >= 0 ? rightRaw : leftRaw;
    if (targetTail.length > 0 && targetTail[targetTail.length - 1].indexOf('.') >= 0) {
      const embeddedV4: string = targetTail[targetTail.length - 1];
      const v4Octets: number[] | undefined = LanAddressGuard.parseIpv4Octets(embeddedV4);
      if (v4Octets === undefined) {
        return undefined;
      }
      targetTail.pop();
      const highWord: number = (v4Octets[0] << 8) | v4Octets[1];
      const lowWord: number = (v4Octets[2] << 8) | v4Octets[3];
      targetTail.push(highWord.toString(16));
      targetTail.push(lowWord.toString(16));
    }

    const leftWords: number[] | undefined = LanAddressGuard.parseHexGroupList(leftRaw);
    const rightWords: number[] | undefined = LanAddressGuard.parseHexGroupList(rightRaw);
    if (leftWords === undefined || rightWords === undefined) {
      return undefined;
    }

    if (doubleColonIdx >= 0) {
      const totalProvided: number = leftWords.length + rightWords.length;
      if (totalProvided >= 8) {
        return undefined;
      }
      const zeroCount: number = 8 - totalProvided;
      const result: number[] = [];
      for (let i: number = 0; i < leftWords.length; i++) {
        result.push(leftWords[i]);
      }
      for (let i: number = 0; i < zeroCount; i++) {
        result.push(0);
      }
      for (let i: number = 0; i < rightWords.length; i++) {
        result.push(rightWords[i]);
      }
      return result;
    }

    if (leftWords.length !== 8) {
      return undefined;
    }
    return leftWords;
  }

  private static parseHexGroupList(groups: string[]): number[] | undefined {
    const words: number[] = [];
    for (let i: number = 0; i < groups.length; i++) {
      const group: string = groups[i];
      if (group.length === 0 || group.length > 4) {
        return undefined;
      }
      let word: number = 0;
      for (let j: number = 0; j < group.length; j++) {
        const code: number = group.charCodeAt(j);
        let digit: number = -1;
        if (code >= 48 && code <= 57) {
          digit = code - 48;
        } else if (code >= 97 && code <= 102) {
          digit = code - 97 + 10;
        } else if (code >= 65 && code <= 70) {
          digit = code - 65 + 10;
        } else {
          return undefined;
        }
        word = (word << 4) | digit;
      }
      words.push(word);
    }
    return words;
  }

  private static isValidZoneId(zone: string): boolean {
    if (zone.length === 0 || zone.length > 32) {
      return false;
    }
    for (let i: number = 0; i < zone.length; i++) {
      const code: number = zone.charCodeAt(i);
      const isAlphaNum: boolean =
        (code >= 48 && code <= 57) ||
        (code >= 65 && code <= 90) ||
        (code >= 97 && code <= 122);
      const isAllowedSymbol: boolean = code === 45 || code === 95 || code === 46; // - _ .
      if (!isAlphaNum && !isAllowedSymbol) {
        return false;
      }
    }
    return true;
  }

  private static isValidMdnsLocalHostname(host: string): boolean {
    if (!host.endsWith('.local') || host.length <= 6 || host.length > 253) {
      return false;
    }
    const prefix: string = host.slice(0, host.length - 6);
    const labels: string[] = prefix.split('.');
    if (labels.length === 0) {
      return false;
    }
    for (let i: number = 0; i < labels.length; i++) {
      const label: string = labels[i];
      if (label.length === 0 || label.length > 63) {
        return false;
      }
      if (label.startsWith('-') || label.endsWith('-')) {
        return false;
      }
      for (let j: number = 0; j < label.length; j++) {
        const code: number = label.charCodeAt(j);
        const isLowerAlphaNum: boolean =
          (code >= 48 && code <= 57) ||
          (code >= 97 && code <= 122);
        if (!isLowerAlphaNum && code !== 45) {
          return false;
        }
      }
    }
    return true;
  }

  private static parseAuthority(authority: string, scheme: 'http' | 'https'): AuthoritySplitResult | undefined {
    const defaultPort: number = scheme === 'https' ? 443 : 80;

    if (authority.startsWith('[')) {
      const closeIdx: number = authority.indexOf(']');
      if (closeIdx <= 1) {
        return undefined;
      }
      const ipv6Host: string = authority.slice(1, closeIdx);
      const afterBracket: string = authority.slice(closeIdx + 1);
      if (afterBracket.length === 0) {
        return {
          hostPart: ipv6Host,
          port: defaultPort,
          hasExplicitPort: false,
          isIpv6Bracketed: true
        };
      }
      if (!afterBracket.startsWith(':')) {
        return undefined;
      }
      const parsedPort: number | undefined = LanAddressGuard.parsePortNumber(afterBracket.slice(1));
      if (parsedPort === undefined) {
        return undefined;
      }
      return {
        hostPart: ipv6Host,
        port: parsedPort,
        hasExplicitPort: true,
        isIpv6Bracketed: true
      };
    }

    const firstColon: number = authority.indexOf(':');
    if (firstColon < 0) {
      return {
        hostPart: authority,
        port: defaultPort,
        hasExplicitPort: false,
        isIpv6Bracketed: false
      };
    }

    // 若出现多个冒号但未加方括号，属于未加括号的裸 IPv6 URL，返回失败
    if (authority.indexOf(':', firstColon + 1) >= 0) {
      return undefined;
    }

    const hostPart: string = authority.slice(0, firstColon);
    const portPart: string = authority.slice(firstColon + 1);
    if (hostPart.length === 0) {
      return undefined;
    }
    const parsedPort: number | undefined = LanAddressGuard.parsePortNumber(portPart);
    if (parsedPort === undefined) {
      return undefined;
    }
    return {
      hostPart: hostPart,
      port: parsedPort,
      hasExplicitPort: true,
      isIpv6Bracketed: false
    };
  }

  private static parsePortNumber(portStr: string): number | undefined {
    if (portStr.length === 0 || portStr.length > 5) {
      return undefined;
    }
    let port: number = 0;
    for (let i: number = 0; i < portStr.length; i++) {
      const code: number = portStr.charCodeAt(i);
      if (code < 48 || code > 57) {
        return undefined;
      }
      port = port * 10 + (code - 48);
    }
    if (port < 1 || port > 65535) {
      return undefined;
    }
    return port;
  }
}
