\# Opencode Remote（v1.0）产品需求文档（PRD）



> \*\*应用名称\*\*：Opencode Remote（桌面图标名与系统应用名统一）

> \*\*文档状态\*\*：v1.0.9 会话级模型切换增强同步稿（面向 Antigravity AI 编码执行）

> \*\*移植参考\*\*：`https://github.com/anomalyco/opencode-mobile/tree/android/v0.9.9`

> \*\*开发环境与版本\*\*：Windows + DevEco Studio 26.0.1 ｜ `targetSdkVersion: 6.0.1(26)` ｜ `compatibleSdkVersion: 6.0.0(20)`（最低支持鸿蒙 API 20）

> \*\*设备范围\*\*：v1 仅手机端（`deviceTypes: \["phone"]`），兼顾折叠屏展开态安全适配，预留后续平板双栏扩展能力



\---



\## 1. AI 编码协同与工程纪律（Antigravity 必读）



本章节为强制执行规则，编码 Agent（Antigravity）在规划、写码、重构、提交及验收全流程必须严格遵守。



\### 1.1 必选参考 Skill 与调用规范



本项目根目录 `.agent/skills/` 中已预置以下两套技能库，编码前必须先检索并遵循其规范：



1\. \*\*HarmonyOS NEXT API 技能库\*\*：`https://github.com/linhay/harmony-next.skills`（`harmony-next`）

&#x20;  \* 覆盖 HarmonyOS NEXT API 12–26 的离线 ArkTS/ArkUI/NDK 接口参考与构建调试规范，严禁凭模型记忆臆造模块名、枚举值或过时 API。

&#x20;  \* 查阅 API 时遵守渐进式检索路径：`SKILL.md` -> `KITS.md` / `TASK\_MAP.md` -> `INDEX.md` / `JsEtsAPIReference/INDEX.md`，命中后再读取对应的目标文档确认接口签名与 API 20 可用性。

&#x20;  \* 凡涉及高于 API 20 引入的接口，必须替换为 API 20 等价能力，或使用 `canIUse` 做运行时降级保护，严禁关闭 DevEco Studio 的高版本 API 兼容性检查。

2\. \*\*HarmonyOS UI 与动效设计技能库\*\*：`https://github.com/dososo/HarmonyOS-Design`

&#x20;  \* \*\*界面与交互实现\*\*：遵循主技能 `harmonyos-design`，优先复用鸿蒙系统原生控件交互、语义色值与转场能力，禁止直接照搬 Android Material 3 动效曲线或硬编码固定宽高。

&#x20;  \* \*\*动效与手感规范\*\*：涉及列表阻尼、抽屉展开、审批卡弹出等动效时参考 `harmonyos-motion-vocabulary`，确保动画可打断、不以高频布局属性驱动重排，并严守\*\*异步状态真实性\*\*（网络或本地写盘未确认前禁止提前展示成功态）。

&#x20;  \* \*\*阶段交付审视\*\*：每完成一个核心 UI 页面，必须按 `review-harmonyos-design` 及其规则库做只读审视（重点排查异步状态真实性、无障碍 `accessibilityText`、深色模式与窗口宽度适配）。



\### 1.2 Git 版本管理与提交信息规范



\* 项目在 Windows 环境下开发，全流程使用 Git 管理，统一使用 UTF-8 编码与 LF 换行符，按原子功能/模块拆分提交，禁止跨阶段打包成单一巨型提交。

\* 仓库 `.gitignore` 必须忽略 `.agent/`、`build/`、`oh\_modules/`、`.hvigor/`、`.idea/`，避免技能包内嵌 `.git` 触发嵌套仓库警告。

\* \*\*每一条 Git Commit Message 必须明确标注本次编码所使用的具体 AI 模型名称\*\*，格式如下：



```text

<type>(<scope>): <简明中文或英文变更描述> \[Model: <具体模型名>]



\- 变更要点 1

\- 变更要点 2

\- PRD 同步：已更新 PRD.md 第 X.X 节 / 无需求变更



Model: <具体模型名>

```



\* \*\*`<type>` 允许值\*\*：`feat`、`fix`、`refactor`、`perf`、`style`、`test`、`docs`、`chore`。

\* \*\*`<scope>` 建议值\*\*：`core\_model`、`core\_net`、`pair`、`chat`、`diff`、`settings`、`nav`、`prd`。

\* \*\*示例\*\*：



```text

feat(core\_net): 实现基于 RCP WriteStream 的 SSE 增量流式解析器 \[Model: Claude-Sonnet-4.5]



\- 新增 SseStreamParser 处理 UTF-8 跨分片解码与 \\r\\n 跨包换行

\- 新增 RcpSseTransport 与 LanAddressGuard 私网校验

\- PRD 同步：无需求变更



Model: Claude-Sonnet-4.5

```



\### 1.3 文档与代码同步铁律（Living PRD）



\* 开发中途如因服务端协议差异、API 20 限制、体验优化或新增功能而\*\*调整架构、修改交互、增删功能或变更字段定义\*\*，必须在编码的同时同步更新本 `PRD.md` 对应章节，并在文末 \*\*第 10 章《需求变更记录》\*\* 追加一条记录（注明日期、变更摘要、影响模块与执行模型）。

\* 文档更新应与对应代码改动落在同一次 Git 提交（或紧随其后的 `docs(prd)` 提交）中，确保 `PRD.md` 始终与主分支代码严格一致。



\---



\## 2. 产品定位、边界与范围



\### 2.1 产品概述



\*\*Opencode Remote\*\* 是开源自托管开发工具 OpenCode（`opencode serve` / `opencode pair`）的鸿蒙原生局域网移动端客户端。用户在电脑端局域网内运行 OpenCode 服务端后，可通过鸿蒙手机扫码配对或手动输入内网地址直连，实现会话管理、流式对话查看、高风险工具权限审批及代码变更 Diff 审查。



\### 2.2 纯局域网架构约束



v1 严格限定为\*\*纯局域网客户端\*\*，从架构层守住以下约束：



1\. \*\*私网地址强白名单（`LanAddressGuard`）\*\*：应用内所有网络入口（二维码解析、手动输入、并发探测、REST 与 SSE 客户端）均必须通过 `LanAddressGuard` 校验，\*\*仅放行私有局域网与本地地址\*\*：

&#x20;  \* IPv4：`10.0.0.0/8`、`172.16.0.0/12`、`192.168.0.0/16`、`127.0.0.0/8`（扫码场景若仅包含回环地址 `127.0.0.1`/`localhost`，需拦截并提示电脑端改监听 `0.0.0.0`）

&#x20;  \* IPv6：`::1`、`fe80::/10`、`fc00::/7`

&#x20;  \* 局域网主机名：`localhost`、`\*.local`

&#x20;  \* 任何公网 IP、公网域名或 `--remote` 隧道地址一律在本地拦截并给出清晰提示。

2\. \*\*零公网流量与零第三方云 SDK\*\*：严禁集成 Push Kit、崩溃上报、数据分析、云端更新检查、公网中继（`relay/`）或外链资源加载。运行时真机抓包必须保证 \*\*0 公网 DNS 解析、0 公网 TCP/UDP 连接\*\*。

