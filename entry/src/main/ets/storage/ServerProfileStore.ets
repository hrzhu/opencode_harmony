import { relationalStore } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import {
  AuthScheme,
  DEFAULT_API_PREFIX,
  ServerProfile,
  UpsertServerProfileInput
} from 'core_model';
import { CredentialVault, LanAddressGuard } from 'core_net';

const LOG_DOMAIN: number = 0x0D11;
const LOG_TAG: string = 'ServerProfileStore';
const RDB_DATABASE_NAME: string = 'opencode_remote_v1.db';
const TABLE_SERVER_PROFILES: string = 'server_profiles';

const COL_SERVER_ID: string = 'server_id';
const COL_DISPLAY_NAME: string = 'display_name';
const COL_BASE_URL: string = 'base_url';
const COL_DIRECTORY: string = 'directory';
const COL_API_PREFIX: string = 'api_prefix';
const COL_AUTH_SCHEME: string = 'auth_scheme';
const COL_USERNAME: string = 'username';
const COL_LAST_CONNECTED_AT: string = 'last_connected_at';
const COL_CREATED_AT: string = 'created_at';

const CREATE_TABLE_SQL: string = `
CREATE TABLE IF NOT EXISTS ${TABLE_SERVER_PROFILES} (
  ${COL_SERVER_ID} TEXT PRIMARY KEY NOT NULL,
  ${COL_DISPLAY_NAME} TEXT NOT NULL,
  ${COL_BASE_URL} TEXT NOT NULL UNIQUE,
  ${COL_DIRECTORY} TEXT NOT NULL DEFAULT '',
  ${COL_API_PREFIX} TEXT NOT NULL DEFAULT '/api',
  ${COL_AUTH_SCHEME} TEXT NOT NULL DEFAULT 'none',
  ${COL_USERNAME} TEXT NOT NULL DEFAULT '',
  ${COL_LAST_CONNECTED_AT} INTEGER NOT NULL DEFAULT 0,
  ${COL_CREATED_AT} INTEGER NOT NULL DEFAULT 0
)`;

const CREATE_INDEX_SQL: string = `
CREATE INDEX IF NOT EXISTS idx_server_profiles_last_connected
ON ${TABLE_SERVER_PROFILES} (${COL_LAST_CONNECTED_AT} DESC)`;

/**
 * 局域网服务器档案持久化仓库（PRD 第 5.1 & 7 节）
 *
 * - 基于 @kit.ArkData relationalStore（SecurityLevel.S1），不含任何密码明文
 * - 按归一化 base_url 幂等存储，复用同一 serverId 防止 AssetStoreKit 凭据键分裂
 * - 所有查询在 try...finally 中调用 resultSet.close()，彻底杜绝 SQLite 句柄泄漏
 * - 删除主机档案时级联调用 CredentialVault.remove(serverId) 清理硬件安全区密钥
 */
export class ServerProfileStore {
  private readonly credentialVault: CredentialVault;
  private rdbStore: relationalStore.RdbStore | undefined = undefined;
  private initPromise: Promise<relationalStore.RdbStore> | undefined = undefined;

  constructor(credentialVault: CredentialVault) {
    this.credentialVault = credentialVault;
  }

  /**
   * 初始化本地 RDB 表结构（幂等单飞）
   */
  public async init(context: common.Context): Promise<void> {
    await this.ensureStore(context);
  }

  /**
   * 是否已完成 RDB 初始化
   */
  public isInitialized(): boolean {
    return this.rdbStore !== undefined;
  }

