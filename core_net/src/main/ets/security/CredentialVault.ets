import { asset } from '@kit.AssetStoreKit';
import { util } from '@kit.ArkTS';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import {
  AuthScheme,
  DEFAULT_BASIC_AUTH_USERNAME,
  ServerCredential
} from 'core_model';

const LOG_DOMAIN: number = 0x0002;
const LOG_TAG: string = 'CredentialVault';
const CREDENTIAL_ALIAS_PREFIX: string = 'opencode:cred:v1:';
const MAX_ASSET_SECRET_BYTES: number = 1024;
const MAX_ASSET_ALIAS_BYTES: number = 256;

/**
 * 凭据请求头注入提供者抽象（避免明文密码在网络层与 UI 层之间裸传）
 */
export interface IAuthHeaderProvider {
  buildAuthHeader(serverId: string): Promise<string | undefined>;
}

/**
 * 基于 @kit.AssetStoreKit 的硬件级凭据安全存储（PRD 第 5.2 节）
 *
 * 安全约束：
 * - 别名格式固定为 opencode:cred:v1:<serverId>
 * - ACCESSIBILITY = DEVICE_FIRST_UNLOCKED
 * - CONFLICT_RESOLUTION = OVERWRITE
 * - 严禁开启 IS_PERSISTENT（无需 STORE_PERSISTENT_DATA 权限，卸载应用自动清除）
 * - 严禁在任何日志或异常信息中输出密码明文或 Authorization 头
 */
export class CredentialVault implements IAuthHeaderProvider {
  private readonly encoder: util.TextEncoder = util.TextEncoder.create('utf-8');
  private readonly decoder: util.TextDecoder = util.TextDecoder.create('utf-8', { ignoreBOM: true });
  private readonly base64Helper: util.Base64Helper = new util.Base64Helper();

  /**
   * 将服务器鉴权凭据加密写入硬件安全区
   */
  public async save(serverId: string, credential: ServerCredential): Promise<void> {
    const normalizedId: string = serverId.trim();
    if (normalizedId.length === 0) {
      throw new Error('CredentialVault.save: serverId 不能为空');
    }

    if (credential.scheme === 'none' || credential.secret.length === 0) {
      await this.remove(normalizedId);
      return;
    }

    const aliasBytes: Uint8Array = this.encodeAlias(normalizedId);
    const payload: ServerCredential = {
      scheme: credential.scheme,
      username: credential.username,
      secret: credential.secret,
      updatedAt: credential.updatedAt > 0 ? credential.updatedAt : Date.now()
    };
    const serialized: string = JSON.stringify(payload);
    const secretBytes: Uint8Array = this.encodeUtf8(serialized);

    if (secretBytes.byteLength === 0 || secretBytes.byteLength >= MAX_ASSET_SECRET_BYTES) {
      throw new Error('CredentialVault.save: 凭据载荷大小超出 AssetStore 安全上限（< 1024 字节）');
    }

    const attrs: asset.AssetMap = new Map<asset.Tag, asset.Value>();
    attrs.set(asset.Tag.ALIAS, aliasBytes);
    attrs.set(asset.Tag.SECRET, secretBytes);
    attrs.set(asset.Tag.ACCESSIBILITY, asset.Accessibility.DEVICE_FIRST_UNLOCKED);
    attrs.set(asset.Tag.CONFLICT_RESOLUTION, asset.ConflictResolution.OVERWRITE);

    try {
      await asset.add(attrs);
    } catch (err) {
      const bizErr: BusinessError = err as BusinessError;
      hilog.error(LOG_DOMAIN, LOG_TAG, 'Failed to save credential to AssetStore, code=%{public}d', bizErr.code ?? -1);
      throw new Error(`CredentialVault.save: 写入硬件安全区凭据失败 (code=${bizErr.code})`);
    }
  }

