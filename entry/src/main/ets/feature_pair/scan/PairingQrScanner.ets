import { scanBarcode, scanCore } from '@kit.ScanKit';
import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { PairingQrPayloadDto } from 'core_model';
import { LanAddressGuard, LanValidationResult, ParsedLanEndpoint } from 'core_net';

/**
 * 扫码配对动作状态分类（PRD 第 5.1 节）
 * - parsed: 成功解析出 1..N 个局域网私网候选地址（可能附带单次配对码与可选工作区）
 * - canceled: 用户主动取消扫码，UI 静默返回不报错
 * - loopback_only: 二维码仅包含 127.0.0.1 / ::1 / localhost，提示电脑端改监听 0.0.0.0
 * - public_blocked: 二维码包含公网 IP 或公网/隧道域名且无有效私网地址，被纯局域网守卫拦截
 * - invalid_payload: 空码、非 OpenCode 格式或语法损坏
 * - scan_error: Scan Kit 内部服务错误或当前设备不支持相机扫码
 */
export type PairingScanStatus =
  | 'parsed'
  | 'canceled'
  | 'loopback_only'
  | 'public_blocked'
  | 'invalid_payload'
  | 'scan_error';

/**
 * 二维码载荷格式来源标识
 */
export type PairingPayloadFormat = 'opencode_json' | 'auth_connect_url' | 'lan_base_url';

/**
 * 扫码配对解析结果模型
 */
export interface PairingScanOutcome {
  status: PairingScanStatus;
  format?: PairingPayloadFormat;
  candidateBaseUrls: string[];
  pairingCode?: string;
  authConnectPath?: string;
  directory?: string;
  userMessage: string;
}

const SCAN_ERROR_CANCELED: number = 1000500002;
const AUTH_CONNECT_MARKER: string = '/auth/connect/';

const MSG_LOOPBACK_ONLY: string =
  '检测到电脑端仅监听本地回环地址（127.0.0.1 / localhost），请在电脑端执行 opencode service set hostname 0.0.0.0（或以 --hostname 0.0.0.0 重启）后重新扫码。';

const MSG_PUBLIC_BLOCKED: string =
  '当前版本仅支持局域网私网连接，已拦截公网地址。请确保电脑与手机处于同一局域网并使用内网地址配对。';

const MSG_INVALID_PAYLOAD: string =
  '未能识别有效的 OpenCode 局域网二维码，请扫描 opencode pair 生成的二维码或直接输入内网地址。';

/**
 * 基于 @kit.ScanKit 默认界面的局域网配对扫码器（PRD 第 3.3 & 5.1 节）
 *
 * - 零 CAMERA / 相册权限声明，由系统托管默认扫码界面（scanTypes: [QR_CODE], enableAlbum: true）
 * - 纯解析函数 parsePayload 与系统 UI 调用彻底分离，便于 100% 单元测试覆盖
 */
export class PairingQrScanner {
  /**
   * 拉起系统默认界面扫描二维码（支持相册选图识码）并解析校验私网载荷
   */
  public static async scanFromSystemUi(context: common.Context): Promise<PairingScanOutcome> {
    if (!canIUse('SystemCapability.Multimedia.Scan.ScanBarcode')) {
      return {
        status: 'scan_error',
        candidateBaseUrls: [],
        userMessage: '当前设备不支持系统扫码服务，请展开下方表单手动输入局域网地址。'
      };
    }

    const options: scanBarcode.ScanOptions = {
      scanTypes: [scanCore.ScanType.QR_CODE],
      enableMultiMode: false,
      enableAlbum: true
    };

    try {
      const result: scanBarcode.ScanResult = await scanBarcode.startScanForResult(context, options);
      return PairingQrScanner.parsePayload(result.originalValue);
    } catch (err) {
      const bizErr: BusinessError = err as BusinessError;
      if (bizErr.code === SCAN_ERROR_CANCELED || bizErr.code === scanCore.ScanErrorCode.SCAN_SERVICE_CANCELED) {
        return {
          status: 'canceled',
          candidateBaseUrls: [],
          userMessage: ''
        };
      }
      return {
        status: 'scan_error',
        candidateBaseUrls: [],
        userMessage: `启动扫码失败（错误码 ${bizErr.code}），请改用局域网自动发现或手动输入地址。`
      };
    }
  }

