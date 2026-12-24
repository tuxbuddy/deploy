# 架构总览

```
                 ┌─────────────────────────────┐
   浏览器 ──────► │ manage-frontend (Nginx :80)  │──静态资源
                 │  /api → service  /repo → service
                 └──────────┬──────────────────┘
                            ▼
                 ┌─────────────────────────────┐
                 │ manage-service (:18080)      │
                 │  /api/v1 控制台 REST         │
                 │  /repo/* 公开镜像源          │
                 │  可选监听器（见端口表）        │
                 └───┬──────────┬──────────────┘
                     ▼          ▼
              SQLite/MySQL   ClickHouse（可选，指标）
                     ▲          ▲
        注册/心跳/任务 │          │ 指标上报
                 ┌─────────────────────────────┐
   受管节点 ────► │ manage-agent (manage-agent)     │
                 │  插件：sysinfo/os-monitor/…  │
                 └─────────────────────────────┘
                     │ 仓库分发（pull 模型）
                     ▼
                 repository-node 工作进程（可选，远程发布节点）
```

### 中继链路（可选，默认关）

A 无法直达 D 时，由各节点的 manage-agent relay 插件按层级前缀逐跳转发（详见 [中继部署与配置指南](relay.md)）：

```
 控制台「中继管理」── 保存节点配置 / 下发 plugin_action configure ──► manage-service
                                                                        │ 运维任务
                                                                        ▼
 客户端 ──► A 入口(/dc1) ──mTLS+yamux──► B 中继(/dc1/b) ──► C 中继(/dc1/b/c) ──► D 端点(/dc1/b/c/d) ──► 本地服务
            ingress :18090              按最长子前缀路由             按最长子前缀路由       expose 白名单
                     ▲                          ▲                          ▲                 ▲
                     └──── 默认反向建链：B dial A，C dial B，D dial C（每跳 TLS 1.3 双向认证）────┘
```

- 控制面只保存节点配置并渲染 `relay.yaml` 清单，经 `plugin_action configure` 写回目标 agent 的 `plugins_conf_dir` 并触发 agent 重启；
- relay 插件默认关闭（双层开关 `enable: false` / `relay.enabled: false`），关闭时零监听、零出站、零指标；
- 每个 agent 最多绑定一个中继节点，`node_id` 全局唯一且按层级前缀决定父子关系；
- 可选运行态自观测（`relay.telemetry.enabled=true`）上报 `relay.*` 指标，控制台拓扑/详情抽屉据此展示链路状态与 OPEN 结果分布。

## 组件

| 组件 | 仓库 | 说明 |
| --- | --- | --- |
| manage-service | tuxbuddy/manage-service | 控制面单二进制，管理部门、用户、主机、运维任务、指标、告警通知与审计。内置 RPM/DEB 私有仓库 |
| manage-agent | tuxbuddy/manage-agent | 受管节点 Agent（`/opt/manage-agent`、单元 `manage-agent.service`，存量节点用迁移脚本原地升级）。插件框架 + 指标采集 + 运维任务执行 + 仓库配置下发 |
| manage-plugins | tuxbuddy/manage-plugins | 插件仓（自 manage-agent 拆出，独立迭代）：插件 SDK / 协议契约 / 共享库（bpfevent、policy）+ 内置插件（os-monitor、sysinfo-collector、kernel-monitor、ebpf-sensor 等 10 个）；manage-agent 按 `PLUGINS_VERSION` 构建消费 |
| manage-frontend | tuxbuddy/manage-frontend | Vue 3 控制台，用户从 `/manage/*` 进入主机、监控、告警和运维页面 |
| Ark | tuxbuddy/ark | 同步主机和环境，维护业务归属与变更历史，按 Manage 授权查询和修改 |
| ai-service | tuxbuddy/ai-service | 提供可选的模型、会话和流式诊断接口 |
| repository-node | manage-service 仓库内 `cmd/repository-node` | 远程发布节点工作进程：向服务注册（一次性 enrollment token 换 node-token），轮询认领同步/发布/分发任务并回执；也可 `-listen` 起被动 HTTP 服务模式 |

## 端口

