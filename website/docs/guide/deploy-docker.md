# Docker Compose 部署

> Kubernetes 部署见 [deploy-k8s.md](deploy-k8s.md)（Helm，组件开关与本文的 compose profile 一一对应）；
> 弱网 / 间歇连接 / 资源受限的 **Edge 模式**见 [deploy-edge.md](deploy-edge.md)（compose overlay：`docker/compose.edge.yaml`）。

## 前置要求

- Docker 24+、Buildx 与支持 `additional_contexts` 和 `depends_on.required` 的 Compose 插件
- 从源码构建时，以下五个仓库放在同一父目录，前端使用 Node.js 22.24 和 npm。已经拉取全部镜像时只需检出 `deploy`，跳过构建命令

## 1. 准备

```bash
git clone https://github.com/tuxbuddy/deploy.git
git clone https://github.com/tuxbuddy/manage-service.git
git clone https://github.com/tuxbuddy/manage-frontend.git
git clone https://github.com/tuxbuddy/manage-agent.git
git clone https://github.com/tuxbuddy/ai-service.git

cd deploy
cp docker/.env.example docker/.env
```

至少填写三个必填项：

```bash
openssl rand -hex 32   # 结果填入 AUTH_JWT_SECRET
# ADMIN_INITIAL_PASSWORD、AGENT_REGISTER_TOKEN 自行设定
```

## 2. 构建并启动

```bash
./scripts/build-images.sh        # 按锁文件编译前端，构建控制面、控制台和主机 Agent
cd docker
docker compose build ai-service    # 已有可用镜像时可以跳过
docker compose up -d
docker compose ps
curl -s http://127.0.0.1:18080/health
```

控制台镜像使用 `Dockerfile.frontend`，预压缩带哈希的 JS、CSS 和 SVG。单独执行 `docker compose build manage-frontend` 前，在 `manage-frontend` 仓库执行 `npm ci && npm run build`。构建只读取生成的 `dist` 目录。接入 Ark 时，先按[单点登录手册](20-zeus-sso.md)配置 `VITE_ARK_CONSOLE_ORIGIN`。

`./scripts/build-images.sh --push --multi-arch` 将控制面、控制台和主机 Agent 的 amd64 与 arm64 镜像推送到指定仓库。AI 服务单独构建。

普通 Compose 内置 `ai-service`。控制台通过 Manage 校验 Cookie 会话，`AI_SERVICE_BASE_URL` 默认指向 `http://ai-service:18000`。模型上游配置和流式转发见[配置说明](config.md)。没有模型时仍可管理主机。弱网场景可用 [Edge 预设](deploy-edge.md)只启用控制台和控制面。

浏览器打开 `http://<主机>/` → 自动跳转 `/#/manage/workbench`，用 `admin` / `ADMIN_INITIAL_PASSWORD` 登录。**首次登录后请立即改密**（右上角 → 改密）。

## 3. 可选组件

```bash
# MySQL 替代 SQLite
vim .env    # 打开 DB_* 注释并设置 MYSQL_ROOT_PASSWORD
docker compose --profile mysql up -d

# ClickHouse 指标库
vim .env    # CLICKHOUSE_URL=http://clickhouse:8123
docker compose --profile clickhouse up -d

# Prometheus + Grafana 监控栈（overlay，见第 9 节 / monitoring.md）
docker compose -f compose.yaml -f compose.monitoring.yaml --profile monitoring up -d
```

## 4. 远程发布节点（repository-node）

单机部署不需要；需要把某个软件仓库发布到远端机器时使用：

```bash
# 管理节点：构造一次静态构建
cd ../../manage-service && make build-repository-node   # 产物 bin/repository-node

# 控制台或 API：为项目创建 enrollment，得到一次性 token
# 远端节点：
sudo ./repository-node -service-url https://manage.example.com:18080 \
    -enroll-token <一次性token> -root /srv/repository-node
# token 交换成功后凭据持久化到 <root>/repository-node-state.json，重启自动复用
```

详见 [architecture.md](architecture.md) 数据流一节与 manage-service `deploy/compose.yaml`（service + 被动模式 node 的最小组合）。

## 5. Agent 接入

见 [agent-install.md](agent-install.md)。内网直连时 Agent 的 `control_plane.base_url` 填 `http://<主机>:18080`；走 Nginx 80 端口亦可（同源反代 `/api`）。

## 6. 升级

```bash
# 从 deploy/docker 进入五个仓库所在的父目录
cd ../..
for repo in deploy manage-service manage-frontend manage-agent ai-service; do
  git -C "$repo" pull --ff-only || exit 1
done
cd deploy
./scripts/build-images.sh
cd docker
docker compose build ai-service
docker compose up -d          # 滚动重建；数据库 schema 启动时自动迁移
```

## 7. 备份与恢复

以下命令在 `deploy` 仓库根目录执行。备份、手工归档与恢复是独立操作。恢复会覆盖目标数据，仅在确认目标和备份后执行。

