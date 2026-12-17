import { appNavigator } from '../navigation/AppNavigator';

@Builder
export function SettingsPageBuilder(): void {
  SettingsPage();
}

/**
 * 设置与局域网排错指南页（Phase 2 基础可用路由，完整连接控制与版本致谢在 Phase 4 完善）
 */
@ComponentV2
export struct SettingsPage {
  build() {
    NavDestination() {
      Scroll() {
        Column() {
          Column({ space: 16 }) {
            Column({ space: 10 }) {
              Text('局域网连接与排错指南')
                .fontSize(16)
                .fontWeight(FontWeight.Medium)
                .fontColor($r('sys.color.font_primary'))
                .width('100%')

              Text('1. 电脑端启动命令：请执行 opencode serve --hostname 0.0.0.0 --port 4096（或 opencode pair 生成局域网配对二维码），避免仅监听 127.0.0.1。')
                .fontSize(13)
                .lineHeight(20)
                .fontColor($r('sys.color.font_secondary'))
                .width('100%')

              Text('2. 网络环境确认：请确保手机与电脑接入同一局域网 Wi-Fi，且路由器未开启 AP 隔离 / 访客网络隔离。')
                .fontSize(13)
                .lineHeight(20)
                .fontColor($r('sys.color.font_secondary'))
                .width('100%')

              Text('3. 防火墙端口放行：请确认电脑系统防火墙已放行 OpenCode 服务端口（默认 4096）。')
                .fontSize(13)
                .lineHeight(20)
                .fontColor($r('sys.color.font_secondary'))
                .width('100%')

              Text('4. 纯局域网私网机制：本应用仅允许 RFC1918 私网、IPv6 ULA/链路本地与 *.local 主机连接，自动拦截一切公网 IP 与公网域名。')
                .fontSize(13)
                .lineHeight(20)
                .fontColor($r('sys.color.font_secondary'))
                .width('100%')
            }
            .width('100%')
            .padding(16)
            .borderRadius(16)
            .backgroundColor($r('sys.color.comp_background_list_card'))

            Column({ space: 8 }) {
              Text('本地数据与隐私说明')
                .fontSize(16)
                .fontWeight(FontWeight.Medium)
                .fontColor($r('sys.color.font_primary'))
                .width('100%')

              Text('所有局域网服务器档案仅保存在本机应用沙箱 RDB（S1），HTTP Basic Auth 密码与配对令牌加密保存在鸿蒙硬件级关键资产存储（AssetStoreKit）中，零公网上传，卸载应用后自动彻底销毁。')
                .fontSize(13)
                .lineHeight(20)
                .fontColor($r('sys.color.font_secondary'))
                .width('100%')

              Button('前往管理服务器连接', { type: ButtonType.Capsule, stateEffect: true })
                .width('100%')
                .constraintSize({ minHeight: 44 })
                .margin({ top: 8 })
                .onClick(() => {
                  appNavigator.pushConnect();
                })
            }
            .width('100%')
            .padding(16)
            .borderRadius(16)
            .backgroundColor($r('sys.color.comp_background_list_card'))
          }
          .width('100%')
          .constraintSize({ maxWidth: 560 })
          .padding({ left: 16, right: 16, top: 16, bottom: 28 })
        }
        .width('100%')
        .alignItems(HorizontalAlign.Center)
      }
      .width('100%')
      .height('100%')
      .scrollBar(BarState.Auto)
      .backgroundColor($r('sys.color.background_secondary'))
    }
    .title('设置与排错指南')
  }
}
