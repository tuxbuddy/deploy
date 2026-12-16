# 控制台总览

控制台随 manage-frontend 一起部署，入口为 `http://<主机>/manage/`（默认重定向 `/manage/projects`）。使用 `admin` 与 `ADMIN_INITIAL_PASSWORD` 首次登录，**登录后立即改密**（右上角 → 改密）。

![控制台总览](../guide/images/dashboard.png)

## 页面地图

| 路由 | 页面 | 主要用途 |
| --- | --- | --- |
| `/manage/projects` | 项目 | 项目列表、成员、项目详情 |
| `/manage/clusters` | 集群 | 集群 CRUD、内核分布、映射导入 |
| `/manage/instances` | 实例 | 资产列表、导入导出、按 IP 查询 |
| `/manage/instances/:id` | 实例详情 | 概览/资产/软件清单/插件/指标/运维 |
| `/manage/monitoring` | 监控 | 多指标图表、最新值、指标元数据 |
| `/manage/operations` | 运维 | 升级/配置推送/重启等任务下发与跟踪 |
| `/manage/artifacts` | 物料 | 上传（分片）、下载、分发 |
| `/manage/plugins` | 插件 | 运行/停止/启停/安装卸载 |
| `/manage/repository-ops` | 仓库运维 | 上游、同步、发布、节点、包管理 |
| `/manage/users` | 用户 | 用户管理、权限覆盖 |
| `/manage/audit` | 审计 | 控制台写操作审计日志 |
| `/manage/ai` | AI | AI 助手（对接 ai-service：会话记忆、工具调用） |
| `/manage/relay` | 中继管理 | 多跳中继节点配置、下发任务追踪、YAML 差异与实时拓扑（见 [中继管理](relay.md)） |

## 权限模型

- `admin` 为超级管理员，可见全部项目；
- 项目内角色 `admin` / `member`：命令下发、仓库写入等操作要求项目 admin；
- 细粒度权限可经「用户 → 权限覆盖」调整。

各页面操作详见左侧用户指南章节。
