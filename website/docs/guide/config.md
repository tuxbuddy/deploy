# 配置参考

配置优先级：**环境变量 > YAML 文件（`CONFIG_PATH` 指向，默认 `configs/config.yaml`）> 内置默认值**。环境变量名为 YAML 键的大写扁平形式（如 `repository.publish_root` → `REPOSITORY_PUBLISH_ROOT`）。

## manage-service

### 服务与数据库

| 环境变量 | 默认 | 说明 |
| --- | --- | --- |
| `SERVER_HOST` / `SERVER_PORT` | 0.0.0.0 / 18080 | 监听地址 |
| `SERVER_MODE` | debug | `release` 启用安全硬校验（见下） |
| `CONFIG_PATH` | — | YAML 配置路径 |
| `DB_DRIVER` | sqlite | `sqlite` / `mysql` |
| `DB_NAME` | ./data/app.db | SQLite 文件路径；MySQL 库名 |
| `DB_HOST` / `DB_PORT` / `DB_USER` / `DB_PASSWORD` / `DB_SSL_MODE` | — | MySQL 连接 |
| `LOG_LEVEL` | info | |

### 安全（release 模式强制）

| 环境变量 | 说明 |
| --- | --- |
| `AUTH_JWT_SECRET` | JWT 签名密钥；release 下禁止为空/开发默认值 |
| `ADMIN_INITIAL_PASSWORD` | 首次启动 admin 密码；release 下禁止 admin123 |
| `AGENT_REGISTER_TOKEN` | Agent 共享注册令牌；release 下禁止为空（可用一次性注册令牌替代） |
| `AUTH_TOKEN_TTL_HOURS`（yaml `auth.token_ttl_hours`） | JWT TTL，默认 24 |

### Agent 相关监听器

| 环境变量 | 说明 |
| --- | --- |
| `AGENT_HTTP_LISTEN_ADDR` | 独立 Agent HTTP 入口（如 :18081）；不设则复用主端口 |
| `AGENT_TLS_CERT_FILE` / `AGENT_TLS_KEY_FILE` | 该监听器服务端证书；release 下开监听必须配 |
| `AGENT_CLIENT_CA_FILE` / `AGENT_REQUIRE_CLIENT_CERT` | 校验 Agent 客户端证书（CN 必须等于路径中 agent_id） |
| `AGENT_MTLS_CA_FILE` / `AGENT_MTLS_KEY_FILE` | 服务端 CA：注册响应给 Agent 签发客户端证书 |
| `AGENT_TCP_LISTEN_ADDR`（yaml `agent_tcp.listen_addr`） | 旧 TCP 帧网关；留空关闭 |
| `AGENT_OFFLINE_THRESHOLD_SEC` | 心跳超时判离线，默认 180s |

### 仓库 / 物料 / 指标 / 其他

| 环境变量 | 默认 | 说明 |
| --- | --- | --- |
| `REPOSITORY_PUBLISH_ROOT` | ./data/publish | 发布树根 |
| `REPOSITORY_REVISION_KEEP` | 10 | 版本保留数；0 = 不 GC |
| `REPOSITORY_PUBLIC_BASE_URL` | 请求 Host | 生成 yum/apt 源 URL 前缀 |
| `ARTIFACT_ROOT` | ./data/artifacts | 物料 CAS 根 |
| `CLICKHOUSE_URL` | 空=写关系库 | 指标库；自动建 MergeTree 表 |
| `AUDIT_READ_ENABLED` | false | 额外记录 GET 读审计 |
| `AI_ATTACHMENT_DIR` | ./data/ai-attachments | 附件目录（24h TTL 自动清理） |
| `LEGACY_TRPC_LISTEN_ADDR` | 空=关闭 | 旧 tRPC 二进制协议监听 |
| `LEGACY_TRPC_TLS_CERT_FILE` / `_KEY_FILE` | — | 上述监听 TLS；另有客户端 CA / `LEGACY_TRPC_DEFAULT_TOKEN` |
| yaml `ai.base_url/api_key/model` | — | 原生 AI（OpenAI 兼容 SSE） |

完整 YAML 见本仓库 `configs/manage-service.yaml`。

## manage-frontend

纯静态资源，无服务端配置。Nginx 需反代 `/api`（含 `/api/v1/ai/` 关闭缓冲）与 `/repo` 到 manage-service，并把 `/api/v2/ai/` 反代到 ai-service:18000（SSE，同样关闭缓冲/缓存）；见 `nginx/manage-console.conf`。

## manage-agent（config.yaml）

常用段（完整示例见 manage-agent 仓库 `config.yaml.example`）：

```yaml
data_dir: /opt/manage-agent/data
plugins_conf_dir: /opt/manage-agent/plugin-conf
heartbeat_interval_sec: 60
cgroup:            # 资源限制（v1 自动发现挂载控制器；v2 join 后启用控制器）
  enabled: false
  cpu_percent: 50
  memory_mb: 256
control_plane:     # HTTP 模式（推荐），字段见 docs/agent-install.md
  enabled: true
  base_url: https://manage.example.com:18080
  register_token: ""
gateway_addrs:     # 旧 TCP 模式（与 control_plane 二选一）
  - "manage.example.com:8989"
taskrunner:
  workdir_ttl_sec: 86400
```

## environment-file 用法

systemd 部署：`/etc/manage-service/manage-service.env`（0600，root 属主），单元内 `EnvironmentFile=-` 已配置；Compose 部署：`.env`。