| 端口 | 组件 | 开关 | 说明 |
| --- | --- | --- | --- |
| 18080 | manage-service | 总是 | 控制台 REST API + 公开镜像源 `/repo/<id>/current\|revisions/...`（无 JWT） |
| 18000 | ai-service | 按需启用 | Manage 内网访问的诊断服务 |
| 80 | frontend (Nginx) | 开启控制台时 | 控制台静态资源，反代 `/api`、`/repo` |
| 自定（如 18081） | service agent HTTP 监听 | `AGENT_HTTP_LISTEN_ADDR` | 专用 Agent 直连入口，建议配 mTLS（`AGENT_TLS_*`） |
| 19090 | repository-node 被动模式 | `-listen` | 远程发布节点的 HTTP 服务（node-token 鉴权） |
| 自定（如 9443 / 18090） | manage-agent relay 插件 | 节点配置 `enabled: true` 并下发 | 逐跳中继隧道监听 / 入口本地端口转发（默认关） |
| 3306 / 8123 | MySQL / ClickHouse | profile | 可选依赖，默认不启用 |

## 认证模型

- 控制台发布版使用 HttpOnly Cookie。支持本地登录或 Zeus 统一登录。超管全局可见，部门角色为 `admin` 或 `member`。首次启动由 `ADMIN_INITIAL_PASSWORD` 创建 `admin`。
- 控制台内 AI 请求经过 `/api/v2/ai/`。Manage 验证当前会话，携带用户 JWT 转发到 `AI_SERVICE_BASE_URL`。配置方法见[控制台内 AI](config.md)。
- **Agent**：注册需共享令牌 `AGENT_REGISTER_TOKEN`（`X-Agent-Token` 头），或超管预签发的一次性注册令牌；注册成功后发放 **per-agent token**（仅返回一次），后续请求同头携带。mTLS 双向可选：`AGENT_TLS_*`（服务端证书）+ `AGENT_CLIENT_CA_FILE`（校验客户端证书 CN=agent_id）；服务端还可签发客户端证书给 Agent。
- **repository-node**：一次性 enrollment token 换 `node_id`/`node_token`，落盘 `<root>/repository-node-state.json`；所有回传请求带 node-token。
- **release 模式硬校验**：`SERVER_MODE=release` 时拒绝开发默认 JWT 密钥、`admin123`、空注册令牌、无 TLS 的 Agent 监听器。

## 数据流

1. Agent 注册 → 每 60s 心跳 → 拉取任务（命令、运维动作 `ops_tasks`：upgrade/config_push/config_fetch/restart/run_artifact/package_install/plugin_action）→ 回执（exit code、输出截断）。
2. 指标：Agent 从 `/proc` 采集 CPU/内存/磁盘/网络（或使用 os-monitor 插件）→ 服务端写关系库或 ClickHouse → 控制台查询/聚合。
3. 软件仓库：上游同步（RPM repomd/primary、DEB Release/Packages，gzip/xz/zstd）→ sha256 校验落盘 → 发布（生成 repodata/Dists 元数据 + Go 原生 OpenPGP 签名）→ 原子切换 `current`，历史进 `revisions/<key>/`，按 `revision_keep` GC → Agent 侧生成 yum/apt 源配置（`repo_gpgcheck=1` / `signed-by`）。
4. 远程发布：控制面入队 `repository_node_tasks` → 节点认领（10 分钟租约，超时重排）→ 拉取文件清单（sha256 校验）→ commit 回执应用结果。
5. 中继：控制台保存节点配置并「下发」→ 控制面创建 `plugin_action configure` 运维任务（载荷为渲染后的 `relay.yaml`）→ 目标 agent 合并写回 `plugins_conf_dir/relay.yaml` 后退出重启 → relay 插件按 `listen`/`links` 建立 mTLS+yamux 隧道，按 `node_id` 前缀逐跳转发；入口监听本地端口，端点按 `expose` 白名单拨本地服务。可选 `telemetry` 上报运行态指标供控制台展示。

## 与 Ark、Zeus 和诊断服务的关系

Manage 可独立运行。TuxBuddy 在 `tuxbuddy/ark` 独立维护轻量 CMDB，按需部署。使用统一登录时由 Zeus 验证用户，各应用建立自己的会话。Manage 继续按项目成员和角色控制主机、告警与任务权限。Agent 仍使用节点凭据。

| 用户要查的内容 | 当前入口与维护方式 |
| --- | --- |
| 主机在哪个部门、哪个环境 | 「主机与资产 → 主机」。部门取 `project_id`，环境取 `cluster_id`，同名文本字段仅供展示 |
| 主机的固资、序列号、主备维护人 | 在主机详情「资产信息」中维护，保留原编辑入口 |
| 哪些应用与主机关联、业务由谁负责、关系何时改变 | 在独立的 Ark 台账中确认和追溯。主机维护人与应用负责人可以不同 |
| 主机当前状态和故障原因 | 在 Manage 告警中心查看通知、确认或关闭告警，结合主机监控核实原因。启用 AI 时由 ai-service 编排诊断，运维任务仍经 manage-service 执行和审计 |

