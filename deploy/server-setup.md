# Linux 服务器部署（Gateway 后端）

在一台常开、能跑 Docker 的 Linux 机器上执行。客户端（Android/macOS/watchOS）
通过 Tailscale 或 WireGuard 连入，**不要把 18789 裸暴露到公网**。

## 1. 拉代码

```bash
git clone https://github.com/Yeechin12/All-Agent.git all-agent
cd all-agent
```

## 2. 配置 .env

```bash
cp .env.example .env
openssl rand -hex 32 | tee -a .env   # 生成 OPENCLAW_GATEWAY_TOKEN（复制到 .env 里）
```

编辑 `.env`，至少设置：

```
OPENCLAW_GATEWAY_TOKEN=<刚才生成的 token>
OPENCLAW_GATEWAY_BIND=lan          # 局域网/tailnet 绑定
OPENCLAW_TZ=Asia/Shanghai          # 你的时区
```

（可选）`OPENCLAW_SANDBOX=1` 开启 agent 执行沙箱——更安全但部分工具受限，
第一版可不开。

## 3. 构建并启动

```bash
bash scripts/docker/setup.sh
```

脚本会构建镜像 `openclaw:local` 并以 compose 起 gateway 容器（带健康检查、
自动重启）。首次启动后进入 onboarding：配置 LLM（填 API key）。

## 4. 验证

```bash
docker compose ps                  # gateway 应为 healthy
curl -s http://127.0.0.1:18789/     # 本机应返回 200/401 之类（非 000）
openclaw gateway status             # 或 docker compose exec openclaw-cli openclaw status
```

## 5. 网络（客户端怎么连）

推荐 Tailscale：

```bash
# 服务器和所有客户端设备都装 Tailscale并登录同一账号
tailscale up
# 服务器上确认网段：
tailscale ip -4
```

客户端填的 Gateway 地址 = 服务器的 Tailscale IP（如 `100.x.x.x`），
端口 18789，token 用第 2 步生成的。Android/macOS App 内有对应配置页。

不用 Tailscale 的替代：WireGuard / ZeroTier，或仅在家用 LAN 内使用
（`OPENCLAW_GATEWAY_BIND=lan` + 防火墙只放行 tailnet/LAN）。

## 6. LLM 配置（onboarding）

首次打开 Control UI（`http://<服务器IP>:18789/`，仅建议经 tailnet 访问）
或跑 CLI onboarding，填入你的 API key（Anthropic/OpenAI/DeepSeek 等都支持）。

## 7. 日常运维

```bash
docker compose logs -f openclaw-gateway   # 看日志
docker compose restart openclaw-gateway  # 重启
docker compose pull && docker compose up -d   # 更新镜像（先 git pull）
```

数据都在挂载目录（默认 `~/.openclaw`）：会话、记忆、配置、workspace 全在这，
删容器不丢数据。