  /**
   * 从硬件安全区读取指定主机的凭据；若不存在则返回 undefined
   */
  public async load(serverId: string): Promise<ServerCredential | undefined> {
    const normalizedId: string = serverId.trim();
    if (normalizedId.length === 0) {
      return undefined;
    }

    const aliasBytes: Uint8Array = this.encodeAlias(normalizedId);
    const query: asset.AssetMap = new Map<asset.Tag, asset.Value>();
    query.set(asset.Tag.ALIAS, aliasBytes);
    query.set(asset.Tag.RETURN_TYPE, asset.ReturnType.ALL);

    try {
      const results: Array<asset.AssetMap> = await asset.query(query);
      if (results.length === 0) {
        return undefined;
      }
      const secretVal: asset.Value | undefined = results[0].get(asset.Tag.SECRET);
      if (!(secretVal instanceof Uint8Array) || secretVal.byteLength === 0) {
        return undefined;
      }
      const jsonText: string = this.decoder.decodeToString(secretVal);
      const parsed: ServerCredential = JSON.parse(jsonText) as ServerCredential;
      if (!this.isValidScheme(parsed.scheme) || typeof parsed.secret !== 'string') {
        return undefined;
      }
      return parsed;
    } catch (err) {
      const bizErr: BusinessError = err as BusinessError;
      if (bizErr.code === asset.ErrorCode.NOT_FOUND) {
        return undefined;
      }
      throw new Error(`CredentialVault.load: 读取硬件安全区凭据失败 (code=${bizErr.code})`);
    }
  }

  /**
   * 从硬件安全区删除指定主机的凭据（不存在时幂等成功）
   */
  public async remove(serverId: string): Promise<void> {
    const normalizedId: string = serverId.trim();
    if (normalizedId.length === 0) {
      return;
    }

    const aliasBytes: Uint8Array = this.encodeAlias(normalizedId);
    const query: asset.AssetMap = new Map<asset.Tag, asset.Value>();
    query.set(asset.Tag.ALIAS, aliasBytes);

    try {
      await asset.remove(query);
    } catch (err) {
      const bizErr: BusinessError = err as BusinessError;
      if (bizErr.code === asset.ErrorCode.NOT_FOUND) {
        return;
      }
      throw new Error(`CredentialVault.remove: 清除硬件安全区凭据失败 (code=${bizErr.code})`);
    }
  }

  /**
   * 直接在安全区内构造 HTTP Authorization 请求头，避免密码明文外泄至上层
   */
  public async buildAuthHeader(serverId: string): Promise<string | undefined> {
    const credential: ServerCredential | undefined = await this.load(serverId);
    if (credential === undefined) {
      return undefined;
    }
    return this.formatAuthorizationHeader(credential);
  }

  /**
   * 将内存态凭据编码为 HTTP Authorization 头（供首次探测验证后落盘前使用，严禁打印返回值）
   */
  public formatAuthorizationHeader(credential: ServerCredential): string | undefined {
    if (credential.scheme === 'none' || credential.secret.length === 0) {
      return undefined;
    }
    if (credential.scheme === 'bearer') {
      return `Bearer ${credential.secret}`;
    }
    if (credential.scheme === 'basic') {
      const username: string =
        (credential.username !== undefined && credential.username.trim().length > 0)
          ? credential.username.trim()
          : DEFAULT_BASIC_AUTH_USERNAME;
      const rawPair: string = `${username}:${credential.secret}`;
      const pairBytes: Uint8Array = this.encodeUtf8(rawPair);
      const encoded: string = this.base64Helper.encodeToStringSync(pairBytes, util.Type.BASIC);
      return `Basic ${encoded}`;
    }
    return undefined;
  }

  private encodeAlias(serverId: string): Uint8Array {
    const alias: string = `${CREDENTIAL_ALIAS_PREFIX}${serverId}`;
    const aliasBytes: Uint8Array = this.encodeUtf8(alias);
    if (aliasBytes.byteLength === 0 || aliasBytes.byteLength > MAX_ASSET_ALIAS_BYTES) {
      throw new Error('CredentialVault: serverId 别名长度非法');
    }
    return aliasBytes;
  }

  private encodeUtf8(input: string): Uint8Array {
    if (input.length === 0) {
      return new Uint8Array(0);
    }
    return this.encoder.encodeInto(input);
  }

  private isValidScheme(scheme: AuthScheme): boolean {
    return scheme === 'none' || scheme === 'basic' || scheme === 'bearer';
  }
}
