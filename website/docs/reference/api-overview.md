# Manage HTTP API 总览

本页列出 **402** 条路由，按服务端的功能域分组。来源为 [manage-service 路由清单](https://github.com/tuxbuddy/manage-service/blob/main/docs/routes.json)，由 `scripts/gen-reference.sh` 生成。

- `user` 表示需要用户身份。控制台使用 Cookie 会话，权限还受项目、部门和角色限制。
- `public` 表示跳过通用用户会话检查。登录、回调和退出仍有各自的校验，详见 [Zeus 与双应用退出](../guide/20-zeus-sso.md)。
- `ark-token` 仅供 Ark 服务端向 Manage 查询授权。其他 `*-token` 接口也需使用对应的专用凭据。
- 表中包含内部接口和按配置启用的路由。升级旧客户端请参阅[旧协议迁移说明](../guide/legacy-compat.md)。

## 认证（5）

| 方法 | 路径 | 鉴权 |
| --- | --- | --- |
| POST | `/api/v1/auth/login` | `public` |
| POST | `/api/v1/auth/logout` | `public` |
| GET | `/api/v1/auth/me` | `user` |
| GET | `/api/v1/users` | `user` |
| POST | `/api/v1/users` | `user` |

## Zeus 登录与退出（7）

| 方法 | 路径 | 鉴权 |
| --- | --- | --- |
| POST | `/api/v1/auth/oidc/backchannel-logout` | `public` |
| GET | `/api/v1/auth/oidc/callback` | `public` |
| GET | `/api/v1/auth/oidc/login` | `public` |
| GET | `/api/v1/auth/oidc/logout` | `public` |
| GET | `/api/v1/auth/oidc/logout/callback` | `public` |
| GET | `/api/v1/auth/oidc/logout/peer` | `public` |
| GET | `/api/v1/auth/oidc/status` | `public` |

## 组织（10）

| 方法 | 路径 | 鉴权 |
| --- | --- | --- |
| DELETE | `/api/v1/business-hierarchies/:id` | `user` |
| PATCH | `/api/v1/business-hierarchies/:id` | `user` |
| GET | `/api/v1/departments` | `user` |
| POST | `/api/v1/departments` | `user` |
| DELETE | `/api/v1/departments/:id` | `user` |
| PATCH | `/api/v1/departments/:id` | `user` |
| GET | `/api/v1/projects/:project_id/business-hierarchies` | `user` |
| POST | `/api/v1/projects/:project_id/business-hierarchies` | `user` |
| GET | `/api/v1/projects/:project_id/profile` | `user` |
| PATCH | `/api/v1/projects/:project_id/profile` | `user` |

## 项目（7）

| 方法 | 路径 | 鉴权 |
| --- | --- | --- |
| GET | `/api/v1/projects` | `user` |
| POST | `/api/v1/projects` | `user` |
| GET | `/api/v1/projects/:project_id` | `user` |
| PATCH | `/api/v1/projects/:project_id` | `user` |
| GET | `/api/v1/projects/:project_id/members` | `user` |
| POST | `/api/v1/projects/:project_id/members` | `user` |
| DELETE | `/api/v1/projects/:project_id/members/:user_id` | `user` |

## Ark 权限（1）

| 方法 | 路径 | 鉴权 |
| --- | --- | --- |
| POST | `/internal/v1/ark/access` | `ark-token` |

## 资产归属（2）

| 方法 | 路径 | 鉴权 |
| --- | --- | --- |
| POST | `/api/v1/projects/:project_id/asset-context/batch` | `user` |
| GET | `/api/v1/projects/:project_id/instances/:agent_id/asset-context` | `user` |

## 实例（30）

| 方法 | 路径 | 鉴权 |
| --- | --- | --- |
| DELETE | `/api/v1/agents/:agent_id` | `user` |
| PATCH | `/api/v1/agents/:agent_id/asset` | `user` |
| GET | `/api/v1/agents/:agent_id/inventory` | `user` |
| POST | `/api/v1/agents/:agent_id/inventory` | `agent-token` |
| GET | `/api/v1/agents/:agent_id/ips` | `user` |
| POST | `/api/v1/agents/:agent_id/ips` | `user` |
| DELETE | `/api/v1/agents/:agent_id/ips/:mapping_id` | `user` |
| GET | `/api/v1/agents/:agent_id/packages` | `user` |
| GET | `/api/v1/agents/:agent_id/plugins` | `user` |
| POST | `/api/v1/agents/:agent_id/plugins/actions` | `user` |
| GET | `/api/v1/catalogs/kernel-releases` | `user` |
| GET | `/api/v1/catalogs/os-names` | `user` |
| DELETE | `/api/v1/clusters/:cluster_id` | `user` |
| PATCH | `/api/v1/clusters/:cluster_id` | `user` |
| GET | `/api/v1/instances/quick-search` | `user` |
| DELETE | `/api/v1/projects/:project_id` | `user` |
| POST | `/api/v1/projects/:project_id/agents/batch-delete` | `user` |
| GET | `/api/v1/projects/:project_id/agents/export` | `user` |
| POST | `/api/v1/projects/:project_id/agents/import` | `user` |
| GET | `/api/v1/projects/:project_id/business-instance-counts` | `user` |
| GET | `/api/v1/projects/:project_id/cluster-instance-mappings` | `user` |
| POST | `/api/v1/projects/:project_id/cluster-instance-mappings` | `user` |
| POST | `/api/v1/projects/:project_id/cluster-instance-mappings/import` | `user` |
| GET | `/api/v1/projects/:project_id/cluster-kernel-stats` | `user` |
| GET | `/api/v1/projects/:project_id/clusters` | `user` |
| POST | `/api/v1/projects/:project_id/clusters` | `user` |
| POST | `/api/v1/projects/:project_id/commands/:command_id/preview` | `user` |
| GET | `/api/v1/projects/:project_id/instances` | `user` |
| GET | `/api/v1/projects/:project_id/overview` | `user` |
| GET | `/api/v1/projects/:project_id/plugins` | `user` |

## 受管主机（11）

| 方法 | 路径 | 鉴权 |
| --- | --- | --- |
| GET | `/api/v1/agent-register-tokens` | `user` |
| POST | `/api/v1/agent-register-tokens` | `user` |
| GET | `/api/v1/agents` | `user` |
| GET | `/api/v1/agents/:agent_id` | `user` |
| PATCH | `/api/v1/agents/:agent_id/assignment` | `user` |
| POST | `/api/v1/agents/:agent_id/heartbeat` | `agent-token` |
| POST | `/api/v1/agents/:agent_id/revoke-token` | `user` |
| GET | `/api/v1/agents/:agent_id/runtime-status` | `user` |
| PATCH | `/api/v1/agents/:agent_id/status` | `user` |
| POST | `/api/v1/agents/register` | `agent-token` |
| POST | `/api/v1/projects/:project_id/agents` | `user` |

## Agent 证书（6）

| 方法 | 路径 | 鉴权 |
| --- | --- | --- |
| POST | `/api/v1/agent-ca/agents/:agent_id/cert-renew` | `user` |
| GET | `/api/v1/agent-ca/cert` | `public` |
| GET | `/api/v1/agent-ca/crl` | `public` |
| POST | `/api/v1/agents/:agent_id/cert-renew` | `agent-token` |
| GET | `/api/v1/agents/:agent_id/certificate` | `user` |
| POST | `/api/v1/agents/:agent_id/revoke-certificate` | `user` |

## AI（20）

| 方法 | 路径 | 鉴权 |
| --- | --- | --- |
| POST | `/api/v1/ai-analyses/:analysis_id/feedback` | `user` |
| DELETE | `/api/v1/ai/attachments/:attachment_id` | `user` |
| GET | `/api/v1/ai/attachments/:attachment_id/download` | `user` |
| POST | `/api/v1/ai/chat` | `user` |
| GET | `/api/v1/ai/config` | `user` |
| GET | `/api/v1/ai/models` | `user` |
| GET | `/api/v1/ai/sessions` | `user` |
| POST | `/api/v1/ai/sessions` | `user` |
| DELETE | `/api/v1/ai/sessions/:session_id` | `user` |
| GET | `/api/v1/ai/sessions/:session_id` | `user` |
| GET | `/api/v1/ai/sessions/:session_id/attachments` | `user` |
| POST | `/api/v1/ai/sessions/:session_id/attachments` | `user` |
| POST | `/api/v1/ai/sessions/:session_id/cancel` | `user` |
| GET | `/api/v1/ai/sessions/:session_id/summary` | `user` |
| GET | `/api/v1/ai/sessions/search` | `user` |
| GET | `/api/v1/ai/suggestions` | `user` |
| GET | `/api/v1/repositories/:repository_id/ai-analyses` | `user` |
| GET | `/api/v1/repositories/:repository_id/ai-analyses/:analysis_id` | `user` |
| POST | `/api/v1/repositories/:repository_id/ai-analysis` | `user` |
| GET | `/api/v1/repositories/:repository_id/ai-context` | `user` |

## AI 代理（9）

| 方法 | 路径 | 鉴权 |
| --- | --- | --- |
| CONNECT | `/api/v2/ai/*path` | `user` |
| DELETE | `/api/v2/ai/*path` | `user` |
| GET | `/api/v2/ai/*path` | `user` |
| HEAD | `/api/v2/ai/*path` | `user` |
| OPTIONS | `/api/v2/ai/*path` | `user` |
| PATCH | `/api/v2/ai/*path` | `user` |
| POST | `/api/v2/ai/*path` | `user` |
| PUT | `/api/v2/ai/*path` | `user` |
| TRACE | `/api/v2/ai/*path` | `user` |

## 审计（14）

| 方法 | 路径 | 鉴权 |
| --- | --- | --- |
| POST | `/api/v1/audit/browse` | `user` |
| GET | `/api/v1/audit/logs` | `user` |
| POST | `/api/v1/auth/password` | `user` |
| GET | `/api/v1/permissions/allow` | `user` |
| GET | `/api/v1/permissions/check` | `user` |
| GET | `/api/v1/permissions/menus` | `user` |
| DELETE | `/api/v1/users/:user_id` | `user` |
| GET | `/api/v1/users/:user_id` | `user` |
| PATCH | `/api/v1/users/:user_id` | `user` |
| POST | `/api/v1/users/:user_id/password` | `user` |
| DELETE | `/api/v1/users/:user_id/permissions` | `user` |
| GET | `/api/v1/users/:user_id/permissions` | `user` |
| PUT | `/api/v1/users/:user_id/permissions` | `user` |
| POST | `/api/v1/users/:user_id/revoke-tokens` | `user` |

## 物料（12）

| 方法 | 路径 | 鉴权 |
| --- | --- | --- |
| POST | `/api/v1/agents/:agent_id/artifacts` | `agent-token` |
| GET | `/api/v1/agents/:agent_id/artifacts/:artifact_id/download` | `agent-token` |
| GET | `/api/v1/artifacts` | `user` |
| POST | `/api/v1/artifacts` | `user` |
| DELETE | `/api/v1/artifacts/:artifact_id` | `user` |
| GET | `/api/v1/artifacts/:artifact_id` | `user` |
| GET | `/api/v1/artifacts/:artifact_id/download` | `user` |
| POST | `/api/v1/artifacts/uploads` | `user` |
| DELETE | `/api/v1/artifacts/uploads/:upload_id` | `user` |
| GET | `/api/v1/artifacts/uploads/:upload_id` | `user` |
| PUT | `/api/v1/artifacts/uploads/:upload_id/chunks/:index` | `user` |
| POST | `/api/v1/artifacts/uploads/:upload_id/complete` | `user` |

## 软件仓库（98）

| 方法 | 路径 | 鉴权 |
| --- | --- | --- |
| GET | `/api/v1/agents/:agent_id/repository-configs` | `agent-token` |
| POST | `/api/v1/agents/:agent_id/repository-configs/:distribution_id/ack` | `agent-token` |
| GET | `/api/v1/projects/:project_id/registration-allowlist` | `user` |
| POST | `/api/v1/projects/:project_id/registration-allowlist` | `user` |
| DELETE | `/api/v1/projects/:project_id/registration-allowlist/:id` | `user` |
| GET | `/api/v1/projects/:project_id/repositories` | `user` |
| POST | `/api/v1/projects/:project_id/repositories` | `user` |
| POST | `/api/v1/projects/:project_id/repositories/batch-apply` | `user` |
| GET | `/api/v1/projects/:project_id/storage-nodes` | `user` |
| POST | `/api/v1/projects/:project_id/storage-nodes` | `user` |
| GET | `/api/v1/projects/:project_id/storage-nodes/:node_id/overview` | `user` |
| GET | `/api/v1/projects/:project_id/upstream-profiles` | `user` |
| POST | `/api/v1/projects/:project_id/upstream-profiles` | `user` |
| DELETE | `/api/v1/repositories/:repository_id` | `user` |
| GET | `/api/v1/repositories/:repository_id` | `user` |
| PATCH | `/api/v1/repositories/:repository_id` | `user` |
| POST | `/api/v1/repositories/:repository_id/checks` | `user` |
| GET | `/api/v1/repositories/:repository_id/distribution-nodes` | `user` |
| GET | `/api/v1/repositories/:repository_id/distributions` | `user` |
| POST | `/api/v1/repositories/:repository_id/distributions` | `user` |
| GET | `/api/v1/repositories/:repository_id/distributions/:distribution_id` | `user` |
| GET | `/api/v1/repositories/:repository_id/distributions/export` | `user` |
| GET | `/api/v1/repositories/:repository_id/enrollments` | `user` |
| POST | `/api/v1/repositories/:repository_id/enrollments` | `user` |
| PUT | `/api/v1/repositories/:repository_id/filters` | `user` |
| GET | `/api/v1/repositories/:repository_id/gpg-keys` | `user` |
| POST | `/api/v1/repositories/:repository_id/gpg-keys` | `user` |
| DELETE | `/api/v1/repositories/:repository_id/gpg-keys/:key_id` | `user` |
| GET | `/api/v1/repositories/:repository_id/install-sources` | `user` |
| POST | `/api/v1/repositories/:repository_id/install-sources` | `user` |
| DELETE | `/api/v1/repositories/:repository_id/install-sources/:source_id` | `user` |
| GET | `/api/v1/repositories/:repository_id/inventory/export` | `user` |
| POST | `/api/v1/repositories/:repository_id/inventory/import/confirm` | `user` |
| POST | `/api/v1/repositories/:repository_id/inventory/import/preview` | `user` |
| POST | `/api/v1/repositories/:repository_id/migrate` | `user` |
| GET | `/api/v1/repositories/:repository_id/node-artifacts` | `user` |
| POST | `/api/v1/repositories/:repository_id/node-artifacts` | `user` |
| DELETE | `/api/v1/repositories/:repository_id/node-artifacts/:artifact_id` | `user` |
| GET | `/api/v1/repositories/:repository_id/node-artifacts/:artifact_id/download` | `user` |
| GET | `/api/v1/repositories/:repository_id/node-config` | `user` |
| GET | `/api/v1/repositories/:repository_id/node-tasks` | `user` |
| POST | `/api/v1/repositories/:repository_id/package-install` | `user` |
| POST | `/api/v1/repositories/:repository_id/package-install/preview` | `user` |
| GET | `/api/v1/repositories/:repository_id/packages` | `user` |
| DELETE | `/api/v1/repositories/:repository_id/packages/:package_id` | `user` |
| POST | `/api/v1/repositories/:repository_id/packages/:package_id/delete-preview` | `user` |
| POST | `/api/v1/repositories/:repository_id/packages/:package_id/quarantine` | `user` |
| POST | `/api/v1/repositories/:repository_id/packages/:package_id/release` | `user` |
| GET | `/api/v1/repositories/:repository_id/preflight` | `user` |
| POST | `/api/v1/repositories/:repository_id/preflight` | `user` |
| POST | `/api/v1/repositories/:repository_id/publish` | `user` |
| POST | `/api/v1/repositories/:repository_id/publish-async` | `user` |
| POST | `/api/v1/repositories/:repository_id/publish-remote` | `user` |
| GET | `/api/v1/repositories/:repository_id/quarantine` | `user` |
| GET | `/api/v1/repositories/:repository_id/quarantine/history` | `user` |
| GET | `/api/v1/repositories/:repository_id/revisions` | `user` |
| POST | `/api/v1/repositories/:repository_id/revisions/gc` | `user` |
| GET | `/api/v1/repositories/:repository_id/signing-keys` | `user` |
| GET | `/api/v1/repositories/:repository_id/sources` | `user` |
| POST | `/api/v1/repositories/:repository_id/sources` | `user` |
| DELETE | `/api/v1/repositories/:repository_id/sources/:source_id` | `user` |
| PATCH | `/api/v1/repositories/:repository_id/sources/:source_id` | `user` |
| GET | `/api/v1/repositories/:repository_id/storage-distributions` | `user` |
| POST | `/api/v1/repositories/:repository_id/storage-distributions` | `user` |
| POST | `/api/v1/repositories/:repository_id/sync` | `user` |
| POST | `/api/v1/repositories/:repository_id/sync-async` | `user` |
| POST | `/api/v1/repositories/:repository_id/sync-remote` | `user` |
| GET | `/api/v1/repositories/:repository_id/sync-schedule` | `user` |
| PUT | `/api/v1/repositories/:repository_id/sync-schedule` | `user` |
| POST | `/api/v1/repositories/:repository_id/sync-schedule/pause` | `user` |
| POST | `/api/v1/repositories/:repository_id/sync-schedule/resume` | `user` |
| GET | `/api/v1/repositories/:repository_id/tasks` | `user` |
| GET | `/api/v1/repositories/:repository_id/tasks/:task_id` | `user` |
| POST | `/api/v1/repositories/:repository_id/tasks/:task_id/cancel` | `user` |
| GET | `/api/v1/repositories/:repository_id/tasks/:task_id/diagnosis` | `user` |
| GET | `/api/v1/repositories/:repository_id/tasks/:task_id/logs` | `user` |
| GET | `/api/v1/repositories/:repository_id/tasks/:task_id/logs/download` | `user` |
| POST | `/api/v1/repositories/:repository_id/tasks/:task_id/retry` | `user` |
| POST | `/api/v1/repositories/:repository_id/uploads` | `user` |
| DELETE | `/api/v1/repositories/:repository_id/uploads/:upload_id` | `user` |
| GET | `/api/v1/repositories/:repository_id/uploads/:upload_id` | `user` |
| GET | `/api/v1/repositories/:repository_id/uploads/:upload_id/chunks` | `user` |
| PUT | `/api/v1/repositories/:repository_id/uploads/:upload_id/chunks/:index` | `user` |
| POST | `/api/v1/repositories/:repository_id/uploads/:upload_id/complete` | `user` |
| POST | `/api/v1/repositories/:repository_id/uploads/:upload_id/pause` | `user` |
| POST | `/api/v1/repositories/:repository_id/uploads/:upload_id/resume` | `user` |
| GET | `/api/v1/repositories/:repository_id/validation-report` | `user` |
| DELETE | `/api/v1/storage-nodes/:node_id` | `user` |
| GET | `/api/v1/storage-nodes/:node_id` | `user` |
| PATCH | `/api/v1/storage-nodes/:node_id` | `user` |
| POST | `/api/v1/storage-nodes/:node_id/probe` | `user` |
| DELETE | `/api/v1/upstream-profiles/:profile_id` | `user` |
| GET | `/api/v1/upstream-profiles/:profile_id` | `user` |
| PATCH | `/api/v1/upstream-profiles/:profile_id` | `user` |
| GET | `/repo/:repository_id/current/*filepath` | `public` |
| HEAD | `/repo/:repository_id/current/*filepath` | `public` |
| GET | `/repo/:repository_id/revisions/:revision_key/*filepath` | `public` |
| HEAD | `/repo/:repository_id/revisions/:revision_key/*filepath` | `public` |

## 发布节点（6）

| 方法 | 路径 | 鉴权 |
| --- | --- | --- |
| POST | `/api/v1/repository-node/enroll` | `node-token` |
| GET | `/api/v1/repository-node/files` | `node-token` |
| POST | `/api/v1/repository-node/heartbeat` | `node-token` |
| POST | `/api/v1/repository-node/tasks/:task_id/commit` | `node-token` |
| POST | `/api/v1/repository-node/tasks/:task_id/heartbeat` | `node-token` |
| POST | `/api/v1/repository-node/tasks/claim` | `node-token` |

## 存储节点（3）

| 方法 | 路径 | 鉴权 |
| --- | --- | --- |
| POST | `/api/v1/storage-nodes/:node_id/install` | `user` |
| POST | `/api/v1/storage-nodes/:node_id/register` | `user` |
| POST | `/api/v1/storage-nodes/:node_id/upgrade` | `user` |

## 中继（12）

| 方法 | 路径 | 鉴权 |
| --- | --- | --- |
| GET | `/api/v1/agents/:agent_id/relay-certificates/:cert_id` | `agent-token` |
| GET | `/api/v1/projects/:project_id/relay/nodes` | `user` |
| POST | `/api/v1/projects/:project_id/relay/nodes` | `user` |
| DELETE | `/api/v1/relay/nodes/:id` | `user` |
| GET | `/api/v1/relay/nodes/:id` | `user` |
| PUT | `/api/v1/relay/nodes/:id` | `user` |
| POST | `/api/v1/relay/nodes/:id/apply` | `user` |
| GET | `/api/v1/relay/nodes/:id/certificate` | `user` |
| POST | `/api/v1/relay/nodes/:id/certificate/issue` | `user` |
| POST | `/api/v1/relay/nodes/:id/certificate/renew` | `user` |
| POST | `/api/v1/relay/nodes/:id/certificate/revoke` | `user` |
| GET | `/api/v1/relay/nodes/:id/yaml` | `user` |

## 中继访问规则（5）

| 方法 | 路径 | 鉴权 |
| --- | --- | --- |
| GET | `/api/v1/projects/:project_id/relay/acl` | `user` |
| POST | `/api/v1/projects/:project_id/relay/acl` | `user` |
| GET | `/api/v1/projects/:project_id/relay/audit` | `user` |
| DELETE | `/api/v1/relay/acl/:id` | `user` |
| PUT | `/api/v1/relay/acl/:id` | `user` |

## 入口（11）

| 方法 | 路径 | 鉴权 |
| --- | --- | --- |
| GET | `/api/v1/projects/:project_id/relay/ingress` | `user` |
| PUT | `/api/v1/projects/:project_id/relay/ingress` | `user` |
| CONNECT | `/api/v1/projects/:project_id/relay/ingress/proxy/*path` | `user` |
| DELETE | `/api/v1/projects/:project_id/relay/ingress/proxy/*path` | `user` |
| GET | `/api/v1/projects/:project_id/relay/ingress/proxy/*path` | `user` |
| HEAD | `/api/v1/projects/:project_id/relay/ingress/proxy/*path` | `user` |
| OPTIONS | `/api/v1/projects/:project_id/relay/ingress/proxy/*path` | `user` |
| PATCH | `/api/v1/projects/:project_id/relay/ingress/proxy/*path` | `user` |
| POST | `/api/v1/projects/:project_id/relay/ingress/proxy/*path` | `user` |
| PUT | `/api/v1/projects/:project_id/relay/ingress/proxy/*path` | `user` |
| TRACE | `/api/v1/projects/:project_id/relay/ingress/proxy/*path` | `user` |

## 指标（11）

| 方法 | 路径 | 鉴权 |
| --- | --- | --- |
| POST | `/api/v1/agents/:agent_id/metrics` | `agent-token` |
| GET | `/api/v1/agents/:agent_id/metrics/latest` | `user` |
| POST | `/api/v1/agents/:agent_id/topk` | `agent-token` |
| GET | `/api/v1/metrics/meta` | `user` |
| PUT | `/api/v1/metrics/meta/:metric` | `user` |
| GET | `/api/v1/metrics/tag-meta` | `user` |
| GET | `/api/v1/projects/:project_id/metrics` | `user` |
| GET | `/api/v1/projects/:project_id/metrics/names` | `user` |
| GET | `/api/v1/projects/:project_id/metrics/series` | `user` |
| GET | `/api/v1/projects/:project_id/metrics/tags` | `user` |
| GET | `/api/v1/projects/:project_id/metrics/topk` | `user` |

## 命令（10）

| 方法 | 路径 | 鉴权 |
| --- | --- | --- |
| GET | `/api/v1/agents/:agent_id/command-tasks` | `agent-token` |
| POST | `/api/v1/agents/:agent_id/command-tasks/:action_id/result` | `agent-token` |
| GET | `/api/v1/command-actions/:action_id` | `user` |
| DELETE | `/api/v1/commands/:command_id` | `user` |
| GET | `/api/v1/commands/:command_id` | `user` |
| PATCH | `/api/v1/commands/:command_id` | `user` |
| GET | `/api/v1/projects/:project_id/command-actions` | `user` |
| GET | `/api/v1/projects/:project_id/commands` | `user` |
| POST | `/api/v1/projects/:project_id/commands` | `user` |
| POST | `/api/v1/projects/:project_id/commands/:command_id/run` | `user` |

## 命令扩展（3）

| 方法 | 路径 | 鉴权 |
| --- | --- | --- |
| GET | `/api/v1/commands/builtin` | `user` |
| POST | `/api/v1/projects/:project_id/command-actions/cleanup` | `user` |
| GET | `/api/v1/projects/:project_id/command-types` | `user` |

## 运维任务（8）

| 方法 | 路径 | 鉴权 |
| --- | --- | --- |
| GET | `/api/v1/agents/:agent_id/ops-tasks` | `agent-token` |
| POST | `/api/v1/agents/:agent_id/ops-tasks/:target_id/result` | `agent-token` |
| GET | `/api/v1/ops-tasks/:task_id` | `user` |
| POST | `/api/v1/ops-tasks/:task_id/cancel` | `user` |
| POST | `/api/v1/ops-tasks/:task_id/retry` | `user` |
| GET | `/api/v1/projects/:project_id/ops-tasks` | `user` |
| POST | `/api/v1/projects/:project_id/ops-tasks` | `user` |
| POST | `/api/v1/projects/:project_id/ops-tasks/cleanup` | `user` |

## 任务查询（3）

| 方法 | 路径 | 鉴权 |
| --- | --- | --- |
| GET | `/api/v1/tasks` | `user` |
| GET | `/api/v1/tasks/:domain/:task_id` | `user` |
| POST | `/api/v1/tasks/:domain/:task_id/reconcile` | `user` |

## 诊断（10）

| 方法 | 路径 | 鉴权 |
| --- | --- | --- |
| GET | `/api/v1/agents/:agent_id/diagnosis-tasks` | `agent-token` |
| POST | `/api/v1/agents/:agent_id/diagnosis-tasks/:task_id/result` | `agent-token` |
| GET | `/api/v1/biztools` | `user` |
| GET | `/api/v1/diagnosis-tasks/:task_id` | `user` |
| POST | `/api/v1/diagnosis-tasks/:task_id/cancel` | `user` |
| POST | `/api/v1/diagnosis-tasks/:task_id/reconcile` | `user` |
| GET | `/api/v1/diagnosis-templates` | `user` |
| GET | `/api/v1/projects/:project_id/diagnosis-tasks` | `user` |
| POST | `/api/v1/projects/:project_id/diagnosis-tasks` | `user` |
| POST | `/api/v1/projects/:project_id/diagnosis-tasks/approvals` | `user` |

## 终端（7）

| 方法 | 路径 | 鉴权 |
| --- | --- | --- |
| POST | `/api/v1/agents/:agent_id/terminal-output` | `agent-token` |
| GET | `/api/v1/agents/:agent_id/terminal-work` | `agent-token` |
| POST | `/api/v1/terminal/sessions` | `user` |
| GET | `/api/v1/terminal/sessions/:session_id` | `user` |
| POST | `/api/v1/terminal/sessions/:session_id/close` | `user` |
| POST | `/api/v1/terminal/sessions/:session_id/input` | `user` |
| GET | `/api/v1/terminal/sessions/:session_id/output` | `user` |

## 告警（9）

| 方法 | 路径 | 鉴权 |
| --- | --- | --- |
| DELETE | `/api/v1/alert-rules/:rule_id` | `user` |
| PUT | `/api/v1/alert-rules/:rule_id` | `user` |
| GET | `/api/v1/alert-template-mappings` | `user` |
| GET | `/api/v1/alerts/:alert_id` | `user` |
| POST | `/api/v1/alerts/:alert_id/ack` | `user` |
| POST | `/api/v1/alerts/:alert_id/resolve` | `user` |
| GET | `/api/v1/projects/:project_id/alert-rules` | `user` |
| POST | `/api/v1/projects/:project_id/alert-rules` | `user` |
| GET | `/api/v1/projects/:project_id/alerts` | `user` |

## 通知渠道（6）

| 方法 | 路径 | 鉴权 |
| --- | --- | --- |
| GET | `/api/v1/alert-channels` | `user` |
| POST | `/api/v1/alert-channels` | `user` |
| DELETE | `/api/v1/alert-channels/:channel_id` | `user` |
| PUT | `/api/v1/alert-channels/:channel_id` | `user` |
| POST | `/api/v1/alert-channels/:channel_id/test` | `user` |
| GET | `/api/v1/alert-rule-presets` | `user` |

## 告警接收（2）

| 方法 | 路径 | 鉴权 |
| --- | --- | --- |
| POST | `/api/v1/integrations/alertmanager` | `inbound-token` |
| POST | `/api/v1/integrations/prometheus` | `inbound-token` |

## 事件（7）

| 方法 | 路径 | 鉴权 |
| --- | --- | --- |
| GET | `/api/v1/event-deliveries` | `user` |
| POST | `/api/v1/event-deliveries/:id/retry` | `user` |
| GET | `/api/v1/event-subscriptions` | `user` |
| POST | `/api/v1/event-subscriptions` | `user` |
| DELETE | `/api/v1/event-subscriptions/:id` | `user` |
| GET | `/api/v1/event-subscriptions/:id` | `user` |
| GET | `/api/v1/events/stream` | `user` |

## eBPF 遥测（3）

| 方法 | 路径 | 鉴权 |
| --- | --- | --- |
| GET | `/api/v1/projects/:project_id/bpf/histograms` | `user` |
| GET | `/api/v1/projects/:project_id/bpf/kernel-events` | `user` |
| GET | `/api/v1/projects/:project_id/bpf/kinds` | `user` |

## 漏洞管理（7）

| 方法 | 路径 | 鉴权 |
| --- | --- | --- |
| GET | `/api/v1/agents/:agent_id/vulnerabilities` | `user` |
| GET | `/api/v1/agents/:agent_id/vulnerabilities/fix-plan` | `user` |
| POST | `/api/v1/agents/:agent_id/vulnerabilities/remediate` | `user` |
| GET | `/api/v1/projects/:project_id/vulnerabilities` | `user` |
| POST | `/api/v1/projects/:project_id/vulnerabilities/scan` | `user` |
| GET | `/api/v1/projects/:project_id/vulnerabilities/scans` | `user` |
| GET | `/api/v1/projects/:project_id/vulnerabilities/summary` | `user` |

## 安全基线（5）

| 方法 | 路径 | 鉴权 |
| --- | --- | --- |
| GET | `/api/v1/agents/:agent_id/baselines` | `user` |
| GET | `/api/v1/projects/:project_id/baselines` | `user` |
| POST | `/api/v1/projects/:project_id/baselines/scan` | `user` |
| GET | `/api/v1/projects/:project_id/baselines/scans` | `user` |
| GET | `/api/v1/projects/:project_id/baselines/summary` | `user` |

## Kubernetes（1）

| 方法 | 路径 | 鉴权 |
| --- | --- | --- |
| POST | `/api/v1/agents/:agent_id/k8s-resources` | `agent-token` |

## 插件数据（3）

| 方法 | 路径 | 鉴权 |
| --- | --- | --- |
| GET | `/api/v1/agents/:agent_id/plugin-data` | `user` |
| POST | `/api/v1/agents/:agent_id/plugin-data` | `agent-token` |
| GET | `/api/v1/agents/:agent_id/plugin-groups` | `user` |

## 基础设施（6）

| 方法 | 路径 | 鉴权 |
| --- | --- | --- |
| GET | `/buildVersion` | `public` |
| GET | `/health` | `public` |
| GET | `/healthz` | `public` |
| GET | `/metrics` | `metrics-token` |
| GET | `/ping` | `public` |
| GET | `/readyz` | `public` |

## 验证（5）

| 方法 | 路径 | 鉴权 |
| --- | --- | --- |
| GET | `/api/v1/projects/:project_id/verification-tasks` | `user` |
| POST | `/api/v1/projects/:project_id/verification-tasks` | `user` |
| GET | `/api/v1/verification-tasks/:task_id` | `user` |
| POST | `/api/v1/verification-tasks/:task_id/cancel` | `user` |
| POST | `/api/v1/verification-tasks/:task_id/retry` | `user` |

## 服务账号（5）

| 方法 | 路径 | 鉴权 |
| --- | --- | --- |
| GET | `/api/v1/service-accounts` | `user` |
| POST | `/api/v1/service-accounts` | `user` |
| GET | `/api/v1/service-accounts/:id` | `user` |
| POST | `/api/v1/service-accounts/:id/revoke` | `user` |
| POST | `/api/v1/service-accounts/:id/rotate` | `user` |

## 自更新（4）

| 方法 | 路径 | 鉴权 |
| --- | --- | --- |
| GET | `/api/v1/agent-releases/manifest` | `agent-token` |
| GET | `/api/v1/agent-releases/status` | `user` |
| GET | `/api/v1/agents/:agent_id/self-update-events` | `user` |
| POST | `/api/v1/agents/:agent_id/self-update-events` | `agent-token` |

## 发布（3）

| 方法 | 路径 | 鉴权 |
| --- | --- | --- |
| POST | `/api/v1/agent-releases/artifacts` | `user` |
| GET | `/api/v1/agent-releases/artifacts/:name` | `user` |
| POST | `/api/v1/agent-releases/manifest` | `user` |

## 收藏（4）

| 方法 | 路径 | 鉴权 |
| --- | --- | --- |
| DELETE | `/api/v1/favorites` | `user` |
| GET | `/api/v1/favorites` | `user` |
| PUT | `/api/v1/favorites` | `user` |
| DELETE | `/api/v1/favorites/all` | `user` |

## 健康检查（3）

| 方法 | 路径 | 鉴权 |
| --- | --- | --- |
| GET | `/live` | `public` |
| GET | `/ready` | `public` |
| GET | `/version` | `public` |

## 配置（1）

| 方法 | 路径 | 鉴权 |
| --- | --- | --- |
| GET | `/api/v1/config/run-mode` | `user` |

## 资源（3）

| 方法 | 路径 | 鉴权 |
| --- | --- | --- |
| GET | `/api/v1/resource-providers` | `user` |
| GET | `/api/v1/resources` | `user` |
| GET | `/api/v1/resources/:resource_id` | `user` |

## OpenAPI（2）

| 方法 | 路径 | 鉴权 |
| --- | --- | --- |
| GET | `/api/v1/openapi.json` | `public` |
| GET | `/api/v1/openapi/docs` | `public` |

## 通用（2）

| 方法 | 路径 | 鉴权 |
| --- | --- | --- |
| GET | `/` | `user` |
| GET | `/api/v1/ping` | `user` |
