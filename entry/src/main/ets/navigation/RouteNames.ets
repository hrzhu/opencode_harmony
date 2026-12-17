/**
 * 系统路由表名称与路由参数契约（严格无 any，匹配 route_map.json）
 */
export class RouteNames {
  public static readonly CONNECT: string = 'ConnectPage';
  public static readonly CHAT: string = 'ChatPage';
  public static readonly DIFF: string = 'DiffPage';
  public static readonly SETTINGS: string = 'SettingsPage';
}

/**
 * 跳转至连接页的可选路由参数
 */
export interface ConnectRouteParam {
  prefillBaseUrl?: string;
  expandManualForm?: boolean;
  reasonMessage?: string;
}

/**
 * 跳转至会话对话页的路由参数（Phase 3 完整实现 ChatPage 时直接复用）
 */
export interface ChatRouteParam {
  sessionId: string;
  title?: string;
  directory?: string;
}

/**
 * 跳转至代码变更 Diff 页的路由参数（Phase 4 完整实现 DiffPage 时直接复用）
 */
export interface DiffRouteParam {
  sessionId: string;
  title?: string;
}

/**
 * 跳转至设置与排错指南页的可选路由参数（Phase 4 完整实现 SettingsPage 时直接复用）
 */
export interface SettingsRouteParam {
  focusTroubleshooting?: boolean;
}
