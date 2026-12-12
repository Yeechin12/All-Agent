# All-Agent 🦞

个人 AI 助手 —— fork 自 [openclaw/openclaw](https://github.com/openclaw/openclaw)，
魔改为「深度接入手机的个人 Agent」：Linux 常开服务器跑 Gateway（agent 后端），
Android / iOS / watchOS 设备作为节点连接，对标并超越 Meta Muse
（原生 API 直连做事，而非浏览器模拟；自托管，数据只经你自己的
API key 发往你选的云端模型厂商）。

## 架构一览

```
Linux 服务器（Gateway：LLM 编排 / 工具路由 / 会话记忆 / 审批门）
   ▲  Tailscale/LAN + 配对 token
Android 节点（日历/联系人/截屏点击 computer-use/微信通知只读…）
iOS 节点（日历/联系人/健康 HealthKit/watch 中继）
watchOS 伴侣 App（自研，展示层：抬腕速览/快捷动作）
```

设备端工具执行：Agent 推理要读手机数据时，Gateway 按能力路由到手机节点
本地执行（EventKit / AccessibilityService / HealthKit），结果回传 Gateway。
需要说清的是：对话内容、以及 computer-use 时的手机截图，会经你自己的
API key 发往云端模型厂商（视觉模型看截图才能决定点哪）；除此之外不经
任何第三方中转，Gateway 与数据都跑在你自己的服务器上。

## 本 fork 的功能改动

- **extensions/screen-control**：Gateway 插件，Android computer-use 桥
  （`mobile.screen.capture` 截图给模型；`mobile.ui.tap/swipe/setText`
  无障碍手势，敏感动作走审批门）
- **apps/android**：`screencontrol` 包（无障碍服务 + 手势 + 截图）、
  `ScreenControlHandler` 节点能力、manifest/配置接入
- **apps/ios + OpenClawKit**：健康摘要扩展（HRV / 血氧 / 睡眠分期 /
  心率区间 / 日趋势序列，支持 week/month 周期）

## 部署

Gateway 跑在自己的 Linux 服务器上（Docker Compose），详见
[deploy/server-setup.md](deploy/server-setup.md)。总指南见
[DEPLOYMENT.md](DEPLOYMENT.md)，架构评审稿见 [ARCHITECTURE.md](ARCHITECTURE.md)。

## 上游

代码 fork 自 openclaw/openclaw（MIT）。remote 约定：`origin` 指向本 fork，
`upstream` 指向 openclaw/openclaw，定期 `git fetch upstream` 挑拣上游修复；
本仓库的定制改动走 PR 合入 `main`。