### 在主机和告警查看业务归属

在「主机与资产 → 业务归属」按当前页查看应用、主机负责人、应用负责人和最后成功同步时间。切换到主机列表会沿用原来的筛选条件。缺少业务信息、未完成同步和访问受限分别展示。只有已关联且缺少应用、主机负责人或某个应用负责人的主机计入本页待确认。多项缺失的主机只计一次。

1. 选择部门，打开「主机」列表，点击「业务归属 · Ark」列中的状态。已保存列配置的用户可从「列配置」勾选该列。每页一次批量查询，最多 100 台。
2. 在主机详情查看环境、主机与环境负责人、关联应用和最近三条可见变更。告警详情显示当前归属，历史告警需结合触发时间核对。已关联表示身份匹配，应用和负责人仍可能待确认。
3. 部门管理员在 Ark 当前部门创建应用或负责人，再建立主机到应用、应用到负责人或主机、环境到负责人的关系。在 Manage 点击「刷新」复核。清单中的维护人和自由文本不会自动变成业务负责人。
4. 选择「带入 AI 诊断」可附加上下文，发送前可以移除。提问时重新查当前权限，只带主机引用、环境、应用名、可见变更和同步时间，告警入口还带告警编号。点击按钮不会自动发送消息。主动切换部门会清除上一个部门的主机、告警和当前会话引用。

### 可选部署

2026-12-22 在 20 环境以 manage-service `1cb3342`、manage-frontend `a5b328c` 和 Ark `cec2049` 验证了[单点登录、部门角色和统一退出](20-zeus-sso.md)。使用对应版本或后续兼容镜像。

- Ark 使用独立的 `read` 服务账号读取项目、环境和主机，默认每 5 分钟同步一次。按 Ark 的 `docs/kubernetes.md` 核对来源绑定、`ARK_MANAGE_SOURCE` 和摘要白名单 `ARK_CONTEXT_PROJECTS`。
- 启用 `ARK_AUTHORIZATION=manage` 后，Ark 每次请求使用 `ARK_ACCESS_TOKEN` 向 Manage 查询已绑定的 Zeus 身份、部门角色与当前资源键。成员只读，部门管理员维护本部门资产，超级管理员可管理全库。独立模式的准入用户仍可维护全库，应限制 Zeus 客户端。
- 跨应用统一退出走标准 Back-Channel Logout：两端登记 `backchannel_logout_uris`，Zeus 向内网投递时需开启 `sso.oidc.backchannel_allow_private`；授权、归属查询和采集分别使用独立凭据。
- 在 manage-service 配置 `ARK_CONTEXT_URL`（Ark 服务根地址）、`ARK_CONTEXT_SOURCE`（与 Ark 来源相同）和 `ARK_CONTEXT_TOKEN`（与 Ark 同一专用随机令牌，至少 32 字节）。只在受保护的服务网络或 HTTPS 上传输。保密配置在部署时注入，浏览器、Agent 和 AI 服务均无需持有凭据。
- Compose 在后端环境中读取这些变量，参见 `docker/.env.example`。Helm 可分别启用归属摘要、部门授权和退出。下例从同命名空间已有 Secret 引用密钥，同时需要启用 Zeus 和 Cookie 登录。

```yaml
service:
  ark:
    url: http://ark.ark.svc.cluster.local
    source: primary
    existingSecret: ark-context
    tokenKey: token
    accessSecret: ark-access-v1
```

manage-service 先验证用户的部门和主机权限，再用库中的主机 UUID 发起一次查询。超过 1 秒降级，连续两个同步周期缺少新快照时标为过期。监控、原有资产表单和运维任务独立可用。清空 URL 后重启 manage-service 可停止反向查询。部署与验证约定见组织仓 `TuxBuddy/docs/RFCs/RFC-0002-manage-ark.md`。

## 磁盘布局（service 数据卷 /data）

```
/data/app.db              SQLite（DB_DRIVER=sqlite 时）
/data/artifacts/          物料 CAS（sha256 内容寻址）
/data/publish/repos/<id>/packages/   包载荷
/data/publish/repos/<id>/meta/       原始元数据
/data/publish/repos/<id>/current/    当前发布（原子切换）
/data/publish/repos/<id>/revisions/<key>/  历史版本（硬链接复用）
/data/publish/repos/<id>/keys/       GPG 公钥
/data/ai-attachments/   AI 附件（24h TTL 清理）
```
