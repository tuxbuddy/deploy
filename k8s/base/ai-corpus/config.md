# 配置参考

配置优先级：**环境变量 > YAML 文件（`CONFIG_PATH` 指向，默认 `etc/config.yaml`）> 内置默认值**。环境变量名为 YAML 键的大写扁平形式（如 `repository.publish_root` → `REPOSITORY_PUBLISH_ROOT`）。

## manage-service

### 服务与数据库

| 环境变量 | 默认 | 说明 |
| --- | --- | --- |
| `SERVER_HOST` / `SERVER_PORT` | 0.0.0.0 / 18080 | 监听地址 |
| `SERVER_MODE` | debug | `release` 启用安全硬校验（见下） |
| `CONFIG_PATH` | — | YAML 配置路径 |
| `DB_DRIVER` | sqlite | `sqlite` / `mysql` / `postgres` |
| `DB_NAME` | ./data/app.db | SQLite 文件路径；MySQL 库名 |
| `DB_HOST` / `DB_PORT` / `DB_USER` / `DB_PASSWORD` / `DB_SSL_MODE` | — | 外置数据库连接，按驱动设置 |
| `LOG_LEVEL` | info | |

### 安全（release 模式强制）

| 环境变量 | 说明 |
| --- | --- |
| `AUTH_JWT_SECRET` | JWT 签名密钥；release 下禁止为空/开发默认值 |
| `ADMIN_INITIAL_PASSWORD` | 首次启动 admin 密码；release 下禁止 admin123 |
| `AGENT_REGISTER_TOKEN` | Agent 共享注册令牌；release 下禁止为空（可用一次性注册令牌替代） |
| `AUTH_TOKEN_TTL_HOURS`（yaml `auth.token_ttl_hours`） | JWT TTL，默认 24 |

### Cookie 会话与 OIDC 统一身份登录（zeus）

| 环境变量 | YAML 键 | 默认 | 说明 |
| --- | --- | --- | --- |
| `AUTH_COOKIE_ENABLED` | `auth.cookie.enabled` | false（示例配置 true） | Cookie 会话总开关；OIDC 要求为 true（关闭时 OIDC 自动停用并告警） |
| `AUTH_OIDC_ENABLED` | `auth.oidc.enabled` | false | 统一身份登录总开关 |
| `AUTH_OIDC_ISSUER_URL` | `auth.oidc.issuer_url` | — | zeus issuer（与 discovery `issuer` 逐字一致） |
| `AUTH_OIDC_CLIENT_ID` | `auth.oidc.client_id` | — | 客户端 ID（manage 为 `tuxbuddy-manage`） |
| `AUTH_OIDC_CLIENT_SECRET` | —（仅 env / Secret） | — | 客户端密钥；YAML 不接收，生产经 Secret 注入 |
| `AUTH_OIDC_REDIRECT_URL` | `auth.oidc.redirect_url` | 空 | 显式回调地址（最高优先）；留空时按 `PUBLIC_ORIGINS` 推导 |
| `AUTH_OIDC_PUBLIC_ORIGINS` | `auth.oidc.public_origins` | 空 | 允许的登录入口 origin 白名单（CSV），命中才推导 `<origin>/api/v1/auth/oidc/callback` |
| `AUTH_OIDC_SCOPES` | `auth.oidc.scopes` | `openid,profile,email` | 授权 scope |
| `AUTH_OIDC_EMAIL_CLAIM` | `auth.oidc.email_claim` | `email` | 邮箱/用户名 claim |
| `AUTH_OIDC_LINK_BY_EMAIL` | `auth.oidc.link_by_email` | false | 是否允许首次登录按 email 绑定已有普通账号（默认关闭） |
| `AUTH_OIDC_LOGIN_REDIRECT` | `auth.oidc.login_redirect` | `/manage/workbench` | 无 return_to 时的默认落地（hash 路由站内路径） |
| `AUTH_OIDC_POST_LOGOUT_REDIRECT` | `auth.oidc.post_logout_redirect` | 空 | 向 zeus 登记的登出中转地址（无 fragment）；留空由回调地址同源推导 |
| `AUTH_SESSION_TOUCH_INTERVAL_SEC` | — | 60 | 会话滑动续期最小写入间隔（秒）；窗口内请求不再每请求 UPDATE；`<0` = 每请求续期（旧行为） |
| `AUTH_SESSION_JWT_CACHE_TTL_SEC` | — | 300 | Cookie 会话内部透传 JWT 的复用窗口（秒）；0 = 每请求现签（旧行为）；吊销会话即失效 |

