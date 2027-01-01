# 43 集群跨节点共享存储与高可用方案（部署记录）

对应 issue deploy#28。目标：k3s43 三节点（master01 / worker01 / worker02）上，PostgreSQL、Redis、ClickHouse 在单节点故障时仍可提供服务和数据，并为 43 提供可重复的部署清单、迁移步骤、演练与回滚办法。

## 背景与约束

- 43 为 3 节点 k3s 集群（每节点 16C/32G，磁盘余量约 master01 89G、worker01 171G、worker02 122G），**唯一 StorageClass 为 local-path**，节点无外网镜像源，镜像需本机拉取/构建后通过 `import-images.sh` 导入三节点 containerd。
- 不引入 Longhorn/Ceph：单盘节点 + 内存偏紧（可用内存约 master01 6.5G、worker01 19.3G、worker02 7.9G）+ 离线镜像获取困难。
- 落地策略：**数据面自身跨节点复制 + K8s 服务入口 + required 反亲和打散 + PDB**，每组件 3 副本；每个副本用 local-path PVC 存本地数据（Redis 为纯缓存用 emptyDir）。应用层文件共享仍由 peerfs（manage-service#180，v0.10.1 的 `STORAGE_PEER_DISCOVERY`）负责，不在本方案内提供 RWX 卷。

## 方案总览

| 组件 | 部署形态 | 副本与分布 | 存储 | 入口 | 故障切换 |
| --- | --- | --- | --- | --- | --- |
| PostgreSQL | CloudNativePG（CNPG）1.31.0 operator + `Cluster/manage-postgres` | 3 实例，required 反亲和跨 3 节点 | 每实例 local-path 10Gi PVC + streaming replication | `manage-postgres-rw` / `-ro` / `-r` Services（CNPG 自动维护） | CNPG 自动选主提升副本；演练约 14s |
| Redis | `StatefulSet/manage-redis-ha`（redis + sentinel 双容器） | 3 Pod，1 master + 2 replica，每 Pod 一个 Sentinel | emptyDir（纯缓存，不持久化） | headless `manage-redis-headless` + Sentinel 26379 | Sentinel quorum=2 自动 failover；应用改用 Sentinel 客户端 |
| ClickHouse | `StatefulSet/clickhouse-ha`（clickhouse + keeper 双容器） | 3 Pod，1 shard × 3 replica；每 Pod 一个 Keeper 组成 3 节点 Raft | 每 Pod local-path 20Gi PVC（ReplicatedMergeTree 跨节点复制） | Service `clickhouse` 指向 `app: clickhouse-ha`（3 端点） | 节点/Pod 故障由其余副本继续提供服务；Keeper 2/3 仲裁；Pod 重建后自动追平 |

对应的清单文件：

- `k8s/ha/postgres/cnpg-cluster.yaml`
- `k8s/ha/redis/manage-redis-ha.yaml`
- `k8s/ha/clickhouse/clickhouse-ha.yaml`
- `k8s/base/manage-service.yaml`（业务接入：`DB_HOST=manage-postgres-rw`、`REDIS_SENTINEL_ADDRS` + `REDIS_MASTER_NAME`、`CLICKHOUSE_URL=http://clickhouse:8123`）

## 各组件实现细节

### PostgreSQL（CNPG）

1. Operator：镜像 `ghcr.io/cloudnative-pg/cloudnative-pg:1.31.0` 已导入三节点；安装使用官方 manifest `kubectl apply --server-side --force-conflicts -f cnpg-1.31.0.yaml`（普通 apply 因 CRD annotation 过长失败），`cnpg-system/cnpg-controller-manager` 1/1 Running。
2. 实例镜像：`ghcr.io/cloudnative-pg/postgresql:16.4` 经镜像源 `ghcr.nju.edu.cn/cloudnative-pg/postgresql:16.4` 拉取后重打标签并导入三节点（直连 ghcr.io 拉取大镜像会超时/失败）。
3. 引导凭据：Secret `manage-postgres-cnpg`（键 `username=manage`、`password` 复用旧库 `manage-postgres-secret/POSTGRES_PASSWORD`，不在清单中明文）。`bootstrap.initdb` 创建数据库 `manage`、owner `manage`；恢复 dump 时用 Pod 内本地 socket 以 `postgres` 超级用户执行（`psql -U postgres -d manage`）。
4. 高可用配置：`instances: 3`、`storage.storageClass: local-path`、`affinity.podAntiAffinityType: required`（`kubernetes.io/hostname`）、`resources` requests 100m/256Mi、limits 1C/2Gi；当前为异步流复制（CNPG 提示未配置 synchronous replication，主库故障时未复制的事务可能丢失；如需强一致可后续在 `spec.postgresql.synchronous` 配置 `minSyncReplicas`）。
5. 服务：CNPG 自动生成 `manage-postgres-rw`（当前主库）、`manage-postgres-ro`（只读副本）、`manage-postgres-r`（全部实例）；`manage-service` 的 `DB_HOST` 改为 `manage-postgres-rw`。

