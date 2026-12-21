# TuxBuddy 控制台

打开 `http://<主机>/#/manage/workbench`。首次使用本地账号时，以 `admin` 和部署时设置的 `ADMIN_INITIAL_PASSWORD` 登录并立即改密。统一身份登录需管理员先启用 OIDC。已登录的用户可以从顶栏切换部门，点击左上角的标志回到工作台。

## 按任务选择页面

| 入口 | 常用操作 | 路由 |
| --- | --- | --- |
| 工作台 | 查看触发中的告警、离线主机、失败任务和内核事件 | `/manage/workbench` |
| [主机与资产](instances.md) | 按部门查看主机、环境和业务归属 | `/manage/instances`、`/manage/clusters`、`/manage/instances?view=ownership` |
| [观测与诊断](monitoring.md) | 检查系统健康、瓶颈、内核事件，打开告警或 AI 诊断 | `/manage/monitoring`、`/manage/alerts`、`/manage/ai` |
| 安全 | 查看[漏洞](vulns.md)和[安全基线](baseline.md) | `/manage/security`、`/manage/security-baseline` |
| [运维](operations.md) | 执行命令、使用远程终端、跟踪运维任务 | `/manage/commands`、`/manage/terminal`、`/manage/operations` |
| 系统管理 | 组织与权限、节点接入、[软件分发](repositories.md)、审计 | `/manage/projects`、`/manage/agents`、`/manage/repositories`、`/manage/audit` |

旧版 `/manage/dashboard` 和 `/overview/dashboard` 书签会进入主机列表。登录链接已有合法站内目标时优先返回原页。如果现有部署设置过 `AUTH_OIDC_LOGIN_REDIRECT`，请按需保留原目标或改为 `/manage/workbench`。

## 权限模型

- `admin` 为超级管理员，可见全部项目；
- 项目内角色 `admin` / `member`：命令下发、仓库写入等操作要求项目 admin；
- 细粒度权限可经「系统管理 → 用户管理 → 权限覆盖」调整。

各页面操作详见左侧用户指南章节。
