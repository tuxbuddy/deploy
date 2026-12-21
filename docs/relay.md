# 中继（relay）部署与配置指南

> 适用版本：r32 及之后的 `manage-service` + `manage-agent` relay 插件（默认关闭）。
> 实现细节与线协议见 [manage-agent/plugins/relay/README.md](https://github.com/tuxbuddy/manage-agent/blob/main/plugins/relay/README.md)；
> 控制台页面操作见用户指南「中继管理」。

中继用于解决 **A 无法直达 D** 的场景：在可达的中间节点上建立逐跳 mTLS + yamux 隧道，按层级前缀把 TCP 字节流转发到隔离区内的服务。典型链路是 A（入口）→ B（中继）→ C（中继）→ D（端点）。

## 1. 概念与角色

| 角色 | 作用 | 关键配置 |
| --- | --- | --- |
| 入口 Ingress（A） | 在入口侧监听本地端口，把连接转发到目标节点的某个服务 | `ingress[]`（listen → target/service） |
| 中继 Relay（B/C） | 持有上游父会话与下游子会话，按前缀路由 `OPEN` 流；不落盘业务数据 | `listen` + `links[]`（通常指向父节点） |
| 端点 Endpoint（D） | 收到 `OPEN` 后按 `expose` 白名单校验服务名与来源前缀，再拨本地服务 | `expose[]`（name → addr + allow_from） |

同一个 relay 进程可以同时兼任多种角色。节点标识 `node_id` 是**层级前缀**（如 `/dc1`、`/dc1/b`、`/dc1/b/c`、`/dc1/b/c/d`）：

- 前缀必须唯一；父/子关系由前缀祖先关系决定，路由按**最长子前缀匹配**；
- 默认**反向建链**：下游节点主动出站 dial 上游（D → C → B → A），天然穿 NAT/防火墙；
- 链路 `dial: self`（默认）表示本节点出站连对端；`dial: peer` 表示由对端连本节点（正向可达场景）；
- 一条代理流对应一条 yamux stream，`OPEN` 成功后透传裸字节（HTTP / gRPC / SSH / 数据库等均可通过）。

```
                        ┌── 上行 OPEN 路由（最长子前缀匹配） ──┐
 客户端 ──► A(/dc1) ──► B(/dc1/b) ──► C(/dc1/b/c) ──► D(/dc1/b/c/d) ──► 本地服务
           入口         中继            中继            端点 127.0.0.1:18081
           :18090                                  
            ▲             ▲                 ▲                 ▲
            └── 默认反向建链：B dial A，C dial B，D dial C（mTLS + yamux 多路复用）
```

**默认关（双层开关）**：`manage-agent` 的插件清单 `relay.yaml` 顶层 `enable: false`，且节点配置 `relay.enabled: false`。关闭时不监听端口、不发起出站拨号、不创建遥测 goroutine。

## 2. 前置条件（每台中继节点主机）

1. **manage-agent 已安装并在线**（注册到控制面、处于当前项目）。
2. **relay 插件与默认清单已就绪**：
   - 清单：`<plugins_conf_dir>/relay.yaml`（默认 `/opt/manage-agent/plugin-conf/relay.yaml`），初始 `enable: false`；
   - 二进制：`/opt/manage-agent/plugins/relay/relay`（与清单 `exec_path` 一致），可执行；
   - 新版 `manage-agent` 镜像/安装包已内置 relay 插件与默认清单；离线环境需确认包内包含两者（见第 6 节）。
3. **开启控制面运维与插件管理权限**（`manage-agent` 的 `config.yaml`）：

   ```yaml
   control_plane:
     enable_ops: true                # 拉取并执行运维任务（默认关）
     allow_plugin_management: true   # 允许 plugin_action（默认关）
   ```

   两项均默认 `false`，属于高危开关，按需显式开启；修改 agent 配置后需重启 agent。未开启时控制台下发任务会停在等待/失败，或返回权限拒绝。
4. **每台主机（agent）只能绑定一个 relay 节点**，一个 `node_id` 全局唯一。
5. **证书**：生产环境应准备 mTLS 证书（见第 3 节）；仅可信内网实验可留空三项走明文（会打告警日志）。

## 3. 手工 mTLS 证书准备

当前 r31/r32 的 mTLS 是**逐跳**的：每一跳 TLS 1.3 双向认证，证书由同一 CA 签发。控制面自动签发尚未上线（见 [manage-service#81](https://github.com/tuxbuddy/manage-service/issues/81)），先按下面的手工流程准备：

- 每个中继节点一份证书（建议 CN 为节点名，如 `relay-d`），**同一 CA** 签发；
- 证书 SAN 必须覆盖对端 dial 时使用的地址：若 `links[].addr` 写 IP（如 `10.60.226.44`）就加对应 **IP SAN**；若写域名就加 **DNS SAN**；否则把节点配置里的 `tls.server_name` 设为证书 SAN 中的名字；
- 客户端与服务端复用同一份证书（`extendedKeyUsage=serverAuth,clientAuth`）；
- 私钥权限 `0600`（属主为运行 agent 的用户，通常 root）；CA 私钥离线保存；
- **r32 仅校验证书链，尚未把证书身份与 `Hello.node_id` 绑定**（见 [manage-service#81](https://github.com/tuxbuddy/manage-service/issues/81)）；请保护各节点私钥，待身份绑定能力上线后再做零信任迁移。

在每台节点（或统一签发机）上生成证书：

```bash
sudo mkdir -p /etc/manage-agent/relay
cd /etc/manage-agent/relay
# 1) 建立 CA（已有统一 CA 时跳过，直接分发 ca.crt）
openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
  -keyout ca.key -out ca.crt -subj "/CN=tuxbuddy-relay-ca"

# 2) 为四类角色各签一份（按节点实际主机名/DNS/IP 修改 SAN）
for name in relay-a relay-b relay-c relay-d; do
  openssl req -newkey rsa:2048 -nodes \
    -keyout "${name}.key" -out "${name}.csr" -subj "/CN=${name}"
  cat > "${name}.ext" <<EOF
basicConstraints=CA:FALSE
keyUsage=digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth,clientAuth
subjectAltName=DNS:${name},IP:127.0.0.1
EOF
  openssl x509 -req -in "${name}.csr" -CA ca.crt -CAkey ca.key -CAcreateserial \
    -out "${name}.crt" -days 825 -sha256 -extfile "${name}.ext"
  rm -f "${name}.csr"
  chmod 600 "${name}.key"
done

# 3) 分发：每个节点拿到 ca.crt + 自己的 *.crt/*.key（例如 D 节点为 relay-d.crt/key）
```

节点配置中的 TLS 三项 `ca_file` / `cert_file` / `key_file` **必须同时配置或全部留空**；只配部分会被控制面/插件拒绝。`server_name` 可留空（默认取 `links[].addr` 的主机名）；若对端地址是 IP 且证书只有 DNS SAN，请显式填写证书里的 DNS 名。

## 4. 四节点配置示例（A → B → C → D）

假设四台主机均运行 agent，主机名/地址分别为 `a.example.com`、`b.example.com`、`c.example.com`、`d.example.com`，D 上有一个本机 HTTP 服务 `127.0.0.1:18081`。在控制台「系统管理 → 中继管理」分别绑定四台主机创建四个节点：

| 节点 | 角色 | agent 主机 | `node_id` | `listen` | 上游链路 `links` | `expose` / `ingress` |
| --- | --- | --- | --- | --- | --- | --- |
| A | 入口 | a.example.com | `/dc1` | `0.0.0.0:9443` | 无 | ingress：`127.0.0.1:18090` → target `/dc1/b/c/d`，service `http` |
| B | 中继 | b.example.com | `/dc1/b` | `0.0.0.0:9443` | peer_id `/dc1`，addr `a.example.com:9443`，dial `self` | 无 |
| C | 中继 | c.example.com | `/dc1/b/c` | `0.0.0.0:9443` | peer_id `/dc1/b`，addr `b.example.com:9443`，dial `self` | 无 |
| D | 端点 | d.example.com | `/dc1/b/c/d` | `0.0.0.0:9443` | peer_id `/dc1/b/c`，addr `c.example.com:9443`，dial `self` | expose：name `http`，addr `127.0.0.1:18081`，allow_from `/dc1` |

四节点 TLS 均配置：`ca_file: /etc/manage-agent/relay/ca.crt`、`cert_file: /etc/manage-agent/relay/relay-X.crt`、`key_file: /etc/manage-agent/relay/relay-X.key`（X 对应 a/b/c/d）。限额使用默认 `max_streams: 1024`、`hop_limit: 16`、`open_timeout_ms: 5000`；运行态指标默认关闭，需要时在「运行态指标（自观测）」打开并设置 `push_interval`（如 `10s` 或 `60s`）。

说明：

- 关闭节点（`enabled: false`）可先保存草稿；**启用状态至少需要 links / ingress / expose 之一**，否则控制面校验拒绝；
- `links[].peer_id` 必须是当前 `node_id` 的祖先或后代前缀，且不能与自身相同；同一 `peer_id` 不允许重复（v1 单链路）；
- 若链路方向是父节点 dial 子节点，把父节点侧配成 `dial: self`（peer_id 填子前缀、addr 填子地址），子节点侧不配反向上行即可；
- 端点 `expose.allow_from` 匹配的是**入口节点 `node_id`**（请求从 A 发起时 Origin=/dc1），按前缀匹配；空列表表示允许任意已认证节点。生产建议显式收紧；
- **链路唯一性**：默认 `ha.enabled=false` 时同一 `peer_id` 只允许一条链路（控制面与插件均校验拒绝）；开启 HA 后才允许同一上游父 `peer_id` 多条 `dial: self` 链路，且 `priority` 必须唯一（0 最高、默认 0）。

### 控制台下发生成的插件清单（YAML）

点击「下发」时控制面渲染与预览一致的 `relay` 插件清单（`plugin_action configure` 载荷）：

```yaml
name: relay
enable: true
mode: daemon
run_on_boot: true
shutdown_grace_sec: 10
relay:
  enabled: true
  node_id: /dc1
  listen: 0.0.0.0:9443
  links: []
  tls:
    ca_file: /etc/manage-agent/relay/ca.crt
    cert_file: /etc/manage-agent/relay/relay-a.crt
    key_file: /etc/manage-agent/relay/relay-a.key
    server_name: ""
  expose: []
  ingress:
    - listen: 127.0.0.1:18090
      target: /dc1/b/c/d
      service: http
  limits:
    max_streams: 1024
    hop_limit: 16
    open_timeout_ms: 5000
  telemetry:
    enabled: false
    push_interval: 60s
```

`relay.yaml` 中的 `version` / `description` / `exec_path` / `args` / `timeout` 等清单字段由 agent 合并时保留；控制面覆盖顶层 `enable` 与 `relay:` 段。

### 双上游主备（HA，默认关，manage-agent#104）

生产 HA 形态之一：给中继节点的同一父节点配置主备两条链路（不同地址/路径），例如 C 同时 dial B 的两个地址：

```yaml
relay:
  ha:
    enabled: true           # 拨号节点与父节点 both 需开启，以保留预热备会话
    failback: false         # 默认 false：主恢复后不自动回切
  links:
    - peer_id: /dc1/b
      addr: b-primary.example.com:9443
      dial: self
      priority: 0           # 主链路（数值越小越优先）
    - peer_id: /dc1/b
      addr: b-backup.example.com:9443
      dial: self
      priority: 1           # 备链路（预热待命）
```

- 关闭 HA（默认）：重复 `peer_id` 仍被控制面与插件校验拒绝，单链路行为与旧版逐字节一致；
- 开启 HA：父节点保留主备会话但只将最优 priority 的 active 会话写入路由表（不产生双父路由/重复子会话）；
- 主链路断开：关闭回调内立即提升存活备链路（本机 Docker 实测接管 ~15ms），新请求成功，原会话上的活跃流明确报错；
- 主链路恢复：`failback: false` 默认不自动回切（仅预热为备）；`failback: true` 可配自动回切，拨号侧通过 Hello 把策略同步给对端；
- 两链路都断：明确 `no_route`/`unreachable`，各链路独立指数退避（1s→5s + jitter），无重连风暴；
- 多入口：同一入口节点支持多条 `ingress`（不同 `listen`）；下游节点主动 dial 多个入口或前置 LB，重复 listen 仍被拒绝；
- 指标新增 `relay.failovers_total`（仅统计故障接管/回切，初始主链路收敛不计）与 `relay.active_uplink_priority`（未开启 HA 或无 active 父链路为 -1）；日志 `relay session primary selected` 记录初始主链路收敛、`relay session failover` 记录故障接管/回切（`role/peer/reason/from_priority/to_priority/from_addr/to_addr`）。

### 流控（带宽配额 / 流空闲超时 / 写超时，默认关，manage-agent#105）

`limits.bandwidth_mbps`（Mbps，0=不限）与 `limits.idle_timeout_ms`（毫秒，0=关闭）默认均为 0，关闭时不建令牌桶、不启用空闲看门狗：

- **带宽配额**：节点级共享令牌桶同时作用于 ingress / relay / endpoint 的 copy 路径；支持 5% burst、多流公平共享、大流不长时间阻塞小流；
- **流空闲超时**：代理 stream 双向无读写超过阈值即关闭并释放本地连接（结构化日志 `relay stream idle timeout` + 指标 `relay.idle_timeouts_total`）；
  有读写活动会刷新计时，活跃长流不被误杀；yamux keepalive 独立于流空闲；
- **写超时**：OPEN 应答/拒绝帧写阻塞上限收口到 `open_timeout_ms`；
- **指标**：`relay.throttle_events_total`（限速等待触发次数）、`relay.idle_timeouts_total`（空闲超时关闭流数）；
- **QUIC/UDP**：本单仅产出 ADR（manage-agent/docs/adr/0001-relay-quic-udp.md），不引入 quic-go、不切换默认传输，建议单独立项做丢包场景实测 spike。

### 端到端内层加密（A↔D，默认关）

逐跳 mTLS 只保护每一条链路，中间节点 B/C 仍能看到 OPEN 之后的明文业务流。需要跨不可信中继保密时，
在入口 A 与端点 D 的配置中开启内层 TLS 1.3（双向认证，每 stream 握一次，典型链路 A→B→C→D）：

- 入口 A：`e2e.enabled: true` + `e2e.tls` 四项（ca/cert/key/server_name），且对应 `ingress[].e2e: true`；
- 端点 D：`e2e.enabled: true` + `e2e.tls` 四项，且对应 `expose[].e2e: true`（`server_name` 应匹配 D 证书 SAN）；
- 中继 B/C：保持 `e2e.enabled: false`（不加载内层证书、零额外握手），只透传路由头与密文；
- 两端条目不一致时端点明确返回 `denied`；内层握手失败返回 `e2e_failed` 并关闭流，绝不降级明文；
- 默认关闭时清单不渲染 `e2e:` 段、配置校验拒绝条目级 `e2e: true`，行为与旧版逐字节一致；
- 性能基线见 `manage-agent/plugins/relay/README.md`（本机 1000 并发流开启后 QPS 约 -19%、p99 约 +121%）。

## 5. 控制台操作步骤

1. 以项目管理员（或超管）登录，进入**系统管理 → 中继管理**（路由 `#/manage/relay?project_id=<id>`）。
2. 点击**新建中继节点**，填写：
   - 基础信息：名称、绑定主机（该项目在线 agent）、节点前缀 `node_id`、监听地址 `listen`、启用节点；
   - 上游链路：对端前缀 `peer_id`、对端地址 `addr`、方向 `dial`（`本节点出站 dial`=`self` / `对端 dial 本节点`=`peer`）；
   - 高可用（默认关）：HA 双上游主备开关与 failback 自动回切开关；链路行增加 `priority`（HA 开启时生效）；
   - 暴露服务（端点）：服务名、本地地址、允许来源前缀（逗号分隔）；
   - 入口转发（入口）：本地监听、目标节点前缀、目标服务名；
   - 限额：并发 stream 上限（1–65535）、最大跳数（1–64）、OPEN 超时毫秒；节点带宽上限（Mbps，0=不限）与流空闲超时（毫秒，0=关闭）；
   - 逐跳 TLS：`ca_file` / `cert_file` / `key_file` / `server_name`（三项全填或全空）；
   - 端到端内层加密（默认关）：总开关开启后填写内层 TLS 的 `ca_file` / `cert_file` / `key_file` / `server_name`，
     并分别勾选入口 `ingress` 与端点 `expose` 条目的 E2E（两端必须同时勾选）；
   - 运行态指标（默认关）：开启后填写 `push_interval`（Go duration，如 `60s`、`10s`）。
3. 点击**保存**（仅写控制面配置）或**保存并下发**。按 A→B→C→D 顺序启用并下发（端点/中继就绪后再启用入口，便于排障）。
4. 每次下发会创建一条 `plugin_action configure` 运维任务。页面行内显示任务状态（等待执行/执行中/下发成功/失败）、失败原因，并可点击**运维任务详情**跳转到运维任务抽屉查看载荷与回执。成功下发后 agent 会退出并由 systemd/容器重启，使新清单生效。
5. 点击 **YAML** 可预览当前渲染清单，并与最近成功下发内容做行级差异对比（`一致` / `待下发（+N / -N）` / `暂无成功下发记录`）。
6. 拓扑预览展示层级缩进与链路关系；开启运行态指标后，每 15s 轮询 7 个 `relay.*` 指标，展示根节点在线/上游在线/上游断开/未上报/未开启指标、子会话/活跃流/累计流、重连与拨号失败；点击**详情**查看指标格与最近 OPEN 结果分布（`ok`/`no_route`/`denied`/`unreachable`/`deadline`/`loop`/`busy`/`bad_request`）。
7. 验证入口：在 A 节点执行 `curl -i http://127.0.0.1:18090/`（或访问 A 的入口地址）；首次连通可同时观察页面拓扑变为「上游在线」。
8. **停止/下线**：把节点改为停用并重新下发；仅在控制台删除配置不会停止节点上已运行的 relay 插件。

修改节点配置后最近下发记录会清空（页面统计显示「待下发」），必须重新下发才会生效。

## 6. 部署形态

### 6.1 Docker Compose

仓库 `docker/compose.yaml` 的 `observability` profile 包含一台 `manage-agent`，并已把插件配置目录**可写**挂载到 `/opt/manage-agent/plugin-conf`（`plugin_action configure` 需要写回 `relay.yaml`）：

```bash
cd manage-agent
# 构建 relay 插件并按 compose 挂载路径准备种子清单（manage-agent/bin/）
mkdir -p bin/plugins/relay bin/plugin-conf
(cd plugins/relay && GOWORK=off go build -trimpath -ldflags="-s -w" -o ../../bin/plugins/relay/relay .)
cp plugins/relay/relay.yaml bin/plugin-conf/relay.yaml

cd ../manage && docker compose --profile observability up -d
```

在 `docker/agent-config.yaml`（由 `agent-config.example.yaml` 拷贝）中把 `control_plane.enable_ops` 与 `control_plane.allow_plugin_management` 设为 `true`，重启 agent 容器后再在控制台下发。详细说明见 [deploy-docker.md](deploy-docker.md)。

### 6.2 Kubernetes：Helm chart（内置可写 plugins_conf_dir）

`k8s/manage` chart 的 agent DaemonSet 已内置可写插件配置目录支持：

- 默认使用 `emptyDir` 挂载到 `/opt/manage-agent/plugin-conf`，`seed-plugin-conf` initContainer 会把 ConfigMap 中的默认清单种子（`relay.yaml`、`ebpf_sensor.yml`）复制进去（已存在不覆盖，保留控制台下发结果）；
- 插件二进制与 `exec_path` 使用镜像内 `/opt/manage-agent/plugins/relay/relay`（新版 manage-agent 镜像已内置 relay 插件）；
- 控制面开关默认关闭，需在 values 中显式开启后才允许中继下发：

```yaml
agent:
  enabled: true
  controlPlane:
    enableOps: true
    allowPluginManagement: true
  # 需要跨 Pod 重建保留控制台下发的 relay.yaml 时，二选一：
  # hostPath: /opt/manage-agent/plugin-conf   # 每节点宿主机目录（DaemonSet 常用）
  # existingClaim: my-rwx-pvc                 # 已有 PVC；多节点共享需 RWX
  pluginsConf:
    hostPath: /opt/manage-agent/plugin-conf
```

> 默认 `emptyDir`：同一 Pod 内容器重启（含下发后 agent 退出重启）会保留；**Pod 被删除/重建会回到默认种子**，需要重新下发或配置持久化。`hostPath` 与 `existingClaim` 互斥。Agent 仍需运行在包含 relay 插件的镜像版本上（见 `docs/deploy-k8s.md`）。完整 values 与验证方式见 [deploy-k8s.md](deploy-k8s.md)。

### 6.3 kustomize / 43 离线集群变体

`k8s/base/manage-agent.yaml` 使用宿主机 `/opt/manage-agent`（`hostPath`，可写）+ prepare initContainer：每次启动把镜像 `/usr/local/share/manage-agent/plugins/*` 刷新到宿主机插件目录，并把 `/usr/local/share/manage-agent/plugin-conf/*` 种子**仅首次**落到宿主机 `/opt/manage-agent/plugin-conf/`（不覆盖现场配置）。开启 `enable_ops` 与 `allow_plugin_management` 后，控制面下发可直接写回宿主机 `relay.yaml`。详见 [deploy-k8s.md](deploy-k8s.md) 的中继小节。

### 6.4 离线安装包检查清单

`scripts/build-offline-bundle.sh` 在兄弟仓 `manage-agent/bin/plugins/relay/relay` 存在时会自动把 relay 插件收入离线包（先用 6.1 的命令把插件构建到 `manage-agent/bin`；默认不阻塞，找不到时打印 note 并可加 `--no-relay` 显式排除）：

```bash
./scripts/build-offline-bundle.sh --tag v0.2.6
find dist/offline-bundle-v0.2.6/agent -path '*relay*'
# 期望存在：
#   agent/plugins/relay/relay
#   agent/plugin-conf/relay.yaml   # 顶层 enable: false，默认关
grep -m1 '^enable:' dist/offline-bundle-v0.2.6/agent/plugin-conf/relay.yaml
```

不需要中继时可加 `--no-relay` 排除。目标节点安装后确认 `plugins_conf_dir/relay.yaml` 与 `plugins_conf_dir/../plugins/relay/relay` 均存在（或清单 `exec_path` 指向实际二进制路径）。

### 6.5 systemd / 裸机

使用官方 `manage-agent-linux-<arch>.tar.gz` 安装包（`install.sh` 会同时安装 `plugins/` 与 `plugin-conf/`），或使用 `scripts/install-agent.sh` 安装二进制后，把 `plugins/relay/relay` 放到 `/opt/manage-agent/plugins/relay/relay`、`plugin-conf/relay.yaml` 放到 `/opt/manage-agent/plugin-conf/`。用 `install-agent.sh` 时可直接传环境变量 `ENABLE_OPS=true ALLOW_PLUGIN_MANAGEMENT=true`（会写入 agent 配置）；已安装节点则修改配置后 `systemctl restart manage-agent`。agent 退出后由 systemd `Restart=always` 拉起重载新清单。

## 7. 本地可复现实验（四进程链，约 1 分钟）

无需 docker/控制面，直接用独立 relay 二进制在回环地址跑 A→B→C→D，验证文档中的证书与配置步骤（Linux/macOS 均可；需要 `go` 与 `openssl`）：

```bash
set -euo pipefail
LAB=/tmp/relay-lab
rm -rf "$LAB" && mkdir -p "$LAB/tls" "$LAB/www"

# 1) 构建 relay 独立二进制
(cd manage-agent/plugins/relay && GOWORK=off go build -trimpath -o "$LAB/relay" .)

# 2) 生成 CA 与四份节点证书（SAN 覆盖 127.0.0.1 与 localhost）
cd "$LAB/tls"
openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
  -keyout ca.key -out ca.crt -subj "/CN=tuxbuddy-relay-ca" >/dev/null 2>&1
for name in relay-a relay-b relay-c relay-d; do
  openssl req -newkey rsa:2048 -nodes -keyout "$name.key" -out "$name.csr" \
    -subj "/CN=$name" >/dev/null 2>&1
  cat > "$name.ext" <<EOF
basicConstraints=CA:FALSE
keyUsage=digitalSignature,keyEncipherment
extendedKeyUsage=serverAuth,clientAuth
subjectAltName=DNS:localhost,IP:127.0.0.1
EOF
  openssl x509 -req -in "$name.csr" -CA ca.crt -CAkey ca.key -CAcreateserial \
    -out "$name.crt" -days 825 -sha256 -extfile "$name.ext" >/dev/null 2>&1
  rm -f "$name.csr"; chmod 600 "$name.key"
done

# 3) 本地 HTTP 服务（D 端点暴露目标）
echo relay-ok > "$LAB/www/index.html"
(cd "$LAB/www" && python3 -m http.server 18081 --bind 127.0.0.1 >"$LAB/http.log" 2>&1) &
HTTP_PID=$!

# 4) 四节点独立配置（根节点形态，无 relay: 包裹）
cat > "$LAB/a.yaml" <<EOF
enabled: true
node_id: /lab
listen: 127.0.0.1:19443
links: []
tls:
  ca_file: $LAB/tls/ca.crt
  cert_file: $LAB/tls/relay-a.crt
  key_file: $LAB/tls/relay-a.key
  server_name: localhost
expose: []
ingress:
  - listen: 127.0.0.1:18090
    target: /lab/b/c/d
    service: http
limits: {max_streams: 1024, hop_limit: 16, open_timeout_ms: 5000}
telemetry: {enabled: false, push_interval: 60s}
EOF
cat > "$LAB/b.yaml" <<EOF
enabled: true
node_id: /lab/b
listen: 127.0.0.1:19444
links: [{peer_id: /lab, addr: 127.0.0.1:19443, dial: self}]
tls:
  ca_file: $LAB/tls/ca.crt
  cert_file: $LAB/tls/relay-b.crt
  key_file: $LAB/tls/relay-b.key
  server_name: localhost
expose: []
ingress: []
limits: {max_streams: 1024, hop_limit: 16, open_timeout_ms: 5000}
telemetry: {enabled: false, push_interval: 60s}
EOF
cat > "$LAB/c.yaml" <<EOF
enabled: true
node_id: /lab/b/c
listen: 127.0.0.1:19445
links: [{peer_id: /lab/b, addr: 127.0.0.1:19444, dial: self}]
tls:
  ca_file: $LAB/tls/ca.crt
  cert_file: $LAB/tls/relay-c.crt
  key_file: $LAB/tls/relay-c.key
  server_name: localhost
expose: []
ingress: []
limits: {max_streams: 1024, hop_limit: 16, open_timeout_ms: 5000}
telemetry: {enabled: false, push_interval: 60s}
EOF
cat > "$LAB/d.yaml" <<EOF
enabled: true
node_id: /lab/b/c/d
listen: 127.0.0.1:19446
links: [{peer_id: /lab/b/c, addr: 127.0.0.1:19445, dial: self}]
tls:
  ca_file: $LAB/tls/ca.crt
  cert_file: $LAB/tls/relay-d.crt
  key_file: $LAB/tls/relay-d.key
  server_name: localhost
expose:
  - name: http
    addr: 127.0.0.1:18081
    allow_from: ["/lab"]
ingress: []
limits: {max_streams: 1024, hop_limit: 16, open_timeout_ms: 5000}
telemetry: {enabled: false, push_interval: 60s}
EOF

# 5) 启动四进程并验证
PIDS=""
for n in a b c d; do
  "$LAB/relay" -config "$LAB/$n.yaml" >"$LAB/$n.log" 2>&1 &
  PIDS="$PIDS $!"
done
sleep 2
curl -fsS -i http://127.0.0.1:18090/
# 期望 HTTP 200，响应体 relay-ok；四个日志都有 "relay tunnel established"

# 6) 清理
kill $PIDS $HTTP_PID 2>/dev/null || true
```

如果第 5 步失败：先看 `/tmp/relay-lab/{a,b,c,d}.log`，常见原因是未 `set -euo pipefail` 导致某节点提前退出、端口占用、证书 SAN 与 `server_name` 不匹配，或 `node_id` 前缀关系写错。

生产/控制面路径（页面下发 → agent configure 热重载 → 四节点组网）已在线上四节点链验证，并由下面的自动化演练持续覆盖。

### 7.1 自动化全链路演练（compose 多容器，dispatch-only）

[deploy#20](https://github.com/tuxbuddy/deploy/issues/20) 提供真实全链路自动化演练：
`manage-service` 控制面 + 4 个独立 `manage-agent` 容器（A 入口 / B、C 中继 / D 端点）
+ `relay-echo` HTTP 端点；脚本经控制台 API 创建 4 条 relay 节点配置并 apply
（真实 `plugin_action configure` 热重载），再验证入口 HTTP、杀中间节点 failover 与
单 yamux 会话 1000 并发流压测。

**手动触发（GitHub Actions）**：Actions → `relay-fullchain` → Run workflow：

- `mode=smoke`：四节点真实进程链 HTTP 200（目标 <3min）；
- `mode=failover`：杀 `relay-c` → 入口明确失败（遥测 `relay.open_total{result=no_route|unreachable}`）→ 重启 C 后自动恢复；
- `mode=perf`：`streams`（默认 1000）条长连接并发流持续 `duration`（默认 10s），记录 QPS / 吞吐 / p50/p95/p99 / 容器峰值内存；
- `mode=all`：依次执行以上三段；
- `e2e=true`（CLI `--e2e`）：开启 A↔D 内层 TLS，smoke 后追加两端不一致（`denied`）与错误 CA（`e2e_failed`）负向验证，
  验证后自动恢复并确认入口 HTTP 200；
- `ha=true`（CLI `--ha`）：C→B 配置双上游主备（主链路经过可杀的宿主机 TCP 代理，备链路直连），smoke 后杀代理验证
  备链路 <1s 接管（入口 HTTP 200 + `relay.failovers_total`/`relay.active_uplink_priority` 遥测），再重启代理确认
  failback=false 不自动回切且备链路持续可用；
- `flow=true`（CLI `--flow`）：入口 A 设置 4Mbps 带宽上限与 500ms 流空闲超时，验证 200KB 大流限速且 1KB 小流快速穿插、
  静默连接约 500ms 被关闭、慢速分片活跃请求跨多个空闲周期仍返回 200，并确认遥测 `relay.throttle_events_total`/`relay.idle_timeouts_total` > 0。

结果写入 run summary，并上传 artifact（`summary.json`、`summary.md`、`perf-loadtest.json`、
`perf-memory.log`、`streams-metrics.json`、各容器日志，保留 90 天）。

**本地运行**（需要 docker + compose v2 + curl + python3 + openssl；perf 需要 go）：

```bash
bash scripts/e2e/relay-fullchain.sh --mode smoke
bash scripts/e2e/relay-fullchain.sh --mode failover
bash scripts/e2e/relay-fullchain.sh --mode perf --streams 1000 --duration 10s
bash scripts/e2e/relay-fullchain.sh --mode smoke --e2e      # 开启端到端内层加密 + 负向验证
bash scripts/e2e/relay-fullchain.sh --mode smoke --ha       # 开启双上游主备故障切换验证
bash scripts/e2e/relay-fullchain.sh --mode smoke --flow     # 开启带宽限速/流空闲超时验证
# 调试：--keep 保留栈与工作目录；已预先构建/加载 ghcr.io/tuxbuddy/*:latest 时可设 RELAY_SKIP_BUILD=1
```

脚本复用 `docker/compose.yaml` 与 `docker/compose.relay.yaml`（profile `relay`），
不会启动默认栈的 console/AI；演练栈使用独立 compose 项目名（默认 `relay-fullchain`，
CI 为 `relay-fullchain-ci`），并在有旧数据卷时默认拒绝以防误清真实数据。

> 压测实现要点：`manage-service/cmd/relayload` 每个 worker 建立一条长连接
> （对应一条 yamux stream）并持续发 keep-alive 请求；relay 节点 yamux
> `AcceptBacklog` 按 `limits.max_streams` 放大（默认 ≥2048），避免单会话突发
> 1k 并发流时触发 yamux 默认 256 backlog 的 RST。

## 8. 运行态指标与日志

`relay.telemetry.enabled` 默认 `false`：关闭时不建上报 goroutine/ticker、不触发 SDK 握手、不产生指标序列。开启后 agent 插件按 `push_interval` 周期经 SDK 指标通道上报以下指标：

| 指标 | 类型 | 标签 | 说明 |
| --- | --- | --- | --- |
| `relay.parent_connected` | gauge | - | 上游父隧道是否在线（1/0） |
| `relay.children` | gauge | - | 当前活跃子节点会话数 |
| `relay.streams_active` | gauge | - | 当前活跃代理 stream 数 |
| `relay.streams_total` | counter | - | 接收的代理 stream 总数 |
| `relay.open_total` | counter | `result` | 按结果分类的 OPEN 次数（9 类固定值：`ok` / `no_route` / `denied` / `unreachable` / `deadline` / `loop` / `busy` / `bad_request` / `e2e_failed`） |
| `relay.dial_failures_total` | counter | - | 上游链路拨号失败次数 |
| `relay.reconnects_total` | counter | - | 上游链路重连尝试次数 |
| `relay.failovers_total` | counter | - | 主备链路切换（故障接管/回切）累计次数（HA） |
| `relay.active_uplink_priority` | gauge | - | 当前 active 上游父链路 priority（0 最高；无 active 父链路或未开启 HA 为 -1） |
| `relay.throttle_events_total` | counter | - | 节点级带宽限速触发的读等待累计次数 |
| `relay.idle_timeouts_total` | counter | - | 因流空闲超时被关闭的代理 stream 累计数 |
| `relay.bytes_rx_total` | counter | - | 隧道 stream 读入字节数 |
| `relay.bytes_tx_total` | counter | - | 隧道 stream 写出字节数 |

- 中继管理页只轮询上表 7 个拓扑/OPEN 指标（不含字节数与 HA 切换指标），且仅当项目内至少一个节点 `telemetry.enabled=true` 时才发起请求；无节点或全部关闭时零请求；
- 节点开启指标但尚未收到样本时拓扑显示「未上报」，详情抽屉提示未上报原因（agent 未升级/尚未上报/延迟）；
- OPEN 拒绝日志按秒采样（最多 20 条/秒），`trace_id`/`origin`/`target`/`service` 截断到 128 字节，避免刷屏；完整指标字典见 `manage-agent` 的 `docs/metrics-help.csv`。

## 9. 错误码与排障

| 错误码 | 含义 | 常见原因与排查顺序 |
| --- | --- | --- |
| `no_route` | 当前节点找不到目标子前缀路由 | 1) 检查目标 `node_id` 与前缀层级是否一致；2) 查看拓扑是否「上游在线/子会话数 >0」；3) 中间节点是否在线、下游是否成功 dial 上游；4) 节点停用或插件未重启 |
| `denied` | 服务未暴露、来源不允许或方向非法 | 1) 端点 `expose` 是否声明了该 `service` 名；2) `allow_from` 是否匹配入口节点 `node_id`（不是客户端 IP）；3) 是否出现子节点反向向父节点 `OPEN`（协议只允许父→子）；4) 若后续启用 ACL（#82）检查规则 |
| `unreachable` | 下一跳断开或本地拨号失败 | 1) 看中间节点隧道日志与重连/拨号失败指标；2) D 的 `expose.addr` 本地服务是否监听；3) 防火墙/端口/监听地址是否可达；4) 中间节点刚重启时等待几秒重连 |
| `deadline` | OPEN 超时（`open_timeout_ms`） | 网络 RTT 高、下游建链/本地服务慢；适当增大 `open_timeout_ms`（同时关注入口/端点）；确认无丢包或中间节点过载 |
| `loop` | 跳数耗尽（`hop_limit`） | `node_id` 前缀嵌套过深或链路成环；链路 `peer_id` 必须是祖先/后代；把 `hop_limit` 调到大于实际跳数（上限 64） |
| `busy` | 并发 stream 超过 `max_streams` | 检查节点流量/长连接泄漏，提高 `max_streams`（上限 65535）或分流；同时看活跃流指标 |
| `bad_request` | 报文协议/参数非法 | 版本不匹配、缺 target/service 等；检查两端插件版本与配置；查看拒绝日志中的 message |
| `e2e_failed` | A↔D 内层 TLS 握手/协商失败 | 1) 检查两端 `e2e.enabled` 与对应条目 `e2e: true` 是否同时开启；2) 核对 `e2e.tls` 的 CA/证书/私钥与 `server_name` 是否匹配对端证书 SAN；3) 确认文件在 agent 主机存在且可读；4) 查看两端 `relay.open_total{result=e2e_failed}` 与拒绝日志 |
| 连接被拒/无响应（应用层看到 502/EOF） | 入口端口已监听但隧道未通 | 1) 入口节点是否启用并下发成功；2) 先看 `relay.open_total` 的 result 分布定位上述错误码；3) 按 A→B→C→D 顺序检查每跳日志 "relay tunnel established"；4) 确认 agent 已重启加载新 `relay.yaml` |