  /**
   * 纯函数解析二维码文本载荷并执行 LanAddressGuard 纯局域网校验
   *
   * 兼容三种格式：
   * 1. OpenCode JSON: {"code":"...","urls":["http://192.168.1.10:4096", ...],"directory":"..."}
   * 2. 配对直连 URL: http://192.168.1.10:4096/auth/connect/<code>（或 /api/auth/connect/<code>）
   * 3. 纯局域网 Base URL: http://192.168.1.10:4096（或缺省 http:// 的 192.168.1.10:4096）
   */
  public static parsePayload(rawValue: string): PairingScanOutcome {
    const trimmed: string = rawValue.trim();
    if (trimmed.length === 0) {
      return {
        status: 'invalid_payload',
        candidateBaseUrls: [],
        userMessage: MSG_INVALID_PAYLOAD
      };
    }

    // 分支 1：JSON 对象载荷
    if (trimmed.startsWith('{') && trimmed.endsWith('}')) {
      return PairingQrScanner.parseJsonPayload(trimmed);
    }

    // 分支 2 & 3：单条 URL 载荷
    return PairingQrScanner.parseSingleUrlPayload(trimmed);
  }

  private static parseJsonPayload(jsonText: string): PairingScanOutcome {
    let dto: PairingQrPayloadDto;
    try {
      dto = JSON.parse(jsonText) as PairingQrPayloadDto;
    } catch {
      return {
        status: 'invalid_payload',
        candidateBaseUrls: [],
        userMessage: MSG_INVALID_PAYLOAD
      };
    }

    const rawCandidates: string[] = [];
    if (dto.urls !== undefined && Array.isArray(dto.urls)) {
      for (let i: number = 0; i < dto.urls.length; i++) {
        const item: string = dto.urls[i];
        if (typeof item === 'string' && item.trim().length > 0) {
          rawCandidates.push(item.trim());
        }
      }
    }
    if (typeof dto.url === 'string' && dto.url.trim().length > 0) {
      rawCandidates.push(dto.url.trim());
    }

    if (rawCandidates.length === 0) {
      return {
        status: 'invalid_payload',
        candidateBaseUrls: [],
        userMessage: MSG_INVALID_PAYLOAD
      };
    }

    let pairingCode: string | undefined =
      (typeof dto.code === 'string' && dto.code.trim().length > 0) ? dto.code.trim() : undefined;
    let authConnectPath: string | undefined = undefined;
    const directory: string | undefined =
      (typeof dto.directory === 'string' && dto.directory.trim().length > 0) ? dto.directory.trim() : undefined;

    const validLanUrls: string[] = [];
    const seenUrls: Set<string> = new Set<string>();
    let sawLoopback: boolean = false;
    let sawPublicBlocked: boolean = false;

    for (let i: number = 0; i < rawCandidates.length; i++) {
      const candidateRaw: string = rawCandidates[i];
      const withScheme: string = PairingQrScanner.ensureHttpSchemeIfHostLike(candidateRaw);
      // 先用 allowLoopback: true 区分公网拦截与回环地址
      const check: LanValidationResult = LanAddressGuard.validateUrl(withScheme, {
        allowLoopback: true
      });

      if (!check.allowed || check.endpoint === undefined) {
        if (check.reason === 'PUBLIC_ADDRESS_BLOCKED') {
          sawPublicBlocked = true;
        }
        continue;
      }

      if (check.endpoint.isLoopback) {
        sawLoopback = true;
        continue;
      }

      const extracted: ExtractedEndpointInfo = PairingQrScanner.extractBaseAndConnectCode(check.endpoint);
      if (pairingCode === undefined && extracted.pairingCode !== undefined) {
        pairingCode = extracted.pairingCode;
      }
      if (authConnectPath === undefined && extracted.authConnectPath !== undefined) {
        authConnectPath = extracted.authConnectPath;
      }

      if (!seenUrls.has(extracted.baseUrl)) {
        seenUrls.add(extracted.baseUrl);
        validLanUrls.push(extracted.baseUrl);
      }
    }

    if (validLanUrls.length > 0) {
      return {
        status: 'parsed',
        format: 'opencode_json',
        candidateBaseUrls: validLanUrls,
        pairingCode: pairingCode,
        authConnectPath: authConnectPath,
        directory: directory,
        userMessage: 'OK'
      };
    }

    if (sawLoopback && !sawPublicBlocked) {
      return {
        status: 'loopback_only',
        format: 'opencode_json',
        candidateBaseUrls: [],
        userMessage: MSG_LOOPBACK_ONLY
      };
    }

    if (sawPublicBlocked) {
      return {
        status: 'public_blocked',
        format: 'opencode_json',
        candidateBaseUrls: [],
        userMessage: MSG_PUBLIC_BLOCKED
      };
    }

    return {
      status: 'invalid_payload',
      candidateBaseUrls: [],
      userMessage: MSG_INVALID_PAYLOAD
    };
  }

