# 备份与恢复

## 备份什么

| 对象 | 说明 | 丢失后果 |
| --- | --- | --- |
| 控制面数据库 | 默认 SQLite 文件（DATA_DIR 下）或外部 MySQL/PostgreSQL | 用户、部门、主机、仓库、任务记录全部丢失 |
| 部署清单 | k8s/ 目录（Deployment/Service/ConfigMap/Secret） | 无法重建一致的环境 |
| 密钥 | k8s/base/secret.yaml、AUTH_JWT_SECRET、LLM_API_KEY | 登录态失效、AI 不可用 |
| 附件与日志 | ai-service 附件目录、任务日志目录 | 历史对话附件、排障证据丢失 |

## 备份步骤（SQLite）

1. 停写：先缩容控制面到 0，或选业务低峰期。
2. 复制数据库文件与 DATA_DIR：`tar czf backup-$(date +%F).tgz <DATA_DIR>`。
3. 记录版本：`kubectl -n manage get deploy -o yaml > deploy-$(date +%F).yaml`。
4. 恢复前先在临时命名空间演练，确认能登录、能看到部门与主机。

**不要**在服务运行时直接 `cp` SQLite 文件：WAL 未合并会得到不一致的快照；先停服或用 `sqlite3 db ".backup out.db"`。

## 恢复步骤

1. 按原版本部署清单拉起控制面（镜像 tag 必须与备份时一致）。
2. 停服状态下覆盖数据目录。
3. 启动后核对：管理员登录、部门列表数量、主机在线数、仓库任务历史。
4. 校验 AI 服务：`GET /status` 应返回 `status:"ok"`，`dependencies` 中可见 rag/attachments 等能力的启用状态。

## 常见坑

- **只备份了数据库没备份密钥**：恢复后所有人被踢下线，且找回密码需要重建超管。
- **镜像 tag 用了浮动 tag**：恢复时拉到新版本，表结构被自动迁移，回滚困难。生产建议固定 tag（如 :k3s43）。
- **跨架构恢复**：amd64 节点上构建的镜像在 arm64 集群里跑不起来，需按目标架构重建。