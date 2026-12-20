# 从旧版控制面迁移

`manage-service` 内置迁移工具 `cmd/migrate-legacy`，从**旧系统控制面数据库**（MySQL）读取存量数据写入新库；旧 SHA-512 密码自动保留并在用户首次登录时升级为 bcrypt。

## 覆盖范围

**自动迁移：**

- 用户（含 email）、项目、项目成员、业务层级
- 集群、实例（含 `biz_desc`、`os_version_id`、机型、多 IP 映射）
- 软件仓库定义、上游源、GPG 公钥（配合 `-mirror-root` 从 `public_key_path` 读取）、同步计划（DAILY/WEEKLY → 间隔）、任务历史
- 旧发布版本 → `legacy` 状态元数据与分发记录（供追溯，不影响新发布）
- 节点安装源 / 注册白名单（旧白名单直接迁移；旧安装源生成为禁用占位，需按新模型重新登记）
- 隔离区标记
- 指标元数据（metrics_description / metrics_tag_info）
- 历史诊断任务（`txsql` → 命令助手 command_actions）
- 旧任务管理器（SQLite `ops_tasks`/`task_targets`）→ 新 `ops_tasks`，配合 `-task-db`
- 存储节点（状态 `legacy`，需重新 enrollment）

**需要手工处理：**

- 旧仓库包载荷：推荐直接对新上游**重新同步**；或用 `-mirror-root <旧发布根>` 复制载荷并生成元数据（`-publish` 可直接发布首个版本）
- 节点级 install sources / enrollments / artifacts：元数据迁移，载荷留在原节点，按新模型重新注册节点

## 用法

```bash
cd manage-service
`cmd/migrate-legacy` 已随兼容面下线移除（2026-12-20；存量迁移请使用 release ≤ 该日期的版本或从 git 历史取用）

# 基础迁移（旧 MySQL → 新库；新库可以是 SQLite 或 MySQL）
./migrate-legacy \
  -source-dsn "user:pass@tcp(10.0.0.1:3306)/旧系统" \
  -target-dsn "file:/var/lib/manage-service/app.db"

# 全量：复制旧仓库载荷 + 任务库 + 直接发布
./migrate-legacy \
  -source-dsn "..." \
  -target-dsn "..." \
  -mirror-root /data/旧系统/repo \
  -task-db /data/旧系统/tasks.db \
  -publish
```

> 旧 DSN 也可用 `-source-dsn` 指向旧 SQLite（工具对两种方言都做了探测）。

## Agent 侧

- **存量 agent**：不升级也能继续工作——服务端开 `AGENT_TCP_LISTEN_ADDR` 即兼容旧 TCP 帧协议（注册/心跳/证书续期/插件数据/任务推送/文件传输）。建议观察一段时间后统一升级到 HTTP 模式（见 [agent-install.md](agent-install.md) 第 4 节）。
- **证书**：旧 agent 证书通过服务端 CA 重新续期；新证书序列与吊销列表由新控制面管理（`/api/v1/agent-ca/*`）。

## 控制台与 API 切换

- 旧前端页面路由（`/instance`、`/repository*`、`/monitor`、`/ipDetail` 等）已全部重定向到 `/manage/*` 对应页面，无需要保留旧入口。
- 外部系统若仍以旧 tRPC 调用：需改造为 `/api/v1` REST（服务端兼容入口已于 2026-12-20 下线；改造对照见 manage-service 仓 `docs/PARITY.md` 能力矩阵）。
- 旧系统中的 `RegisterAccount`（本就不支持）与 `QueryJWTSecret`（暴露签名密钥）没有对应实现，属有意裁剪。

## 迁移后核对清单

1. 控制台登录（旧密码可用，登录后自动升级 bcrypt）
2. 项目/成员/实例数量与旧系统一致
3. 每个仓库执行一次同步 → 发布，确认 `current` 与 GPG 签名
4. 受管节点逐批升级到 HTTP 模式，关闭 `AGENT_TCP_LISTEN_ADDR`
5. 有外部 tRPC 调用方的，切换期间保留 `LEGACY_TRPC_LISTEN_ADDR`