3\. \*\*无离线演示模式\*\*：不在正式包中添加 Mock 演示模式或模拟对话剧本，保持产品纯粹的局域网客户端定位；做好未连接态的引导与排错说明。



\### 2.3 v1.0 范围界定



| 类别 | v1.0 明确包含（In-Scope） | 明确延后至 v1.1+ / v2（Out-of-Scope） |

| :--- | :--- | :--- |

| \*\*连接与配对\*\* | Scan Kit 扫码配对、多网卡私网并发探测、手动输入、HTTP Basic Auth / 配对令牌存储、多主机档案管理 | 公网隧道（`--remote`）、中继推送（`relay/`）、多服务器同时保活 |

| \*\*会话与对话\*\* | 会话列表与新建、异步发送文本与基础 `/` 命令、中断生成、33ms 合帧块级增量 Markdown 渲染、代码块高亮、工具执行状态卡 | `@` 仓库文件模糊补全、图片附件上传、语音对话、消息内嵌浏览器预览 |

| \*\*权限与审查\*\* | 非阻塞底部 `permission.asked` 并发审批队列、多端 `permission.replied` 自动消除、扁平虚拟化行级 Unified Diff 查看器 | 完整代码仓库文件树浏览器、行内代码编辑 |

| \*\*设备与形态\*\* | 纯手机端单栏布局、折叠屏展开态安全适配、深色模式、局域网排错指南 | 平板双栏分屏适配（v1 仅预留 `Navigation` 切换开关）、离线 Demo 模式 |



\---



\## 3. 技术架构与工程结构



\### 3.1 技术栈选型



\* \*\*开发语言与范式\*\*：纯原生 ArkTS（所有模块均不启用 Native C/C++）+ ArkUI 状态管理 V2（`@ComponentV2`、`@ObservedV2`、`@Trace`、`@Monitor`、`@Param`、`@Event`、`@Local`），严禁出现 `any` 与未类型化的动态反射。

\* \*\*路由架构\*\*：系统 `Navigation` + `NavPathStack` + `route\_map.json` 系统路由表。v1 显式锁定 `NavigationMode.Stack`（手机单栏），通过 `AppNavigator.ENABLE\_SPLIT\_LAYOUT = false` 为后续平板双栏升级预留零重构开关。

\* \*\*鸿蒙系统 Kit 映射\*\*：

&#x20; \* REST \& SSE：`@kit.RemoteCommunicationKit`（RCP）

&#x20; \* 网络状态监听与子网亲和度：`@kit.NetworkKit`（`connection`）

&#x20; \* 二维码扫描：`@kit.ScanKit`（`scanBarcode.startScanForResult` 系统默认界面）

&#x20; \* 敏感凭据存储：`@kit.AssetStoreKit`（硬件级关键资产存储）

&#x20; \* 服务器档案持久化：`@kit.ArkData`（`relationalStore`）



\### 3.2 Stage 三模块目录结构与依赖规则



严格保持单向依赖：\*\*`entry`（HAP）-> `core\_net`（HAR）-> `core\_model`（HAR）\*\*，禁止循环依赖或逆向引用；所有 HAR 模块均为纯 ArkTS 静态库（不开启 `Enable native`）。



```text

OpencodeRemote/

├── PRD.md                                  # 本产品需求文档（随代码实时同步更新）

├── build-profile.json5                     # targetSdkVersion: 6.0.1(26), compatibleSdkVersion: 6.0.0(20)

├── oh-package.json5

├── AppScope/

│   ├── app.json5                           # app.label -> $string:app\_name

│   └── resources/base/element/string.json  # app\_name = "Opencode Remote"

├── core\_model/                             # \[HAR] 纯模型、DTO 与抽象接口，零系统 Kit 依赖

│   ├── oh-package.json5

│   └── src/main/ets/

│       ├── client/IOpenCodeClient.ets

│       ├── dto/OpenCodeDtos.ets

│       └── store/ServerProfile.ets

├── core\_net/                               # \[HAR] 局域网安全校验、RCP、SSE、并发探测与安全存储

│   ├── oh-package.json5                    # 依赖 core\_model

│   └── src/main/ets/

│       ├── guard/LanAddressGuard.ets

│       ├── security/CredentialVault.ets

│       ├── probe/LanEndpointProber.ets

│       ├── sse/

│       │   ├── SseStreamParser.ets

│       │   ├── RcpSseTransport.ets

│       │   └── SseConnectionManager.ets

│       └── client/

│           ├── RcpRestClient.ets

│           └── LanOpenCodeClient.ets

└── entry/                                  # \[HAP] 纯手机端 UI、状态编排、RDB 持久化与路由

&#x20;   ├── oh-package.json5                    # 依赖 core\_model, core\_net

&#x20;   └── src/main/

&#x20;       ├── module.json5                    # deviceTypes: \["phone"], 仅 2 个最小权限, routerMap

&#x20;       ├── resources/

&#x20;       │   ├── base/

&#x20;       │   │   ├── element/string.json     # EntryAbility\_label = "Opencode Remote"

&#x20;       │   │   └── profile/

&#x20;       │   │       ├── main\_pages.json     # 仅包含 pages/Index

&#x20;       │   │       ├── route\_map.json      # Navigation 路由映射表

&#x20;       │   │       └── network\_config.json # 局域网明文 HTTP 放行（系统自动加载）

&#x20;       │   ├── zh\_CN/element/string.json   # EntryAbility\_label = "Opencode Remote"

&#x20;       │   └── en\_US/element/string.json   # EntryAbility\_label = "Opencode Remote"

&#x20;       └── ets/

&#x20;           ├── entryability/EntryAbility.ets

&#x20;           ├── app/AppSessionHost.ets

&#x20;           ├── storage/

&#x20;           │   ├── ServerProfileStore.ets

&#x20;           │   └── AppPreferencesStore.ets

&#x20;           ├── navigation/

&#x20;           │   ├── RouteNames.ets

&#x20;           │   └── AppNavigator.ets

&#x20;           ├── feature\_pair/

&#x20;           │   └── scan/PairingQrScanner.ets

&#x20;           ├── feature\_chat/

&#x20;           │   ├── stream/DeltaBatcher.ets

&#x20;           │   ├── markdown/

&#x20;           │   │   ├── MarkdownModel.ets

&#x20;           │   │   └── IncrementalMarkdownEngine.ets

&#x20;           │   ├── ui/

&#x20;           │   │   ├── TranscriptDataSource.ets

&#x20;           │   │   ├── MarkdownBlockView.ets

&#x20;           │   │   ├── TranscriptListView.ets

&#x20;           │   │   └── ModelPickerSheet.ets

&#x20;           │   └── permission/

&#x20;           │       ├── PermissionQueueStore.ets

&#x20;           │       └── PermissionApprovalDock.ets

&#x20;           ├── feature\_diff/

&#x20;           │   ├── parser/UnifiedDiffParser.ets

&#x20;           │   └── ui/

&#x20;           │       ├── DiffListDataSource.ets

&#x20;           │       └── DiffViewer.ets

&#x20;           └── pages/

&#x20;               ├── Index.ets               # Navigation 根容器：会话列表 / 未连接引导

&#x20;               ├── ConnectPage.ets         # 扫码 / 手动输入 / 已保存主机

&#x20;               ├── ChatPage.ets            # 流式对话 + 底部权限审批停靠卡 + 输入栏

&#x20;               ├── DiffPage.ets            # 行级代码变更审查

&#x20;               └── SettingsPage.ets        # 连接管理、局域网排错指南与本地数据说明

```



