# 20 环境的 Ark 项目凭据

[Ark b46690f](https://github.com/tuxbuddy/ark/commit/b46690fe7ed868d5b0d84c9f6569da1df84d9f42) 使用 Manage SDK v0.2.0。这里的策略合并补丁只适用 20 当前的单项目部署，保留原有数据卷、SSO、内部调用凭据、Manage 地址和同步间隔。其他环境需单独核对授权范围和镜像平台。请勿将此补丁用于已经升级到更新镜像的实例。

在 `ark` 命名空间创建 `ark-manage-v020`，键 `1` 只保存项目 1 的 `agents:read` 凭据。不要提交真实凭据。确认进程所属组能读取 `0440` 文件，单副本 `Recreate` 环境先做好 SQLite 在线备份并验证完整性，保存当前 Deployment 和镜像摘要。切换前需核对镜像可拉取，且用隔离副本确认同步结果与资产清单一致。

```sh
kubectl --context prod-home -n ark patch deployment ark --type=strategic \
  --patch-file k8s/examples/sdk-20/ark.patch.yaml --dry-run=server -o name
```

确认当前配置、代次与预演一致后再按受控变更流程切换。补丁移除旧的 `ARK_MANAGE_API_KEY` 引用，使用 `ARK_MANAGE_PROJECTS=1` 和 `ARK_MANAGE_PROJECT_KEY_DIR`。凭据按项目号挂载，避免 `subPath`。不要清理仍被其他服务使用的旧密钥。

至少验证启动和下一次定时同步，逐项检查创建、更新、不变和跳过数量，复核资产关系、负责人和跨项目访问拒绝。轮换时先签发同范围新密钥，更新挂载，等完整同步周期通过后再撤销旧密钥。如需回退，先确认没有并发变更，按切换前快照恢复相匹配的镜像和授权方式。数据库还原会覆盖新写入，仅在确认数据受损并停止写入后按恢复流程操作。