```bash
# 一键备份（manage-data 卷整体 + mysql profile 运行中时追加 mysqldump）
./scripts/backup.sh              # 产物在 <仓库根>/backups/

# 或手工备份（SQLite + 发布树 + 物料）；compose 项目名固定为 manage（docker/compose.yaml 的 name: 字段）
docker run --rm -v manage_manage-data:/data -v "$PWD":/backup alpine \
    tar czf /backup/manage-data-$(date +%F).tgz -C /data .
# 手工备份也要写后校验：损坏/混入杂讯时删掉重来，别交付坏件（issue #13）
tar -tzf manage-data-$(date +%F).tgz >/dev/null \
    || { rm -f manage-data-$(date +%F).tgz; echo "备份校验失败，已删除半成品" >&2; }

# 一键恢复：停服务 → 还原卷 → （有 mysql dump 时）重建库导入 → 拉起并等 /health
# 非交互环境（CI / 脚本）必须带 --yes；交互执行会先确认
./scripts/restore.sh backups/                # 缺省取目录里最新的 manage-data-*.tgz
./scripts/restore.sh backups/ <时间戳> --yes
```

恢复步骤以 [scripts/restore.sh](https://github.com/tuxbuddy/deploy/blob/main/scripts/restore.sh) 为单一真相源，本文档不再复制手工步骤（避免文档与脚本漂移）；备份 → 破坏 → 恢复 → 存活校验的完整链路由 `scripts/ci/fullchain-e2e.sh` 在 CI 持续验证。

已知取舍：

- **备份产物自带写后校验**：backup.sh 先写 `.partial` 临时名，`tar -tzf`（dump 用 `gzip -t`）通过才改名为最终产物并写 `.sha256` 旁车，失败删半成品非零退出；restore.sh 在停服务/清卷**之前**核对旁车与结构，坏备份不会先毁掉现有数据（issue #13）。
- **ClickHouse 指标不在备份内**：指标可由 agent 重新上报重建，恢复后指标为空，重建时长 ≈ 各 agent 的常规上报周期（分钟级）；确需即时补齐按 `clickhouse-backup` 流程另行处理，不在脚本范围内。
- **MySQL 只备份 `manage` 库**（mysqldump 单库）；恢复时 restore.sh 先重建库再导入 dump，mysql 容器未运行时跳过并保留 dump 待手工处理。
- 全链路（含升级）E2E 覆盖范围见 `scripts/ci/fullchain-e2e.sh` 头注释；Kubernetes 部署的备份恢复见 [deploy-k8s.md](deploy-k8s.md) 第 7 节。

## 8. eBPF 观测档（--profile observability）

单机 compose 默认**不部署 agent、不授予任何特权**。需要内核级观测（CPU 调度延迟、块 IO 延迟、TCP 重传/RTT、OOM 与进程异常退出）时，用 observability 档显式拉起 manage-agent：

```bash
# 1) agent 配置（register_token 与 .env 的 AGENT_REGISTER_TOKEN 保持一致）
cp agent-config.example.yaml agent-config.yaml && vim agent-config.yaml

# 2) ebpf-sensor 插件二进制（#78 起镜像已内置；如需自定义版本可用 build.sh 产出后由 compose 挂载覆盖）
cd ../../manage-agent/plugins/ebpf-sensor && bash build.sh && cd -

# 3) 拉起（默认 compose 完全不受影响）
docker compose --profile observability up -d
```

档位声明的是**容器启动期**的能力与挂载（后加不了，所以显式列在 compose）：

| 注入项 | 值 | 用途 |
| --- | --- | --- |
| `cap_add` | `CAP_BPF` + `CAP_PERFMON` | 内核 ≥5.8 的 BPF 系统调用与采样权限 |
| `pid: host` | — | `/proc` 呈现宿主机进程，BPF 事件里的 host pid 才能对上 |
| 挂载 | `/sys`（只读） | BTF（`/sys/kernel/btf`）、tracefs、cgroup |

内核 <5.8 没有 `CAP_BPF` 语义：编辑 compose 取消 `CAP_SYS_ADMIN` 一行的注释（旧内核 eBPF 需要）。

### 探针默认关闭与内核兼容范围

- 插件配置随 `../../manage-agent/bin/plugin-conf/ebpf_sensor.yml` 挂进容器，**默认 `enable: false`**——即档位只给「能力面」，真正加载 BPF 程序要把该文件的 `enable` 改为 `true`（重启容器生效）。
- **中继插件（r31/r32）**：`manage-agent` 镜像已内置 relay 插件与默认清单（`enable: false`）。控制台「系统管理 → 中继管理」保存节点配置并「下发」会创建 `plugin_action configure` 运维任务（把配置合并写回 `plugins_conf_dir/relay.yaml` 并重启 agent 生效）——compose 的 `../../manage-agent/bin/plugin-conf` 挂载因此为**可写**（宿主目录需先按 [中继指南](relay.md) 第 6.1 节构建/复制出含 `relay.yaml` 的种子清单；否则下发报 `plugin config not found`）。在 `docker/agent-config.yaml` 中开启 `control_plane.enable_ops: true` 与 `control_plane.allow_plugin_management: true`（默认均关，高危开关按需显式开）并重启 agent 后生效。概念、证书准备、四节点示例与排障见 [中继部署与配置指南](relay.md)。
- 先在节点上验证能力矩阵（无需开档）：`docker compose --profile observability run --rm manage-agent ebpf_sensor -doctor`，输出结构化 JSON（能力探测 + 每探针 `enabled/quality/transport/reason` 决策）。

| 探针 | 内核要求 | BTF | 缺失/不支持时的行为 |
| --- | --- | --- | --- |
| sched（CPU 调度延迟） | ≥4.19 | 不需要 | tracepoint 缺失的子功能自动降级 |
| blockio（块 IO 延迟） | ≥4.19（4.19–6.6 布局一致） | 不需要 | 慢 IO 阈值可配；异常计数可观测 |
| tcp（重传/RTT/建连） | ≥5.5 | **需要** | doctor 判定 `unsupported` 并给原因，不影响其他探针 |
| oom（OOM/异常退出） | mark_victim ≥4.19；退出事件 ≥5.5 | 退出事件需要 | 无 BTF 时退出事件降级为仅计数（结构化标注） |
| 事件通道 ringbuf | ≥5.8 | — | <5.8 自动回退 `perf_buffer` |

- 降级永远显式可见且不影响 agent 心跳/资产上报；内核矩阵（Debian 11/5.10 降级档 + Ubuntu 24.04/6.8 全量档 + Ubuntu 24.04/6.8 arm64 跨架构档 #11，档位定义见 [kernel-matrix-tiers.yaml](https://github.com/tuxbuddy/deploy/blob/main/scripts/ci/kernel-matrix-tiers.yaml)）的加载/降级/卸载证据由 `scripts/ci/ebpf-kernel-matrix.sh` 在 CI nightly/manual 持续产出。
- 离线包可携带预编译探针（目标节点零编译依赖）：`./scripts/build-offline-bundle.sh --ebpf-sensor <build.sh 产物目录>`，见 [release.md](release.md)。

## 9. 监控栈（--profile monitoring）

给两侧指标面（service `:18080/metrics`、agent `:19714/metrics`）配 Prometheus +
Grafana 抓取与看板（overlay `docker/compose.monitoring.yaml`，默认不启用）：

```bash
cd docker
vim .env                       # 设置 GRAFANA_ADMIN_PASSWORD（缺省 admin 仅限本机）
docker compose -f compose.yaml -f compose.monitoring.yaml --profile monitoring up -d
# Grafana http://127.0.0.1:3000/（看板已 provisioning 导入）；Prometheus :9090
```

抓取拓扑（服务 DNS 直抓，不经 Nginx）、agent file_sd 目标、**agent 跨机抓取的
loopback 放开 + 限源前置**（manage-agent#51 D2-A）与告警规则入口见
[monitoring.md](monitoring.md)（含 Helm / 自备栈两种替代形态与看板来源）。

## 10. 统一身份登录（zeus OIDC，可选）

默认关闭。启用前，在 Zeus 登记下方的登录和退出回调地址。对外使用 HTTPS，反向代理需传递正确的 `X-Forwarded-Proto`。确保 `configs/manage-service.yaml` 中 `auth.cookie.enabled=true`。只有 Zeus 可安全投递时才登记后端通知 `/api/v1/auth/oidc/backchannel-logout`。

```bash
# docker/.env
AUTH_OIDC_ENABLED=true
AUTH_OIDC_ISSUER_URL=https://sso.example.com
AUTH_OIDC_CLIENT_ID=tuxbuddy-manage
AUTH_OIDC_PUBLIC_ORIGINS=https://manage.example.com
AUTH_OIDC_CLIENT_SECRET=<zeus 登记的 32-256 字节随机密钥>
AUTH_OIDC_REDIRECT_URL=https://manage.example.com/api/v1/auth/oidc/callback
AUTH_OIDC_POST_LOGOUT_REDIRECT=https://manage.example.com/api/v1/auth/oidc/logout/callback
```

`docker compose up -d` 后访问 `/api/v1/auth/oidc/status` 应返回 `{"enabled":true}`；登录页出现「统一身份登录（SSO）」。双应用授权与退出验收见 [Manage 与 Ark 单点登录](20-zeus-sso.md)。

## 常见问题

- **80 端口被占**：`.env` 改 `CONSOLE_PORT=8080`。
- **`AGENT_REGISTER_TOKEN` 泄露**：控制台用户管理页可换发一次性注册令牌并关闭共享令牌（`AGENT_REGISTER_TOKEN` 置空 + release 模式会拒绝启动，需先关闭共享令牌校验策略，见 [config.md](config.md)）。
- **上传 413**：Nginx `client_max_body_size` 已按 2 GiB 物料上限配置；如经外部 LB 需同步调整。
