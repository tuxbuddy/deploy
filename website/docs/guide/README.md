# 文档索引

manage 套件的文档按「入门 → 架构 → 用户指南 → 参考 → FAQ」组织。部署细节见三个部署指南，控制台操作见用户指南。

## 入门

| 文档 | 说明 |
| --- | --- |
| **[10 分钟快速开始](quickstart.md)** | **从零到登录、Agent 在线、命令闭环** |
| [无 AI 单机面板](panel-recovery.md) | 固定版本安装、Agent 注册、升级与失败恢复演练 |
| [Docker Compose 部署](deploy-docker.md) | 初始化、可选 MySQL/ClickHouse、repository-node、升级与备份 |
| [Kubernetes 部署](deploy-k8s.md) | Helm chart：安装/升级/回滚、组件开关、ingress、OCI chart |
| [systemd 部署](deploy-systemd.md) | 裸机/单机：源码构建、单元文件、加固 |
| [Agent 安装](agent-install.md) | 受管节点一键安装（OpenCloudOS/CentOS/Ubuntu/Debian） |

## 架构

| 文档 | 说明 |
| --- | --- |
| [Manage 与 Ark 单点登录](20-zeus-sso.md) | 配置 Zeus、部门授权、双应用退出及验收 |
| [20 环境部署记录](20-deploy-log.md) | 当前镜像、实测结果与回退方法 |
| [架构总览](architecture.md) | 组件、端口、认证模型、数据流、磁盘布局 |
| [中继部署与配置指南](relay.md) | 概念角色、mTLS 证书、A→B→C→D 示例、控制台步骤、错误码排障与 v2 路线图 |

## 用户指南

| 文档 | 说明 |
| --- | --- |
| [控制台总览](../user-guide/) | 页面地图与登录 |
| [项目与集群](../user-guide/projects.md) | 项目/成员/集群管理 |
| [实例与资产](../user-guide/instances.md) | 实例列表、详情页、插件、按 IP 查询 |
| [软件仓库](../user-guide/repositories.md) | 建仓、同步、发布、分发、包管理、GPG |
| [命令与运维](../user-guide/operations.md) | 命令助手、运维任务、物料、审计 |
| [监控与 AI 助手](../user-guide/monitoring.md) | 指标采集查询、AI 助手（ai-service） |
| [中继管理](../user-guide/relay.md) | 中继节点创建/下发、YAML 差异、实时拓扑与运行详情 |

## 参考

| 文档 | 说明 |
| --- | --- |
| [配置参考](config.md) | service / frontend / agent 配置（YAML 与环境变量） |
| [REST API 总览](../reference/api-overview.md) | 按功能域查找方法、完整路径和鉴权方式 |
| [数据模型](../reference/data-model.md) | 按功能域查找数据库表 |
| [迁移指南](migration.md) | 迁移存量数据和受管节点 |
| [旧协议迁移](legacy-compat.md) | 旧 tRPC 和 Agent TCP 调用方的替换步骤 |

## 运维与开发

| 文档 | 说明 |
| --- | --- |
| [排障手册](runbook.md) | 生产 SOP：按现象定位（上线/同步/上传/磁盘/升级） |
| [开发与发布](development.md) | 本仓库目录、校验约定、网站与 chart 发版流程 |

## FAQ

| 文档 | 说明 |
| --- | --- |
| [常见问题](faq.md) | 部署、Agent 注册、令牌、上传等 |
