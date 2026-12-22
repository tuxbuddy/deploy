#!/usr/bin/env bash
# 从兄弟仓库 manage-service 的源码生成网站参考页：
#   website/docs/reference/api-overview.md   REST 路由分组总览
#   website/docs/reference/data-model.md     数据表清单（AutoMigrate / TableName）
# 产物入库提交；API/模型变更后在 deploy 仓库手动重跑本脚本。
# 用法：./scripts/gen-reference.sh   （需要 ../manage-service 存在）
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SVC="$ROOT/../manage-service"
[ -d "$SVC" ] || { echo "缺少 ../manage-service" >&2; exit 1; }
DEST="$ROOT/website/docs/reference"
mkdir -p "$DEST"

python3 - "$SVC" "$DEST" <<'PYEOF'
import collections, glob, json, re, sys

svc, dest = sys.argv[1], sys.argv[2]

# ---------- 数据模型 ----------
# 结构体清单来自 migrate.go 的 AutoMigrate（权威集合）；
# 表名 = TableName 覆盖（若有）否则 GORM 默认命名 snake_case + 复数 s
src = open(f'{svc}/internal/repo/db/migrate.go').read()
models = re.search(r'func schemaModels\(\) \[\]any \{(.*?)\n\}', src, re.S)
if not models:
    sys.exit('找不到 schemaModels()，请检查 manage-service 的迁移入口')
structs = re.findall(r'^\s*&model\.(\w+)\{\}', models[1], re.M)
def snake(name):
    s = re.sub(r'([A-Z]+)([A-Z][a-z])', r'\1_\2', name)   # 初始ism：IPMapping→IP_Mapping
    s = re.sub(r'([a-z0-9])([A-Z])', r'\1_\2', s)          # 常规驼峰
    return s.lower()
override = {}
for f in glob.glob(f'{svc}/internal/repo/db/model/*.go'):
    src2 = open(f).read()
    # 兼容 (Type) / (name Type) / (name *Type) 三种接收者
    for m in re.finditer(r'func \((?:\w+\s+\*?)?(\w+)\)\s*TableName\(\) string \{\s*return "([a-z0-9_]+)"', src2):
        override[m.group(1)] = m.group(2)
def plural(s):
    if s.endswith('data') or s.endswith('ies'):
        return s                       # 不可数/已复数
    if s.endswith('y') and s[-2:-1] not in 'aeiou':
        return s[:-1] + 'ies'          # hierarchy→hierarchies
    if s.endswith(('s', 'x', 'z', 'ch', 'sh')):
        return s + 'es'                # patch→patches
    return s + 's'
def table_of(st):
    if st in override:
        return override[st]
    return plural(snake(st))
tables = sorted({table_of(st) for st in structs})
if not tables or len(tables) != len(structs):
    sys.exit('领域模型表为空或表名重复，请核对 schemaModels()')