  /**
   * 按最近连接时间倒序读取全部已保存局域网服务器档案
   */
  public async listProfiles(): Promise<ServerProfile[]> {
    const store: relationalStore.RdbStore = this.requireStore();
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates(TABLE_SERVER_PROFILES);
    predicates.orderByDesc(COL_LAST_CONNECTED_AT);
    predicates.orderByDesc(COL_CREATED_AT);

    let rs: relationalStore.ResultSet;
    try {
      rs = await store.query(predicates);
    } catch (err) {
      const bizErr: BusinessError = err as BusinessError;
      hilog.error(LOG_DOMAIN, LOG_TAG, 'listProfiles query failed, code=%{public}d', bizErr.code ?? -1);
      throw new Error(`读取已保存主机列表失败 (code=${bizErr.code ?? -1})`);
    }
    try {
      const list: ServerProfile[] = [];
      while (rs.goToNextRow()) {
        list.push(ServerProfileStore.mapRowToProfile(rs));
      }
      return list;
    } catch (err) {
      const bizErr: BusinessError = err as BusinessError;
      hilog.error(LOG_DOMAIN, LOG_TAG, 'listProfiles row iteration failed, code=%{public}d', bizErr.code ?? -1);
      throw new Error(`解析已保存主机列表失败 (code=${bizErr.code ?? -1})`);
    } finally {
      try {
        rs.close();
      } catch {
        // 忽略重复关闭异常
      }
    }
  }

  /**
   * 获取最近一次成功连接过的服务器档案（供冷启动静默重连）
   */
  public async getMostRecentProfile(): Promise<ServerProfile | undefined> {
    const profiles: ServerProfile[] = await this.listProfiles();
    for (let i: number = 0; i < profiles.length; i++) {
      if (profiles[i].lastConnectedAt > 0) {
        return profiles[i];
      }
    }
    return profiles.length > 0 ? profiles[0] : undefined;
  }

  /**
   * 按归一化 base_url 查找已有服务器档案
   */
  public async findByBaseUrl(rawBaseUrl: string): Promise<ServerProfile | undefined> {
    const normalizedBaseUrl: string = LanAddressGuard.normalizeBaseUrl(rawBaseUrl, {
      allowLoopback: true
    });
    const store: relationalStore.RdbStore = this.requireStore();
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates(TABLE_SERVER_PROFILES);
    predicates.equalTo(COL_BASE_URL, normalizedBaseUrl);

    let rs: relationalStore.ResultSet;
    try {
      rs = await store.query(predicates);
    } catch (err) {
      const bizErr: BusinessError = err as BusinessError;
      hilog.error(LOG_DOMAIN, LOG_TAG, 'findByBaseUrl query failed, code=%{public}d', bizErr.code ?? -1);
      throw new Error(`查询主机档案失败 (code=${bizErr.code ?? -1})`);
    }
    try {
      if (rs.goToNextRow()) {
        return ServerProfileStore.mapRowToProfile(rs);
      }
      return undefined;
    } catch (err) {
      const bizErr: BusinessError = err as BusinessError;
      hilog.error(LOG_DOMAIN, LOG_TAG, 'findByBaseUrl row read failed, code=%{public}d', bizErr.code ?? -1);
      throw new Error(`读取主机档案失败 (code=${bizErr.code ?? -1})`);
    } finally {
      try {
        rs.close();
      } catch {
        // 忽略重复关闭异常
      }
    }
  }

  /**
   * 按 serverId 查找服务器档案
   */
  public async findById(serverId: string): Promise<ServerProfile | undefined> {
    const trimmedId: string = serverId.trim();
    if (trimmedId.length === 0) {
      return undefined;
    }
    const store: relationalStore.RdbStore = this.requireStore();
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates(TABLE_SERVER_PROFILES);
    predicates.equalTo(COL_SERVER_ID, trimmedId);

    let rs: relationalStore.ResultSet;
    try {
      rs = await store.query(predicates);
    } catch (err) {
      const bizErr: BusinessError = err as BusinessError;
      hilog.error(LOG_DOMAIN, LOG_TAG, 'findById query failed, code=%{public}d', bizErr.code ?? -1);
      throw new Error(`按 ID 查询主机档案失败 (code=${bizErr.code ?? -1})`);
    }
    try {
      if (rs.goToNextRow()) {
        return ServerProfileStore.mapRowToProfile(rs);
      }
      return undefined;
    } catch (err) {
      const bizErr: BusinessError = err as BusinessError;
      hilog.error(LOG_DOMAIN, LOG_TAG, 'findById row read failed, code=%{public}d', bizErr.code ?? -1);
      throw new Error(`按 ID 读取主机档案失败 (code=${bizErr.code ?? -1})`);
    } finally {
      try {
        rs.close();
      } catch {
        // 忽略重复关闭异常
      }
    }
  }