> 启用 OIDC 前：① `auth.cookie.enabled=true`，manage-frontend 以 `VITE_AUTH_MODE=cookie` 构建；
> ② 在 Zeus 登记登录与登出回调并注入 `AUTH_OIDC_CLIENT_SECRET`。仅在可投递时登记后端登出通知。
> ③ 参见[20 环境的双应用示例](https://github.com/tuxbuddy/deploy/blob/main/docs/20-zeus-sso.md)和[登录与迁移手册](https://github.com/tuxbuddy/TuxBuddy/blob/main/docs/specs/2026-12-18-zeus-oidc-rollout-runbook.md)。

### Manage 与 Ark 联动

| Manage 侧变量 | 用途 |
| --- | --- |
| `ARK_CONTEXT_URL`、`ARK_CONTEXT_SOURCE`、`ARK_CONTEXT_TOKEN` | 从 Ark 读取主机归属摘要，数据源标识与 Ark 端一致 |
| `ARK_ACCESS_TOKEN` | 供 Ark 在内网查询当前身份的部门及角色 |
| `ARK_LOGOUT_KEY`、`ARK_CONSOLE_ORIGIN` | 校验跨站退出请求，锁定 Ark 的公开 HTTPS 源 |

Ark 端的 `ARK_CONTEXT_PROJECTS` 用于限定可返回归属摘要的项目，用户实际权限由 Manage 的部门和角色决定。采集、归属查询、权限查询和退出使用独立凭据。密钥只配置在服务端。Ark 端的配套参数和验收步骤见[单点登录手册](https://github.com/tuxbuddy/deploy/blob/main/docs/20-zeus-sso.md)。

### Agent 相关监听器

| 环境变量 | 说明 |
| --- | --- |
| `AGENT_HTTP_LISTEN_ADDR` | 独立 Agent HTTP 入口（如 :18081）；不设则复用主端口 |
| `AGENT_TLS_CERT_FILE` / `AGENT_TLS_KEY_FILE` | 该监听器服务端证书；release 下开监听必须配 |
| `AGENT_CLIENT_CA_FILE` / `AGENT_REQUIRE_CLIENT_CERT` | 校验 Agent 客户端证书（CN 必须等于路径中 agent_id） |
| `AGENT_MTLS_CA_FILE` / `AGENT_MTLS_KEY_FILE` | 服务端 CA：注册响应给 Agent 签发客户端证书 |
| `AGENT_OFFLINE_THRESHOLD_SEC` | 心跳超时判离线，默认 180s |

### 仓库 / 物料 / 指标 / 其他

| 环境变量 | 默认 | 说明 |
| --- | --- | --- |
| `REPOSITORY_PUBLISH_ROOT` | ./data/publish | 发布树根 |
| `REPOSITORY_REVISION_KEEP` | 10 | 版本保留数；0 = 不 GC |
| `REPOSITORY_PUBLIC_BASE_URL` | 请求 Host | 生成 yum/apt 源 URL 前缀 |
| `ARTIFACT_ROOT` | ./data/artifacts | 物料 CAS 根 |
| `CLICKHOUSE_URL` | 空=写关系库 | 指标库；自动建 MergeTree 表（大规模/长保留可选，简易监控无需） |
| `METRIC_RETENTION_HOURS` | 720 | 关系库采样保留（小时）；0 = 不清理 |
| `METRIC_RAW_RETENTION_HOURS` | 48 | 轻量分层：原始样本保留窗口（小时）；更早数据读 5m/1h rollup 汇总；0 = 禁用分层全量保留 |
| `METRIC_ROLLUP_INTERVAL_SEC` | 60 | rollup 巡检周期（秒） |
| `AUDIT_READ_ENABLED` | false | 额外记录 GET 读审计 |
| `AI_ATTACHMENT_DIR` | ./data/ai-attachments | 附件目录（24h TTL 自动清理） |
| `AGENT_TOKEN_CACHE_TTL_SEC` | 0 = 关 | agent 接入令牌鉴权缓存（秒；建议 30–60）；吊销/禁用/轮换即失效 |
| `AGENT_HTTP_MAX_BODY_BYTES` | 0 = 跟随全局 | agent 监听器请求体上限（建议 32MiB）；非上传路由另有零读早拒守卫 |
| `STORAGE_PURGE_BATCH_ROWS` / `STORAGE_PURGE_BATCH_SLEEP_MS` | 5000 / 20 | 保留期清理分批参数（批行数 / 批间让出毫秒） |

## manage-frontend

发布版使用 `VITE_AUTH_MODE=cookie`。浏览器访问同源的 `/api` 和 `/repo`，Nginx 转发到 manage-service。代理配置以 `nginx/manage-console.conf` 为准。接入 Ark 时按[单点登录手册](https://github.com/tuxbuddy/deploy/blob/main/docs/20-zeus-sso.md)设置构建参数和站点地址。

### 控制台内 AI

`/api/v2/ai/` 经 manage-service 校验会话后转发给 AI 服务。Manage 从用户会话取得 JWT，AI 服务校验签名。控制台和反向代理不需要读取模型密钥。Nginx 和 Ingress 需关闭此路径的响应缓冲、缓存，以便 SSE 逐段输出。

| 配置 | 用途 |
| --- | --- |
| `AI_SERVICE_BASE_URL` | 配置在 manage-service 上，填可信的 AI 服务根地址。普通 Compose 默认 `http://ai-service:18000`，Edge 与 Helm 默认留空 |
| `AUTH_JWT_SECRET` | 内置的 Manage 和 AI 服务使用同一用户 JWT 签名密钥。独立安装的 AI 套件继续使用独立凭据 |
| `AI_LLM_BASE_URL`、`AI_LLM_API_KEY`、`AI_LLM_MODEL` | 普通 Compose 将其映射到 AI 容器的 `LLM_BASE_URL`、`LLM_API_KEY`、`LLM_MODEL`，分别指定兼容接口地址、密钥和模型 |

`/ai/` 是旧客户端的独立路径。普通 Compose 和 Kustomize 基线保留兼容转发。Edge 关闭该路径，Helm 默认关闭。

## manage-agent（config.yaml）

常用段（完整示例见 manage-agent 仓库 `etc/config.yaml.example`）：

```yaml
data_dir: /opt/manage-agent/data
plugins_conf_dir: /opt/manage-agent/plugin-conf
heartbeat_interval_sec: 60
cgroup:            # 资源限制（v1 自动发现挂载控制器；v2 join 后启用控制器）
  enabled: false
  cpu_percent: 50
  memory_mb: 256
control_plane:     # HTTP 模式，字段见 docs/agent-install.md
  enabled: true
  base_url: https://manage.example.com:18080
  register_token: ""
taskrunner:
  workdir_ttl_sec: 86400
```

## environment-file 用法

systemd 部署：`/etc/manage-service/manage-service.env`（0600，root 属主），单元内 `EnvironmentFile=-` 已配置；Compose 部署：`.env`。
