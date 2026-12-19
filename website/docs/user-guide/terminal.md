# 远程终端

`/manage/terminal`：在目标主机上维持一个会话式 shell（行级输入/输出轮询）。
非 PTY：不支持 `vim`/`top` 等全屏程序；`cd`/`export` 等状态在会话内持久。
批量脚本请使用「命令助手」。

## 前置条件（三道门禁，创建会话时校验）

1. 节点 agent 开启 `execute_commands` + `enable_terminal`（两个开关都默认关；
   单机面板本机 agent 默认开启）；
2. 节点未被禁用且在线（心跳新鲜）；
3. agent ≥ 0.4.0，或心跳已上报 `terminal_enabled: true`。

仅会话创建者（或超级管理员）可读写自己的会话；`TERMINAL_LEGACY_AUTHZ=true`
可临时恢复「项目成员均可」的旧口径。

## 会话治理

- 同一操作者 + 节点的新会话自动顶替旧会话；
- 空闲自动关闭：`TERMINAL_IDLE_TIMEOUT_MIN`（缺省 30 分钟）内浏览器无轮询即关；
- 输入/输出/会话记录保留 `TERMINAL_RETENTION_DAYS`（缺省 7 天），每小时清理；
- 输入投递为「租约 + 确认」语义：响应丢失会在 15 秒租约过期后重投（命令至多
  重复执行一次，不静默丢失）；agent 写入 stdin 成功即确认。

## 长轮询

浏览器与 agent 两侧均支持长轮询，空闲流量接近于零：

| 环境变量 / 配置 | 缺省 | 说明 |
| --- | --- | --- |
| `TERMINAL_LONG_POLL_ENABLED`（service） | false | 开启后 `terminal-work` 与浏览器 output 接受 `wait_ms`（≤25s），挂起等待新工作/新输出 |
| `control_plane.terminal_idle_poll_interval_ms`（agent） | 2000 | 无活跃会话时的空闲轮询间隔；有会话回到 `terminal_poll_interval_ms`（缺省 300，最小 100） |
| `control_plane.terminal_long_poll`（agent） | false | 与服务端开关配套开启 |
| `terminal_poll_interval_ms`（agent） | 300 | 活跃会话时的轮询间隔 |

agent 侧终端请求共享 6 rps 客户端限速 + 429 指数退避，与控制面按节点的接入
限流（10 rps）互不挤占。

## 审计与安全

- 全部输入/输出落库（7 天），控制台可回看；
- 会话创建/关闭/接管记录审计日志；
- shell 以 agent 身份运行（容器部署下为容器内用户；单机面板默认 root），
  关闭会话按进程组清杀（前后台子进程一并回收，页面上明示）。