by = collections.OrderedDict([
    ('用户与权限', lambda t: t in {'users', 'projects', 'project_members', 'user_permissions', 'user_favorites', 'audit_logs'}),
    ('认证与会话', lambda t: t.startswith(('user_session', 'auth_', 'oidc_')) or t in {'service_accounts', 'approval_credentials'}),
    ('主机与资产', lambda t: t.startswith(('agent_', 'instance_')) or t in {'agents', 'agent_register_tokens', 'agent_certificates', 'clusters', 'instance_ip_mappings', 'instance_packages', 'instance_patches', 'instance_plugins', 'instance_system_args', 'instance_plugin_data', 'business_hierarchies', 'departments'}),
    ('软件仓库', lambda t: t.startswith(('repository', 'repositories', 'upstream'))),
    ('中继', lambda t: t.startswith('relay_')),
    ('安全检查', lambda t: t.startswith(('vuln', 'baseline_'))),
    ('告警与订阅', lambda t: t.startswith(('alert_', 'event_'))),
    ('运维与命令', lambda t: t.startswith('terminal_') or t in {'commands', 'command_actions', 'ops_tasks', 'ops_task_targets', 'diagnosis_tasks', 'verification_tasks'}),
    ('物料', lambda t: t.startswith('artifact')),
    ('监控与 AI', lambda t: t.startswith(('metric', 'ai_', 'bpf_'))),
])
grouped = set()
lines = ['# 数据模型参考', '', '由 `scripts/gen-reference.sh` 从 manage-service 的 `schemaModels()` 和 GORM 表名生成。迁移锁和数据修复记录属于迁移工具内部表，未计入领域模型。', '']
for name, pred in by.items():
    sel = [t for t in tables if pred(t) and t not in grouped]
    if not sel:
        continue
    grouped.update(sel)
    lines.append(f'## {name}（{len(sel)}）')
    lines.append('')
    lines.append('| 表 | 说明 |')
    lines.append('| --- | --- |')
    zh = {
        'user_sessions': '用户会话', 'oidc_logout_jtis': 'OIDC 退出通知去重',
        'auth_login_throttle': '登录限流', 'auth_cache_generations': '认证缓存版本',
        'service_accounts': '服务账号', 'approval_credentials': '审批凭据',
        'agent_selfupdate_events': 'Agent 自更新事件', 'agent_presence_states': 'Agent 在线状态',
        'instance_disks': '磁盘', 'instance_nics': '网卡', 'instance_pci': 'PCI 设备', 'instance_users': '主机用户',
        'repository_control_leases': '仓库控制租约', 'diagnosis_tasks': '诊断任务', 'verification_tasks': '验证任务',
        'terminal_inputs': '终端输入', 'terminal_outputs': '终端输出', 'terminal_sessions': '终端会话',
        'alert_rules': '告警规则', 'alert_instances': '告警实例', 'alert_channels': '通知渠道',
        'event_deliveries': '事件投递', 'event_subscriptions': '事件订阅',
        'baseline_findings': '基线检查结果', 'baseline_scan_runs': '基线扫描记录',
        'vuln_advisories': '漏洞公告', 'vuln_scan_runs': '漏洞扫描记录', 'vulnerability_findings': '漏洞发现记录',
        'relay_nodes': '中继节点', 'relay_ingress_configs': '中继入口配置', 'relay_certificates': '中继证书',
        'relay_acl_rules': '中继访问规则', 'relay_open_events': '中继连接事件',
        'bpf_histogram_buckets': '直方图区间', 'bpf_histogram_rollups': '直方图聚合',
        'bpf_histogram_samples': '直方图样本', 'bpf_kernel_events': '内核事件',
        'metric_catalog': '指标目录', 'metric_latest': '最新指标', 'metric_rollups': '指标聚合',
        'metric_rollup_states': '指标聚合进度',
        'users': '用户', 'projects': '项目', 'project_members': '项目成员',
        'user_permissions': '用户权限覆盖', 'user_favorites': '收藏', 'audit_logs': '审计日志',
        'agents': '受管主机', 'agent_register_tokens': '一次性注册令牌', 'agent_certificates': 'Agent 证书与吊销',
        'clusters': '集群', 'instance_ip_mappings': '实例 IP 映射', 'instance_packages': '软件包清单',
        'instance_patches': '资产补丁信息', 'instance_plugins': '插件实例状态', 'instance_system_args': '系统参数',
        'instance_plugin_data': '插件上报数据', 'business_hierarchies': '业务层级', 'departments': '部门',
        'commands': '命令（内置 + 项目自定义）', 'command_actions': '命令执行记录', 'ops_tasks': '运维任务',
        'ops_task_targets': '运维任务目标', 'artifacts': '物料 CAS', 'artifact_uploads': '物料上传会话',
        'artifact_chunks': '物料分片', 'metric_samples': '指标样本', 'metrics_description': '指标元数据',
        'metrics_tag_info': '指标标签', 'ai_sessions': 'AI 会话', 'ai_messages': 'AI 消息',
        'ai_attachments': 'AI 附件', 'repositories': '软件仓库', 'upstream_sources': '上游源',
        'repository_tasks': '仓库任务', 'repository_packages': '仓库包', 'repository_revisions': '发布版本',
        'repository_distributions': '分发（agent 绑定）', 'repository_ai_analyses': '仓库 AI 分析',
        'repository_node_artifacts': '节点制品', 'repository_task_logs': '任务日志',
        'repository_sync_schedules': '同步计划', 'repository_gpg_keys': 'GPG 密钥',
        'repository_uploads': '包上传会话', 'repository_upload_chunks': '包上传分片',
        'repository_storage_nodes': '存储节点', 'repository_preflight_records': '节点预检',
        'repository_node_enrollments': '发布节点注册',
        'repository_registration_allowlists': '节点注册白名单', 'repository_upstream_profiles': '上游画像',
        'repository_node_install_sources': '节点安装源（项目级）',
        'repository_node_registration_allowlists': '节点注册白名单',
        'repository_storage_distributions': '存储分发', 'repository_node_tasks': '发布节点任务队列',
        'repository_quarantine_records': '隔离区记录',
    }
    for t in sel:
        lines.append(f'| `{t}` | {zh.get(t, "")} |')
    lines.append('')
