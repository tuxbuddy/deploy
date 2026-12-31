# 主机文件管理（只读）设计文档（2026-12-31）

> 状态：设计评审中（尚未实现）。
> 形态：面板「运维」分组一级页面 + manage-agent 内置只读能力，按节点显式开启，默认关闭。
> 写操作（上传 / 编辑 / 新建 / 重命名 / 移动 / 删除 / 压缩解压 / chmod / chown）留待二期，
> 本期 Agent 侧不实现任何写路径。

## 1. 目标与非目标

**目标**：登录用户在权限范围内（按节点所属项目，与「远程终端」同口径）在线完成宿主机文件的只读运维：

- 浏览目录：列目录、进入子目录、上级、面包屑、路径直达、按名称过滤；
- 查看元信息：类型（dir / file / symlink / other）、大小、权限位、uid/gid、修改时间、符号链接目标；
- 文本预览：按 offset / 长度读取（默认 64 KiB，上限 256 KiB），超长显式截断标记，二进制拒绝预览；
- 下载普通文件：Agent 分块回传（256 KiB/块）、全文件 sha256、大小上限（缺省 64 MiB）。

**非目标（本期不做）**：

- 任何写操作；
- 浏览 Agent 容器自身 rootfs（k8s 下只面向宿主机根 `file_root`）；
- 修复既有「远程终端」在 k8s 下未 chroot 到宿主机的问题（单列事项，不在本期范围）；
- 通用面板插件运行时，或把文件能力塞进 manage-plugins 采集插件体系。

## 2. 关键决策

1. **文件 I/O 只发生在目标节点的 manage-agent 内**。manage-service 多副本运行、不直接读盘；
   Agent 只出站长轮询（无入站端口），沿用远程终端已验证的通道模型
   （见 `manage-service/internal/app/terminal/service.go` 头部注释）。
2. **根目录由 `file_root` 显式配置**：裸机 / systemd 填 `/`（缺省）；k8s 把宿主根挂到 `/host`
   后填 `/host`。与 `command_host_root` 相互独立（命令面 chroot 与文件面路径根互不影响）。
3. **宿主机可见性取决于部署形态**：
   - 裸机 / systemd：Agent 就在宿主机上，`file_root: /`；
   - Helm chart 默认 DaemonSet（`k8s/manage/templates/agent-daemonset.yaml`）：零特权、无宿主机挂载，
     **看不到宿主机文件**，心跳上报 `file_manager_enabled=false`，控制台按「节点未开启文件管理」拒绝；
   - 43 变体（`k8s/base/manage-agent.yaml`）：privileged DaemonSet，宿主 `/` 已挂 `/host`，
     配置模板补 `enable_file_manager: true` 与 `file_root: "/host"` 即可用；
   - **chart 不新增任何 `privileged: true` 渲染**（CI 有渲染断言）；k8s 专用配置写进 `docs/deploy-k8s.md`
     的 opt-in 说明（需要自行以 hostPath 挂载宿主根）。
4. **只读**：op 集合只有 `list / stat / read / download`，Agent worker 结构上不存在写操作分支。
5. **不做成插件**：manage-plugins 是单向推送的采集插件且明确「插件无执行通路」
   （`manage-agent/internal/httpreport/privileged.go` 的隔离纪律）；本能力做成 Agent 内置
   `file_worker` + 面板一级页面（`nav.ts` / `router/index.js` 静态注册），不引入插件框架。
6. **默认全关**：Agent `enable_file_manager: false`；服务端以心跳能力位 `file_manager_enabled` 判定，
   旧 Agent（无该字段）一律视为不支持，不做版本号猜测。
7. **下载内容分块暂存数据库**，不落服务端本地盘：多副本下任一副本都能响应
   `GET .../content`，不依赖共享卷；读操作幂等，agent 结果可安全重投（at-least-once）。

## 3. 端到端数据流

```
浏览器                  manage-service                     manage-agent（目标节点）
  |  POST /api/v1/files/requests                              |
  |  {agent_id, op, path, args}                               |
  |-----------------------> 鉴权 + 能力门禁                    |
  |                        建 file_requests(status=pending)    |
  |<-- {request_id, status}                                    |
  |                                                           |
  |  GET /api/v1/files/requests/:id （500ms 轮询，前端超时 20s）|
  |                                                           |  GET /agents/:id/file-work（长轮询/短轮询）
  |                                                           |<---------------------------|
  |                                                           |  领取 pending → running + 30s 租约
  |                                                           |  执行 list/stat/read 或分块 download
  |                                                           |  POST /agents/:id/file-result（可多次：分块）
  |                                                           |<---------------------------|
  |  done 后：result（小结果）或 content 流式下载               |
  |<-- Content-Disposition 附件 --------------------------------|
```

