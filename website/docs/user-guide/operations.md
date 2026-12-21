# 运维

![命令助手与执行历史](../guide/images/commands.png)

## 命令助手

`commands` 分内置命令（主机信息等，随启动刷新，项目维度为全局）与项目自定义命令；参数用 `{name}` 占位符，下发时单引号转义渲染。

- 项目内新建/编辑命令 → 选择目标主机批量执行；
- 执行记录（`command_actions`）保留退出码与输出（有输出上限），支持超时；
- 预览渲染结果后再下发，避免占位符误替换。

## 运维任务（ops-tasks）

六类动作：`upgrade` / `config_push` / `config_fetch` / `restart` / `run_artifact` / `package_install`（另有 `plugin_action` 管理插件）。

1. 运维页选择动作与目标主机（可多选）下发；
2. 任务按目标拆分，Agent 拉取-租约执行，逐目标回报状态（pending/running/success/failed/timeout）；
3. 支持取消与重试；Agent 离线时任务在上线后继续被拉取。

![运维任务](../guide/images/operations.png)

## 物料（artifacts）

- 上传走分片协议（断点续传），单包上限 2 GiB；
- 物料按 sha256 内容寻址存储，可关联 run_artifact 任务分发到主机执行；
- 上传暂停/恢复在物料页操作。

![运维物料](../guide/images/artifacts.png)

## 插件

`/manage/plugins` 按项目聚合插件状态；单机操作在实例详情 → 插件 Tab。安装/卸载通过物料内置插件包完成，Agent 重启后生效。

## 审计

所有控制台写操作（含下发、删除、权限变更）记录在 `/manage/audit`，可按操作人与时间检索；读审计可经 `AUDIT_READ_ENABLED` 开启。
