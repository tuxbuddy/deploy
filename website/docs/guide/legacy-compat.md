# 旧协议迁移

2026-12-20 起，Manage 移除了旧 tRPC 的 JSON、二进制入口和旧 Agent TCP 帧网关。旧配置项已失效。变更范围见 [manage-service 兼容面下线说明](https://github.com/tuxbuddy/manage-service/blob/main/docs/PARITY.md)。

| 原有调用方 | 切换方法 | 验收 |
| --- | --- | --- |
| 旧控制台与 tRPC 客户端 | 在 [HTTP API 总览](../reference/api-overview.md) 查找对应路径、方法和鉴权要求，更新请求体和响应解析 | 用普通用户核对本部门数据，再验证无权限的部门不可见 |
| 旧 TCP Agent | [升级 Agent](agent-install.md)，配置 `control_plane.base_url` 和注册凭据 | 核对实例身份、心跳、清单与指标 |
| 旧库迁移脚本 | 参照[迁移指南](migration.md)准备备份和隔离验证库 | 比对用户、部门、角色、主机和仓库记录，演练回退 |

使用 Zeus 的控制台还要验证[登录和统一退出](20-zeus-sso.md)。Ark 的授权查询由服务端完成，浏览器无需持有内部凭据。