### Redis（主从 + Sentinel）

1. `StatefulSet/manage-redis-ha` 3 副本，Pod 内 `redis` 与 `sentinel` 两容器，emptyDir；Pod 按 hostname required 反亲和分布到 3 节点；headless Service `manage-redis-headless` 设置 `publishNotReadyAddresses: true`，用于 Pod 间与 Sentinel 互相发现；PDB `minAvailable: 2`。
2. `start-redis.sh` 防脑裂逻辑：Pod 启动时先探测对端 Redis 的实际 `ROLE` / `INFO replication`，确认已是 master/slave 关系则直接跟随；仅当对端均不可达时才回退查询 Sentinel 的 `get-master-addr-by-name manage-redis`，首次部署按 ordinal 0 为 master。
3. 应用接入：`manage-service` 代码已支持 `REDIS_SENTINEL_ADDRS` + `REDIS_MASTER_NAME`（`internal/conf/config.go`、`internal/repo/redis/redis.go`，提交 `ad461f1`，发版 v0.10.1 / 提交 `5bcc531`）。启动日志 `redis connected ... master=manage-redis` 验证通过。
4. 缓存数据不持久化：节点重建后为空缓存，由业务回源数据库重建；当前 Sentinel 视图：master=`manage-redis-ha-1`（master01），slave=`manage-redis-ha-0`（worker02）、`manage-redis-ha-2`（worker01）。

### ClickHouse（ReplicatedMergeTree + Keeper）

1. `StatefulSet/clickhouse-ha` 3 副本（`podManagementPolicy: Parallel`），每 Pod 运行 clickhouse 与 keeper sidecar；required 反亲和跨 3 节点；每副本 local-path 20Gi PVC；PDB `minAvailable: 2`。
2. 配置由 ConfigMap `clickhouse-ha-templates` 的 initContainer 按 Pod ordinal 渲染：`ha.xml.tmpl`（`<remote_servers>` 1 shard × 3 replica、`interserver_http_port 9009`、Keeper 节点列表 9181）、`keeper.xml.tmpl`（Raft server_id 1/2/3、9234 端口）。Keeper 3 节点满足 2/3 仲裁。
   - **Keeper 运行用户修复（2026-12-31 测试发现）**：keeper 容器最初以 root 运行，而 clickhouse 容器启动后会把持久卷属主改为 `clickhouse(101)`，Pod 重建后 keeper 重新以 root 启动触发 `MISMATCHING_USERS_FOR_PROCESS_AND_DATA` 并 CrashLoopBackOff。修复：initContainer 挂载 data 卷执行 `mkdir -p /var/lib/clickhouse/keeper && chown -R 101:101 /var/lib/clickhouse/keeper`，keeper 容器显式设置 `securityContext: {runAsUser: 101, runAsGroup: 101, runAsNonRoot: true}`；CI 断言同步覆盖。
3. 表：在 `msg_etl` 创建 5 张 Replicated 表（`manage_metrics`、`manage_plugin_data`、`manage_bpf_kernel_events`、`manage_plugin_data_latest`、`bpf_histogram_buckets`）+ 物化视图 `manage_plugin_data_latest_mv`；数据从旧单机 ClickHouse 复制并做增量补齐（见迁移记录）。
4. 业务入口：Service `clickhouse` 选择器由旧 `app.kubernetes.io/name: clickhouse` 切换为 `app: clickhouse-ha`，当前 3 个端点（8123 HTTP），`http://clickhouse:8123` 经 Service 验证 `SELECT 1` 成功；三副本 `system.replicas` 均为 `total_replicas=3 active_replicas=3 queue_size=0`。

## 迁移与切换记录（2026-12-31 短维护窗口）

备份快照：`.deploy-state/43-ha-20261231/`（含切换前 PG/Redis/CH/service/sts/svc/pvc/pv JSON、`secret-pg.json` 仅本地留存不外泄、`pg-manage-before.sql.gz`、`clickhouse-schema-before.sql`、`pg-manage-final.sql.gz`）。**注意：包含 Secret 的本地快照不得提交或外发。**

