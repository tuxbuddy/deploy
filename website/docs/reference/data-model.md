# 数据模型参考

由 `scripts/gen-reference.sh` 从 manage-service 的 `schemaModels()` 和 GORM 表名生成。迁移锁和数据修复记录属于迁移工具内部表，未计入领域模型。

## 用户与权限（6）

| 表 | 说明 |
| --- | --- |
| `audit_logs` | 审计日志 |
| `project_members` | 项目成员 |
| `projects` | 项目 |
| `user_favorites` | 收藏 |
| `user_permissions` | 用户权限覆盖 |
| `users` | 用户 |

## 认证与会话（6）

| 表 | 说明 |
| --- | --- |
| `approval_credentials` | 审批凭据 |
| `auth_cache_generations` | 认证缓存版本 |
| `auth_login_throttle` | 登录限流 |
| `oidc_logout_jtis` | OIDC 退出通知去重 |
| `service_accounts` | 服务账号 |
| `user_sessions` | 用户会话 |

## 主机与资产（18）

| 表 | 说明 |
| --- | --- |
| `agent_certificates` | Agent 证书与吊销 |
| `agent_presence_states` | Agent 在线状态 |
| `agent_register_tokens` | 一次性注册令牌 |
| `agent_selfupdate_events` | Agent 自更新事件 |
| `agents` | 受管主机 |
| `business_hierarchies` | 业务层级 |
| `clusters` | 集群 |
| `departments` | 部门 |
| `instance_disks` | 磁盘 |
| `instance_ip_mappings` | 实例 IP 映射 |
| `instance_nics` | 网卡 |
| `instance_packages` | 软件包清单 |
| `instance_patches` | 资产补丁信息 |
| `instance_pci` | PCI 设备 |
| `instance_plugin_data` | 插件上报数据 |
| `instance_plugins` | 插件实例状态 |
| `instance_system_args` | 系统参数 |
| `instance_users` | 主机用户 |

## 软件仓库（23）

| 表 | 说明 |
| --- | --- |
| `repositories` | 软件仓库 |
| `repository_ai_analyses` | 仓库 AI 分析 |
| `repository_control_leases` | 仓库控制租约 |
| `repository_distributions` | 分发（agent 绑定） |
| `repository_gpg_keys` | GPG 密钥 |
| `repository_node_artifacts` | 节点制品 |
| `repository_node_enrollments` | 发布节点注册 |
| `repository_node_install_sources` | 节点安装源（项目级） |
| `repository_node_registration_allowlists` | 节点注册白名单 |
| `repository_node_tasks` | 发布节点任务队列 |
| `repository_packages` | 仓库包 |
| `repository_preflight_records` | 节点预检 |
| `repository_quarantine_records` | 隔离区记录 |
| `repository_revisions` | 发布版本 |
| `repository_storage_distributions` | 存储分发 |
| `repository_storage_nodes` | 存储节点 |
| `repository_sync_schedules` | 同步计划 |
| `repository_task_logs` | 任务日志 |
| `repository_tasks` | 仓库任务 |
| `repository_upload_chunks` | 包上传分片 |
| `repository_uploads` | 包上传会话 |
| `repository_upstream_profiles` | 上游画像 |
| `upstream_sources` | 上游源 |

## 中继（5）

| 表 | 说明 |
| --- | --- |
| `relay_acl_rules` | 中继访问规则 |
| `relay_certificates` | 中继证书 |
| `relay_ingress_configs` | 中继入口配置 |
| `relay_nodes` | 中继节点 |
| `relay_open_events` | 中继连接事件 |

## 安全检查（5）

| 表 | 说明 |
| --- | --- |
| `baseline_findings` | 基线检查结果 |
| `baseline_scan_runs` | 基线扫描记录 |
| `vuln_advisories` | 漏洞公告 |
| `vuln_scan_runs` | 漏洞扫描记录 |
| `vulnerability_findings` | 漏洞发现记录 |

## 告警与订阅（5）

| 表 | 说明 |
| --- | --- |
| `alert_channels` | 通知渠道 |
| `alert_instances` | 告警实例 |
| `alert_rules` | 告警规则 |
| `event_deliveries` | 事件投递 |
| `event_subscriptions` | 事件订阅 |

## 运维与命令（9）

| 表 | 说明 |
| --- | --- |
| `command_actions` | 命令执行记录 |
| `commands` | 命令（内置 + 项目自定义） |
| `diagnosis_tasks` | 诊断任务 |
| `ops_task_targets` | 运维任务目标 |
| `ops_tasks` | 运维任务 |
| `terminal_inputs` | 终端输入 |
| `terminal_outputs` | 终端输出 |
| `terminal_sessions` | 终端会话 |
| `verification_tasks` | 验证任务 |

## 物料（3）

| 表 | 说明 |
| --- | --- |
| `artifact_chunks` | 物料分片 |
| `artifact_uploads` | 物料上传会话 |
| `artifacts` | 物料 CAS |

## 监控与 AI（14）

| 表 | 说明 |
| --- | --- |
| `ai_attachments` | AI 附件 |
| `ai_messages` | AI 消息 |
| `ai_sessions` | AI 会话 |
| `bpf_histogram_buckets` | 直方图区间 |
| `bpf_histogram_rollups` | 直方图聚合 |
| `bpf_histogram_samples` | 直方图样本 |
| `bpf_kernel_events` | 内核事件 |
| `metric_catalog` | 指标目录 |
| `metric_latest` | 最新指标 |
| `metric_rollup_states` | 指标聚合进度 |
| `metric_rollups` | 指标聚合 |
| `metric_samples` | 指标样本 |
| `metrics_description` | 指标元数据 |
| `metrics_tag_info` | 指标标签 |

## 其他

- `idempotency_records`
- `k8s_resources`
- `leader_leases`
