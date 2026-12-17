/**
 * OpenCode 服务端鉴权方案
 * - none: 无密码局域网直连
 * - basic: HTTP Basic Auth（默认用户名 opencode）
 * - bearer: 配对令牌 Bearer Token
 */
export type AuthScheme = 'none' | 'basic' | 'bearer';

/**
 * 默认 Basic Auth 用户名（遵循 OpenCode 服务端约定）
 */
export const DEFAULT_BASIC_AUTH_USERNAME: string = 'opencode';

/**
 * 默认 OpenCode 局域网服务端口
 */
export const DEFAULT_OPENCODE_PORT: number = 4096;

/**
 * 默认 OpenCode REST / SSE API 路由前缀（避免命中无前缀 Web SPA HTML）
 */
export const DEFAULT_API_PREFIX: string = '/api';

/**
 * 保存在硬件安全区（AssetStoreKit）中的极简凭据模型
 * 序列化后字节长度严格小于 1024 字节
 */
export interface ServerCredential {
  scheme: AuthScheme;
  username?: string;
  secret: string;
  updatedAt: number;
}

/**
 * 保存在本地 RDB 中的局域网服务器档案模型（不含密码明文）
 */
export interface ServerProfile {
  serverId: string;
  displayName: string;
  baseUrl: string;
  directory?: string;
  apiPrefix?: string;
  authScheme: AuthScheme;
  username?: string;
  lastConnectedAt: number;
  createdAt: number;
}

/**
 * 新建或更新服务器档案的输入参数
 */
export interface UpsertServerProfileInput {
  serverId?: string;
  displayName: string;
  baseUrl: string;
  directory?: string;
  apiPrefix?: string;
  authScheme: AuthScheme;
  username?: string;
}
