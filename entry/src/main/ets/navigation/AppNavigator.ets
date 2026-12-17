import {
  ChatRouteParam,
  ConnectRouteParam,
  DiffRouteParam,
  RouteNames,
  SettingsRouteParam
} from './RouteNames';

/**
 * 全局导航控制器封装（PRD 第 3.1 节）
 *
 * v1 显式锁定 NavigationMode.Stack（纯手机单栏 + 折叠屏展开态安全居中），
 * 通过 ENABLE_SPLIT_LAYOUT = false 预留后续平板双栏零重构扩展开关。
 */
export class AppNavigator {
  public static readonly ENABLE_SPLIT_LAYOUT: boolean = false;

  public readonly pathStack: NavPathStack = new NavPathStack();

  /**
   * 获取当前 Navigation 模式（v1 固定返回 NavigationMode.Stack）
   */
  public getNavigationMode(): NavigationMode {
    return AppNavigator.ENABLE_SPLIT_LAYOUT ? NavigationMode.Auto : NavigationMode.Stack;
  }

  /**
   * 跳转至局域网连接与配对页（若已在栈顶则不重复压栈）
   */
  public pushConnect(param?: ConnectRouteParam): void {
    if (this.getTopRouteName() === RouteNames.CONNECT) {
      return;
    }
    const payload: ConnectRouteParam = param ?? {};
    this.pathStack.pushPathByName(RouteNames.CONNECT, payload, true);
  }

  /**
   * 跳转至指定会话页面（若当前已在栈顶会话页则替换，否则压栈）
   */
  public openChat(param: ChatRouteParam): void {
    if (this.getTopRouteName() === RouteNames.CHAT) {
      this.pathStack.replacePathByName(RouteNames.CHAT, param, true);
      return;
    }
    this.pathStack.pushPathByName(RouteNames.CHAT, param, true);
  }

  /**
   * 跳转至会话代码变更 Diff 页
   */
  public pushDiff(param: DiffRouteParam): void {
    if (this.getTopRouteName() === RouteNames.DIFF) {
      return;
    }
    this.pathStack.pushPathByName(RouteNames.DIFF, param, true);
  }

  /**
   * 跳转至设置与局域网排错指南页
   */
  public pushSettings(param?: SettingsRouteParam): void {
    if (this.getTopRouteName() === RouteNames.SETTINGS) {
      return;
    }
    const payload: SettingsRouteParam = param ?? {};
    this.pathStack.pushPathByName(RouteNames.SETTINGS, payload, true);
  }

  /**
   * 返回上一级页面
   */
  public pop(): void {
    if (this.pathStack.size() > 0) {
      this.pathStack.pop(true);
    }
  }

  /**
   * 清空二级页面栈回到首页会话列表
   */
  public popToRoot(): void {
    if (this.pathStack.size() > 0) {
      this.pathStack.clear(true);
    }
  }

  /**
   * 获取当前栈顶路由名称
   */
  public getTopRouteName(): string | undefined {
    const names: Array<string> = this.pathStack.getAllPathName();
    if (names.length === 0) {
      return undefined;
    }
    return names[names.length - 1];
  }
}

export const appNavigator: AppNavigator = new AppNavigator();