排障常用命令：

```bash
# agent / relay 日志
journalctl -u manage-agent -f
# 或 docker compose --profile observability logs -f manage-agent

# 本机监听（入口端口 + 隧道端口）
ss -lntp | grep -E '18090|9443'

# 入口验证（服务名对应 D 的 expose）
curl -v http://127.0.0.1:18090/

# 检查 agent 清单文件是否已更新
sed -n '1,80p' /opt/manage-agent/plugin-conf/relay.yaml
```

**下发失败常见原因**：

- `plugin config not found`：目标节点 `plugins_conf_dir` 下没有 `relay.yaml`（镜像/离线包未带种子，或 Helm 持久卷为空且未 seed）；
- `plugin_action` 权限拒绝/一直等待：agent 未开 `control_plane.enable_ops` 或 `allow_plugin_management`；
- `invalid plugin config`：控制面渲染内容与节点上插件校验冲突（如 TLS 三项不全、`node_id` 为空、limits 非正、duration 非法）；
- 下发成功后仍无流量：确认 agent 进程确实重启（`systemctl status manage-agent` / 容器重启计数），并检查 relay 日志启动行是否显示新的 `node_id`/`listen`。

## 10. 与设计提案 r30 / r32 实现的差异与已知边界

当前实现（r31/r32）是 **v1 单链路、逐跳 mTLS**，以下能力仍在路线图，不要按已有能力规划生产：