  /**
   * 按归一化 base_url 幂等新增或更新服务器档案，始终复用已有记录的 serverId
   */
  public async upsertProfile(
    input: UpsertServerProfileInput,
    markConnectedNow: boolean = false
  ): Promise<ServerProfile> {
    const store: relationalStore.RdbStore = this.requireStore();
    const normalizedBaseUrl: string = LanAddressGuard.normalizeBaseUrl(input.baseUrl, {
      allowLoopback: true
    });
    const now: number = Date.now();

    const existingByUrl: ServerProfile | undefined = await this.findByBaseUrl(normalizedBaseUrl);
    const existingById: ServerProfile | undefined =
      (existingByUrl === undefined && input.serverId !== undefined && input.serverId.trim().length > 0)
        ? await this.findById(input.serverId)
        : undefined;
    const existing: ServerProfile | undefined = existingByUrl ?? existingById;

    const resolvedServerId: string = existing !== undefined
      ? existing.serverId
      : ((input.serverId !== undefined && input.serverId.trim().length > 0)
          ? input.serverId.trim()
          : ServerProfileStore.deriveDeterministicServerId(normalizedBaseUrl));

    const trimmedName: string = input.displayName.trim();
    const fallbackName: string = ServerProfileStore.deriveDefaultDisplayName(normalizedBaseUrl);
    const resolvedName: string = trimmedName.length > 0
      ? trimmedName
      : (existing !== undefined && existing.displayName.length > 0 ? existing.displayName : fallbackName);

    const resolvedDir: string = input.directory !== undefined ? input.directory.trim() : (existing?.directory ?? '');
    const resolvedPrefix: string = input.apiPrefix !== undefined
      ? ServerProfileStore.normalizeApiPrefix(input.apiPrefix)
      : (existing?.apiPrefix ?? DEFAULT_API_PREFIX);
    const resolvedScheme: AuthScheme = ServerProfileStore.normalizeAuthScheme(input.authScheme);
    const resolvedUsername: string = resolvedScheme === 'basic'
      ? (input.username !== undefined ? input.username.trim() : (existing?.username ?? ''))
      : '';
    const resolvedCreatedAt: number = existing !== undefined && existing.createdAt > 0 ? existing.createdAt : now;
    const resolvedLastConnectedAt: number = markConnectedNow
      ? now
      : (existing !== undefined ? existing.lastConnectedAt : 0);

    const bucket: relationalStore.ValuesBucket = {
      'server_id': resolvedServerId,
      'display_name': resolvedName,
      'base_url': normalizedBaseUrl,
      'directory': resolvedDir,
      'api_prefix': resolvedPrefix,
      'auth_scheme': resolvedScheme,
      'username': resolvedUsername,
      'last_connected_at': resolvedLastConnectedAt,
      'created_at': resolvedCreatedAt
    };

    try {
      if (existing !== undefined) {
        const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates(TABLE_SERVER_PROFILES);
        predicates.equalTo(COL_SERVER_ID, existing.serverId);
        await store.update(bucket, predicates);
      } else {
        await store.insert(TABLE_SERVER_PROFILES, bucket);
      }
    } catch (err) {
      const bizErr: BusinessError = err as BusinessError;
      hilog.error(LOG_DOMAIN, LOG_TAG, 'upsertProfile write failed, code=%{public}d', bizErr.code ?? -1);
      throw new Error(`保存主机档案失败 (code=${bizErr.code ?? -1})`);
    }

    const saved: ServerProfile = {
      serverId: resolvedServerId,
      displayName: resolvedName,
      baseUrl: normalizedBaseUrl,
      directory: resolvedDir.length > 0 ? resolvedDir : undefined,
      apiPrefix: resolvedPrefix,
      authScheme: resolvedScheme,
      username: resolvedUsername.length > 0 ? resolvedUsername : undefined,
      lastConnectedAt: resolvedLastConnectedAt,
      createdAt: resolvedCreatedAt
    };
    return saved;
  }

