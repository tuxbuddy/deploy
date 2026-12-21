# 架构总览

```
终端用户 ⇄ ai-agent（TUI/沙箱/MCP/技能） ⇄ ai-service :18000（ReAct 编排/会话/审计）
                                                    │
                     ┌──────────────────────────────┼──────────────────────────┐
                     ↓                              ↓                          ↓
             LLM 上游（OpenAI 兼容）          diaglite :8787               manage 管控面
                                     任务网关/内置 RAG/执行后端      （可选，实例/包/清单查询）
                                            │
                                            ↓
                              执行后端：manage（免 SSH）| ansible（SSH）| tms
```

## 组件

| 组件 | 端口 | 职责 |
|---|---|---|
| ai-service | 18000 | 用户对话入口；ReAct 循环编排工具调用（可确认/审计）；会话与附件存储；diaglite/diagagent/manage 集成的编排方 |
| diaglite | 8787 | 诊断任务网关：任务持久化（SQLite）、内置 RAG、多后端脚本执行、目标机聚合 |
| diagagent | 8788 | 多轮 LLM 诊断执行器（可选，profile diag） |
| ai-agent | 无端口 | 用户机器上的终端 TUI Agent：Bubble Tea + PTY、沙箱命令执行、MCP 客户端、技能、子代理 |

## 关键设计

- **插拔集成**：`integration.*` 的 base_url 为空即关闭该集成，运行时不拨号。
- **免 SSH 诊断**：diaglite 的 `manage` 执行后端经 manage-service 原生 REST 下发
  run_artifact，末端由其 agent 通道投递（legacy TCP 帧 + mTLS 推送 / control_plane
  HTTP 拉取），目标机无需 SSH 与私钥分发。
- **12-factor 配置**：环境变量优先，`CONFIG_PATH` YAML 作为底本；`${VAR}` 占位符由进程按自身环境展开。
- **会话取消与确认**：对话流式响应可在轮间取消；高危工具调用走确认流（TTL 600s）。