\### 3.3 应用名称、最小权限与网络配置规范



1\. \*\*应用名称资源统一\*\*：

&#x20;  \* `AppScope/resources/base/element/string.json` 中 `app\_name` 设为 `Opencode Remote`（若存在 `zh\_CN` / `en\_US` 同步设置）。

&#x20;  \* `entry/src/main/resources/{base,zh\_CN,en\_US}/element/string.json` 中 `EntryAbility\_label` 统一设为 `Opencode Remote`。

2\. \*\*权限清单（`entry/src/main/module.json5`）\*\*：全应用仅声明 \*\*2 个 `system\_grant` 基础网络权限\*\*，零 `user\_grant` 动态弹窗：

&#x20;  \* `ohos.permission.INTERNET`（局域网 RCP 通信）

&#x20;  \* `ohos.permission.GET\_NETWORK\_INFO`（`connection.createNetConnection()` 断网重连监听与本机 IPv4 子网读取）

&#x20;  \* \*\*禁止声明\*\*：`CAMERA`（Scan Kit 默认界面托管相机）、`STORE\_PERSISTENT\_DATA`（Asset Store 不开持久化）、`LOCATION`、`GET\_WIFI\_INFO`、存储或相册权限。

3\. \*\*明文传输配置（`entry/src/main/resources/base/profile/network\_config.json`）\*\*：

&#x20;  \* 系统 Network Kit / RCP 会自动读取该固定路径，\*\*不要\*\*在 `module.json5` 中添加额外 `metadata` 引用。

&#x20;  \* 配置 `base-config.cleartextTrafficPermitted: true` 以支持局域网动态私网 IP 的明文 HTTP，同时由代码层 `LanAddressGuard` 兜底拦截一切公网访问。

4\. \*\*软键盘避让\*\*：在 `EntryAbility.onWindowStageCreate` 中启用 `KeyboardAvoidMode.RESIZE`，确保弹出软键盘时底部输入框与权限审批卡自动上推，不遮挡最新流式输出。



\---



\## 4. OpenCode 服务端协议与网络层需求



\### 4.1 核心 REST 端点映射



所有请求按需注入 `Authorization` 头及可选工作区头 `x-opencode-directory`。底层 `RcpRestClient`、`RcpSseTransport`、`LanEndpointProber` 与 `LanOpenCodeClient` 默认启用 `apiPrefix = '/api'`（避免无前缀路径命中 Web SPA 的 `text/html`，同时保留可配置项以兼容自定义反代前缀）。



| 编号 | 端点（含默认 `/api` 前缀） | 用途与关键契约 |

| :--- | :--- | :--- |

| API-01 | `GET /api/session` | 连通性与鉴权探测（实测服务端无 `/global/health`）；`200` 且响应头 `Content-Type` 含 `application/json` 视为在线通过，`401` 视为在线但需鉴权 |

| API-02 | `GET /api/session` | 拉取会话列表；兼容分页包裹 `{"data": \[...], "cursor": {...}}` 与数组结构，工作区目录兼容 `location.directory ?? directory`，按 `time.updated` 倒序展示 |

| API-03 | `POST /api/session` | 创建新会话（请求体 `{ title?, parentID? }`）；响应兼容裸 `SessionDto` 及 `{ data } / { session } / { info }` 包裹结构 |

| API-04 | `GET /api/session/status` | （旧版兼容）批量获取各会话 `idle / busy / retry` 运行态；OpenCode v2 实测已废弃该端点（返回 `400` / `404`），客户端对账遇到 `400/404` 静默降级跳过，优先根据 `GET /api/session` 的 `time.busy` / `time.idle` 推导运行态 |

| API-05 | `GET /api/session/:id/message` | 拉取会话历史消息快照（水合与重连对账用）；兼容 v2 分页倒序包裹 `{"data": \[...], "cursor": {...}}` 并重排为按 `time.created` 升序，支持 v2 扁平 `user / assistant / idle` 与 `content\[]`（`reasoning` / `text` / `tool`，过滤空白/加密 `reasoning`，拼接工具 `state.content\[]` 并提取 `metadata.exit / truncated / files`）及旧版 `{ info, parts }` 结构 |

| API-06 | `POST /api/session/:id/prompt` | 发送用户指令：v2 优先调用 `POST /api/session/:id/prompt`（扁平请求体 `{"text": "...", "id": "msg\_..."}`）；仅在命中 HTTP `404` 时平滑回退旧版 `POST /api/session/:id/prompt\_async`（`{ parts: \[{ type: 'text', text }] }`） |

| API-07 | `POST /api/session/:id/interrupt?resume=true` | 中断正在生成的会话任务：v2 优先调用 `POST /api/session/:id/interrupt?resume=true`（`Content-Type: application/json`，空体 `{}`）；仅在命中 HTTP `404` 时平滑回退旧版 `POST /api/session/:id/abort` |

| API-08 | `GET /api/session/:id/diff` | 获取会话代码变更列表（兼容 `diff`/`patch` 及 `before`/`after` 降级） |

| API-09 | `GET /api/permission` | （旧版兼容）拉取服务端待处理底层权限请求；OpenCode v2 实测已废弃该端点（返回 `404` / `400`），客户端对账遇到 `400/404` 静默降级跳过且保留当前活跃的 v2 交互表单项 |

| API-10 | `POST /api/session/:id/form/:formID/reply` | 提交交互表单或权限审批回复：v2 优先通过 `POST /api/session/:id/form/:formID/reply` 提交 `{ answer: Record<string, string> }`；同时保留旧版 `POST /api/permission/:requestID/reply`（`{ reply: 'once' \\| 'always' \\| 'reject', message? }`）兼容 |

| API-11 | `GET /auth/connect/:code` | 一次性 `opencode pair` 配对码兑换（请求头 `Accept: application/json`，优先根路径 `/auth/connect/:code`，兼容 `/api/auth/connect/:code` 与 `POST` 兜底）；返回 `token` / `sessionToken` 后依次校验 Basic Auth（用户名 `opencode`）与 Bearer 鉴权方案 |

| API-12 | `GET /api/model` | 拉取当前工作区可用模型列表：存在会话 `workspaceDirectory` 时附加 `?location\[directory]=<encodeURIComponent(workspaceDirectory)>`，无目录时不强传 query 参数；兼容 `data\[]` 包裹与裸数组，过滤 `enabled === false`，映射 `id`、`modelID`、`providerID`、`name`、`enabled`、`status`（`active` / `beta`）、`limit?.context` 与 `variants\[]` |

| API-13 | `POST /api/session/:id/model` | 切换当前会话使用的模型（`Content-Type: application/json`，请求体 `{"model": {"id": "<model.id>", "providerID": "<model.providerID>"}}`）；失败时严格保留原已选模型并在面板内展示内联错误，严禁伪成功 |