  /**
   * 刷新指定主机的最近成功连接时间戳
   */
  public async touchLastConnected(serverId: string, timestampMs: number = Date.now()): Promise<void> {
    const trimmedId: string = serverId.trim();
    if (trimmedId.length === 0) {
      return;
    }
    const store: relationalStore.RdbStore = this.requireStore();
    const bucket: relationalStore.ValuesBucket = {
      'last_connected_at': timestampMs
    };
    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates(TABLE_SERVER_PROFILES);
    predicates.equalTo(COL_SERVER_ID, trimmedId);
    try {
      await store.update(bucket, predicates);
    } catch (err) {
      const bizErr: BusinessError = err as BusinessError;
      hilog.error(LOG_DOMAIN, LOG_TAG, 'touchLastConnected update failed, code=%{public}d', bizErr.code ?? -1);
      throw new Error(`更新主机最近连接时间失败 (code=${bizErr.code ?? -1})`);
    }
  }

  /**
   * 删除指定主机档案，并强制级联清理 AssetStoreKit 硬件安全区中的关联凭据
   */
  public async deleteProfile(serverId: string): Promise<void> {
    const trimmedId: string = serverId.trim();
    if (trimmedId.length === 0) {
      return;
    }
    const store: relationalStore.RdbStore = this.requireStore();

    // 先清理硬件安全区凭据（幂等，若失败则直接抛错阻断，避免孤儿密钥残留）
    await this.credentialVault.remove(trimmedId);

    const predicates: relationalStore.RdbPredicates = new relationalStore.RdbPredicates(TABLE_SERVER_PROFILES);
    predicates.equalTo(COL_SERVER_ID, trimmedId);
    try {
      await store.delete(predicates);
    } catch (err) {
      const bizErr: BusinessError = err as BusinessError;
      hilog.error(LOG_DOMAIN, LOG_TAG, 'deleteProfile RDB delete failed, code=%{public}d', bizErr.code ?? -1);
      throw new Error(`删除主机档案记录失败 (code=${bizErr.code ?? -1})`);
    }
  }

  /**
   * 基于归一化 baseUrl 派生确定性且满足 AssetStore 别名长度约束的 serverId（纯函数，便于测试）
   */
  public static deriveDeterministicServerId(normalizedBaseUrl: string): string {
    // 双 32-bit FNV-1a 摘要拼接，确保确定性、无特殊字符且长度固定短小
    let h1: number = 0x811c9dc5;
    let h2: number = 0x01000193;
    for (let i: number = 0; i < normalizedBaseUrl.length; i++) {
      const ch: number = normalizedBaseUrl.charCodeAt(i);
      h1 ^= ch;
      h1 = Math.imul(h1, 0x01000193) >>> 0;
      h2 ^= (ch + i);
      h2 = Math.imul(h2, 0x85ebca6b) >>> 0;
    }
    const hex1: string = h1.toString(16).padStart(8, '0');
    const hex2: string = h2.toString(16).padStart(8, '0');
    return `srv_${hex1}${hex2}`;
  }

  /**
   * 从归一化 baseUrl 提取易读的默认主机显示名称（如 192.168.1.10:4096）
   */
  public static deriveDefaultDisplayName(normalizedBaseUrl: string): string {
    const idx: number = normalizedBaseUrl.indexOf('://');
    if (idx >= 0 && idx + 3 < normalizedBaseUrl.length) {
      return normalizedBaseUrl.slice(idx + 3);
    }
    return normalizedBaseUrl;
  }

