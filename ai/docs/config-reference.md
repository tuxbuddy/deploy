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
