# 监控栈（Prometheus / Grafana 抓取与看板）

manage 套件两侧**指标面已就绪但默认没有抓取方**（issue #10）：

| 指标面 | 端点 | 缺省监听 | 出处 |
| --- | --- | --- | --- |
| manage-agent | `GET /metrics`（Prometheus text） | `127.0.0.1:19714`（仅回环） | [manage-agent/docs/metrics.md](https://github.com/tuxbuddy/manage-agent/blob/main/docs/metrics.md)（#51） |
| manage-service | `GET /metrics`（oekit/metrics 门面） | 容器/进程全接口 `:18080/metrics` | `cmd/server/bootstrap/bootstrap.go`（SkipPaths 免审计日志） |

本仓提供**三种落地形态**，按环境选一即可（默认全关，不装不启）：

| 形态 | 适用 | 入口 |
| --- | --- | --- |
| **A. compose `monitoring` profile** | 单机 Docker Compose | `docker/compose.monitoring.yaml` |
| **B. Helm `monitoring.enabled`** | Kubernetes | `k8s/manage` values `monitoring` 段 |
| **C. 轻量自备栈** | 已有 Prometheus / Grafana 的环境 | 本页 scrape 片段 + 看板导入 |

> `nginx` 不代理 `/metrics`（指标面不经控制台入口暴露）——三种形态都是
> Prometheus **直连服务端口抓取**，不走前端反代。

## 1. Compose 形态（`--profile monitoring`）

overlay + profile 双闸门：不带 `compose.monitoring.yaml`、或不给
`--profile monitoring`，`docker compose up -d` 的行为与之前完全一致。

```bash
cd docker
cp .env.example .env && vim .env     # 至少设置 GRAFANA_ADMIN_PASSWORD
docker compose -f compose.yaml -f compose.monitoring.yaml --profile monitoring up -d

# Grafana：http://127.0.0.1:3000/   （admin / GRAFANA_ADMIN_PASSWORD）
# Prometheus 查询界面：http://127.0.0.1:9090/
```

可与其它档叠加（如 edge 站点边跑边观测）：

```bash
docker compose -f compose.yaml -f compose.edge.yaml -f compose.monitoring.yaml \
  --profile edge --profile monitoring up -d
```

### 抓取拓扑

配置在 `docker/monitoring/prometheus.yml`（promtool 语法校验，CI validate-compose 跑）：

| job | 目标 | 间隔 | 说明 |
| --- | --- | --- | --- |
| `manage-service` | `manage-service:18080/metrics` | 15s | compose 服务 DNS（项目名固定 `manage`） |
| `prometheus` | `localhost:9090` | 15s | 自监控 |
| `manage-agent` | file_sd：`docker/monitoring/targets/*.yaml` | **30s** | 缺省空列表；agent 侧指标变化不快，30s 足够且开销减半 |

**跨机（宿主机 systemd agent）静态抓取示例**在 `prometheus.yml` 末尾注释块，
取消注释并填实际地址即可。

### ⚠ agent 跨机/跨网络抓取的前置与限源（manage-agent#51 D2-A）

agent 指标面**缺省只绑 `127.0.0.1:19714`**（回环监听，本机抓取零改动）。要让
Prometheus 抓到它，必须逐环境做两件事：

1. **放开监听**：agent 配置 `metrics.listen` 改为网卡地址（容器网络内通常
   `0.0.0.0:19714`），重启 agent 生效；
2. **限源**：用防火墙 / 安全组 / 网络策略只放行 Prometheus 所在地址。

端点只读、只含指标、无敏感数据，但**仍是攻击面**——不建议无防护暴露到公网。
未放开时抓取目标会显示 DOWN（连接拒绝），属预期而非故障。

### 端口与资源

- 端口缺省只绑回环（`MONITORING_BIND` 可改，跨机访问自行限源）；
- 资源预算（compose 强制执行）：prometheus ≤ 512m + 0.5 CPU、
  grafana ≤ 256m + 0.25 CPU；镜像版本钉死 `prom/prometheus:v3.17.0` /
  `grafana/grafana:13.3.3`（不用 latest）；
- Prometheus TSDB 保留期默认 15d（`PROMETHEUS_RETENTION` 可覆盖）；
  数据在 `prometheus-data` / `grafana-data` 卷，随卷持久。

## 2. Helm 形态（`monitoring.enabled`，chart ≥ 0.6.0）

```yaml
# my-values.yaml
monitoring:
  enabled: true          # 默认 false：不开启时 chart 零监控资源（CI 渲染断言把关）
```

```bash
helm upgrade manage ./k8s/manage -n manage -f my-values.yaml
kubectl -n manage port-forward svc/manage-grafana 3000:3000   # Grafana
kubectl -n manage port-forward svc/manage-prometheus 9090:9090 # Prometheus
```

开启后渲染 **Deployment + Service + ConfigMap** 形态（不引入任何 CRD）：

| 资源 | 名字（`<release>` 为 release 前缀） | 说明 |
| --- | --- | --- |
| ConfigMap | `<release>-prometheus-config` | prometheus.yml：自监控 + `<release>-service:18080/metrics` |
| Deployment/Service | `<release>-prometheus` | `prom/prometheus:v3.17.0`，TSDB 保留期 `monitoring.prometheus.retention` |
| ConfigMap ×2 | `<release>-grafana-provisioning` / `-grafana-dashboards` | 数据源 + 看板目录 provider；看板 JSON 随 chart 携带 |
| Deployment/Service | `<release>-grafana` | `grafana/grafana:13.3.3`，`/api/health` 探针 |

- **Grafana 初始口令**：`monitoring.grafana.adminPassword` 留空时回退 chart
  Secret 的 `ADMIN_INITIAL_PASSWORD`（= 控制台 admin 初始口令，**登录后请改密**）；
  显式设置则覆盖。
- **agent Pod 发现**：chart 的 agent DaemonSet（`agent.enabled`）缺省不声明
  19714 端口，且 agent 指标面缺省只绑 127.0.0.1——`kubernetes_sd_configs`
  发现逻辑以**注释态**写在 `<release>-prometheus-config` 的 prometheus.yml 里，
  按注释里的前置（放开 `metrics.listen` + 限源 + 端口声明）放开后取消注释
  `helm upgrade` 即可。
- **operator 替代路径（文档指引，本 chart 未实现）**：需要告警路由、长期存储、
  Prometheus 联邦或 ServiceMonitor 自动发现时，用集群既有的
  [prometheus-operator](https://prometheus-operator.dev/)：把本页第 3 节的
  scrape 片段做成 `ServiceMonitor`/`PodMonitor` 即可，**无需改本 chart**
  （chart 保持零 CRD 依赖是既有纪律）。

## 3. 轻量自备栈（C 路径：已有 Prometheus / Grafana）

不部署任何本仓组件，只把抓取与看板接进已有栈：

1. **scrape 片段与告警规则**：直接引用
   [manage-agent/docs/metrics.md](https://github.com/tuxbuddy/manage-agent/blob/main/docs/metrics.md)
   —— §快速开始（scrape_configs，含 30s 间隔建议与 loopback 放开说明）、
   §告警示例（5 条可直接粘贴的 alert rules）、§性能与开销设计（三档开销与基数预算）。
   manage-service 侧补一条：

   ```yaml
   - job_name: manage-service
     metrics_path: /metrics
     static_configs:
       - targets: ['<manage-service 地址>:18080']
   ```

2. **看板导入**（两种方式任选）：
   - **UI 导入**：Grafana → Dashboards → Import → Upload JSON，选本仓
     `docker/monitoring/dashboards/manage-agent.json`（34 面板）与
     `manage-service.json`（最小内置 5 面板）；导入时选 Prometheus 数据源
     （看板用 `${DS_PROMETHEUS}` 数据源变量，任何数据源名都可绑定）；
   - **provisioning 拷贝**：把两个 JSON 放进已有 Grafana 的看板目录（provider
     `path` 指向处），参考 `docker/monitoring/grafana/provisioning/` 两份配置。

## 看板来源（provenance）

| 文件 | 来源 | 同步方式 |
| --- | --- | --- |
| `docker/monitoring/dashboards/manage-agent.json` | 兄弟仓 `manage-agent/docs/dashboards/manage-agent.json` **原样拷贝**（34 面板，源 commit `6b3f9f5a62952014a004e1ff8b134215558a3ca8`，[文件链接](https://github.com/tuxbuddy/manage-agent/blob/6b3f9f5a62952014a004e1ff8b134215558a3ca8/docs/dashboards/manage-agent.json)） | 跨仓文件挂载不可用故入库；上游更新时 `cp` 后对比 `git log` 记录新源 commit |
| `docker/monitoring/dashboards/manage-service.json` | 本仓新建（5 面板最小看板） | 指标名逐一核对自 manage-service 源码：`app_http_requests_total` / `app_http_request_duration_seconds`（oekit middleware，`cmd/server/bootstrap/bootstrap.go` 的 `Namespace: "app_http"`）、`go_goroutines` / `process_resident_memory_bytes`（oekit/metrics 门面）、`app_audit_queue_depth`（`internal/transport/http/middleware/audit.go`）——**未发明指标名** |

Helm 侧看板副本由 `scripts/sync-k8s-configs.sh` 从
`docker/monitoring/dashboards/` 拷入 `k8s/manage/files/dashboards/`
（chart 模板经 `.Files.Get` 引用；`helm install/upgrade` 前执行一次，CI lint-chart
亦会执行）。

## 告警规则入口

- **agent**：[manage-agent/docs/metrics.md §告警示例](https://github.com/tuxbuddy/manage-agent/blob/main/docs/metrics.md)
  ——心跳停滞 / 遥测丢弃 / outbox 积压 / 自升级失败 / 插件 crashloop 五条，
  表达式可直接粘进 Prometheus `rule_files`（compose 形态挂进
  `docker/monitoring/` 后由 prometheus 加载；自备栈放进既有 rules 目录）。
- **service**：`app_audit_queue_depth`（持续顶到 1024 即审计写入积压）、
  `app_audit_queue_dropped_total`（已开始丢审计）见上表出处。
- 本仓不内置 Alertmanager（路由/静音/通知渠道属自备栈职责，见 C 路径）。

## 已知边界（诚实声明）

1. **agent 跨机抓取需逐环境放开 + 限源**（见第 1 节警示）：缺省 loopback 下，
   除本机 Prometheus 外一律抓不到，这是有意的安全默认（#51 D2-A），不是缺陷。
2. **Helm 形态指标历史不持久**：prometheus/grafana 数据卷是 emptyDir，Pod 重启
   即清空（看板/数据源为 provisioning 只读注入，不受影响）。生产要持久化或
   告警路由，请走第 3 节 C 路径外接既有栈。
3. **Grafana 口令回落**：`monitoring.grafana.adminPassword` 留空且 Secret 缺
   `ADMIN_INITIAL_PASSWORD` 键（自建 existingSecret 未带该键）时，Grafana 回落
   `admin/admin`——此时必须显式设置口令。
4. **ServiceMonitor / prometheus-operator 路径只文档指引未实现**（chart 零 CRD
   依赖纪律）；本仓监控栈是「能抓、能看」的最小配套，不含告警通知闭环。
5. **Edge 档默认不带监控栈**：边缘站点资源/带宽预算有限，通常按 C 路径把指标
   交给中心栈；确需站点本地监控时 overlay/Helm 开关可与 edge 同开（资源预算
   自行核算）。
6. compose 形态的 prometheus/grafana 镜像与 Helm 形态**版本钉死一致**
   （`v3.17.0` / `13.3.3`），升级时两处同步改（CI 断言锁版本字面量）。
