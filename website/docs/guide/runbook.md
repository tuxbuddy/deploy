# 生产排障手册（Runbook）

按「现象 → 检查 → 处理」组织。命令默认 `kubectl -n manage`（Helm 部署）或 `cd deploy/docker && docker compose`（Compose 部署）。

## 控制台打不开 / 502

| 步骤 | 命令/检查 |
| --- | --- |
| 1. Pod 状态 | `kubectl get pods`（Compose: `docker compose ps`） |
| 2. service 健康 | `curl http://<svc>:18080/health`（集群内：`kubectl exec` 进 frontend curl `manage-service:18080`） |
| 3. frontend nginx | ConfigMap `manage-nginx`（`/manage/` 前缀路由、`proxy_pass` 上游名是否与 release 前缀一致） |
| 4. 处理 | `kubectl rollout restart deploy/manage-frontend` |

## manage-service CrashLoopBackOff

| 现象（看日志） | 原因 | 处理 |
| --- | --- | --- |
| JWT/密码/令牌校验失败 | `secrets.*` 用了开发默认值 | `helm upgrade` 传真实密钥（release 模式拒绝默认值） |
| 连不上 MySQL | Secret 缺 `MYSQL_ROOT_PASSWORD`；mysql 未就绪 | 补密钥；确认 `mysql` StatefulSet ready |
| PVC 挂载失败 | StorageClass / 卷残留 Recreate 竞态 | 检查 PVC 事件；service 固定 1 副本勿扩容 |

## Agent 不上线

1. Agent 侧：`systemctl status manage-agent`、`/opt/manage-agent/config.yaml` 的 `base_url` 能否 `curl <base_url>/health`；
2. 令牌：注册用 `X-Agent-Token`（共享令牌 = `AGENT_REGISTER_TOKEN`，或控制台换发的一次性令牌）——401 多为令牌不一致；
3. 主机时钟偏差过大导致 JWT 校验失败；
4. 在线状态由 `last_seen_at` 推导（阈值 `agent.offline_threshold_sec`，默认 180s）——心跳到了但时间戳旧也会显示离线；
5. 启用 mTLS/CA 时确认 `ca_file` 与服务端 `AGENT_TLS_*` 匹配。

## 仓库同步/发布失败

1. 仓库运维页 → 任务日志与诊断 JSON 下载；
2. 上游可达性：管理节点 `curl -I <上游 repomd/Release URL>`（代理环境检查代理变量）；
3. 签名校验失败进隔离区 → 隔离区记录页核查，确认上游 GPG 与仓库 GPG 配置；
4. 远程发布节点失败：节点心跳是否超 5 分钟（超时判离线）、节点磁盘、`repository-state.json` 是否残留坏凭据。

## 客户端拉不到镜像源

1. `curl -I http://<域名>/repo/<id>/current/repodata/repomd.xml`（deb 为 `dists/stable/...`）；
2. `/repo/*` 无需认证——若 401 说明请求被反代改写（检查 ingress 与 frontend nginx 的 `/repo` 转发）；
3. 客户端 GPG：导入公开钥（`/repo/<id>/current/keys/`）或临时关闭 `repo_gpgcheck` 定位。

## 上传 413 / 大文件失败

- ingress 注解 `proxy-body-size: 2200m`、frontend nginx `client_max_body_size 2200m`，自建 LB/CDN 需同步；
- 分片 8 MiB，失败分片可续传；对象存储侧（如有）超时同步调整。

## AI 回答中断

- `ai.base_url`/`api_key` 可用性：管理侧先 `curl <base_url>/v1/models`；
- SSE 被缓冲：确认 ingress `proxy-buffering: off` 与 `proxy-read-timeout: 600`；
- 附件超限：单条 ≤5 个、单个 ≤20 MiB、文本注入 ≤64 KiB（环境变量可调）。

## 磁盘 / PVC 满

1. 发布树增长：调整 `repository.revision_keep`（默认 10，0 不回收）触发 GC；
2. 物料清理：物料页删除无用产物；
3. PVC 扩容（存储类支持在线扩容时）：`kubectl patch pvc manage-data -p '{"spec":{"resources":{"requests":{"storage":"50Gi"}}}}'`；
4. AI 附件 24h TTL 自动清理，无需人工。

## 升级后行为异常

- schema 迁移在启动时自动执行——升级前**必备份**（[备份](deploy-docker.md#_7-备份与恢复) / [k8s 备份](deploy-k8s.md#_7-备份与恢复)）；
- 回滚只回程序版本，schema 不可自动回退 → 用备份恢复；
- 升级后配置未生效：ConfigMap 不会热更，`kubectl rollout restart deploy`。

## 应急速查

```bash
# 全链路健康
curl -s http://<入口>/api/v1/.../health && kubectl get pods
# 回滚
helm -n manage history manage && helm -n manage rollback manage <rev>
# 数据备份（Compose）
./scripts/backup.sh
```