\### 4.2 SSE 流式传输、UTF-8 跨分片与重连机制



1\. \*\*零内存缓冲流式接收与防死循环保护（`RcpSseTransport`）\*\*：

&#x20;  \* 默认订阅 `/api/event`（受 `apiPrefix` 控制），必须通过 `request.destination = { kind: 'stream', stream: writeStream }` 接收二进制分片，严禁将整个长连接缓存到 `response.body` 引发 OOM。

&#x20;  \* 超时配置：`connectMs: 10000`、`transferMs: 0`（关闭总传输超时）、`inactivityMs: 45000`（配合服务端心跳检测 TCP 半开假死）。

&#x20;  \* \*\*协议与鉴权致命拦截\*\*：建链必须同时满足 HTTP `2xx` 且响应头 `Content-Type` 包含 `text/event-stream` 后才回调 `CONNECTED`；若收到 `text/html`（误命中 Web SPA 页面）或 HTTP `401` / `403` / `404`，一律标记为致命错误并立即停止退避重试，避免毫秒级死循环重连。

2\. \*\*增量解析器与多格式事件归一化（`SseStreamParser` \& `LanOpenCodeClient`）\*\*：

&#x20;  \* 单连接复用同一个 `util.TextDecoder.create('utf-8', { ignoreBOM: true })`，每次分片调用 `decodeToString(u8, { stream: true })`，彻底消除中文/Emoji 跨 TCP 包乱码。

&#x20;  \* 正确处理跨分片 `\\r\\n` 换行、多行 `data:` 拼接、`:` 注释心跳行、`id:`（缓存 `Last-Event-ID`）与 `retry:` 字段。

&#x20;  \* 同时兼容实测 `/api/event`（`{ id, created, type, location?, data, durable? }`）、旧版 `/event`（`{ type, properties }`）与 `/api/global/event`（`{ directory, payload }`）包裹结构，载荷字段按 `raw.data ?? raw.properties ?? raw.payload` 优先级提取。

&#x20;  \* \*\*OpenCode v2 实测完整事件归一化\*\*：覆盖 `session.reasoning.*`（`started` / `delta` / `ended`）、`session.text.*`（`started` / `delta` / `ended`）、`session.tool.*`（`input.started` / `called` / `progress` / `success` / `error`）、`session.execution.*`（`started` / `succeeded` / `aborted` / `failed`）、`session.step.*`、`session.inbox.enqueued`、`session.model.selected`（由静默忽略升级为多端实时同步：电脑端网页/TUI 切换模型后，手机端自动更新对应会话的模型显示名与选中态）、`form.created` / `form.replied`，并兼容旧版 `message.part.delta` / `message.part.updated`（长度差分兜底）与 `permission.asked` / `permission.replied`；静默忽略后台元数据事件（如 `agent.*`、`model.*`、`session.usage.updated`）。

&#x20;  \* \*\*思考/正文独立建键防时序覆盖规则\*\*：流式合帧与增量引擎强制将思考通道（`${messageId}:reasoning:${ordinal}`）与正文通道（`${messageId}:text:${ordinal}`）完全独立建键；即使实测中 `session.reasoning.ended` 晚于 `session.text.started` 及多条 `session.text.delta` 到达，也仅校准并冻结对应思考块，绝不覆盖或清空正在流式输出的正文块；空白或加密思考内容直接跳过不生成空块。

3\. \*\*前后台切换与网络感知重连（`SseConnectionManager`）\*\*：

&#x20;  \* 在 `EntryAbility.onCreate` 绑定进程级 `ApplicationContext.on('applicationStateChange')` 与 `connection.createNetConnection()`。

&#x20;  \* \*\*切后台\*\*：启动 \*\*5 秒宽限期\*\*；宽限期内切回前台不断链，仅做轻量对账；超过 5 秒主动 `abort()` 挂起连接进入 `SUSPENDED\_BACKGROUND` 状态节省电量。

&#x20;  \* \*\*回前台 / 断线重连\*\*：立刻重置退避计数发起建链；连接恢复后触发 `onReconcileNeeded`，执行单飞对账（并发拉取 `GET /api/session`、`GET /api/permission` 与当前活跃会话 `GET /api/session/:id/message`）弥补断线窗口事件缺失。

&#x20;  \* \*\*退避策略\*\*：带随机抖动（0–500ms）的指数退避，初始 1000ms，上限 30000ms；无网络时暂停计时器等待 `netAvailable` 唤醒。



\---



\## 5. 功能模块详细需求



\### 5.1 FR-01：局域网连接与配对（`ConnectPage`）



\* \*\*入口 1：Scan Kit 扫码配对（`PairingQrScanner`）\*\*

&#x20; \* 调用 `scanBarcode.startScanForResult`（`scanTypes: \[QR\_CODE]`、`enableAlbum: true`），支持从相册识别电脑端截图二维码。

&#x20; \* 兼容三种载荷格式：OpenCode JSON（`{"code":"...","urls":\[...]}`）、`/auth/connect/<code>` 直连 URL、纯局域网 Base URL。

&#x20; \* 识别三类异常并给出明确反馈：用户取消静默返回；仅含 `127.0.0.1`/`localhost` 提示电脑端执行 `opencode service set hostname 0.0.0.0`；含公网地址提示“当前版本仅支持局域网私网连接，已拦截公网地址”。

\* \*\*多网卡并发竞速探测（`LanEndpointProber`）\*\*

&#x20; \* 先用本机 IPv4 子网做亲和度排序：同 `/24` 网段（+100）-> `192.168.\*`（+60）-> `10.\*`（+50）-> `.local`（+30）-> 其他 `172.16–31.\*`（+20）-> IPv6（+5）-> Docker 默认网桥 `172.17.\*`（-20）。

&#x20; \* \*\*只读探测与单次配对严格解耦\*\*：仅对 `GET /api/session` 并发竞速（`connectMs: 1800`、`transferMs: 2500`），首个返回 `200`（且 `Content-Type` 包含 `application/json`，严防 Web SPA `text/html` 误判）或 `401` 的地址胜出并立即取消其余在途请求；确定唯一胜出地址后再单通道提交一次性配对码（防止多网卡双通冲废单次有效的 `code`）。

\* \*\*入口 2：手动输入与 401 鉴权承接\*\*

&#x20; \* 支持折叠展开手动填写局域网地址、备注名、可选工作区目录及 Basic Auth 用户名/密码（默认用户名 `opencode`）。

&#x20; \* 扫码或一键重连命中 `401` 且本地无可用凭据时，自动回填地址、展开手动表单并提示补输密码；密码落盘后立刻清空组件内存明文。

\* \*\*入口 3：已保存主机档案（`ServerProfileStore`）\*\*

&#x20; \* 基于 `@kit.ArkData` `relationalStore`（`SecurityLevel.S1`）按归一化 `base\_url` 幂等存储，复用同一 `serverId` 防止安全区凭据键分裂。

&#x20; \* 支持点击一键重连与删除；删除主机时必须级联调用 `CredentialVault.remove(serverId)` 清除硬件安全区密钥。

