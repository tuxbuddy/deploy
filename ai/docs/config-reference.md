# 配置参考

两个服务均为 **环境变量优先（12-factor）**，`CONFIG_PATH`/`-config` 指向的 YAML 作为底本；
`${VAR}` 占位符由进程按自身环境展开。参考副本见本仓 `configs/`。

## ai-service（:18000）

| 键 / 环境变量 | 默认 | 说明 |
|---|---|---|
| `SERVER_PORT` / server.port | 18000 | 监听端口 |
| `SERVER_MODE` / server.mode | debug | release 强制校验 JWT 密钥 |
| `SERVER_READ_TIMEOUT` | 120 | 读超时（秒） |
| `SERVER_WRITE_TIMEOUT` | 0 | 写超时（0 = 不限，SSE 长流） |
| `DB_DRIVER` / database.driver | sqlite | sqlite / mysql / postgres |
| `DB_NAME` | data/ai-service.db | SQLite 文件路径或库名 |
| `AUTH_JWT_SECRET` | — | **release 必填**，空密钥拒绝启动 |
| `LLM_API_KEY` / llm.api_key | — | OpenAI 兼容上游 Key |
| `LLM_BASE_URL` / llm.base_url | api.openai.com/v1 | 上游地址 |
| `LLM_MODEL` / llm.model | gpt-4o-mini | 模型名 |
| llm.max_tool_hops | 8 | ReAct 工具轮数上限 |
| `ENABLE_REDIS` + `REDIS_ADDR` | 关 | 二者同时设置才启用 |
| `MANAGER_BASE_URL` + `MANAGER_TOKEN` | 关 | manage-service 管控面集成（实例/包/清单查询） |
| `DIAGLITE_BASE_URL` + `DIAG_AUTH_HEADER` | 关 | 诊断网关集成 |

## 诊断引用复核

该功能默认关闭。需要支持引用复核的控制面、ai-service、diagagent 和前端。先部署支持精确 IP 查询的控制面。诊断来源和复核请求必须指向同一控制面。保留项目隔离，给采集端单独配置有权读取目标实例的凭据。切勿将取证令牌放在聊天端。

| 组件 | 设置 |
|---|---|
| Compose | 用 `--profile diag`。在未入库的环境文件设置 `DIAGAGENT_BASE_URL=http://diagagent:8788`、`DIAGAGENT_API_TOKEN`、`DIAG_EVIDENCE_BASE_URL` 和 `DIAG_EVIDENCE_TOKEN`。Manage 地址使用容器可达的服务根地址 |
| Helm | 本图表连接已独立部署的 diagagent。设置 `integration.diagagentBaseUrl` 和 `integration.readingsBaseUrl`。在 `existingSecret` 添加 `diagagentApiToken` 键，或通过受保护的 values 文件提供 `secrets.diagagentApiToken` |
| diagagent | 使用 `DIAGAGENT_API_TOKEN` 鉴权。配置 `DIAG_EVIDENCE_BASE_URL` 和 `DIAG_EVIDENCE_TOKEN`。共享地址或查询失败时先核对资产归属 |
| ai-service | `DIAG_READINGS_BASE_URL` 仅用于按当前用户 JWT 重查项目权限和实例归属。另配 `DIAGAGENT_BASE_URL`、`DIAGAGENT_API_TOKEN`。diaglite 继续使用 `DIAG_AUTH_HEADER` |

这个选项不会注册内核探针工具组。单独给 ai-service 配置 `DIAG_EVIDENCE_BASE_URL` 会注册该组，按需发起探针仍须确认。通过 `python3 -B scripts/ci/citation-config.py` 可离线渲染并验证两种配置。该检查只需本地 Docker Compose 和 Helm 命令，无需连接集群。

## diaglite（:8787）

| 键 / 环境变量 | 默认 | 说明 |
|---|---|---|
| listen | :8787 | 监听地址 |
| sqlite_path | ./data/diaglite.sqlite | 任务库路径 |
| `DIAGLITE_API_TOKEN` | — | API Bearer 鉴权（ai-service 侧同值） |
| executor.backend | ansible | manage / tms / ansible |
| executor.manage.base_url / token | — | manage-service REST 下发（免 SSH） |
| executor.manage.timeout_seconds | 300 | 任务级超时，上限 1800 |
| executor.manage.wrapper_format | tar_gz | tar_gz 两通道通用；raw 仅 HTTP 通道 |

## 环境文件（systemd）

`/etc/ai-service/ai-service.env`，`KEY=Value` 形式；compose 则用 `docker/.env`。
