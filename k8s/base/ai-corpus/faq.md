# 常见问题

## 启动 / 登录

**Q：启动日志出现 "dev-only-manage-service-secret" 警告？**
开发模式未设 `AUTH_JWT_SECRET` 时的提示；生产务必设随机密钥并以 `SERVER_MODE=release` 启动（release 下未设会直接拒绝启动）。

**Q：admin 密码忘了？**
SQLite：停服后删除/重建 admin 行最简单的方式是删库重新初始化（或先用另一超管账号改密）。生产建议至少保留两个超管。

**Q：release 模式报 "agent 监听器必须配置 TLS"？**
`AGENT_HTTP_LISTEN_ADDR` 与 release 同时启用时必须提供 `AGENT_TLS_CERT_FILE/KEY_FILE`；不需要独立 Agent 入口就留空该地址。

## Agent

**Q：Agent 注册 401？**
共享令牌（`AGENT_REGISTER_TOKEN`，头 `X-Agent-Token`）或一次性令牌不匹配；注意共享令牌不会被当作一次性令牌消费，两者可用同一值。

**Q：Agent 显示离线但进程在跑？**
心跳 180s 超时判离线。查 `journalctl -u manage-agent`、网络到 `base_url` 的连通性、反向代理是否透传 `/api/v1/agents/*`。

**Q：插件不运行？**
HTTP 模式下插件管理默认开启；确认 `plugin-conf` YAML `enable: true`，控制台实例详情 → 插件 页可远程 run/enable。

**Q：macOS/容器里跑插件测试崩溃？**
`go-m1cpu` 在 macOS host 的容器里 init 时段错误、`/proc` 缺失均属环境限制，插件测试请在 Linux 容器（特权，cgroup 可写）验证。

## 仓库

**Q：yum 源报 GPG 校验失败？**
确认使用了控制台生成的 `.repo`（`repo_gpgcheck=1`）并导入 `/repo/<id>/current/keys/` 下公钥；DEB 侧对应 `signed-by`。

**Q：上传 413 / 大包失败？**
Nginx `client_max_body_size`（部署配置已按 2 GiB 设置）；经外部 LB 时需同步调大。

**Q：历史版本占满磁盘？**
`REPOSITORY_REVISION_KEEP`（默认 10）自动 GC；被某 `repository_distributions` 引用的版本与 `current` 不会被删。

## 兼容

**为什么旧 tRPC 调用会返回 404？**

兼容入口已于 2026-12-20 下线。请按 [HTTP 路由清单](https://github.com/tuxbuddy/manage-service/blob/main/docs/routes.json)更新客户端的路径、方法和鉴权。

**旧 Agent 如何接入？**

[升级 Agent](https://github.com/tuxbuddy/deploy/blob/main/docs/agent-install.md)，将 `control_plane.base_url` 指向控制面或中继。核对注册令牌、CA 证书和节点心跳。

## 数据

**如何切换到 MySQL？**

先备份并在隔离环境演练数据迁移。设置 `DB_DRIVER=mysql` 和 `DB_HOST`、`DB_PORT`、`DB_USER`、`DB_PASSWORD`、`DB_NAME`，核对 `MIGRATION_MODE`。建表与升级表结构不会复制 SQLite 里的业务数据。

**Q：备份哪些东西？**
保留数据卷、配置和密钥，外置数据库单独备份。按 [Compose 备份与恢复](https://github.com/tuxbuddy/deploy/blob/main/docs/deploy-docker.md)验证校验文件并演练恢复。systemd 部署的数据目录默认为 `/var/lib/manage-service`。
