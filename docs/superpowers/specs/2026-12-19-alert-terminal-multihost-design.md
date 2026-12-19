# 告警中心 / 远程终端 / 多机运维 设计记录（2026-12-19）

> 状态：已实现（各仓 feature 分支）。本页是 ①监控+告警 / ③远程终端 / ②多机运维
> 三个子项目的设计决策记录，与 ④ 单机面板部署的设计文档
> （[2026-12-19-panel-single-host-deploy-design.md](2026-12-19-panel-single-host-deploy-design.md)）配套。

## ① 监控 + 告警（告警中心）

**目标**：在既有指标采集/监控页/告警规则引擎（issue #10/#37/#38）之上补齐告警闭环：
通知渠道管理、多渠道分发、规则模板、控制台告警中心页面。

**决策**：

- 通知渠道为**全局配置、仅超管管理**（对齐 1Panel 的告警通知设置形态），落库
  `alert_channels`；渠道类型 webhook / email(SMTP) / dingtalk / wecom / feishu。
  钉钉支持加签 Secret（HMAC-SHA256）；IM 渠道用各平台群机器人 payload 格式。
- 密钥类字段（`secret` / `password`）API 输出脱敏 `******`；更新时提交脱敏占位或
  空值 = 保留原密钥（前端无需重新输入密钥）。
- 通知分发：触发 / 恢复 / 失败均推送全部启用渠道；旧 `ALERT_WEBHOOK_URL` 继续
  作为额外 Webhook 通道（存量部署零迁移）；失败写回 `notify_error` 不吞告警。
- 规则模板走后端 `GET /api/v1/alert-rule-presets`（CPU/内存/磁盘/负载），前端
  「从模板创建」一键填充，避免前端硬编码指标名。
- 前端新增「告警中心」页（实例 / 规则 / 渠道三 Tab），项目作用域沿用 projectScope。

**边界**：SMTP 真实发信与群机器人真实投递未做集成测试（单测覆盖 payload/签名/错误码）；
外部 Alertmanager 入站告警同样走多渠道分发。

## ③ 远程执行（远程终端）

**目标**：补 1Panel 式「终端」，脚本/批量命令继续由既有「命令助手」承担
（自定义命令 + 参数模板 + 批量下发 + 审计）。

**关键决策——会话式 shell（行级轮询），不做 PTY/WebSocket**：

- agent 只出站轮询（`terminal-work` / `terminal-output`），天然适配 NAT/防火墙后的节点，
  不需要入站连接与 WebSocket 基建；代价是**不支持 vim/top 等全屏交互程序**（页面明示）。
- agent 侧每个会话维持一个持久 shell 进程（`/bin/bash` 优先，`/bin/sh` 兜底），
  `cd/export` 等状态在会话内持久；输出合并 stdout/stderr 进有界缓冲（256 KiB），
  每轮回传，shell 退出自动关闭会话。
- 门控：`execute_commands && enable_terminal` 双开关，默认全关；单机面板本机 agent
  默认开启。轮询周期 `terminal_poll_interval_ms`（缺省 300，最小 100）。
- 治理：输入 1–4 KiB、输出片段 256 KiB 上限；输入/输出全部落库可审计；同一操作者 +
  节点新会话顶替旧会话；**30 分钟无活动自动关闭**（防浏览器异常退出后的僵尸 shell）；
  输入/输出/会话记录**保留 7 天**（`terminal-retention` 后台清理）。
- 鉴权：浏览器面按节点所属项目校验（未归属项目仅超管）；agent 面走既有
  X-Agent-Token（`IsAgentEndpoint` 已登记 `/terminal-work`、`/terminal-output`）。

**边界**：macOS 上单测用真实 shell 验证了输入→输出→关闭闭环；全链路真机验收待做。

## ② 多机运维

**目标**：在既有主机列表（筛选/关联到环境/批量删除/导入导出）之上补齐面板级批量操作。

**决策**：

- 主机列表多选「批量准入 / 批量禁用」（逐台复用既有 `PATCH /agents/:id/status`，
  带确认弹窗与失败统计；不新增后端批量接口，避免重复语义）。
- 每行新增「远程终端」入口，跳转 `/manage/terminal?agent_id=...`，终端页读取 query
  预选主机（同项目上下文）。

**边界**：批量操作为前端串行调用（批量禁用一次性最多一页 50 台量级可接受）；
跨页全选与后端批量事务接口留待后续（如需要再加 `POST /agents/batch-status`）。

## 验证记录

| 仓 | 验证 |
| --- | --- |
| manage-service | `go test`：alert / terminal / routeinv / openapi / middleware / repo/db 全绿；parity 仅存量 OIDC WIP（另一会话）失败 |
| manage-agent | `go test`：config / metrics / httpreport（含真实 shell 终端 worker 单测）全绿 |
| manage-frontend | `npm run typecheck:manage` + 全量 vitest 626 用例全绿 |
| manage | `panel-selftest.sh` + `selftest.sh` 全绿，`docker compose config` 通过 |