- **逐跳可见明文**：B/C 作为 yamux 端点在 OPEN 之后能看到业务明文；端到端加密（A↔D 内层 TLS/Noise）未实现，见 [manage-agent#103](https://github.com/tuxbuddy/manage-agent/issues/103)；
- **证书身份未绑定 node_id**：仅校验同一 CA 证书链，未校验证书 CN/SAN 与 `Hello.node_id` 一致；自动签发/轮换/CRL 未实现，见 [manage-service#81](https://github.com/tuxbuddy/manage-service/issues/81)；
- **ACL 只有端点 `expose.allow_from`**：入口/中继不做项目级 ACL 裁决，OPEN 审计查询未实现（只有控制面写操作审计 + 拒绝日志/指标），见 [manage-service#82](https://github.com/tuxbuddy/manage-service/issues/82)；
- **manage-service 内置 ingress 未实现**：入口只能由某台 agent 的 relay 插件执行，service 自身不能作为入口节点，见 [manage-service#83](https://github.com/tuxbuddy/manage-service/issues/83)；
- **单上游无 HA**：每个节点每个 `peer_id` 只允许一条链路，无主备切换/多入口自动 failover，见 [manage-agent#104](https://github.com/tuxbuddy/manage-agent/issues/104)；
- **无带宽配额/流空闲超时**：只有 `max_streams` / `hop_limit` / `open_timeout_ms`，QUIC/UDP 未支持，见 [manage-agent#105](https://github.com/tuxbuddy/manage-agent/issues/105)；
- **控制台删除配置不等于停插件**：只删控制面记录，节点上插件需停用并重新下发后才会停止；
- **修改配置会清空最近下发记录**：页面显示待下发，需重新下发；YAML 预览没有最近成功任务时会显示「暂无成功下发记录」。

## 11. 参考

- 插件 README（线协议/错误码/遥测）：[manage-agent/plugins/relay/README.md](https://github.com/tuxbuddy/manage-agent/blob/main/plugins/relay/README.md)
- 独立运行示例配置：[manage-agent/plugins/relay/app.conf.yml](https://github.com/tuxbuddy/manage-agent/blob/main/plugins/relay/app.conf.yml)
- agent 插件清单种子：[manage-agent/plugins/relay/relay.yaml](https://github.com/tuxbuddy/manage-agent/blob/main/plugins/relay/relay.yaml)
- Docker 部署：[deploy-docker.md](deploy-docker.md)
- Kubernetes / Helm 部署：[deploy-k8s.md](deploy-k8s.md)
- 架构与端口：[architecture.md](architecture.md)
- 相关 issue：配置面/页面 [#15](https://github.com/tuxbuddy/manage-frontend/issues/15)、运行态自观测 [#102](https://github.com/tuxbuddy/manage-agent/issues/102)、端到端内层加密 [#103](https://github.com/tuxbuddy/manage-agent/issues/103)、全链路 e2e/压测 [#20](https://github.com/tuxbuddy/deploy/issues/20)、文档 [#19](https://github.com/tuxbuddy/deploy/issues/19)