- 浏览器创建请求即落审计（module=`file`，记录 op / path / agent_id / request_id / 结果状态）。
- 租约过期（30s）且未完成：read 类操作幂等，重新置回 pending 允许重复领取；
  同一 `(request_id, seq)` 分块上报为 upsert（重投不产生重复行）。
- 终态结果（done / failed / denied）与分块保留 30 分钟，后台清理；pending 超过 2 分钟未领取 → expired。

## 4. 接口契约

### 4.1 浏览器面（控制台 JWT，路径带 `/api/v1/files/` 前缀，避免被识别为 agent 端点）

| 方法 | 路径 | 说明 |
| --- | --- | --- |
| POST | `/api/v1/files/requests` | 创建文件请求。body: `{agent_id, op, path, args?}`；op ∈ list/stat/read/download |
| GET | `/api/v1/files/requests/:request_id` | 查询请求状态与结果（小结果直接返回；download 返回分块数与 sha256） |
| GET | `/api/v1/files/requests/:request_id/content` | 下载已完成请求的内容流（仅 op=download 且 done；带 Content-Disposition 与 Content-Length） |

创建请求返回：

```json
{"request": {"id": 12, "agent_id": 3, "op": "list", "path": "/var/log", "status": "pending",
             "error_code": "", "error": "", "created_at": "...", "updated_at": "..."}}
```

查询结果返回（`result` 或 `download` 二选一，视 op 而定）：

```json
{"request": {"id": 12, "op": "list", "status": "done", "...": "..."},
 "result": {"path": "/var/log", "entries": [
    {"name": "messages", "type": "file", "size": 20480, "mode": "0644",
     "uid": 0, "gid": 0, "mtime": "2026-12-31T10:00:00Z", "symlink_target": ""}
 ], "truncated": false}}
```

各 op 入参与结果：

| op | args | result |
| --- | --- | --- |
| list | `{q?: string, limit?: int}`（limit 缺省/上限 2000） | `{path, entries[], truncated}`；条目按「目录在前、名称升序」由服务端或前端统一排序 |
| stat | 无 | `{name, path, type, size, mode, uid, gid, mtime, symlink_target?}` |
| read | `{offset?: int, limit?: int}`（缺省 65536，上限 262144） | `{path, size, offset, encoding: "utf-8" \| "binary", content, truncated}`；binary=true 时 content 为空 |
| download | 无 | 分块回传；浏览器查询视图含 `download: {chunk_count, total_size, sha256}` |

错误码（`error_code`）：`invalid_path` / `denied_by_policy` / `not_found` / `not_regular` / `too_large` / `io_error` / `agent_error` / `expired`。

### 4.2 Agent 面（X-Agent-Token，主监听器 + agent 专用监听器双注册，与 terminal 同构）

| 方法 | 路径 | 说明 |
| --- | --- | --- |
| GET | `/api/v1/agents/:agent_id/file-work?limit=10` | 领取 pending 请求（置 running + 30s 租约；`wait_ms` 可选，服务端开启长轮询时生效） |
| POST | `/api/v1/agents/:agent_id/file-result` | 回传结果 / 下载分块 / 失败或拒绝原因 |

`file-work` 返回：

```json
{"requests": [{"id": 12, "op": "read", "path": "/var/log/messages", "args": {"offset": 0, "limit": 65536}, "lease_until": "..."}]}
```

`file-result` body：

```json
{"request_id": 12, "status": "done",
 "result": {"path": "/var/log/messages", "size": 20480, "offset": 0, "encoding": "utf-8",
            "content": "...", "truncated": false}}
```

download 分块上报（可多次）：`{"request_id": 13, "status": "done", "chunk": {"seq": 0, "data": "<base64>", "last": false}}`，
最后一块额外带 `"total_size": 123456, "sha256": "<hex>"` 且 `chunk.last = true`；
失败/拒绝：`{"request_id": 13, "status": "failed"|"denied", "error_code": "...", "error": "..."}`（已收分块作废）。

## 5. 数据模型（manage-service）

- `model.Agent` 新增列 `file_manager_enabled`（`*bool`，与 `terminal_enabled` 同构，心跳字段
  `file_manager_enabled` 上报；NULL = 旧 Agent 不支持）。心跳写入/幂等比对/回复三处同步（`internal/app/agent/service.go`）。
