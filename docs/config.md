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
> ③ 参见[20 环境的双应用示例](20-zeus-sso.md)和[登录与迁移手册](https://github.com/tuxbuddy/TuxBuddy/blob/main/docs/specs/2026-12-18-zeus-oidc-rollout-runbook.md)。

### Manage 与 Ark 联动

| Manage 侧变量 | 用途 |
| --- | --- |
| `ARK_CONTEXT_URL`、`ARK_CONTEXT_SOURCE`、`ARK_CONTEXT_TOKEN` | 从 Ark 读取主机归属摘要，数据源标识与 Ark 端一致 |
| `ARK_ACCESS_TOKEN` | 供 Ark 在内网查询当前身份的部门及角色 |

Ark 端的 `ARK_CONTEXT_PROJECTS` 用于限定可返回归属摘要的项目，用户实际权限由 Manage 的部门和角色决定。采集、归属查询、权限查询和退出使用独立凭据。密钥只配置在服务端。Ark 端的配套参数和验收步骤见[单点登录手册](20-zeus-sso.md)。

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

### 远程终端

详见用户指南「远程终端」页；治理缺省：空闲 30 分钟自动关闭、记录保留 7 天、
仅会话属主可读写。

| 环境变量 | 默认 | 说明 |
| --- | --- | --- |
| `TERMINAL_LONG_POLL_ENABLED` | false | `terminal-work` 与浏览器 output 接受 `wait_ms` 长轮询（≤25s） |
| `TERMINAL_IDLE_TIMEOUT_MIN` | 30 | 空闲自动关闭窗口（以浏览器轮询新鲜度为准） |
| `TERMINAL_RETENTION_DAYS` | 7 | 输入/输出/会话记录保留天数 |
| `TERMINAL_LEGACY_AUTHZ` | false | `true` 恢复「项目成员均可读写会话」的旧口径（缺省仅属主/超管） |

### 主机文件管理（只读）

详见用户指南「文件管理」页；面板只提供 `list` / `stat` / `read` / `download`，没有写入口。
节点默认关闭（agent 侧 `control_plane.enable_file_manager: false`），心跳上报
`file_manager_enabled=true` 后服务端才放行；旧 agent 或未开启的节点一律不支持。
路径解析、符号链接重落地与内置拒绝清单（`/proc` `/sys` `/dev` `/var/lib/kubelet`
`/var/lib/docker` `/var/lib/containerd`）在 manage-agent 侧执行。

| 环境变量 | 默认 | 说明 |
| --- | --- | --- |
| `FILE_PENDING_TTL_MIN` | 2 | 未完成文件请求过期时间（分钟），过期置 expired |
| `FILE_RESULT_RETENTION_MIN` | 30 | 终态请求与下载分块保留时间（分钟） |
| `FILE_DOWNLOAD_MAX_BYTES` | 67108864 | 单次下载大小上限（默认 64 MiB，硬上限 512 MiB） |

### 告警中心

详见用户指南「告警中心」页；行为开关全部缺省关。

| 环境变量 | 默认 | 说明 |
| --- | --- | --- |
| `ALERT_EVAL_INTERVAL_SEC` | 60 | 评估周期（10–3600） |
| `ALERT_AUTODIAG_ENABLED` | false | 命中后自动下发限时诊断的全局门控 |
| `ALERT_METRIC_RULE_SUSTAINED` | false | 指标规则「持续成立」语义（above=窗口内全部样本超阈） |
| `ALERT_AUTO_RESOLVE` | false | 规则型告警连续 2 轮未命中自动恢复 + 恢复通知 |
| `ALERT_NOTIFY_ASYNC` / `_WORKERS` / `_RETRY` / `_RATE_PER_MIN` / `_AGGREGATE` | false / 2 / false / 0 / false | 通知异步化 / worker 数 / 失败重试 / 每渠道分钟限速 / 风暴聚合 |

### 漏洞管理（CVE 发现面，TuxBuddy#32 分期 1/2）

详见用户指南「漏洞管理」页；扫描与修复全部缺省关。

| 环境变量 / YAML（`vuln:` 节） | 默认 | 说明 |
| --- | --- | --- |
| `VULN_SCAN_ENABLED` / `scan_enabled` | false | 扫描总开关：关 = 零 OSV 外呼零后台任务；列表/统计接口不受影响 |
| `VULN_SCAN_INTERVAL_HOURS` / `scan_interval_hours` | 0 | 定时扫描周期（小时），0 = 仅手动；热启用需重启（多副本走领导门） |
| `VULN_OSV_API_URL` / `osv_api_url` | OSV 官方 | 匹配源地址，离线/代理部署指向自建镜像 |
| `VULN_REQUEST_TIMEOUT_SEC` / `request_timeout_sec` | 30 | 单次 OSV HTTP 超时 |
| `VULN_MAX_PACKAGES_PER_AGENT` / `max_packages_per_agent` | 2000 | 单节点参与匹配的包数上限（超出截断并记入扫描任务） |
| `VULN_QUERY_BATCH_SIZE` / `query_batch_size` | 500 | 每次 querybatch 查询数（OSV 上限 1000） |
| `VULN_REMEDIATION_ENABLED` / `remediation_enabled` | false | 修复下发总开关；开启后仍需控制台每次显式确认（双门控） |
| `VULN_OCSA_ENABLED` / `ocsa_enabled` | false | OCSA 公告源接入（OpenCloudOS 本地匹配，issue #113）；关闭时 opencloudos 节点显式 unsupported |
| `VULN_OCSA_API_URL` / `ocsa_api_url` | 官方安全中心 | OCSA API 基址 |

### 安全基线（主机安全防护一期，TuxBuddy#35）

详见用户指南「安全基线」页；扫描触发缺省关（节点侧插件另有双层默认关）。

| 环境变量 / YAML（`baseline:` 节） | 默认 | 说明 |
| --- | --- | --- |
| `BASELINE_SCAN_ENABLED` / `scan_enabled` | false | 扫描触发总开关：关 = 零触发零后台任务；列表/统计接口不受影响 |
| `BASELINE_SCAN_INTERVAL_HOURS` / `scan_interval_hours` | 0 | 定时扫描周期（小时），0 = 仅手动；热启用需重启（多副本走领导门） |

完整 YAML 见本仓库 `configs/manage-service.yaml`。

## manage-frontend

发布版使用 `VITE_AUTH_MODE=cookie`。浏览器访问同源的 `/api` 和 `/repo`，Nginx 转发到 manage-service。代理配置以 `nginx/manage-console.conf` 为准。接入 Ark 时按[单点登录手册](20-zeus-sso.md)设置构建参数和站点地址。

### 控制台内 AI

`/api/v2/ai/` 经 manage-service 校验会话后转发给 AI 服务。Manage 从用户会话取得 JWT，AI 服务校验签名。控制台和反向代理不需要读取模型密钥。Nginx 和 Ingress 需关闭此路径的响应缓冲、缓存，以便 SSE 逐段输出。

| 配置 | 用途 |
| --- | --- |
| `AI_SERVICE_BASE_URL` | 配置在 manage-service 上，填可信的 AI 服务根地址。普通 Compose 默认 `http://ai-service:18000`，Edge 与 Helm 默认留空 |
| `AUTH_JWT_SECRET` | 内置的 Manage 和 AI 服务使用同一用户 JWT 签名密钥。独立安装的 AI 套件继续使用独立凭据 |
| `MANAGER_BASE_URL` | Compose 的 AI 容器默认通过 `http://manage-service:18080` 按当前用户权限查询主机、部门和归属。仅可覆盖为可信的 Manage 地址。显式设为空字符串可禁用这些工具。 |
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
