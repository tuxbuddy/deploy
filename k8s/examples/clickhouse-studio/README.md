# 30 集群单实例 ClickHouse

2026-12-24 部署到 `prod-studio` 的 `node33`（10.10.30.33）。独立命名空间为 `clickhouse`。同日已将 `buddy/manage-service` 的指标、插件数据和内核事件接入独立的 `tuxbuddy` 库。业务主库继续使用 MySQL。详见 [TuxBuddy 接入、验证和回退](buddy/README.md)。

## 快速连接

在本目录执行以下命令。脚本通过当前操作者的 Kubernetes 权限连接指定集群，从 Secret 读取口令，并在 Pod 内运行自带的客户端。它不会把密码打印出来或写入工作区。

```bash
echo 'SELECT version(), hostName(), currentUser()' | ./query.sh
echo 'SELECT name, formatReadableSize(free_space), formatReadableSize(keep_free_space) FROM system.disks' | ./query.sh
```

| 连接项 | 值 |
| --- | --- |
| 集群内域名 | `clickhouse.clickhouse.svc.cluster.local` |
| HTTP / Native TCP | `8123` / `9000` |
| 初始数据库 | `default` |
| 管理员 | `ch_admin` |
| 认证 | `clickhouse` 命名空间下的不可变 Secret `clickhouse-auth`，字段 `username` 和 `password` |
| 访问策略 | 允许 `buddy` 和 `clickhouse` 命名空间的 Pod 访问数据库。仅允许 `monitoring` 中的 Prometheus 访问指标端口 `9363`。实例出站只放行集群 DNS。 |

服务类型为 ClusterIP，无 NodePort 或公网入口。HTTP 和原生端口使用普通 TCP。跨集群访问可在本机通过 Kubernetes API 转发端口，保持终端开启。

```bash
kubectl --context=prod-studio -n clickhouse port-forward --address 127.0.0.1 svc/clickhouse 18123:8123 19000:9000
```

另开终端测试 HTTP。TuxBuddy 通过独立的 `tuxbuddy_svc` 账号连接，无需使用管理账号。

```bash
curl -fsS http://127.0.0.1:18123/ping
```

## 容量与故障范围

- StatefulSet `clickhouse` 固定在 `node33`，单副本。官方镜像为 `26.8.74.6`，清单锁定了 Linux amd64 镜像摘要。
- Kubernetes 申请 2 核、4 GiB，上限 4 核、8 GiB。ClickHouse 内存跟踪上限 6 GiB，默认单查询上限 3 GiB、4 个线程。后台合并池 4 个线程，本地写入限速 64 MiB/s，合并读取限速 50 MiB/s。
- PVC `data-clickhouse-0` 申请 500 GiB，挂载到 `/var/lib/clickhouse`。StatefulSet 在缩容或删除时保留 PVC，当前 PV 的回收策略也已单独设为 `Retain`。没有改动其他 PV 或 StorageClass。
- 节点上的 ext4 根卷由 ClickHouse、etcd 和其他服务共用。[local-path 的容量限制说明](https://github.com/rancher/local-path-provisioner#cons)指出该存储类不强制执行卷大小。部署后宿主机可用约 1707.19 GiB，设置 `keep_free_space_bytes=1296212598784`，为其他服务预留约 1207.19 GiB。初始 ClickHouse 可写约 500 GiB，会随同盘其他负载变化。用 [system.disks](https://clickhouse.com/docs/reference/system-tables/disks) 查看剩余空间，用 `system.parts` 查看实际表占用。
- 正常 Pod 重建将重新挂载原卷。节点或硬盘失效时，单实例无法自动切换到其他机器。未新增跨节点副本或异机备份。PV 保留无法替代备份。

## 监控与验收

`ServiceMonitor/clickhouse` 每 30 秒采集一次。Prometheus 规则组 `clickhouse.node33` 的预警条件是可分配空间低于 100 GiB 或 MergeTree 表超过 400 GiB，持续 10 分钟。严重告警条件是低于 25 GiB 或超过 475 GiB，持续 3 分钟。实例未就绪或指标丢失持续 5 分钟也会告警。部署时 Alertmanager 的外发集成数量为 0，告警状态可在 Prometheus 查看。

```bash
kubectl --context=prod-studio -n clickhouse get sts,pod,pvc,svc,servicemonitor,prometheusrule
kubectl --context=prod-studio -n clickhouse logs clickhouse-0 -c clickhouse --tail=40
kubectl --context=prod-studio -n monitoring port-forward --address 127.0.0.1 svc/kube-prometheus-stack-prometheus 19090:9090
```

在本机 Prometheus（`http://127.0.0.1:19090`）中可查询下列表达式，依次得到采集状态、ClickHouse 可分配的 GiB 数和表数据 GiB 数。

```promql
up{namespace="clickhouse",service="clickhouse",endpoint="metrics"}
ClickHouseAsyncMetrics_DiskUnreserved{namespace="clickhouse",disk="default"} / 1024^3
ClickHouseAsyncMetrics_TotalBytesOfMergeTreeTables{namespace="clickhouse"} / 1024^3
```

首次验收在临时 MergeTree 表写入 1,000 行。Pod 更换 UID 后仍绑定同一 PVC，读回 1,000 行，ID 之和 499500，逐行内容全部匹配。HTTP 追加写入也已通过原生端口读回。两个端口均拒绝匿名查询。临时数据库和客户端 Pod 已删除。

## 复核及更新

以下命令在此目录执行。日常检查只需运行 `diff`。变更镜像或 XML 会触发单副本重建，期间连接短暂中断。保留上一版不含密码的 ConfigMap 以支持回滚。

```bash
kubectl --context=prod-studio diff --server-side --field-manager=studio-clickhouse -k .
```

首次安装或有计划地重新应用清单时，先确认 API 地址为 `https://10.10.30.31:6443`、目标为 `node33`。换盘或迁移时需重新计算磁盘预留量。已有实例若丢失 Secret，先核对原凭据来源和轮换计划，避免无意中改变连接口令。

```bash
set -e
kubectl --context=prod-studio apply --server-side --field-manager=studio-clickhouse -f namespace.yaml
python3 bootstrap-auth.py
kubectl --context=prod-studio apply --server-side --field-manager=studio-clickhouse --dry-run=server -k .
kubectl --context=prod-studio apply --server-side --field-manager=studio-clickhouse -k .
kubectl --context=prod-studio -n clickhouse rollout status statefulset/clickhouse --timeout=300s
python3 protect-volume.py
echo 'SELECT version(), hostName()' | ./query.sh
```