&#x20; \* 探测全失败时输出结构化排错提示（确认同 Wi-Fi / 电脑监听 `0.0.0.0` / 防火墙放行端口）。



\### 5.2 FR-02：硬件级凭据安全存储（`CredentialVault`）



\* 基于 `@kit.AssetStoreKit` 按 `opencode:cred:v1:<serverId>` 别名存储序列化后的极简凭据 JSON（长度严格小于 1024 字节）。

\* 固定配置：`ACCESSIBILITY = DEVICE\_FIRST\_UNLOCKED`、`CONFLICT\_RESOLUTION = OVERWRITE`、\*\*不设置 `IS\_PERSISTENT`\*\*（卸载 App 自动销毁且零额外权限）。

\* 对外直接提供 `buildAuthHeader(serverId)`，避免密码明文在 ViewModel、UI 与 `hilog` 中传播；严禁在任何日志中打印凭据或 `Authorization` 头。



\### 5.3 FR-03：首页会话管理与全局状态中枢（`Index` \& `AppSessionHost`）



\* \*\*顶部标题\*\*：导航栏主标题为 `Opencode Remote`。

\* \*\*冷启动静默重连\*\*：`EntryAbility.onCreate` 初始化 `AppSessionHost` 与 `ServerProfileStore`，若存在最近连接主机则后台静默发起连接；失败时不弹阻断窗，在首页展示未连接/重连提示。

\* \*\*未连接态完整性\*\*：无活动服务器时展示清晰的连接引导（主按钮跳转 `ConnectPage`，次按钮直达《局域网连接与排错说明》），无空屏、无失效按钮。

\* \*\*会话列表\*\*：展示会话标题、工作区目录、运行中（`busy`）标识，支持下拉刷新与右上角新建会话/切换主机/设置入口。

\* \*\*跨会话权限提醒条\*\*：若全局 `PermissionQueueStore` 存在待审批项，首页顶部常驻醒目提醒条，点击直达对应会话处理。

\* \*\*防串台与单飞对账\*\*：切换会话采用递增 `sessionLoadEpoch` 丢弃慢返回的旧会话响应；重连对账采用 `reconciling` 单飞锁 + 200ms 合并防抖。



\### 5.4 FR-04：流式对话与块级增量 Markdown 渲染（`ChatPage`）



\* \*\*33ms Token 合帧器（`DeltaBatcher`）\*\*：

&#x20; \* 高频 `session.reasoning.delta` / `session.text.delta` / `message.text.delta` 按 `${messageId}:reasoning|text:${ordinal}` 独立通道在纯 Map 中拼接，每 33ms 批量提交一次，将 UI 刷新压至 30fps。

&#x20; \* 遇到 `form.created`、`permission.asked`、`session.tool.*`、`session.reasoning.ended`、`session.text.ended`、`session.status` 等控制事件前必须先执行 `flushNow()`，保证“文本说明先于工具卡与审批卡”的因果顺序。

\* \*\*块级增量解析引擎（`IncrementalMarkdownEngine`）\*\*：

&#x20; \* 将消息扁平拆分为独立的 `@ObservedV2` `MarkdownBlockItem`（`USER\_MESSAGE`、`REASONING\_BLOCK`、`TOOL\_CARD`、`HEADING`、`PARAGRAPH`、`QUOTE`、`LIST\_ITEM`、`CODE\_BLOCK`）。

&#x20; \* 历史闭合块标记 `finalized = true` 后彻底冻结，流式吐字仅原地修改最后一个活跃块的 `@Trace` 字段，单帧解析复杂度保持 $O(\\text{tail})$；思考流与正文流严格分键隔离，防止晚到的 `session.reasoning.ended` 覆盖正文。

&#x20; \* 支持粗体、斜体、行内代码等行内语法（未闭合标记流式降级为普通文本防闪烁）；代码块引入 `previewLine` 承接未换行尾行避免重复拼接。

\* \*\*可折叠思考块、工具状态卡与虚拟化代码块渲染（`TranscriptListView` \& `MarkdownBlockView`）\*\*：

&#x20; \* \*\*`REASONING\_BLOCK`（`ReasoningCard`）\*\*：默认折叠，展示“思考过程”及思考中/已完成状态，点击平滑展开/收起；空文本或加密空思考不渲染。

&#x20; \* \*\*`TOOL\_CARD`（`ToolCard`）\*\*：展示工具名（`shell` / `read` / `write` / `edit` / `question` 等）、图标+文案双通道运行态胶囊（运行中/已完成/失败）、单行输入摘要（命令或文件路径）以及退出码/文件改动行数（如 `exit 0` / `+2 -2`），点击平滑展开/折叠查看完整输出预览与文件清单。

&#x20; \* 使用 `List` + `LazyForEach`（`TranscriptDataSource`），Key 严格固定为不可变 `blockId`（严禁拼入 `rawText` 或 `revision` 导致每帧重建 `ListItem`）。

&#x20; \* \*\*`CODE\_BLOCK`（`CodeBlockView`）\*\*：使用 `TextController + MutableStyledString` 渲染单节点语法高亮（禁止为每个词法 Token 创建独立 `Span`），顶部显示语言名、“生成中...”状态与一键复制按钮（调用 `@kit.BasicServicesKit` `pasteboard`，展示真实复制成功/失败反馈），支持横向滚动。

&#x20; \* \*\*智能贴底滚动\*\*：在底部时随 `streamTick` 无动画贴底；用户手指向上滑动离开最后 2 块立即解锁贴底，不再强行拉回底部，并在右下角浮现“回到底部”悬浮按钮（点击平滑回底并重新锁底）。

\* \*\*底部输入栏与会话级模型切换（`ModelPickerSheet`）\*\*：支持多行文本与 `/` 基础斜杠命令输入；发送时乐观插入用户气泡（待 `session.inbox.enqueued` 按 `inboxID` 幂等确认），发送按钮展示真实发送中态；会话处于 `busy` 时提供一键“停止生成”按钮触发 `POST /api/session/:id/interrupt?resume=true`（404 回退 `/abort`），展示真实“正在停止...”进行态，失败时内联提示可恢复。输入栏正上方提供紧凑模型切换胶囊（展示当前会话模型 `name`，未获取到时显示“选择模型”），点击通过 API 20 兼容 `bindSheet` 打开底部半模态 `ModelPickerSheet`：按 `providerID` 分组清晰呈现可用模型（过滤 `enabled: false`）、上下文长度（如 `200K` / `1M`）、`beta` 轻标签与 `variants` 摘要；当前选中项高亮并显示勾选图标，点击其他模型进入真实“切换中...”禁用防连点态，服务端确认成功后自动更新胶囊并收起面板，失败时留在面板内展示内联错误可重试；内置手动刷新、加载中/空列表态、深浅色语义色、宽屏 `640vp` 限宽居中与图标按钮 `accessibilityText`，并通过 SSE `session.model.selected` 实现手机端与电脑端实时同步。



\### 5.5 FR-05：统一审批与交互表单队列（`PermissionQueueStore` \& `PermissionApprovalDock`）



\* \*\*非阻塞停靠布局\*\*：停靠在 `ChatPage` 输入框正上方（严禁使用全屏模态弹窗遮挡上方对话与代码上下文）；首页 `Index` 顶部跨会话提醒条直连 `PermissionQueueStore`，存在待处理表单或权限时常驻显示，点击直达对应会话。

