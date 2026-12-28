# TuxBuddy Deploy

> Manage 保持原有目录，AI 可独立安装，两个套件分别维护版本、凭据、数据卷和回滚流程。

| 安装目标 | 入口 |
| --- | --- |
| Manage 集中运维 | [Compose](docker/compose.yaml) · [Helm](k8s/manage/Chart.yaml) · [Kustomize](k8s/base/kustomization.yaml) |
| TuxBuddy AI 独立部署 | [快速开始](ai/README.md) · [Compose](ai/docker/compose.yaml) · [Helm](ai/k8s/ai/Chart.yaml) |
| Ark CMDB | [独立交付](https://github.com/tuxbuddy/ark) · [Manage 配置](docs/architecture.md) |

## 原仓升级

原 `manage` 仓已改名，使用现有检出时执行 `git remote set-url origin https://github.com/tuxbuddy/deploy.git`。保留现有目录、Compose 项目名、Helm release、数据卷和 Secret。GitOps 请将 `repoURL` 指向新地址，部署子目录保持原路径。独立 AI 用户参阅 [AI 升级与回退](ai/README.md)。

## Manage

[![ci](https://github.com/tuxbuddy/deploy/actions/workflows/ci.yaml/badge.svg)](https://github.com/tuxbuddy/deploy/actions/workflows/ci.yaml)

TuxBuddy Manage 套件的**部署与说明文档**仓库：Docker Compose / systemd / Kubernetes 三种部署方式、Nginx 配置、Agent 安装脚本，以及架构、配置、升级与运维等全套文档。

在线文档站（VuePress）：**<https://tuxbuddy.github.io/deploy/>**（源码在本仓库 `website/`，推送 main 自动发布）。

> **产品定位**：Manage 是 TuxBuddy 三条产品线之一——**Linux 系统全生命周期健康管理与可观测平台**（企业级系统观测产品及统一发行）。组织定位：AI-Native Linux 系统可观测与故障诊断生态，Kubernetes 只做系统观测（[TuxBuddy#8](https://github.com/TuxBuddy/TuxBuddy/issues/8)）。

## 套件组成

| 仓库 | 说明 | 语言/框架 |
| --- | --- | --- |
| [manage-service](https://github.com/tuxbuddy/manage-service) | 控制面、告警通知与处置（REST `/api/v1`、公开镜像源 `/repo/*`） | Go · Hertz + oekit |
| [manage-agent](https://github.com/tuxbuddy/manage-agent) | 管理节点 Agent（多发行版、插件、指标、运维任务执行） | Go |
| [manage-frontend](https://github.com/tuxbuddy/manage-frontend) | 控制台（`/manage/*`） | Vue 3 + Vite |
| [ark](https://github.com/tuxbuddy/ark) | 独立 CMDB，按 Manage 部门和角色授权 | Go |
| [ai-service](https://github.com/tuxbuddy/ai-service) | 控制台内诊断，通过 Manage 验证用户会话 | Go |
| [deploy](https://github.com/tuxbuddy/deploy) | 部署物与文档（本仓库） | Markdown / Compose / systemd / Helm |

**可选资产服务**　TuxBuddy 在 `tuxbuddy/ark` 独立维护 Ark，按需部署。Ark 只读同步主机和环境。启用后在主机列表点击「业务归属 · Ark」，或在主机详情和告警中查看当前归属、负责人和近期变更。主机管理、告警通知和处置都在 Manage 完成。详见[架构说明](docs/architecture.md)。

## 快速开始（Docker Compose）

```bash
git clone https://github.com/tuxbuddy/deploy.git
git clone https://github.com/tuxbuddy/manage-service.git
git clone https://github.com/tuxbuddy/manage-frontend.git
git clone https://github.com/tuxbuddy/manage-agent.git
git clone https://github.com/tuxbuddy/ai-service.git
# 五个仓库放在同一个父目录下。前端构建使用 Node.js 22.24 和 npm。

cd deploy
./scripts/build-images.sh     # 构建 manage-service、manage-agent 和 manage-frontend
cd docker
cp .env.example .env          # 至少设置 AUTH_JWT_SECRET / ADMIN_INITIAL_PASSWORD / AGENT_REGISTER_TOKEN
docker compose build ai-service    # 已有可用镜像时可以跳过
docker compose up -d
```

打开 `http://<主机>/`，使用 `admin` 与 `ADMIN_INITIAL_PASSWORD` 登录 `/manage/` 控制台。

## 快速开始（Kubernetes）

20 环境使用 [AI Agent 个人终端](ai-agent/README.md) 按需查询资产。[Ark 的项目级同步补丁](k8s/examples/sdk-20/README.md)及[切换验证记录](docs/20-deploy-log.md#ark)适用于同一套 Manage SDK v0.2.0。

已有 Manage 和 Ark 的环境可参考[使用 Zeus 单点登录](docs/20-zeus-sso.md)，其中包括两个客户端、HTTPS 入口、权限边界和匿名检查。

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
| [告警值班与升级验收](docs/incident-duty.md) | 渠道归属、维护静默、实测与回退、五人首次诊断计时 |
| [docs/deploy-docker.md](docs/deploy-docker.md) | Compose 部署：初始化、可选 MySQL/ClickHouse、repository-node、升级与备份 |
| [docs/deploy-k8s.md](docs/deploy-k8s.md) | Kubernetes Helm 部署：安装/升级/回滚、MySQL/ClickHouse 开关、ingress、备份 |
| [docs/deploy-systemd.md](docs/deploy-systemd.md) | systemd 单机部署：源码构建、单元文件、加固 |
| [docs/panel-recovery.md](docs/panel-recovery.md) | 无 AI 单机面板的固定版本新装、升级、同卷回退与备份恢复实测 |
| [docs/deploy-panel.md](docs/deploy-panel.md) | 单机面板一键部署（systemd / Docker，自动接入本机 agent） |
| [docs/agent-install.md](docs/agent-install.md) | 受管节点 Agent 安装与 HTTP 控制面注册 |
| [docs/config.md](docs/config.md) | service / frontend / agent 配置参考（YAML 与环境变量） |
| [docs/migration.md](docs/migration.md) | 从早期部署环境迁移的核对清单与验收步骤 |
| [docs/release.md](docs/release.md) | 组合发行、组件版本和 HTTP 接入契约 |
| [docs/faq.md](docs/faq.md) | 常见问题 |

## 目录结构

```
deploy/
├── ai/                   # 独立 AI 部署、备份与安装测试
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

## 许可证

本仓（TuxBuddy Manage 套件部署与文档）采用 **GNU General Public License v2.0 only**（SPDX: `GPL-2.0-only`，见 [`LICENSE`](./LICENSE)）。Manage 套件派生自 OpenCloudOS OCManager（GPL-2.0）的归属说明与第三方组件说明见 [`NOTICE`](./NOTICE)。
