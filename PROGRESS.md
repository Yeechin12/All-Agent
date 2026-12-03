# All-Agent 进度（Gateway 魔改优先，watchOS/Android 均搁置）

## 仓库

- **项目家仓库**：github.com/Yeechin12/All-Agent（remote `github` 已指向；
  本地分支 `all-agent-custom` 的提交先本地，完成+验证后统一 push）
- upstream：github.com/openclaw/openclaw（remote `origin`，定期 fetch 挑拣修复）

## 产品愿景（对标 Meta Muse，做得更好）

- **对标物**：[Meta Muse](https://muse.ai/)——Meta 2026-09-08 发布的个人 AI 智能体
  （Muse Spark 模型），定位「替你做事」：比价下单、管邮件日历、订行程、
  自主开浏览器操作。跑云端沙箱，仅美加开放。
- **差异化（做得更好的三件事）**：
  1. 原生 API 直连做事（EventKit/CalendarContract/HealthKit），而非浏览器自动化
  2. 中国生态：微信通知只读（Android NotificationListener）——Muse 进不来
  3. 自托管隐私：数据不过第三方，跑在用户自己的 Linux 服务器
- **目标能力清单**：日历、微信（只读）、笔记、闹钟、联系人、电话、
  高铁/飞机出行、购物（v1 建议砍）、watchOS 健康（HealthKit）
- **架构**：设备端工具执行——Gateway 工具注册表按能力路由到手机节点，
  本地执行后回传。iOS 端 Calendar/Contacts/Health Service 骨架现成，
  Android 端 NodeApp 节点体系现成。

## 功能规划（用户陆续提出的）

### Android Computer-Use（手机屏幕查看 + 模拟点击）

- **架构**：Gateway 工具 screen.control（fork 新增）→ 循环：截图 → 视觉模型
  → 动作 JSON → Android 节点执行（AccessibilityService dispatchGesture，无 root）
- **现成资产**：用户之前写的 `android-screen-control/` 模块（Programme 根目录，
  ~900 行 Kotlin：tap/long-press/swipe/setText + takeScreenshot API30+ +
  MediaProjection 前台服务），从 All-Agent revert 了，**复活集成即可**
- **OpenClaw 现状**：cua-computer 插件只管桌面（Mac/Win/Linux），Android 侧全新做；
  设备能力路由 + 人工审批机制现成可复用
- **待决**：~~① 截图隐私~~ → **已定：云端视觉 API**（用户自己的 key）；
  ~~② 安全门~~ → **已定：用户自行设置**——挂进 OpenClaw 现有 exec-approvals
  审批配置（敏感动作清单可配），不发明新机制；③ v1 范围（点按+滑动+文本，
  长按/手势/系统键后置）
- **优化**：优先无障碍 UI 树（确定性、零 token），树不够再截图视觉——
  同 cua-computer 桌面端做法

### 健康数据（watchOS → OpenClaw）

- **关键事实**：Apple Watch 数据自动同步进 iPhone HealthKit——数据通路
  不需要手表 App，iPhone 节点现成（HealthSummaryService 读 4 类）
- **缺口**：Agent 工具入口（health.query 注册）、数据类型扩展
  （HRV/血氧/睡眠分期）、趋势查询；watchOS App 只是展示层，继续搁置

## 环境备忘（agent-7 实测 + lead 补充）

- Android 构建环境已通（pnpm android:assemble BUILD SUCCESSFUL，APK 139MB；
  ScreenControlHandlerTest 10/10；全量单测 13 个失败全为预存环境问题）
- iOS：用户已装 Xcode 26.6（/Applications/Xcode.app）；
  xcodegen 2.46.0 装于 ~/.local/bin（npm 无此版本，从 GitHub release 下载——
  GitHub 直连慢，curl --http1.1 --max-time 280 可下）；工程生成：
  `cd apps/ios && ~/.local/bin/xcodegen generate`（先跑 scripts/ios-configure-signing.sh
  等前置，或 pnpm ios:gen）
- iOS 构建命令：`cd apps/ios && xcodebuild -project OpenClaw.xcodeproj -scheme
  OpenClaw -destination "generic/platform=iOS Simulator" -configuration Debug build`
- SPM 依赖（WebRTC/SwiftSodium）走 GitHub，网络差时重试即可（Xcode 缓存已克隆的）
  - **GitHub 克隆 workaround**（实测）：git 全局代理 127.0.0.1:7890——
    **代理没启动时所有 GitHub 操作全灭**（clone/xcodegen/SPM 都报
    "Failed to connect to 127.0.0.1 port 7890"）；**代理启动后直连反而是死的**
    （000/超时），一切走代理：curl -x http://127.0.0.1:7890、git 全局配置已指向它；
    HTTP/2 会断时用 --http1.1；xcodegen 2.46.0 从 GitHub release 下（npm 无此版本）
  - **SPM 解析失败 workaround**：预克隆到 /tmp/spm-packages 并 checkout pin 的
    revision（swift-sodium=cfd195c…，WebRTC=tag 154.0.0），构建加
    `-clonedSourcePackagesDirPath /tmp/spm-packages`；纯 depth-1 HEAD 克隆不满足
    revision pin，Xcode 仍会重试克隆
- watchOS：watchOS SDK 在 Xcode 内；watchOS 模拟器 runtime 单独下载（用户进行中）
- Hackintosh Gradle 补丁在，Gradle wrapper 升级时需重做

## 开发中（2026-12-02 派发，三个子智能体并行）

- ~~agent-1/2/4/5/6 中途夭折（环境问题，零产出）~~ → **lead 接管全部开发**，
  agent-3 留下 iOS 健康扩展的实质工作（已审查采纳）
- ✅ **extensions/screen-control**（TS 插件，vitest 3 过）：
  mobile.screen.capture（安全）+ mobile.ui.tap/swipe/setText（dangerous 门控）
- ✅ **Android screen-control 集成**（Kotlin，编译+单测已验证）：
  screencontrol 包（服务+门面）、ScreenControlHandler（4 命令+参数校验）、
  InvokeDispatcher 门控接入、manifest/配置/字符串、Robolectric 单测（10/10）
- ✅ **iOS 健康扩展**（Swift，swiftc -parse 语法验证已过后、xcodebuild 待 Xcode）：
  HRV/血氧/心率/睡眠分期/心率区间/日序列、week/month 周期、consent 文案、
  契约与测试更新；health.summary 命令链全通（Gateway 核心策略表已注册）

**对接协议**（Gateway 插件 ↔ Android 节点）：
- 命令：mobile.screen.capture / mobile.ui.tap / mobile.ui.swipe / mobile.ui.setText
- 截图返回：{mimeType, width, height, image: "data:image/png;base64,..."}
- 动作参数：tap{x,y}、swipe{x1,y1,x2,y2}、setText{text}；错误码 SCREEN_CONTROL_UNAVAILABLE
- 能力广播：复用 MobileUI 能力名；敏感动作走现有 exec-approvals 审批

**验证状态**：TS 插件单测通过；Android 已编译验证通过（assemble + ScreenControlHandlerTest 10/10，
见下「构建环境备忘」）；iOS 已语法验证（swiftc -parse 全过，无 xcodebuild）。

## 构建环境备忘（2026-12-02 本机验证通过）

### Android（apps/android，Hackintosh macOS）

环境变量（每次构建前 export）：
```bash
export ANDROID_HOME=~/Library/Android/sdk
export ANDROID_SDK_ROOT=~/Library/Android/sdk
export JAVA_HOME=/Library/Java/JavaVirtualMachines/jdk-25.jdk/Contents/Home
```
- SDK：platforms;android-37.2 + build-tools;37.0.0 + platform-tools；`local.properties` 已写 sdk.dir
- daemon JVM：gradle-daemon-jvm.properties 已钉 JDK 25（foojay URL 已删）
- Hackintosh 补丁：native-platform jar 的 MutableSystemInfo 已重编译替换（.orig 备份在旁）；
  **Gradle wrapper 升级时需重做**（方法见 DEPLOYMENT.md）
- **网络**：Maven Central 从本机下载大文件必断（81MB KSP jar、159MB Robolectric
  nativeruntime、213MB android-all 均实测 premature EOF / 429）。已写
  `~/.gradle/init.d/mirrors.gradle`：把 repo.maven.apache.org/dl.google.com/
  plugins.gradle.org 重写为阿里云镜像（public/google/gradle-plugin 三个仓库）。
  注意仓库声明在 settings.gradle.kts 的 dependencyResolutionManagement，
  重写必须挂在 settingsEvaluated（不是 allprojects）——已踩过坑。
- Robolectric 运行时（android-all-instrumented）走 `~/.m2/repository` 缓存，
  首次跑单测会下载 ~400MB，慢但只需一次

命令与结果：
- `pnpm android:assemble` → **BUILD SUCCESSFUL**（:app:assemblePlayDebug + :wear + :wear-shared）
- `./gradlew :app:testPlayDebugUnitTest --tests ai.openclaw.app.node.ScreenControlHandlerTest`
  → **10/10 通过**（commit 8ab656a95）
- `pnpm android:test` 全量：3835 tests / 13 failed——**全部为环境问题，与新代码无关**：
  ① ConversationNotificationsTest 首次失败是 SDK34 运行时下载 EOF，重试即过；
  ② NodeForegroundServiceTest/GatewaySessionTlsTest/ChatInlineWidgetTlsTest 等 12 个：
  JDK 25 + Robolectric conscrypt 的 `JarVerifier` 初始化失败
  （ASN.1 DIGEST_AND_KEY_TYPE_NOT_SUPPORTED），TLS fixture 建不了 keystore；
  ③ ChatTurnRecapResolverTest：JVM `-Duser.language=zh` 下阿拉伯数字格式化。
  这三类在装 Xcode/换 JDK 或 CI 环境应自然消失；新代码（screen-control）零失败。
- 修复合并 commit：`8ab656a95 fix(android): compile fixes for screen-control integration`
  （contentOrNull import、coroutines 1.11 resume 需 onCancellation lambda、
  InvokeDispatcherTest 新构造参数、ScreenControlHandlerTest 的 Main dispatcher 设置）

### iOS（apps/ios + apps/shared/OpenClawKit）

- **Xcode 未安装**：xcode-select 指向 CommandLineTools；softwareupdate 无完整 Xcode；
  本机无 brew/xcodes 工具 → **Xcode 安装需用户手动完成**（Apple ID 交互登录 + ~12GB 下载）
- swiftc 6.3.3（CLT 自带）可用：`swiftc -parse <file>` 语法检查全过
  （HealthSummaryService.swift、NodeAppModel.swift、IOSDeviceSettingsConsent.swift、
  LocalDeviceSettingsScreen.swift、OpenClawKit HealthCommands.swift、HealthCommandsTests.swift）
  ——只查语法，import/类型未验证；**无编译错误需修，iOS 无 fix commit**
- 装好 Xcode 后：`cd apps/ios && xcodebuild build`（或 SPM `swift build`）做真实验证

## 最终方案

- **Linux Gateway**：魔改 OpenClaw（fork 在 `openclaw/`，分支 `all-agent-custom`）——agent 后端，跑常开服务器。**当前主线**
- **watchOS App**：自研（SwiftUI），**已搁置**——将来开工时的既定偏好：**iPhone 中继**
  （自写极简 iPhone 伴侣 App + WatchConnectivity），协议届时再定
- **Android**：搁置未定（环境已备好，代码未动）
- **macOS**：暂用 OpenClaw 原版 App（待确认）

## 已完成（截至上次暂停）

- [x] fork 定位 + 分支 `all-agent-custom`（6 个提交：部署文档 ×2、Hackintosh 修复记录、daemon JVM 25、进度文件）
- [x] `pnpm install` + `pnpm build` 通过；Gateway 生产路径冒烟通过（HTTP 200，19 插件）
- [x] Android 环境：SDK 37.2 + JDK 25 + local.properties（构建被暂停，暂不需要）
- [x] Hackintosh Gradle 架构探测修复（MutableSystemInfo 重编译补丁，Gradle 升级时需重做）
- [x] 文档：`DEPLOYMENT.md`、`deploy/server-setup.md`

## watchOS 自研 App（搁置，将来开工时的设计输入）

- 连接模型已定：**iPhone 中继**（自写极简 iPhone 伴侣 App + WatchConnectivity）
- 协议未定：届时二选一——移植 OpenClaw Gateway Protocol，或魔改 Gateway 加轻量 watch API
- v1 功能范围未定（文字聊天 + 通知为最小闭环的默认假设）
- 推送链路：APNs 需证书 + 服务器配置
- 参考资产（只读借鉴，不抄代码）：`apps/android/wear/BEHAVIOR.md`（行为契约）、
  `apps/ios/WatchApp/Sources/`（功能清单）、`apps/shared/OpenClawWatchRTC/README.md`（实时语音可行性）

## 待办（当前主线：Gateway 部署 + 魔改）

1. **Linux 服务器部署**：用户在服务器上执行 `deploy/server-setup.md`
   （clone fork、.env token、`scripts/docker/setup.sh`、Tailscale 组网、LLM onboarding）
2. **工具接入开工顺序**（用户说「再说」）：Android 先行（微信/闹钟/通话记录
   差异化最大）vs iOS 先行（代码现成见效快）vs 先部署 Gateway——未定
3. **Gateway 魔改点**：渠道裁剪？人格模板？工具集？默认配置？— 待用户定
4. （搁置）watchOS App：设计已定一半（iPhone 中继），等用户喊开工
5. ~~（搁置）Android App 构建~~ → **已验证通过**（2026-12-02：assemble + 单测，
   见「构建环境备忘」）；iOS 编译验证仍待 Xcode 安装
6. （待确认）macOS 是否用原版 App

## 注意事项

- Gradle 升级 wrapper 版本时 Hackintosh 补丁需重做（方法见 DEPLOYMENT.md）
- web_search 配额上次用完（DeepSeek 402），再遇到换查询词或稍后再试
- 本机无真机、无完整 Xcode（iOS/watchOS 编译验证需先装 Xcode）
- 服务器部署前确认：服务器能跑 Docker、有公网或 tailnet 接入方案
