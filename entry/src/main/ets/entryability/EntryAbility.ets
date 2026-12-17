import { AbilityConstant, ConfigurationConstant, UIAbility, Want } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { KeyboardAvoidMode, window } from '@kit.ArkUI';
import { appSessionHost } from '../app/AppSessionHost';

const LOG_DOMAIN: number = 0x0D10;
const LOG_TAG: string = 'OpencodeEntry';

export default class EntryAbility extends UIAbility {
  onCreate(_want: Want, _launchParam: AbilityConstant.LaunchParam): void {
    hilog.info(LOG_DOMAIN, LOG_TAG, '%{public}s', 'EntryAbility onCreate: initializing AppSessionHost');

    try {
      this.context.getApplicationContext().setColorMode(ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET);
    } catch {
      // 保持跟随系统深浅色模式
    }

    // 初始化本地 RDB 主机档案仓库、绑定前后台状态监听，并后台触发冷启动静默重连（失败不弹阻断窗）
    appSessionHost.bootstrap(this.context).catch(() => {
      hilog.warn(LOG_DOMAIN, LOG_TAG, '%{public}s', 'Cold-start silent bootstrap finished with fallback');
    });
  }

  onDestroy(): void {
    hilog.info(LOG_DOMAIN, LOG_TAG, '%{public}s', 'EntryAbility onDestroy: disposing AppSessionHost');
    appSessionHost.dispose();
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    hilog.info(LOG_DOMAIN, LOG_TAG, '%{public}s', 'EntryAbility onWindowStageCreate');

    windowStage.loadContent('pages/Index', (err) => {
      if (err.code) {
        hilog.error(LOG_DOMAIN, LOG_TAG, 'Failed to load pages/Index. code=%{public}d', err.code);
        return;
      }

      // 启用 KeyboardAvoidMode.RESIZE（PRD 第 3.3.4 节），确保软键盘弹出时自动压缩视口上推底部表单/输入区
      try {
        const mainWin: window.Window = windowStage.getMainWindowSync();
        mainWin.getUIContext().setKeyboardAvoidMode(KeyboardAvoidMode.RESIZE);
      } catch {
        hilog.warn(LOG_DOMAIN, LOG_TAG, '%{public}s', 'Failed to apply KeyboardAvoidMode.RESIZE');
      }
    });
  }

  onWindowStageDestroy(): void {
    hilog.info(LOG_DOMAIN, LOG_TAG, '%{public}s', 'EntryAbility onWindowStageDestroy');
  }

  onForeground(): void {
    hilog.info(LOG_DOMAIN, LOG_TAG, '%{public}s', 'EntryAbility onForeground');
  }

  onBackground(): void {
    hilog.info(LOG_DOMAIN, LOG_TAG, '%{public}s', 'EntryAbility onBackground');
  }
}