  private async ensureStore(context: common.Context): Promise<relationalStore.RdbStore> {
    if (this.rdbStore !== undefined) {
      return this.rdbStore;
    }
    if (this.initPromise !== undefined) {
      return await this.initPromise;
    }

    const config: relationalStore.StoreConfig = {
      name: RDB_DATABASE_NAME,
      securityLevel: relationalStore.SecurityLevel.S1,
      encrypt: false
    };

    const openTask: Promise<relationalStore.RdbStore> = (async (): Promise<relationalStore.RdbStore> => {
      const store: relationalStore.RdbStore = await relationalStore.getRdbStore(context, config);
      await store.executeSql(CREATE_TABLE_SQL);
      await store.executeSql(CREATE_INDEX_SQL);
      this.rdbStore = store;
      return store;
    })();

    this.initPromise = openTask;
    try {
      return await openTask;
    } catch (err) {
      this.initPromise = undefined;
      throw err instanceof Error ? err : new Error('初始化本地主机档案数据库失败');
    }
  }

  private requireStore(): relationalStore.RdbStore {
    if (this.rdbStore === undefined) {
      throw new Error('ServerProfileStore 尚未初始化，请先在 EntryAbility.onCreate 调用 init(context)');
    }
    return this.rdbStore;
  }

  private static mapRowToProfile(rs: relationalStore.ResultSet): ServerProfile {
    try {
      const serverId: string = rs.getString(rs.getColumnIndex(COL_SERVER_ID));
      const displayName: string = rs.getString(rs.getColumnIndex(COL_DISPLAY_NAME));
      const baseUrl: string = rs.getString(rs.getColumnIndex(COL_BASE_URL));
      const directoryRaw: string = rs.getString(rs.getColumnIndex(COL_DIRECTORY));
      const apiPrefixRaw: string = rs.getString(rs.getColumnIndex(COL_API_PREFIX));
      const authSchemeRaw: string = rs.getString(rs.getColumnIndex(COL_AUTH_SCHEME));
      const usernameRaw: string = rs.getString(rs.getColumnIndex(COL_USERNAME));
      const lastConnectedAt: number = rs.getLong(rs.getColumnIndex(COL_LAST_CONNECTED_AT));
      const createdAt: number = rs.getLong(rs.getColumnIndex(COL_CREATED_AT));

      return {
        serverId: serverId,
        displayName: displayName,
        baseUrl: baseUrl,
        directory: directoryRaw.length > 0 ? directoryRaw : undefined,
        apiPrefix: ServerProfileStore.normalizeApiPrefix(apiPrefixRaw),
        authScheme: ServerProfileStore.normalizeAuthScheme(authSchemeRaw),
        username: usernameRaw.length > 0 ? usernameRaw : undefined,
        lastConnectedAt: lastConnectedAt,
        createdAt: createdAt
      };
    } catch (err) {
      const bizErr: BusinessError = err as BusinessError;
      hilog.error(LOG_DOMAIN, LOG_TAG, 'mapRowToProfile failed, code=%{public}d', bizErr.code ?? -1);
      throw new Error(`反序列化主机档案行失败 (code=${bizErr.code ?? -1})`);
    }
  }

  private static normalizeAuthScheme(raw: string): AuthScheme {
    if (raw === 'basic' || raw === 'bearer') {
      return raw;
    }
    return 'none';
  }

  private static normalizeApiPrefix(raw: string): string {
    const trimmed: string = raw.trim();
    if (trimmed.length === 0 || trimmed === '/') {
      return '';
    }
    let normalized: string = trimmed.startsWith('/') ? trimmed : `/${trimmed}`;
    while (normalized.length > 1 && normalized.endsWith('/')) {
      normalized = normalized.slice(0, normalized.length - 1);
    }
    return normalized;
  }
}
