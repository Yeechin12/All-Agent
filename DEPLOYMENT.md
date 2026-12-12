# All-Agent 部署与魔改指南

> 本仓库 fork 自 [openclaw/openclaw](https://github.com/openclaw/openclaw)。
> remote 约定：`origin` 指向本 fork（Yeechin12/All-Agent），`upstream` 指向
> openclaw/openclaw；定制改动走 PR 合入 `main`。
> 定位：**个人 Agent 助手**——Linux 常开服务器跑 Gateway（agent 后端），日常主力
> Android 手机 + Apple Watch（watchOS），macOS 桌面为辅。

## 现状：四端已全部就绪

| 平台 | 代码位置 | 状态 |
|---|---|---|
| Gateway 核心（agent 后端） | `src/`、`packages/` | ✅ 完整 |
| Android App（含 Wear OS 伴侣） | `apps/android` | ✅ 完整 |
| macOS App | `apps/macos` | ✅ 完整 |
| Linux App（Tauri） | `apps/linux` | ✅ 完整（本项目中仅做服务器，UI 不管） |
| **watchOS App** | `apps/ios/WatchApp`（25 个 Swift 文件） | ✅ 完整：实时语音（OpenClawWatchRTC）、通知、iPhone 中继 |

watchOS 链路说明：手表 App 经 iPhone 中继连 Gateway（WatchConnectivity 传输层在
`apps/ios/Sources/Services/WatchConnectivityTransport.swift`），**手表不持有 Gateway
凭证**（与 Wear OS 的安全契约一致）；实时语音走 `apps/shared/OpenClawWatchRTC`
（Rust WebRTC，watchOS 11+）。

## 一、Linux 服务器部署（agent 后端）

推荐 Docker Compose 路径（仓库自带 `docker-compose.yml` + `scripts/docker/setup.sh`）：

```bash
git clone <你的 fork> && cd all-agent
bash scripts/docker/setup.sh          # 构建镜像 + 起 gateway 容器
# 首次进入 onboarding：配置 LLM provider（API key）
```

关键配置（`.env`）：

| 变量 | 说明 |
|---|---|
| `OPENCLAW_GATEWAY_TOKEN` | 鉴权 token，`setup.sh` 自动生成并写入 `.env`（已有则复用）；绑定非 loopback 时必填 |
| `OPENCLAW_GATEWAY_BIND` | `lan`（局域网）或 `loopback`（仅本机，配合 Tailscale） |
| `OPENCLAW_TZ` | 容器时区 |
| `OPENCLAW_SANDBOX` | agent 执行沙箱开关（1 开启，需 Docker CLI） |

网络建议：**不要裸暴露 18789 到公网**。三选一：
1. Tailscale 组网（文档见 `docs/gateway/tailscale.md`），客户端走 tailnet 直连；
2. WireGuard / ZeroTier；
3. 必须公网时走 TLS 反代（nginx/Caddy）+ 强 token。

端口：Gateway 18789（WS）、Bridge 18790、MSTeams webhook 3978。
自带 `docker-compose.yml` 默认只把 18789 绑在 `127.0.0.1`，18790/3978
默认注释掉（用不到就不开；MSTeams webhook 需要时也应走 TLS 反代，不要裸开）。
走 Tailscale 时，把 compose 里 18789 那行的 `127.0.0.1` 改成本机 Tailscale IP
（`tailscale ip -4` 查到的 `100.x.x.x`），客户端填这个 IP + 18789；
走局域网则改成局域网 IP。不要改成 `0.0.0.0` 裸暴露公网——那样只剩 token 一道防线。

## 二、客户端配对

- **Android**：装 App 必须用 third-party flavor：
  `pnpm android:install:third-party`。默认的 `pnpm android:install` 装的是
  Play flavor，其中无障碍屏幕控制被编译期关死（开关面板不出现、
  screen-control 命令恒不可用），装了也用不了本 fork 的头号功能。
  装好后填 Gateway 地址 + token → 手机通知直回、Tile 快捷启动；
  再到应用设置里打开「控制其他应用」开关，并按提示在系统无障碍设置里
  启用对应服务。
- **watchOS**：先装 iPhone 伴侣 App（`apps/ios`，Xcode 构建），Watch App 随之安装；
  手表经 iPhone 中继，不需要单独配置 Gateway 地址。
- **macOS**：`apps/macos` 构建后同样填地址 + token。

配对有**两级审批**，缺一不可（详见 `docs/nodes/pairing-and-status.md`）：
设备连上后先批设备准入，手机重连后再批它声明的命令面。未批命令面时
没有任何手机命令生效，表现为「连上了但 agent 调不到手机能力」。在
Gateway 机器上执行：

```bash
openclaw devices list
openclaw devices approve <deviceRequestId>
# 手机重连后：
openclaw nodes pending
openclaw nodes approve <nodeRequestId>
openclaw nodes status
```

另外，screen-control 的四个命令不在默认放行名单里，还要在 Gateway 配置
（`~/.openclaw/openclaw.json`）里显式 allow，之后重启 Gateway 生效：

```json5
{
  gateway: {
    nodes: {
      commands: {
        allow: [
          "mobile.screen.capture",
          "mobile.ui.tap",
          "mobile.ui.swipe",
          "mobile.ui.setText",
        ],
      },
    },
  },
}
```

注意 allow 只是「允许这类命令被调用」；tap/swipe/setText 每次执行前仍会
弹逐次审批，截图则靠手机端开关控制。
## 三、魔改指引

常见定制点与对应位置：

| 定制 | 位置 |
|---|---|
| 品牌名/图标 | `apps/*/Resources`、`apps/android/app/src/main/res`、`apps/ios/Assets.xcassets` |
| 保留哪些聊天渠道 | `src/channels/`（删掉不用的渠道包减小体积） |
| 系统提示词/人格 | `docs/reference/templates/Soul.md` 等模板 + 配置 |
| 工具集裁剪 | `src/agents/tools/`、`packages/plugin-sdk` |
| Gateway 默认配置 | `openclaw.json` 模板 / `OPENCLAW_*` 环境变量 |
| watchOS 行为 | `apps/ios/WatchApp/Sources/`（参照 `apps/android/wear/BEHAVIOR.md` 契约） |

**升级策略**：`origin` 指向本 fork，`upstream` 指向 openclaw/openclaw，
定期 `git fetch upstream` 挑拣上游修复；定制改动走 PR 合入 `main`，
不在 `main` 上直接提交。

## 四、本机构建命令速查

```bash
pnpm install            # 依赖（首次）
pnpm build              # 构建 gateway dist
pnpm gateway:dev         # 本地起 gateway（跳过渠道）
pnpm android:install:third-party  # Android debug 安装（third-party flavor，含屏幕控制）
pnpm ios:build          # iOS/watchOS（需完整 Xcode，本机当前仅 CLT）
```

注意：iOS/watchOS 构建需要完整 Xcode（`xcode-select` 切到 Xcode 而非 CLT），
本机目前只有 Command Line Tools，iOS/watchOS 构建需在装好 Xcode 的机器上执行。

### 本机（Hackintosh）Gradle 架构探测修复记录

本机为 AMD Hackintosh（`uname -m` = x86_64），Gradle 9.8.2 的原生平台库
（`native-platform-0.22-milestone-29.jar` 里的 `MutableSystemInfo`）把
`sysctl machdep.cpu.brand_string`（CPU 品牌串 "AMD Ryzen ..."）当作「内核架构名」，
不在 `amd64/x86_64/arm64` 映射表内 → Android 构建直接失败：
`Cannot determine architecture from kernel architecture name 'AMD Ryzen ...'`。

修复方式（已完成，作用于 `~/.gradle/wrapper/dists/gradle-9.8.2-bin/*/lib/` 下的
native-platform jar）：重编译 `MutableSystemInfo`，在 `getArchitectureName()`
的 Darwin 分支补了回退——Darwin + 非 Apple/Intel 品牌串 → `x86_64`。
源码存于 `/tmp/rg-classes/src/...`（临时目录，重装 Gradle 版本后需重新应用；
升级 Gradle wrapper 版本时此补丁需重做，查找方式：解压
`native-platform-*.jar` → `javap -p` 看 `getArchitectureName` → 同法重编译替换）。
