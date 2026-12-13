# All-Agent 架构评审稿

> 供用户审核。基于对 OpenClaw master 源码的实际盘点（2026-12-02），
> 非营销描述。标注【现有】= OpenClaw 已实现；【fork 新增】= 我们要写的。

## 一、系统总览

```
┌────────────────────────────────────────────────────────────┐
│ Linux 常开服务器（你的 VPS/家用机）                          │
│  OpenClaw Gateway【现有】                                    │
│  ├─ Agent 循环：LLM 编排（云端 API）→ 工具调用 → 回复       │
│  ├─ 会话/记忆/技能/定时任务（SQLite）                        │
│  ├─ 工具注册表 + 设备能力路由                                │
│  ├─ 审批门（exec-approvals，现成）                          │
│  └─ WebSocket :18789（配对 token 鉴权）                     │
└────────────────────────────────────────────────────────────┘
        ▲ 配对/WS/TLS（Tailscale 或 LAN）
  ┌─────┴───────────────┬──────────────────────┐
  │ iPhone 节点          │ Android 节点          │  【现有】
  │ Swift App           │ Kotlin App           │
  │ ├─ 日历/联系人/      │ ├─ NodeApp 节点体系   │
  │ │  健康(HealthKit)   │ ├─ 日历/联系人        │
  │ ├─ 节点能力广播      │ └─ (计算机使用待集成) │
  └─────────────────────┴──────────────────────┘
        ▲ WatchConnectivity
  ┌─────┴──────┐
  │ watchOS App │ 【自研，搁置——展示/快捷层】
  └────────────┘
```

## 二、核心机制：设备端工具执行（一切功能的基石）

这是整个架构最关键的设计，OpenClaw 已实现【现有】：

```
Agent（LLM 推理）决定调用工具 "读日历"
  → Gateway 查工具注册表：calendar 能力在哪个节点？
  → 路由到 iPhone 节点（WS 调用）
  → iPhone 本地 EventKit 执行 → 结果回传
  → Agent 继续推理（可能再调下一个工具）
```

**为什么重要**：手机 App 的数据（日历、微信通知、健康）只有手机本地能读——
Gateway 在服务器上永远读不到。设备端工具执行让「Agent 大脑」和「手机数据」
通过能力路由连起来。这就是 Muse（云端沙箱+浏览器模拟）做不到而你能做的
「原生直连」。

## 三、三条功能线的数据流

### 1. Android Computer-Use【fork 新增】

```
Gateway 工具 screen_capture【fork 新增】+ 八个节点命令 mobile.screen.capture / mobile.ui.tap / mobile.ui.longPress / mobile.ui.swipe / mobile.ui.setText / mobile.ui.clickText / mobile.ui.back / mobile.ui.home
  循环：
   1. 截图请求 → Android 节点 takeScreenshot（API 30+，你的模块已有）
   2. 截图 → 云端视觉 API（已定：用户自己的 key）→ 动作 JSON
      （优化：先取无障碍 UI 树【现有机制】，树不够再截图）
   3. 动作（tap/longPress/swipe/setText/clickText/back/home）→ Android 节点
      AccessibilityService dispatchGesture 执行【你的模块已有，无 root】
   4. 执行回执 → Gateway → 回到 1，直到任务完成
  安全门：八个命令全部 dangerous 分级 + 逐次审批（截图也一样，allow-once、
      无审批通道 fail-closed）；tap/longPress/swipe/setText/clickText 强制
      带 expectedPackage（截图报告的前台包名，执行时前台不符则手机拒绝，
      back/home 豁免）；clickText 精确匹配控件文字；插件禁用时核心以
      PLUGIN_POLICY_MISSING fail-closed，不会绕过审批直通手机
```

### 2. 健康数据【fork 新增工具入口】

```
Apple Watch（传感器）
  → 自动同步进 iPhone HealthKit【系统行为，无需代码】
iPhone 节点 HealthSummaryService【现有：读步数/睡眠/静息心率/运动】
  → fork 扩展：+HRV/血氧/睡眠分期/心率区间 + 趋势查询
  → Gateway 节点命令 health.summary（period: today/week/month）
  → Agent 自然语言调用（"昨晚睡得怎么样"）
watchOS App【自研，搁置】：抬腕速览/实时 workout 心率/快捷动作——
  纯展示层，不参与数据通路（数据还是 iPhone 一条路）
```

### 3. 手机 App 深度接入【部分现有 + fork 扩展】

| 能力 | iOS | Android | 通路 |
|---|---|---|---|
| 日历/提醒/联系人 | 【现有】 | 【现有】 | 设备端工具执行 |
| 微信只读 | — | fork 新增 NotificationListener | 通知内容→节点→Agent |
| 闹钟/通话记录 | —（iOS 无 API） | fork 新增 | 同上 |
| 航班状态 | 服务端工具【fork 新增】 | 同左 | Gateway 直连公开 API，不经手机 |

## 四、安全模型

| 面 | 措施 | 状态 |
|---|---|---|
| 网络 | Gateway 不裸暴露公网；Tailscale/LAN 直达；token 鉴权 | 【现有】docker-compose 配置 |
| 设备配对 | 节点配对协议（手机 App 扫码/码配对） | 【现有】 |
| 凭证 | 截图/健康数据出设备前明示流向；API key 只在服务器 | fork 需明示截图隐私 |
| 审批 | exec-approvals 分级（computer-use 敏感动作清单可配） | 【现有机制】 |
| 沙箱 | agent 执行可选 Docker 沙箱 | 【现有】开关 |

## 五、部署形态

- **Gateway**：Docker Compose【现有】，数据挂载在 `~/.openclaw`（会话/记忆/配置全持久）
- **LLM**：云端 API key（onboarding 配置）
- **客户端**：Android App debug 构建（环境已备）；iOS/watchOS 待 Xcode
- **网络**：Tailscale 组网，服务器+手机同账号

## 六、现有 vs. 待建清单（诚实盘点）

**现有（直接用）**：
- Gateway 全套（Agent 循环、工具路由、审批、配对、插件体系 19 个）
- iOS App：日历/联系人/健康服务、节点体系
- Android App：NodeApp 节点体系、日历能力
- 部署件：docker-compose、setup.sh、tailscale 文档

**fork 新增（要写的）**：
1. Gateway 工具注册：screen_capture（computer-use 循环 + 八个命令逐次审批，含截图）
2. Android 集成：你的 screen-control 模块复活进 App（manifest/权限/能力广播）
3. 健康命令：health.summary + HealthSummaryService 扩展（数据类型+趋势）
4. Android：微信通知监听、闹钟、通话记录（NotificationListener 等）
5. 服务端工具：航班/高铁查询
6. watchOS App（搁置期不做）
7. 渠道裁剪/人格模板等定制（等你定）

## 七、已知约束（审核时注意）

1. **iOS 硬限制**：闹钟/笔记/通话记录无公开 API——不是技术问题，Apple 不开放
2. **微信写入**：个人微信无官方 API，协议破解有封号风险——只做只读
3. **截图隐私**：computer-use 截图会过云端视觉 API（已定接受，key 是你的）
4. **12306/购票**：查询可用非官方接口（脆弱），购票保持手动
5. **watchOS**：数据通路不需要手表 App（HealthKit 自动同步），App 只是展示层
6. **Hackintosh**：本机构建需 Gradle 补丁（已做，Gradle 升级需重做）