rest = [t for t in tables if t not in grouped]
if rest:
    lines.append('## 其他')
    lines.append('')
    lines.extend(f'- `{t}`' for t in rest)
    lines.append('')
# ---------- API 总览 ----------
# 以服务端导出清单为准，保留路由分组前缀、通配符、鉴权方式和注册方法。
with open(f'{svc}/docs/routes.json') as source:
    manifest = json.load(source)
routes = manifest['routes']
if not routes or len(routes) != manifest['summary']['total']:
    sys.exit('路由清单数量不一致，请先重新导出 manage-service/docs/routes.json')
if len({(r['method'], r['path']) for r in routes}) != len(routes):
    sys.exit('路由清单中存在重复的方法和路径')

domains = {
    'auth': '认证', 'oidc': 'Zeus 登录与退出', 'org': '组织', 'project': '项目',
    'ark': 'Ark 权限', 'asset_context': '资产归属', 'instance': '实例',
    'agent': '受管主机', 'agentca': 'Agent 证书', 'agent_register_tokens': '注册令牌',
    'ai': 'AI', 'ai_proxy': 'AI 代理', 'audit': '审计', 'artifact': '物料',
    'repository': '软件仓库', 'repository_node': '发布节点', 'storage_node_access': '存储节点',
    'relay': '中继', 'relay_acl': '中继访问规则', 'ingress': '入口', 'metric': '指标',
    'command': '命令', 'command_extras': '命令扩展', 'ops': '运维任务', 'task_query': '任务查询',
    'diagnosis': '诊断', 'terminal': '终端', 'alerts': '告警', 'alert_channels': '通知渠道',
    'alert_inbound': '告警接收', 'events': '事件', 'bpf_telemetry': 'eBPF 遥测',
    'vuln': '漏洞管理', 'baseline': '安全基线', 'k8s': 'Kubernetes', 'plugin_data': '插件数据',
    'infra': '基础设施', 'verification': '验证', 'serviceaccount': '服务账号',
    'selfupdate': '自更新', 'release': '发布', 'favorite': '收藏', 'health': '健康检查',
    'config': '配置', 'resources': '资源', 'openapi': 'OpenAPI', 'common': '通用',
}
groups = collections.defaultdict(list)
for route in routes:
    groups[route['domain']].append(route)

out = [
    '# Manage HTTP API 总览', '',
    f'本页列出 **{len(routes)}** 条路由，按服务端的功能域分组。来源为 [manage-service 路由清单](https://github.com/tuxbuddy/manage-service/blob/main/docs/routes.json)，由 `scripts/gen-reference.sh` 生成。', '',
    '- `user` 表示需要用户身份。控制台使用 Cookie 会话，权限还受项目、部门和角色限制。',
    '- `public` 表示跳过通用用户会话检查。登录、回调和退出仍有各自的校验，详见 [Zeus 与双应用退出](../guide/20-zeus-sso.md)。',
    '- `ark-token` 仅供 Ark 服务端向 Manage 查询授权。其他 `*-token` 接口也需使用对应的专用凭据。',
    '- 表中包含内部接口和按配置启用的路由。升级旧客户端请参阅[旧协议迁移说明](../guide/legacy-compat.md)。', '',
]
for key in list(domains) + sorted(groups.keys() - domains.keys()):
    if key not in groups:
        continue
    items = groups[key]
    out.extend([f'## {domains.get(key, key)}（{len(items)}）', '', '| 方法 | 路径 | 鉴权 |', '| --- | --- | --- |'])
    for r in sorted(items, key=lambda r: (r['path'], r['method'])):
        out.append(f"| {r['method']} | `{r['path']}` | `{r['auth']}` |")
    out.append('')

for page, content in [('api-overview', out), ('data-model', lines)]:
    with open(f'{dest}/{page}.md', 'w') as output:
        output.write('\n'.join(content).rstrip() + '\n')
print(f'data-model: {len(tables)} 表，api-overview: {len(routes)} 路由')
PYEOF
echo "生成完成 $DEST"
