# manage

[![ci](https://github.com/tuxbuddy/manage/actions/workflows/ci.yaml/badge.svg)](https://github.com/tuxbuddy/manage/actions/workflows/ci.yaml)

TuxBuddy manage 套件的**部署与说明文档**仓库：Docker Compose / systemd / Kubernetes 三种部署方式、Nginx 配置、Agent 安装脚本，以及架构、配置、迁移、旧系统兼容等全套文档。

在线文档站（VuePress）：**<https://tuxbuddy.github.io/manage/>**（源码在本仓库 `website/`，推送 main 自动发布）。

> **产品定位**：Manage 是 TuxBuddy 三条产品线之一——**Linux 系统全生命周期健康管理与可观测平台**（企业级系统观测产品及统一发行）。组织定位：AI-Native Linux 系统可观测与故障诊断生态，Kubernetes 只做系统观测（[TuxBuddy#8](https://github.com/TuxBuddy/TuxBuddy/issues/8)）。

## 套件组成

| 仓库 | 说明 | 语言/框架 |
| --- | --- | --- |
| [manage-service](https://github.com/tuxbuddy/manage-service) | 控制面（REST `/api/v1`、公开镜像源 `/repo/*`、旧 tRPC/TCP 兼容层） | Go · Hertz + oekit |
| [manage-agent](https://github.com/tuxbuddy/manage-agent) | 管理节点 Agent（多发行版、插件、指标、运维任务执行） | Go |
| [manage-frontend](https://github.com/tuxbuddy/manage-frontend) | 控制台（`/manage/*` 新控制台 + 旧页面资源） | Vue 3 + Vite + TDesign |
| [manage](https://github.com/tuxbuddy/manage) | 部署物与文档（本仓库） | Markdown / Compose / systemd / Helm |

**可选资产服务**　TuxBuddy 在 `tuxbuddy/ark` 独立维护 Ark，按需部署。Ark 从 Manage 只读导入主机，记录业务归属和变更。主机管理、告警通知和处置都在 Manage 完成。详见[架构说明](docs/architecture.md)。

## 快速开始（Docker Compose）

```bash
git clone https://github.com/tuxbuddy/manage.git
git clone https://github.com/tuxbuddy/manage-service.git
git clone https://github.com/tuxbuddy/manage-frontend.git
# 四个仓库放在同一个父目录下（compose 从兄弟目录构建镜像）

cd manage
./scripts/build-images.sh     # 构建 manage-service / manage-frontend 镜像
cd docker
cp .env.example .env          # 至少设置 AUTH_JWT_SECRET / ADMIN_INITIAL_PASSWORD / AGENT_REGISTER_TOKEN
docker compose up -d
```

打开 `http://<主机>/`，使用 `admin` 与 `ADMIN_INITIAL_PASSWORD` 登录 `/manage/` 控制台。

## 快速开始（Kubernetes）

```bash
# 集群可拉取镜像后（helm 3.8+）：
cp k8s/manage/values.yaml my-values.yaml   # 至少设置 secrets.* 三项（或改用 existingSecret）
./scripts/sync-k8s-configs.sh
helm install manage ./k8s/manage -n manage --create-namespace -f my-values.yaml
```

详见 [docs/deploy-k8s.md](docs/deploy-k8s.md)（MySQL/ClickHouse 开关、升级与回滚）。

## 文档索引

| 文档 | 内容 |
| --- | --- |
| [docs/architecture.md](docs/architecture.md) | 组件、端口、认证模型、数据流、磁盘布局 |
| [docs/deploy-docker.md](docs/deploy-docker.md) | Compose 部署：初始化、可选 MySQL/ClickHouse、repository-node、升级与备份 |
| [docs/deploy-k8s.md](docs/deploy-k8s.md) | Kubernetes Helm 部署：安装/升级/回滚、MySQL/ClickHouse 开关、ingress、备份 |
| [docs/deploy-systemd.md](docs/deploy-systemd.md) | systemd 单机部署：源码构建、单元文件、加固 |
| [docs/deploy-panel.md](docs/deploy-panel.md) | 单机面板一键部署（systemd / Docker，自动接入本机 agent） |
| [docs/agent-install.md](docs/agent-install.md) | 受管节点 Agent 安装（OpenCloudOS/CentOS/Ubuntu/Debian；HTTP 与旧 TCP 两种模式） |
| [docs/config.md](docs/config.md) | service / frontend / agent 配置参考（YAML 与环境变量） |
| [docs/migration.md](docs/migration.md) | 从旧版控制面存量环境迁移（`cmd/migrate-legacy`） |
| [docs/legacy-compat.md](docs/legacy-compat.md) | 旧 tRPC（JSON/二进制）与旧 TCP 帧兼容层说明 |
| [docs/faq.md](docs/faq.md) | 常见问题 |

## 目录结构

```
manage/
├── docker/                  # Docker Compose 部署
│   ├── compose.yaml         #   service + frontend（可选 MySQL/ClickHouse profile）
│   └── .env.example         #   环境变量模板
├── k8s/manage/              # Kubernetes Helm chart
│   ├── templates/           #   service / frontend / ingress / mysql / clickhouse
│   ├── files/               #   configs/ + nginx/ 的同步副本（sync-k8s-configs.sh 生成）
│   └── values.yaml          #   组件开关、存储、密钥、镜像等参数
├── configs/                 # manage-service 基础配置（三种部署共用）
├── nginx/manage-console.conf # 控制台 Nginx 配置（代理 /api、/repo；三种部署共用）
├── systemd/                 # manage-service / manage-agent 单元
├── scripts/
│   ├── build-images.sh      # 从兄弟仓库构建镜像（--multi-arch 支持 amd64+arm64）
│   ├── install-agent.sh     # 受管节点一键安装 Agent（支持 DOWNLOAD_URL + SHA256）
│   ├── backup.sh            # compose 部署一键备份
│   ├── sync-k8s-configs.sh  # configs/ + nginx/ → k8s/manage/files 配置副本
│   └── ci/                  # CI 自测（多系统矩阵与容器 E2E 复用同一脚本）
│       ├── selftest.sh      #   bash -n / shellcheck / 错误路径 / 输出纪律
│       └── install-agent-e2e.sh  # 多发行版容器内真实安装测试
└── docs/                    # 上述文档
```