  private static parseSingleUrlPayload(rawText: string): PairingScanOutcome {
    const withScheme: string = PairingQrScanner.ensureHttpSchemeIfHostLike(rawText);
    const check: LanValidationResult = LanAddressGuard.validateUrl(withScheme, {
      allowLoopback: true
    });

    if (!check.allowed || check.endpoint === undefined) {
      if (check.reason === 'PUBLIC_ADDRESS_BLOCKED') {
        return {
          status: 'public_blocked',
          candidateBaseUrls: [],
          userMessage: MSG_PUBLIC_BLOCKED
        };
      }
      return {
        status: 'invalid_payload',
        candidateBaseUrls: [],
        userMessage: MSG_INVALID_PAYLOAD
      };
    }

    if (check.endpoint.isLoopback) {
      return {
        status: 'loopback_only',
        candidateBaseUrls: [],
        userMessage: MSG_LOOPBACK_ONLY
      };
    }

    const extracted: ExtractedEndpointInfo = PairingQrScanner.extractBaseAndConnectCode(check.endpoint);
    const queryCode: string | undefined = PairingQrScanner.extractQueryParam(check.endpoint.search, 'code');
    const queryDir: string | undefined = PairingQrScanner.extractQueryParam(check.endpoint.search, 'directory');
    const finalCode: string | undefined = extracted.pairingCode ?? queryCode;
    const format: PairingPayloadFormat =
      extracted.pairingCode !== undefined ? 'auth_connect_url' : 'lan_base_url';

    return {
      status: 'parsed',
      format: format,
      candidateBaseUrls: [extracted.baseUrl],
      pairingCode: finalCode,
      authConnectPath: extracted.authConnectPath,
      directory: queryDir,
      userMessage: 'OK'
    };
  }

  /**
   * 从已验证的局域网端点中剥离 /auth/connect/<code>（及可选前缀路径），还原干净的 Base URL
   */
  private static extractBaseAndConnectCode(endpoint: ParsedLanEndpoint): ExtractedEndpointInfo {
    const pathname: string = endpoint.pathname;
    const markerIdx: number = pathname.indexOf(AUTH_CONNECT_MARKER);
    if (markerIdx < 0) {
      return {
        baseUrl: endpoint.normalizedBaseUrl
      };
    }

    let prefixPath: string = pathname.slice(0, markerIdx);
    // 若二维码路径为 /api/auth/connect/<code>，剥离末尾 /api 避免与默认 apiPrefix='/api' 重复叠加
    if (prefixPath.endsWith('/api')) {
      prefixPath = prefixPath.slice(0, prefixPath.length - 4);
    }
    while (prefixPath.length > 1 && prefixPath.endsWith('/')) {
      prefixPath = prefixPath.slice(0, prefixPath.length - 1);
    }

    const baseUrl: string = (prefixPath.length === 0 || prefixPath === '/')
      ? endpoint.normalizedOrigin
      : `${endpoint.normalizedOrigin}${prefixPath}`;

    const rawAfterMarker: string = pathname.slice(markerIdx + AUTH_CONNECT_MARKER.length);
    const nextSlash: number = rawAfterMarker.indexOf('/');
    const rawCodeSegment: string = nextSlash >= 0 ? rawAfterMarker.slice(0, nextSlash) : rawAfterMarker;
    let decodedCode: string = rawCodeSegment.trim();
    if (decodedCode.length > 0) {
      try {
        decodedCode = decodeURIComponent(decodedCode);
      } catch {
        // 保留原始片段
      }
    }

    return {
      baseUrl: baseUrl,
      pairingCode: decodedCode.length > 0 ? decodedCode : undefined,
      authConnectPath: pathname
    };
  }

  private static extractQueryParam(search: string, key: string): string | undefined {
    if (search.length <= 1 || !search.startsWith('?')) {
      return undefined;
    }
    const pairs: string[] = search.slice(1).split('&');
    for (let i: number = 0; i < pairs.length; i++) {
      const pair: string = pairs[i];
      const eqIdx: number = pair.indexOf('=');
      if (eqIdx <= 0) {
        continue;
      }
      const k: string = pair.slice(0, eqIdx);
      if (k === key) {
        const rawVal: string = pair.slice(eqIdx + 1);
        try {
          const decoded: string = decodeURIComponent(rawVal).trim();
          return decoded.length > 0 ? decoded : undefined;
        } catch {
          const fallback: string = rawVal.trim();
          return fallback.length > 0 ? fallback : undefined;
        }
      }
    }
    return undefined;
  }

  /**
   * 对形如 192.168.1.10:4096 或 macbook.local:4096 的无协议头文本补全 http://；
   * 若已含 :// 或明显不是主机地址（含空格/换行）则保持原样交由 LanAddressGuard 拒绝。
   */
  private static ensureHttpSchemeIfHostLike(raw: string): string {
    if (raw.indexOf('://') >= 0) {
      return raw;
    }
    for (let i: number = 0; i < raw.length; i++) {
      const ch: number = raw.charCodeAt(i);
      if (ch <= 0x20) {
        return raw;
      }
    }
    if (raw.indexOf('.') >= 0 || raw.startsWith('[') || raw.startsWith('localhost')) {
      return `http://${raw}`;
    }
    return raw;
  }
}

interface ExtractedEndpointInfo {
  baseUrl: string;
  pairingCode?: string;
  authConnectPath?: string;
}
