# TuxBuddy 接入 ClickHouse

2026-12-24 12:09（北京时间）在 `prod-studio` 启用。应用为 `buddy/manage-service` v0.4.2，构建提交 `4529f68`。本次只在 Deployment 中增加 5 个 `CLICKHOUSE_*` 环境变量，保留了原有版本、MySQL 配置和数据卷。

| 项目 | 运行配置 |
| --- | --- |
| 数据库服务 | `http://clickhouse.clickhouse.svc.cluster.local:8123` |
| 数据库和账号 | `tuxbuddy`、`tuxbuddy_svc` |
| 应用凭据 | `buddy/tuxbuddy-clickhouse` Secret，字段 `username` 和 `password` |
| 指标 | `tuxbuddy.manage_metrics`，TTL 720 小时 |
| 插件 | `manage_plugin_data`、`manage_plugin_data_latest`，TTL 168 小时。物化视图 `manage_plugin_data_latest_mv` 同步最新值 |
| 内核事件及直方图 | `manage_bpf_kernel_events`、`bpf_histogram_buckets`，TTL 720 小时 |

v0.4.2 通过同一个 ClickHouse 配置切换这些存储。账号、项目、Agent 等业务数据仍使用 MySQL。ClickHouse 直方图是桶分布镜像，关系库仍保存相关摘要。旧内核事件仍留在 MySQL。

- 12:53 合入保留期内的历史原始指标，独立保存原有汇总和超出保留期的样本。13:21 复核后清空 MySQL 的 `metric_samples` 和 `metric_rollups`，保留表结构。详见[历史指标迁移、清理与曲线验收](history-20261224.md)。
- 13:47:59 合入 17,998,301 条插件历史记录并补齐最新值。另有 7 条采集时间超出保留期的磁盘健康记录独立归档。14:06:51 复核后清空 MySQL 的 `manage.instance_plugin_data`，保留表结构，表空间减少 7.73 GiB。详见[插件历史迁移、清理与查询验收](plugin-history-20261224.md)。

## 日常复查

在当前目录执行以下只读命令。查询脚本需要有读取 ClickHouse 管理 Secret 和执行 Pod 命令的权限。

```bash
kubectl --context=prod-studio -n buddy get pod -l app=manage-service -o wide
kubectl --context=prod-studio -n clickhouse get pod,pvc
../query.sh < verify.sql
../query.sh < verify-plugin-history.sql
```

`samples_5m` 为近 5 分钟的真实样本数。`active_in_90s` 统计最近 90 秒内有 CPU 采样的 Agent。`application_exceptions` 统计应用账号的 ClickHouse 查询异常。ClickHouse 查询日志异步刷新，插入完成时间与样本采集时间也可能不同，两个窗口的行数无需完全相等。

首次验收时，启动日志确认已启用 ClickHouse。32 个 Agent 均写入 CPU、内存、磁盘和网络指标。使用 TuxBuddy 的 `/api/v1/agents/{id}/metrics/latest` 抽查 3 个 Agent，CPU 样本的时间和值均与 ClickHouse 对应。同一个 Agent 还核对了项目指标原始查询和 60 秒聚合。验收前的权限测试使用独立临时表，已清理。

## 重新接入

此目录的补丁独立于父目录的 ClickHouse Kustomize 配置。仅用于 `prod-studio`。脚本复用已有 Secret，首次执行时才生成随机密码。数据库权限只在 `tuxbuddy.*` 上生效，包含服务启动所需的建库、建表、建视图、TTL 管理和读写权限。应用不会获得管理账号。

```bash
set -e
python3 provision.py
kubectl --context=prod-studio -n buddy patch deployment manage-service --type=strategic --patch-file manage-service.patch.yaml --dry-run=server
kubectl --context=prod-studio -n buddy patch deployment manage-service --type=strategic --patch-file manage-service.patch.yaml
kubectl --context=prod-studio -n buddy rollout status deployment/manage-service --timeout=180s
../query.sh < verify.sql
```

## 回退到原有关系库存储

仅在需要回退时执行。以下补丁只移除 5 个 ClickHouse 环境变量。当前服务为单副本 Recreate，更新时会短暂中断。**MySQL 两张指标历史表和插件历史表已清空，直接回退将无法查看此前的指标曲线和插件历史。** 如需保留历史，请在 ClickHouse 数据到期前另行导回并验证。回退保留 ClickHouse 数据库、账号、Secret 和卷。

```bash
kubectl --context=prod-studio -n buddy patch deployment manage-service --type=strategic --patch-file disconnect.patch.yaml --dry-run=server
kubectl --context=prod-studio -n buddy patch deployment manage-service --type=strategic --patch-file disconnect.patch.yaml
kubectl --context=prod-studio -n buddy rollout status deployment/manage-service --timeout=180s
```
