# TuxBuddy AI 独立部署

> 下列命令以交付仓的 `ai/` 为起点。Manage 控制台用户按[组合部署说明](../README.md)操作。

`ai-service`（AI 对话与工具编排服务）与 `ai-agent`（终端 TUI Agent）的**安装、部署与产品介绍网站**集中仓。

组件与交付入口

| 仓库 | 说明 |
|---|---|
| [tuxbuddy/ai-service](https://github.com/tuxbuddy/ai-service) | AI 对话/ReAct 工具编排 + diaglite 诊断网关 + diagagent（Go + oekit + Hertz） |
| [tuxbuddy/ai-agent](https://github.com/tuxbuddy/ai-agent) | 终端原生 TUI Agent（沙箱执行 / MCP / 技能 / 多子代理） |
| [交付仓根目录](../README.md) | Manage 组合交付和发行清单 |

## 仓库布局

```
docker/        compose 部署（ai-service + diaglite + 产品站 nginx；mysql/redis/diag profile）
configs/       生产参考配置（ai-service / diaglite）
deploy/        systemd 单元（裸机/虚机部署）
scripts/       镜像构建 / 双组件安装 / 备份 / CI 自测
k8s/ai/        Helm chart（Deployment/Ingress/可选 mysql+redis，站点经 nginx 容器随包发布）
site/          产品介绍静态站（纯 HTML/CSS，无构建依赖，nginx 直接托管）
docs/          中文部署与配置文档
```

## 快速开始

### Docker Compose（推荐）

将 `ai-service` 和交付仓检出在同一级目录，进入交付仓的 `ai/` 执行 `bash scripts/build-images.sh`。也可以提前拉取包含 ai-service、diaglite、diagagent 的镜像，并在下方的 `.env` 设置 `AI_SERVICE_IMAGE` 指向该镜像。独立运行不依赖 Manage，远程任务执行另见 [FAQ](docs/faq.md)。

从旧仓升级时，保留原来的 Compose 项目名（默认 `ai`）、卷和运行时密钥。先停止写入并按 [备份说明](docs/faq.md) 备份。逐项合并旧的 `.env` 和自定义配置，特别检查诊断执行后端。需要回退时，使用原检出和镜像，必要时将备份恢复到空卷。不要使用 `down -v` 清除业务卷。

```bash
cd docker
cp .env.example .env && vim .env     # 设置 .env.example 的必填项，渲染时也要提供 MYSQL_ROOT_PASSWORD
docker compose up -d
# 控制台与产品站:  http://<host>:8080
# ai-service API:  http://<host>:18000
# diaglite API:    http://<host>:8787
```

### 裸机 systemd

```bash
sudo bash scripts/install-service.sh        # 安装 ai-service + systemd 单元
sudo bash scripts/install-agent.sh          # 安装 ai-agent（终端 Agent）
```

### Kubernetes

```bash
helm install ai k8s/ai \
  --set secrets.authJwtSecret=$(openssl rand -hex 32) \
  --set secrets.llmApiKey="$LLM_API_KEY" \
  --set secrets.diagliteApiToken="$DIAGLITE_API_TOKEN"
```

## 文档

- [架构总览](docs/architecture.md)
- [Docker Compose 部署](docs/deploy-docker.md)
- [systemd 裸机部署](docs/deploy-systemd.md)
- [Kubernetes/Helm 部署](docs/deploy-k8s.md)
- [ai-agent 安装](docs/install-agent.md)
- [配置参考](docs/config-reference.md)
- [FAQ](docs/faq.md)

## 平台支持

Linux amd64 / arm64：Ubuntu 22.04/24.04、Debian 12/13、Rocky 9、CentOS Stream、OpenCloudOS。
macOS 不在支持范围。