\* \*\*统一队列、并发排队与翻页\*\*：统一承载 OpenCode v2 `form.created`（`kind: 'form'`）与旧版 `permission.asked`（`kind: 'permission'`），按 `id` 幂等去重入队，多条并发请求展示 `1 / N` 前后翻页器；当待处理项来自后台子 Agent 或其他会话时，显示“来自其他会话 · 点击查看”直达跳转标签。

\* \*\*双形态渲染与风险防护\*\*：

&#x20; \* \*\*v2 交互表单（`form`）\*\*：展示标题、说明、可点击选项列表（`label` + `description`）；当 `field.custom === true`（兼容 `allowCustom`）时提供可展开的自定义文本输入框；支持单字段快速点选提交与多字段统一提交。

&#x20; \* \*\*底层权限审批（`permission`）\*\*：对 `bash` / `shell` / `external\_directory` 标示高风险警示色；待执行命令/路径放入限高可滚动等宽预览区支持一键复制；点击“始终允许”前增加轻二次确认防单手误触。

\* \*\*异步真实性与多端同步\*\*：点击提交或审批按钮后立刻置灰锁定进入“提交中...”状态（防连点），仅服务端确认成功后才出队，失败保留卡片并展示内联错误支持原地重试；收到 SSE `form.replied` / `permission.replied` 或重连对账发现电脑端已处理时自动消除。



\### 5.6 FR-06：行级 Unified Diff 代码审查（`DiffPage`）



\* \*\*多源数据融合与优雅降级（`UnifiedDiffParser`）\*\*：

&#x20; \* 优先尝试调用 `GET /api/session/:id/diff`（兼容裸数组及 `{ data / diffs / files }` 包裹结构），并与当前会话已水合的 `ToolCard`（`edit` / `write` / `patch` 及 `state.metadata.files` 的 `patch` / `additions` / `deletions`）按归一化路径融合。

&#x20; \* 若服务端返回 `404/400` 或网络不可用，自动优雅降级为基于会话消息 `ToolCard` 补丁汇总，绝不阻断页面打开；本地已有工具补丁时首屏即刻渲染。

&#x20; \* 支持标准 Unified Diff（`@@ -a,b +c,d @@`）、多文件合并补丁及 `before`/`after` 全文降级生成，对空补丁与非标准格式安全兜底展示 `META` 提示。

\* \*\*一维扁平化解析与渲染（`DiffListDataSource` \& `DiffViewer`）\*\*：

&#x20; \* 将多文件 `FileDiffDto\[]` 拍平为单一 `DiffRowItem\[]`（`FILE\_HEADER`、`HUNK\_HEADER`、`ADD`、`DEL`、`CONTEXT`、`META`、`TRUNCATE\_EXPAND`），禁止双层嵌套列表破坏虚拟化。

&#x20; \* `LazyForEach` 设置 `cachedCount(16)`，双列定宽行号槽（旧行号 | 新行号）+ 变更符号列 + 等宽代码文本，配备独立深浅色高对比度语义色资源（`base/dark/element/color.json` 柔和绿/红底与文字）。

&#x20; \* 顶部栏展示返回按钮、会话变更统计胶囊（`N 文件 · +X -Y`）、“全部展开 / 全部折叠”切换与刷新按钮；无代码变更时展示友好空状态引导返回 `ChatPage`。

&#x20; \* 文件头支持按文件名/状态（新建/修改/删除/重命名）点击折叠展开，并提供一键复制单文件 Diff 补丁能力（调用 `pasteboard` 异步真实反馈）；变更文件大于 8 个时自动默认折叠超过 200 行的大文件；单文件超过 3000 行首屏截断前 300 行并提供“展开全文”开关。

&#x20; \* 提供“横向滚动 / 自动换行”切换：横向模式通过外层单个 `Scroll(Horizontal)` 包裹定高 `List` 实现整页联动平移（文件头宽度随视口自适应，确保复制按钮始终首屏可点），禁止在每一行内单独放横向 `Scroll`；主体施加 `constraintSize({ maxWidth: 640 })` 居中适配宽屏/折叠屏。



\### 5.7 FR-07：设置、服务器管理与局域网排错指南（`SettingsPage`）



\* \*\*连接与多服务器管理\*\*：

&#x20; \* 展示当前已连接服务器详情（名称、局域网地址、协议前缀、可选默认目录、实时 SSE 连接态双通道胶囊），提供“重新连接”、“切换 / 扫码配对”（跳转 `ConnectPage`）与带轻二次确认的“断开并清除当前凭据”（异步确认清除 `AssetStoreKit` 密钥并更新 RDB 后再断开，防误删）。

&#x20; \* 若 `ServerProfileStore` 保存了多台局域网主机，列表展示当前已连/默认标识，支持一键切换连接、设为冷启动默认主机与带二次确认的级联删除（同步清除 RDB 与硬件安全区凭据）。

\* \*\*对话与显示偏好（本地持久化：`AppPreferencesStore`）\*\*：

&#x20; \* 基于 `@kit.ArkData` `preferences` 持久化最小必要开关：代码块自动换行 / 横向滚动偏好（实时联动 `CodeBlockView`）、默认展开 / 折叠思考块（实时联动 `ReasoningCard`），写盘失败自动回滚开关状态严守异步真实性；提供“清理本地视图缓存”操作与清晰说明。

\* \*\*内置纯本地《局域网连接与排错检查卡》\*\*：

&#x20; 1. 电脑端启动参数示例（`opencode serve --hostname 0.0.0.0 --port 4096` / `opencode pair`，支持一键复制启动命令）

&#x20; 2. 确认手机与电脑处于同一局域网 Wi-Fi 且关闭路由器 AP 隔离 / 访客网络隔离

&#x20; 3. 检查 Windows / 系统防火墙放行 OpenCode 端口（默认入站 TCP 4096）

&#x20; 4. `Basic Auth` 凭据核对（默认用户名 `opencode` 与 `OPENCODE\_SERVER\_PASSWORD` 或 `opencode pair` 一次性码）

&#x20; 5. 权限与隐私最小化说明：纯局域网直连（`LanAddressGuard` 强拦截公网）、仅 2 个网络权限、零第三方遥测、无云端中转、硬件安全区 `AssetStoreKit` 隔离存储，卸载即彻底清除。

\* \*\*关于信息与宽屏适配\*\*：展示应用名（`Opencode Remote`）、版本号（`v1.0.0`）、系统兼容基线（`API 20 / HarmonyOS 6.0.0`）与 OpenCode 开源致谢；主体施加 `constraintSize({ maxWidth: 640 })` 居中约束。



\---



\## 6. UI/UX 设计与多形态适配基线



严格落地 `dososo/HarmonyOS-Design` 的设计与评审准则：



1\. \*\*视觉与深色模式\*\*：优先采用系统语义色资源（如 `$r('sys.color.comp\_background\_list\_card')`、`$r('sys.color.font\_primary')`、`font\_secondary`），代码区与 Diff 区使用高对比度深色配色方案，完整支持系统浅色/深色主题自动切换。

