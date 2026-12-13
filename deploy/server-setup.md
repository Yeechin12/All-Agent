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
```

编辑 `.env`，至少设置：

```
OPENCLAW_GATEWAY_BIND=lan          # Docker 场景保持 lan；暴露面由 compose 端口绑定控制（见第 5 节），改 loopback 会连不上
OPENCLAW_TZ=Asia/Shanghai          # 你的时区
```

`OPENCLAW_GATEWAY_TOKEN` 不用自己生成：`scripts/docker/setup.sh` 会自动
生成随机 token 并写进 `.env`（已有的会复用）。注意 `.env.example` 里那行
token 是占位符，Gateway 会拒绝用它启动；把那行删掉或留空即可，setup.sh
会写入真 token。装完后 token 在仓库目录的 `.env` 里查，客户端配对时填它。
不要把 `openssl rand` 的输出裸追加进 `.env`——没有 `KEY=` 的行会把
compose 的 env 解析写坏。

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
docker compose exec openclaw-cli openclaw status   # 宿主机一般没装 openclaw CLI，走容器里查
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
端口 18789，token 用 `.env` 里的 `OPENCLAW_GATEWAY_TOKEN`。
Android/macOS App 内有对应配置页。

注意自带 `docker-compose.yml` 默认把 18789 只绑在 `127.0.0.1`（防公网
裸暴露）。走 Tailscale 时，要把 compose 里 18789 那行的 `127.0.0.1`
改成本机 Tailscale IP 再 `docker compose up -d`，否则客户端连不上。
容器内的 `OPENCLAW_GATEWAY_BIND` 保持 `lan` 不要改 `loopback`——Docker
把端口转发到容器 IP，进程只绑容器内 loopback 时转发进来的连接没人接。
Bridge 18790 与 MSTeams 3978 默认不发布，需要时按 compose 里注释打开。

不用 Tailscale 的替代：WireGuard / ZeroTier，或仅在家用 LAN 内使用
（`OPENCLAW_GATEWAY_BIND=lan` + 防火墙只放行 tailnet/LAN）。

## 6. LLM 配置（onboarding）

首次打开 Control UI（`http://<服务器IP>:18789/`，仅建议经 tailnet 访问）
或跑 CLI onboarding，填入你的 API key（Anthropic/OpenAI/DeepSeek 等都支持）。

## 7. 日常运维

```bash
docker compose logs -f openclaw-gateway   # 看日志
docker compose restart openclaw-gateway  # 重启
git pull && bash scripts/docker/setup.sh  # 更新：拉新代码后重跑 setup（会重建本地镜像）
```

镜像是本地构建的 `openclaw:local`，`docker compose pull` 拉不到新版本，
只 `up -d` 也不会重建——更新必须重跑 setup.sh（或 `docker compose up -d --build`）。

### 备份（换机/恢复要备全三处）

数据不在一个目录里，漏备任何一处都会丢凭证：

| 位置 | 内容 |
|---|---|
| `~/.openclaw` | 会话、记忆、配置（openclaw.json）、workspace |
| `~/.openclaw-auth-profile-secrets` | auth profile 加密密钥（丢了已存的登录凭证解不开） |
| 仓库目录 `.env` | Gateway token 与部署设置 |

```bash
tar czf all-agent-backup-$(date +%F).tar.gz -C ~ .openclaw .openclaw-auth-profile-secrets
cp .env all-agent-backup.env   # 与上面的包放一起，妥善保管
chmod 600 all-agent-backup.env
```

`.env` 与密钥目录含凭证：本机权限收紧（`chmod 600 .env`、
`chmod 700 ~/.openclaw-auth-profile-secrets`），备份包不要放公开网盘。
删容器不丢数据；删上面三处才丢。