- `model.FileRequest`（表 `file_requests`）：
  `ID, ProjectID, AgentID, OperatorID, OperatorName, Op, Path, ArgsJSON, Status(pending|running|done|failed|denied|expired),
  LeaseUntil *time.Time, ErrorCode, Error, ResultJSON, ChunkCount, TotalSize, SHA256, CreatedAt, UpdatedAt, CompletedAt *time.Time`。
  索引：`(agent_id, status)`、`(operator_id, status)`、`updated_at`。
- `model.FileChunk`（表 `file_request_chunks`）：
  `ID, RequestID（唯一索引 request_id+seq）, Seq, Data []byte（gorm size:262144 → MySQL mediumblob / Postgres bytea / SQLite blob）, Size, CreatedAt`。
- 两表登记进 `internal/repo/db/migrate.go` 的 `schemaModels()` 唯一清单。

## 6. 安全设计（重点）

**鉴权**：与远程终端同口径——按 Agent 所属项目校验（未归属项目的节点仅超管），节点状态必须
allowed、在线、心跳 `file_manager_enabled=true`，否则创建请求直接报错（对齐 `checkAgentTerminalReady`）。
Agent 端点进入 `middleware/agent_token.go` 的 agent 端点分类与独立限流桶（`/file-work`、`/file-result`，
避免挤占心跳/指标额度）。`docs/routes.json`、openapi 与 routeinv 测试同步。

**路径解析算法（Agent 侧）**：

1. 请求路径按宿主机绝对路径语义：必须以 `/` 开头；拒绝 NUL 字节与任何 `..` 段（Clean 之前先判）；
   `path.Clean` 规范化。
2. 逻辑路径与 `file_root` 拼接前做前缀包含校验；校验前缀必须带分隔符
   （防止 `/host` 误匹配 `/hostfoo`）。返回给浏览器的始终是去根后的宿主机视角路径。
3. **符号链接必须手动逐段解析（最多 40 跳）**：读链接目标；绝对目标按 `file_root` 重新落地
   （宿主机 `/etc/localtime -> /usr/share/zoneinfo/...` 不能按容器根打开），相对目标相对链接所在目录；
   任一步越界即 `denied_by_policy`。最终打开用 `O_RDONLY|O_NOFOLLOW`，再 `fstat` 校验常规文件（防尾段 TOCTOU）。
4. **拒绝清单**（按逻辑路径匹配路径本身及其后代，前缀校验带分隔符）：内置
   `/proc`、`/sys`、`/dev`、`/var/lib/kubelet`、`/var/lib/docker`、`/var/lib/containerd`；
   可由 `file_deny_paths` 追加（不提供从内置清单里移除的口子）。
   注：`/host/proc` 反映的是读取进程的挂载命名空间且混入 bind 挂载（见 `docs/43-deploy-log.md`），默认拒绝。
5. **特殊文件拒绝**：设备、FIFO、socket、块/字符设备仅允许在列表中显示类型为 `other`，不得 read/download。
6. **限额**：list 2000 条（超出 `truncated=true`）；read 缺省 64 KiB、上限 256 KiB，UTF-8 安全截断并
   返回是否截断；文件首 8 KiB 含 NUL 判为 binary；download 单文件超过 `file_download_max_bytes`（缺省 64 MiB，
   上限 512 MiB）报 `too_large`；同一操作者同一节点未完成请求 ≤ 8。
7. **审计**：每个文件请求一条审计（module=`file`，记录 op / path / agent_id / request_id / 结果），
   Agent 侧写结构化日志（plane="file"）。

## 7. 配置项

**manage-agent（`control_plane` 段，`internal/config/config.go`）**：

| 配置 | 缺省 | 说明 |
| --- | --- | --- |
| `enable_file_manager` | false | 文件只读 worker 总开关；随心跳上报 `file_manager_enabled` |
| `file_root` | `/` | 文件面路径根；k8s 填 `/host` |
| `file_deny_paths` | [] | 追加拒绝路径（逻辑路径前缀） |
| `file_poll_interval_ms` | 1000 | 有请求时的轮询周期（最小 200） |
| `file_idle_poll_interval_ms` | 3000 | 上一轮为空时的空闲周期 |
| `file_download_max_bytes` | 67108864 | 单文件下载上限（上限 536870912） |

**manage-service（环境变量，`internal/conf/config.go` 新增 `File` 段）**：