2\. \*\*折叠屏安全与响应式布局\*\*：v1 `deviceTypes` 仅包含 `\["phone"]`，同时兼容折叠屏展开态：

&#x20;  \* 所有页面、列表项采用 `width('100%')` 与 `layoutWeight(1)`，严禁写死直板机像素宽度。

&#x20;  \* 未连接引导区、表单区、`ConnectPage` 主体、`PermissionApprovalDock` 与输入栏施加 `constraintSize({ maxWidth: 560 })`（对话与审批卡 `maxWidth: 640`）并居中对齐，防止折叠屏展开后拉成通栏畸形排版。

&#x20;  \* 不在 `module.json5` 硬锁死竖屏；草稿与队列状态保存在响应式 Store 中，保证折叠屏开合过程不断连、不丢输入草稿。

3\. \*\*异步状态真实性\*\*：连接探测、发送指令、权限审批、删除主机等所有异步动作，必须展示真实进行态并禁用重复触发，仅在服务端或本地存储确认完成后才切换至最终状态。

4\. \*\*无障碍可访问性\*\*：所有纯图标按钮（导航栏菜单、翻页箭头、复制图标、停止按钮）必须配置明确的 `accessibilityText`，触控热区不小于 `40vp × 40vp`。



\---



\## 7. 非功能性需求与性能指标



| 维度 | 目标指标与验收标准 |

| :--- | :--- |

| \*\*流式帧率\*\* | 服务端以 80–120 tokens/s 高速输出含多个代码块的 5000 字长回复时，列表滚动与尾块更新保持流畅不卡顿（DeltaBatcher 33ms 合帧 + 历史块零重排） |

| \*\*内存稳定性\*\* | 连续保持 SSE 连接运行 2 小时以上，无响应体累积泄漏（RCP `WriteStream` 零缓冲）、无 SQLite `ResultSet` 句柄泄漏 |

| \*\*并发探测速度\*\* | 4 个以上网卡候选 IP（含不可达的 Docker/WSL 虚拟网桥）在局域网同网段下 2 秒内完成胜出地址定位 |

| \*\*前后台恢复\*\* | 切后台 5 秒内回前台不断链；切后台 1 分钟后回前台在 2 秒内自动重连 SSE 并补齐断线期间丢失的消息与审批请求 |

| \*\*包体与权限\*\* | 纯原生 ArkTS 无跨端引擎开销，仅 2 个基础网络权限，运行时零公网请求 |



\---



\## 8. 分阶段开发计划与验收里程碑



Antigravity 应严格按以下 4 个阶段顺序推进，每阶段完成自测、提交合规 Git Commit（附模型名）并确认 `PRD.md` 同步后再进入下一阶段：



\### Phase 1：工程基建与协议网络层（`core\_model` + `core\_net`）

\* \*\*交付物\*\*：三模块 Stage 工程依赖配置、`AppScope` 与 `entry` 的 `Opencode Remote` 命名资源对齐、`module.json5`（2 权限 + `phone`）、`network\_config.json`、`route\_map.json`、`OpenCodeDtos`、`IOpenCodeClient`、`LanAddressGuard`、`CredentialVault`、`LanEndpointProber`、`SseStreamParser`、`RcpSseTransport`、`SseConnectionManager`、`RcpRestClient`、`LanOpenCodeClient`。

\* \*\*验收标准\*\*：

&#x20; \* 通过单元测试覆盖：`LanAddressGuard` 拦截全部公网地址；`SseStreamParser` 正确拼接跨分片 UTF-8 中文/Emoji 与跨包 `\\r\\n`；`LanEndpointProber` 正确按网段排序。

&#x20; \* 真机或联调环境下成功连上局域网 `opencode serve` 并实时打印 `/api/event` 增量事件。



\### Phase 2：状态中枢、持久化与局域网配对闭环（`entry` 连接主干）

\* \*\*交付物\*\*：`EntryAbility`、`AppNavigator`、`ServerProfileStore`、`AppSessionHost`、`PairingQrScanner`、`Index.ets`、`ConnectPage.ets`。

\* \*\*验收标准\*\*：

&#x20; \* 完成“扫码配对 / 手动输入 -> 并发探测 -> 401 密码补录 -> AssetStoreKit 落盘 -> 首页展示会话列表 -> 冷启动静默重连”全流程。

&#x20; \* 删除已保存主机后确认 RDB 与 AssetStoreKit 凭据同步清空。



\### Phase 3：流式对话引擎与并发权限审批（`feature\_chat` + `ChatPage`）

\* \*\*交付物\*\*：`DeltaBatcher`、`MarkdownModel`、`IncrementalMarkdownEngine`、`TranscriptDataSource`、`MarkdownBlockView`（含 `CodeBlockView`）、`TranscriptListView`、`PermissionQueueStore`、`PermissionApprovalDock`、`ChatPage.ets`。

\* \*\*验收标准与实测记录\*\*：

&#x20; \* 高频流式输出无乱码、无闪烁、上滑翻看历史不被强拉回底；Phase 4 已同步修复“打开会话默认停在顶部”尾差（消除 `scrollToIndex` 与 `scrollEdge` 同帧覆盖冲突，确保首帧水合及 `sessionLoadEpoch` 切换后直接定位底部）。

&#x20; \* 并发触发多条 `permission.asked` / `form.created` 可正常翻页审批；电脑端提前审批后手机端卡片自动消失；前后台切换后消息与审批状态完整对账。

&#x20; \* \*\*验收结论\*\*：Phase 3 真机已验收放行；注：真机未自动触发横屏，`640vp` 居中限宽需在 DevEco Studio Previewer 宽屏/折叠屏尺寸下补测留档。



\### Phase 4：行级 Diff、设置排错页与质量收口（`feature\_diff` + `DiffPage` + `SettingsPage`）

\* \*\*交付物\*\*：`UnifiedDiffParser`、`DiffListDataSource`、`DiffViewer`、`DiffPage.ets`、`AppPreferencesStore`、`SettingsPage.ets`、`UnifiedDiffParser.test.ets`、既有 32 处异常编译告警清理及 Phase 3 首次打开贴底修补。

\* \*\*验收标准\*\*：

&#x20; \* 多文件与 500+ 行 Diff 流畅滚动、支持按文件折叠、单文件补丁复制、深浅色高对比度配色与自动换行/横向滚动切换。

&#x20; \* 按 `review-harmonyos-design` 完成 `DiffPage`、`SettingsPage` 与 `TranscriptListView` 自审并修复发现项。

&#x20; \* 完成 API 20 兼容性与 `hvigorw` 编译零告警验证、`core\_net` / `entry` 全量 Hypium 单测全绿，并在 DevEco Studio Previewer（含宽屏/折叠屏 `640vp` 限宽）与真机完成最终验收闭环。



\---



\## 9. 技术风险与应对预案



| 风险项 | 应对策略 |

| :--- | :--- |

