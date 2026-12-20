---
home: true
heroImage: /logo.svg
heroText: manage
tagline: TuxBuddy 运维管理套件 —— 控制面、多发行版 Agent、控制台与私有软件仓库
actions:
  - text: Docker Compose 快速开始
    link: /guide/deploy-docker
    type: primary
  - text: Helm 部署
    link: /guide/deploy-k8s
    type: secondary
  - text: GitHub
    link: https://github.com/tuxbuddy/manage
    type: secondary
features:
  - title: 三种部署形态
    details: Docker Compose 单机起步、systemd 裸机部署、Helm chart 上 Kubernetes（OCI chart 发布在 ghcr.io/tuxbuddy/charts/manage），可选 MySQL / ClickHouse 组件一键接线。
  - title: 多发行版 Agent
    details: manage-agent 兼容 OpenCloudOS / CentOS / Ubuntu / Debian，通过 HTTP 控制面注册、上报指标和领取运维任务。
  - title: 私有软件仓库
    details: RPM / DEB 上游同步、元数据 GPG 签名、发布版本管理、分发节点与公开镜像源（/repo），yum / apt 客户端直接可用。
  - title: 控制台与运维
    details: 在 Manage 查看主机和指标、配置告警通知、确认或关闭告警，按需使用 AI 诊断。
  - title: 可选资产台账
    details: TuxBuddy 的 Ark 独立部署，从 Manage 只读导入主机。应用、负责人和变更历史在 Ark 维护。
  - title: 统一登录
    details: Manage 与 Ark 分别接入 Zeus，独立管理会话和权限。Manage 按部门成员与角色授权。
footer: TuxBuddy · 由 VuePress 驱动
---