1. 停止写入：`kubectl scale sts manage-service --replicas=0`，等待两个 Pod 退出（维护窗口约 15:04–15:10 CST，约 6 分钟）。
2. PostgreSQL 最终迁移：从旧 `manage-postgres-0` 导出 `pg_dump -U manage -d manage` → `pg-manage-final.sql.gz`（111 张表）；旧 PG 使用较新 pg_dump 生成的 `\restrict` / `\unrestrict` 元命令不被 CNPG 16.4 的 psql 识别，恢复前过滤这两行后通过 `psql -U postgres -d manage -v ON_ERROR_STOP=1` 灌入 CNPG 主库，恢复 111 张表且 owner 均为 `manage`；用 `manage-postgres-cnpg` 凭据经 `manage-postgres-rw` 做应用用户连接测试（`manage|111`）通过。
3. ClickHouse 增量补齐：旧库表名为 `msg_etl.manage_*`，初次复制在 06:47–06:51 UTC 通过 `remote('10.42.204.143:9000', ...)` 全量导入；停写后按各表最新时间戳做增量 `INSERT ... SELECT FROM remote(...) WHERE ts/observed_at > max(...)`，并对复制窗口内迟到数据按分钟窗口执行 `ALTER TABLE ... DELETE` + 重新导入修补（metrics 06:47 分钟 4067 行、plugin_data 06:48–06:50 共 1130 行）；`manage_plugin_data_latest` 做 `OPTIMIZE FINAL` 后新旧 `FINAL` 计数一致（12,410）。其余计数差异（如 metrics 239,922 行、plugin_data 约 130 万行）经按小时/日对比确认位于 TTL 168h 边界，是旧表未及时清理的过期数据，不是迁移丢失。
4. 切换 ClickHouse Service 选择器到 `app: clickhouse-ha`；更新 `k8s/base/manage-service.yaml` 的 `DB_HOST=manage-postgres-rw` 并 apply，恢复 `manage-service` 2 副本（v0.10.1，镜像 `tuxbuddy/manage-service:k3s43`，image config `sha256:12cda4ce…`、Pod imageID `sha256:093666a8…`）。
5. 验证：`/health` 200、前端 200、admin 登录成功（`/api/v1/auth/login`）、`/api/v1/projects` 200、`/api/v1/agents` 200；Pod 日志 `redis connected`（Sentinel master=manage-redis）；CNPG `pg_stat_activity` 显示 12 条 manage 连接；新 ClickHouse 写入时间戳持续前进，旧 ClickHouse 已停止写入。
6. 旧单机组件：`manage-postgres`、`manage-redis`、`clickhouse` 三个 StatefulSet 已缩容为 0，**保留旧 PVC**（`data-manage-postgres-0`、`data-clickhouse-0`）作为回滚数据；旧 Redis 为 emptyDir 无持久卷。
7. 发布基线：`service-release.json` 更新为 v0.10.1 / commit `5bcc531` / db_service `manage-postgres-rw`；`service-image.tgz` 更新为当前镜像；移除 `service.lock`；`watch-service.sh --once` 返回 0；旧版备份保留在 `service-*-before-v0.10.1.*`。

## 故障演练

| 演练 | 操作 | 结果 |
| --- | --- | --- |
| Redis 主节点故障（早期） | 删除 master Pod `manage-redis-ha-0`；发现重启 Pod 误按旧 Sentinel 视图成为新 master 的脑裂风险 | 已修改 `start-redis.sh` 先对端探测再回退 Sentinel，重建 pod0 后角色正确：ha-1 master、ha-0/ha-2 slave；Sentinel 指向 `manage-redis-ha-1`；登录/projects 200；期间 service 日志有 9/19 条瞬时 redis 错误，failover 后恢复 |
| Redis 主节点故障（生产接入路径复测） | 删除当前 master Pod `manage-redis-ha-1` | Sentinel 将 `manage-redis-ha-0` 提升为 master，三节点 Sentinel 视图一致；`manage-redis-ha-1` 自动重建并作为 slave 加入（约 17s）；演练期间 login/health 连续 12/12 返回 200，Projects/Agents 200；应用日志仅出现瞬时 redis pool/dial 告警（切换后恢复 `new master=manage-redis-ha-0`），无持续错误 |
| PostgreSQL 主节点故障 | 删除当前主 Pod `manage-postgres-1`（第一次） | 约 14s 完成 failover：新主库 `manage-postgres-2`（worker01），`manage-postgres-1` 自动重建；集群 3/3 healthy；`manage-postgres-rw` 端点切到 10.42.71.67；health 200、登录后 `/api/v1/projects` 200 |
| PostgreSQL 主节点故障（持续探测） | 再次删除当前主 Pod `manage-postgres-2`，每秒探测 health/login | 新主库 `manage-postgres-1`；t+3 秒登录恢复 200（期间 2 次瞬时失败：t+1 500、t+2 000），15/15 次 health 200，登录 13/15 成功；Pod 自动重建，集群 3/3 healthy，Projects 200 |
| PostgreSQL 副本故障 | 删除副本 `manage-postgres-1` | 主库不变，Pod 约 12s 自动重建并追平，集群恢复 3/3；期间 login 6/6 返回 200，Projects 200 |
| ClickHouse Pod 故障（修复前，发现缺陷） | 删除 `clickhouse-ha-1`，同时用探针每秒经 Service 查询 | 业务探针 30/30 成功（其余 2 副本继续服务），但重建 Pod 的 keeper 容器因数据属主 clickhouse 与 root 不一致 CrashLoopBackOff；已修复清单（见上文 Keeper 运行用户修复） |
| ClickHouse Pod 故障（修复后复测） | 滚动更新验证 3 Pod 依次重建后，再次删除 `clickhouse-ha-0` 并用探针每秒经 Service 查询 | 探针 20/20 成功，三 Pod 均 2/2 Running 且 0 重启（keeper uid=101）；三副本 `system.replicas` 15/15 active、queue_size=0；经 Service HTTP 写入一行测试数据后三副本均立即可见，清理后三副本均为 0 |
| manage-service 滚动更新 | `kubectl rollout restart sts/manage-service` 并每秒探测 health/login | 滚动期间 health 38/38、login 38/38 均为 200；两副本就绪，`/version=v0.10.1`，`watch-service.sh --once` rc=0 |