| \*\*不同版本 `opencode serve` 路由或字段微调\*\* | `RcpRestClient` 预留 `apiPrefix`（默认 `/api`）；`prompt` 与 `interrupt?resume=true` 对 `404` 自动回退旧版 `/prompt\_async` 与 `/abort`；`/session/status` 与 `/permission` 对 `400/404` 静默降级；SSE 同时归一化 v2 `session.*` / `form.*` 与旧版 `message.part.*` / `permission.*` 双通道；`diff` 兼容 `patch` 与 `before/after` |

| \*\*一次性 `opencode pair` 配对码兑换接口差异\*\* | 严格在并发探测胜出单一局域网地址后再执行单通道兑换；联调核对实际配对端点后同步更新本 PRD 第 4.1 节与 `ConnectPage` |

| \*\*超大 Diff 阻塞主线程\*\* | `UnifiedDiffParser` 对单文件超过 3000 行的变更默认首屏截断至 300 行并提供“展开全文”，超过 500KB 时移交 `taskpool` 子线程解析 |



\---



\## 10. 需求变更记录（Changelog）



> 每次中途变更需求、修复协议偏差或新增功能时，Antigravity 必须在此表格追加一行记录。



| 版本 | 日期 | 变更摘要 | 影响章节 / 模块 | 执行模型 |

| :--- | :--- | :--- | :--- | :--- |

| v1.0.0 | 2026-12-16 | 初版定稿：确立纯手机端、纯局域网架构，移除离线演示模式与应用市场提审清单，明确 API 20 与双 Skill 执行约束 | 全文 | Gemini |

| v1.0.1 | 2026-12-16 | 确定应用名称为 `Opencode Remote` 并补充 `AppScope`/`entry` 多语言资源配置；明确 Windows 开发环境与全模块纯 ArkTS（不启用 Native）约束 | 顶部元信息、1.2、2.1、3.1–3.3、5.3、5.7、8 | Gemini |

| v1.0.2 | 2026-12-17 | 根据真机与 `opencode serve` 实测联调结果修正协议层：默认启用 `apiPrefix = '/api'`；探测路径改为 `GET /api/session` 并增加 `Content-Type: application/json` 防 HTML 误判；SSE 建链增加 `Content-Type: text/event-stream` 校验及 `text/html` 致命终止保护；会话列表兼容 `{ data, cursor }` 分页包裹与 `location.directory`；SSE 事件归一化兼容 `{ id, type, data }` 载荷结构 | 4.1、4.2、5.1、8、10 / `core\_model`、`core\_net` | Gemini 4 Carbon |

| v1.0.3 | 2026-12-17 | 根据实测 OpenCode v2 `opencode serve` CLI 参数列表，移除已废弃的 `--mdns` 启动参数示例，统一修正应用内排错提示与文档命令为 `opencode serve --hostname 0.0.0.0 --port 4096`，并在 `ConnectPage` mDNS 监听提示中补充未开启广播时的扫码/手动输入引导 | 5.7、10 / `Index.ets`、`ConnectPage.ets`、`SettingsPage.ets` | Gemini 4 Carbon |

| v1.0.4 | 2026-12-17 | 修复 `opencode pair` 扫码配对命中 HTTP 401 问题：将一次性配对码兑换端点由 `POST` 修正为 OpenCode 标准 `GET /auth/connect/:code`（带 `Accept: application/json`，兼容 `/api/auth/connect/:code` 与 `POST` 兜底），并对兑换返回的 `token`/`sessionToken` 自动按 HTTP Basic Auth（用户名 `opencode`）与 Bearer 双方案验真后落盘 | 4.1、10 / `AppSessionHost.ets`、`ConnectPage.ets`、`PairingQrScanner.test.ets` | Gemini 4 Neon |

| v1.0.5 | 2026-12-20 | 修复点击新建会话触发 `cannot read property slice of undefined`：适配 `POST /api/session` 的 `{ data } / { session } / { info }` 包裹响应并加固 `normalizeSessionDto` 与 `Index.resolveSessionTitle` 空值保护 | 4.1、10 / `LanOpenCodeClient.ets`、`Index.ets`、`PairingQrScanner.test.ets` | Gemini 4 Neon |

| v1.0.6 | 2026-12-20 | 精简移除客户端 mDNS 局域网自动发现模块（新版 OpenCode v2 `opencode serve` 已移除 `--mdns` 广播能力）：删除 `LanMdnsDiscoverer`，`ConnectPage` 聚焦扫码配对、手动输入与已保存主机档案 | 2.1–2.3、3.1–3.3、5.1、8、10 / `ConnectPage.ets`、`Index.ets`、`PairingQrScanner.ets` | Gemini 4 Neon |

| v1.0.7 | 2026-12-21 | 同步 Phase 3A/3B OpenCode v2 协议与流式对话/审批完整实现：更新 `/prompt`、`/interrupt?resume=true`（含 404 回退）、`/form/:formID/reply`、v2 分页倒序消息与 `content\[]` 结构、`/session/status` 与 `/permission` 400/404 静默降级；补充 v2 SSE 全量事件与思考/正文独立建键防覆盖规则；补充 `REASONING\_BLOCK`、`TOOL\_CARD` 及统一承载 `form.created` 与 `permission.asked` 的底部停靠卡；清理第 5.1 节“与发现”标题残留与第 9 章 `/doc` 导出说明 | 4.1、4.2、5.1、5.4、5.5、9、10 / `core\_model`、`core\_net`、`feature\_chat`、`ChatPage.ets`、`Index.ets` | Gemini 4 Neon |

| v1.0.8 | 2026-12-21 | 完成 Phase 4 最终收口并同步文档：补齐第 5.6 节 `DiffPage`（服务端 `/diff` 与 `ToolCard` 补丁融合、404 优雅降级、一维扁平化虚拟渲染、深浅色 Diff 语义色、横滚/换行切换与单文件复制）与第 5.7 节 `SettingsPage`（当前连接与多主机管理、二次确认清除凭据、`AppPreferencesStore` 本地偏好持久化、纯本地局域网排错检查卡与关于信息）；记录 Phase 3 真机放行结论与 `640vp` 宽屏 Previewer 补测留档说明；修复打开会话默认停顶问题并清理 5 个核心文件 32 处异常编译告警 | 3.2、5.6、5.7、8、10 / `feature\_diff`、`DiffPage.ets`、`SettingsPage.ets`、`AppPreferencesStore.ets`、`TranscriptListView.ets`、`core\_net`、`ServerProfileStore.ets` | Gemini 4 Neon |

| v1.0.9 | 2026-12-21 | 为 `ChatPage` 增加会话级模型切换增强能力：新增 `GET /api/model`（按 `location\[directory]` 查询并过滤 `enabled: false`，映射 `limit.context` / `status` / `variants`）与 `POST /api/session/:id/model`；将 SSE `session.model.selected` 从静默忽略升级为多端实时同步；新增 ArkUI V2 `ModelPickerSheet` 底部半模态选择面板与 `ChatPage` 紧凑模型胶囊（含异步防连点切换、失败保留原模型内联重试、手动刷新、深浅色与 `640vp` 居中适配及无障碍文案），并补齐 `core\_net` / `entry` Hypium 单元测试 | 3.2、4.1、4.2、5.4、10 / `core\_model`、`core\_net`、`AppSessionHost.ets`、`ModelPickerSheet.ets`、`ChatPage.ets` | Gemini Neon |