| 环境变量 | 缺省 | 说明 |
| --- | --- | --- |
| `FILE_PENDING_TTL_MIN` | 2 | pending 超过该时长未领取 → expired |
| `FILE_RESULT_RETENTION_MIN` | 30 | 终态请求与分块保留时长，后台清理 |
| `FILE_DOWNLOAD_MAX_BYTES` | 67108864 | 服务端下载大小闸（与 Agent 双重校验） |

**deploy 仓**：`k8s/manage/templates/agent-config.yaml` 加默认关闭项；`k8s/agent-config.template.yaml`（43）
在既有 `/host` 挂载基础上开启 `enable_file_manager: true`、`file_root: "/host"`；`docs/deploy-k8s.md`、
`docs/config.md` 补说明（含 chart 默认 DaemonSet 不可用、需 hostPath 挂载宿主根的 opt-in 形态）。

## 8. 各仓改动面

- **manage-agent**：`internal/config/config.go`（新字段与校验）；`internal/httpreport/file_worker.go`、
  `file_client.go`（轮询、路径解析、4 个只读 op、分块）；`client.go` 心跳加 `file_manager_enabled`；
  `runner.go` 装配 worker（只在 `enable_file_manager=true` 时启动）。
- **manage-service**：`internal/app/filemanager/`（新领域包：service、路径/限额校验、租约、清理）；
  `internal/repo/db/model/file.go` + `dao/file.go`；`model/agent.go` 新列与心跳三处同步；
  `internal/transport/http/parity/file.go`（路由）；`middleware/agent_token.go`；`internal/conf/config.go`；
  `docs/routes.json`、openapi、routeinv；领域目录清理 worker 挂载点（对齐 terminal retention）。
- **manage-frontend**：`src/manage/api/files.ts`（`filesApi`，导出加入 `api/index.ts` 并更新
  `api.surface.test.ts` 基线）；`src/pages/manage/Files.vue`；`router/index.js` 注册 `/manage/files`；
  `src/manage/nav.ts` 「运维」分组新增「文件管理」（排在远程终端之后）。
- **deploy（manage/）**：上文第 7 节配置与文档。
- **manage-plugins**：无改动。

## 9. 前端页面（只读）

- 顶部主机选择（复用 Terminal.vue 的主机选择与 `agent_id` query 预选模式；列出有权限的节点）；
  节点不支持/离线时直接展示服务端拒绝原因，不进入目录。
- 路径栏 + 面包屑 + 上级 + 刷新 + 名称过滤框；只读模式提示条（明确「本期不支持上传/编辑/删除」）。
- 文件表格：名称（目录/文件/软链图标）、类型、大小（人类可读）、权限位、属主（uid:gid）、修改时间；
  目录在前、名称升序；`truncated` 时提示「仅显示前 2000 项」。
- 点击目录进入；点击文本文件打开右侧预览抽屉（读取前 64 KiB，展示截断提示；binary 提示不可预览并提供下载）；
  每行提供「下载」按钮（经 `filesApi` 带鉴权头取 blob 保存，文件名取 basename，大小超限由服务端报错提示）。

## 10. 失败语义与清理

- Agent 离线 / 请求超时：请求在客户端轮询 20s 后停止；服务端 pending 2 分钟自动 expired，running 租约 30s 过期后重投。
- `content` 下载仅在 done 后可取；未完成或已过期 → 对应 4xx 错误。
- 清理 worker：删除过期 pending/终态请求及分块（按 `updated_at` 分批，避免长事务）。

## 11. 测试与验收

| 仓 | 测试 |
| --- | --- |
| manage-agent | 路径解析单测：`..` 越界、绝对/相对符号链接逃逸、`/host` 与 `/hostfoo` 前缀、拒绝清单、特殊文件、二进制检测、截断 UTF-8、分块与 sha256（临时目录伪造 `file_root`） |
| manage-service | filemanager 服务单测：鉴权/门禁/能力位、租约重投、分块 upsert、content 流、保留清理；routeinv / openapi / middleware 限流桶测试 |
| manage-frontend | `filesApi` 单测、`Files.vue` 基本渲染测试、`npm run typecheck:manage` |
| 真机验收 | 43 环境（privileged DaemonSet + `/host`）对 `/etc/os-release` 列出 / 预览 / 下载；`/proc` 等拒绝；容器形态未挂载宿主根时控制台明确提示不可用 |

## 12. 二期（写操作）预留

上传（分块 + 校验）、新建、编辑保存、重命名、移动、删除、压缩/解压、chmod/chown 作为独立
op 集与权限点在本设计之上扩展：需新增写开关（如 `file_writable` + 节点本地白名单）、
写前备份策略、更细的审计与二次确认；本期不实现、不暴露入口。