## 运维与回滚

- 日常检查：
  - `kubectl --context k3s43 -n manage get cluster.postgresql.cnpg.io manage-postgres`（PRIMARY、READY=3）
  - `kubectl --context k3s43 -n manage get pods -o wide | grep -E 'manage-(postgres|redis-ha)|clickhouse-ha'`
  - Redis：`kubectl --context k3s43 -n manage exec manage-redis-ha-1 -c sentinel -- redis-cli -p 26379 sentinel get-master-addr-by-name manage-redis`
  - ClickHouse：`kubectl --context k3s43 -n manage exec clickhouse-ha-0 -c clickhouse -- clickhouse-client -q "SELECT database,table,total_replicas,active_replicas,queue_size FROM system.replicas WHERE database='msg_etl'"`
- 镜像导入：CNPG 实例镜像需先 `docker pull ghcr.nju.edu.cn/cloudnative-pg/postgresql:16.4` 并重标签为 `ghcr.io/cloudnative-pg/postgresql:16.4` 再用 `IMAGES=... bash import-images.sh` 导入三节点；更新 operator 后同样导入 `ghcr.io/cloudnative-pg/cloudnative-pg` 镜像。
- 回滚（旧组件缩容为 0、PVC 保留；回滚会丢失切换后写入的新数据，执行前先备份 CNPG/新 CH）：
  1. `kubectl scale sts manage-service --replicas=0`；
  2. PostgreSQL：`kubectl scale sts manage-postgres --replicas=1`，将 `k8s/base/manage-service.yaml` 的 `DB_HOST` 改回 `manage-postgres`；
  3. ClickHouse：`kubectl scale sts clickhouse --replicas=1`，`kubectl patch svc clickhouse` 将 selector 改回 `{"app.kubernetes.io/name":"clickhouse"}`（同时需回退清单选择器）；
  4. Redis：`kubectl scale sts manage-redis --replicas=1`，将 manage-service 的 Redis 配置改回 `REDIS_ADDR=manage-redis:6379`（v0.10.1 仍支持 RedisConfig 的普通模式）；
  5. 重新 apply `k8s/base/manage-service.yaml` 并等待 2 副本就绪后做登录/接口验证；若要重新切回 HA，按上述正向步骤执行并更新 `service-release.json` 基线。
- 已知限制：
  - local-path 是单节点本地盘，底层无副本；跨节点可用性依赖数据库自身复制（PG streaming、CH ReplicatedMergeTree、Redis 复制），磁盘损坏时仍需从备份恢复。
  - CNPG 当前为异步复制，主库故障时未同步的最后事务可能丢失；PG 数据量较小但未启用同步复制以换取故障时可用性，如业务要求 RPO=0 可开启 `synchronous` 配置并评估写延迟。
  - ClickHouse 每副本 20Gi local-path，TTL 到期数据删除在各副本/旧表间存在时间差；旧表已停写。
  - 单节点永久丢失时，local-path PV 仍绑定原节点，CNPG/ClickHouse 对应副本需要人工清理 PVC/PV 后在剩余节点重建副本（CNPG 可基于剩余副本重新克隆，ClickHouse 可基于 Keeper 元数据重建副本）；剩余 2 副本继续服务，但 PDB minAvailable=2 会限制自愿驱逐。
