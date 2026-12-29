# FAQ

**Q: LLM 上游必须用 OpenAI 吗？**
不需要。任何 OpenAI 兼容 `/v1/chat/completions` 服务均可，改 `LLM_BASE_URL` 与 `LLM_MODEL`。

**Q: 对话流式响应被代理截断？**
SSE 需要代理关闭缓冲。compose 内置 nginx 与 Helm Ingress 注解已处理；自建代理参考
`docker/nginx/ai-console.conf`（`proxy_buffering off` + 读超时 ≥ 600s）。

**Q: 诊断脚本如何到目标机？免 SSH 吗？**
独立安装默认不配置远程执行凭据，诊断网关可直接启动。若选择 Ansible，需要另行提供含 Ansible 的镜像、主机清单、已知主机和受限的 SSH 凭据。
如需使用已注册的 Manage Agent，在 `configs/diaglite.yaml` 设置 `executor.backend: manage`，向网关注入 `MANAGE_BASE_URL` 和目标部门授权的 `MANAGE_TOKEN`。Helm 部署需同步配置副本并通过 Secret 注入令牌。AI 服务查询控制面另用 `MANAGER_BASE_URL` 和 `MANAGER_TOKEN`。

**Q: 数据存在哪里、如何备份？**
默认 SQLite（compose 卷 / PVC / `/var/lib/ai-service`），可选 MySQL/Redis。
`scripts/backup.sh` 默认只打包停写的独立 AI Compose 卷和参考配置。覆盖 Compose 项目名时设置 `COMPOSE_PROJECT_NAME`。备份裸机 SQLite 时设置 `AI_SQLITE_PATH` 并使用 Python 3。脚本不会停止服务。每次使用新目录，仅有 `COMPLETE` 标记的备份可用于恢复。另行保管密钥并备份 MySQL 与 Redis。

**如何验证恢复流程？**

在 `deploy/ai` 目录运行 `bash scripts/ci/backup-restore.sh`。演练使用独立的随机项目名，把两个临时卷的备份解包到另外两个空卷并核对内容，另建 SQLite 库检查备份完整性。演练不读取业务卷。

恢复实际备份时先确认 `COMPLETE` 和停写窗口，核对配置与镜像版本。将 `service-data.tar.gz` 和 `diaglite-data.tar.gz` 分别恢复到新的空卷，使用隔离项目验证，再切换挂载。不要直接覆盖现用卷。裸机部署还需检查 SQLite 文件属主与读写权限。

**Q: 支持 macOS / Windows 吗？**
不支持。发布物、安装脚本与 CI 均只覆盖 Linux amd64/arm64。

**Q: diaglite 的 manage 后端报 agent 未找到？**
确认目标机已注册，IP 与项目归属均正确。精确查询会拒绝同址歧义，旧版控制面若返回满 20 条的搜索页，请使用实例编号或先升级控制面。派发任务要求拥有目标项目的管理权限。

**为什么只能看到引用编号？**

检查当前部门和实例归属，并确认聊天服务可以用当前用户的 JWT 读取该实例。旧会话、已撤回的权限、匿名诊断端点、无可用读数和超时都可能只保留编号。参考[复核配置](config-reference.md#诊断引用复核)后重新打开会话。
