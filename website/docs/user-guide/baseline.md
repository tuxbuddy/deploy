# 安全基线

`/manage/security-baseline` 展示主机安全基线核查面（安全防护 epic 一期，
TuxBuddy#35 / manage-service#116）：节点侧 `baseline-scanner` 插件执行只读
核查，只上报不合规项，控制面按「最新完整批次」对账入库。与「漏洞管理」
互补——漏洞管"软件有没有洞"，基线管"系统配置是否符合安全基准"。

## 工作方式

1. 插件在节点本地按 **D1 决策双引擎探测**执行扫描（照 ebpf-sensor 原则：
   实测探测，不按内核版本猜测）：
   - **OpenSCAP + SSG 优先**：`oscap` 二进制存在且 scap-security-guide
     datastream 可读即用，默认跑 CIS profile（候选序列
     cis → cis_level1_server → common，按序试跑首个可用者）；只收集
     result=fail 的规则项。
   - **Lynis 兜底**：SSG 缺失或过老（如 CentOS 7）时落捆绑 Lynis
     （锁版本随包分发，GPLv3），解析 warning（→高危）与 suggestion（→中危）。
2. 发现经 `data_type=45` 上报，控制面按 `(节点, 基线项, 引擎)` 对账：
   新增插入、仍在刷新 last_seen、缺席 resolved。双引擎规则体系互不覆盖，
   各自独立对账。
3. 扫描全过时插件推送**空批次**（附引擎标记）= 该引擎全量清白，已有
   发现自动转「已整改」。

### 发行版支持面（epic D1/D2/D3 定案 + 2026-12-20 容器实跑校准）

| 档 | 系统 | 基线引擎 |
| --- | --- | --- |
| oscap+SSG | RHEL 9 / CentOS 9 / Rocky 9 / Alma 9 / OpenCloudOS 9（SSG 内容包仅在 RHEL 系官方仓存在；Rocky 实测只发 `ssg-rl9-ds.xml` 短名，插件候选序列自动选中发行版专属 content） | oscap+SSG |
| Lynis 兜底 | Ubuntu 24.04/26.04（openscap-scanner 在而 scap-security-guide 官方包不存在，已核 packages.ubuntu.com）、Debian 12/13（两者皆无） | Lynis |
| unsupported | 双引擎都缺席（Lynis 捆绑未执行时） | 结构化降级 + reason |

容器实跑记录（2026-12-20）：Rocky 9 全链路 5 条 CIS fail 正确收集（ID/标题/
严重度/修复建议）；CentOS 7 落 Lynis 兜底 35 条；Debian 12 双缺席 unsupported
exit 1；Ubuntu 24.04 有 oscap 无 SSG 时探测正确拒绝（不因二进制在就宣称可用）。

**D1 决策（已定案）**：双引擎探测顺序 oscap+SSG 优先、Lynis 兜底——RHEL 系
是 OpenSCAP 主场（CIS 映射精确、官方维护，且 SSG 内容包只在 RHEL 系官方
存在），Lynis 纯 shell 零依赖做通用兜底；`engine: oscap|lynis` 可显式钉死
（探测失败结构化 unsupported，不静默换引擎）。探测原则 = 实测不猜：
oscap 二进制**和** datastream 内容都在场才算可用。

**D2 决策（已定案）**：RHEL 8（kernel 4.18）等中代内核**不提供** Falco
classic driver——per-kernel 构建 + kernel-devel 在离线机房不现实，运行时
检测降级为 auditd 规则面（二期 `security-sensor` 交付，基线不受影响）。

**D3 决策（已定案）**：CentOS 7 / RHEL 7（kernel 3.10，已 EOL）只承诺
基线扫描 + auditd 基本面，不承诺运行时检测；插件侧显式降级并标注原因，
不静默。

## 扫描开关（全部缺省关）

三层默认关：节点侧插件清单 `enable: false`（agent 不拉起）→ 插件配置
`baseline_scanner.enabled: false`（拉起也不执行）→ 控制面触发开关
`baseline.scan_enabled: false`（不触发、零后台任务）。

| 配置 | 环境变量 | 缺省 | 说明 |
| --- | --- | --- | --- |
| `baseline.scan_enabled` | `BASELINE_SCAN_ENABLED` | false | 控制面触发总开关；关闭时列表/统计接口不受影响 |
| `baseline.scan_interval_hours` | `BASELINE_SCAN_INTERVAL_HOURS` | 0 | 定时扫描周期（小时）；0 = 仅手动。**热启用需重启**（多副本走领导门） |

「立即扫描」按钮在未启用时禁用并提示；手动触发需要项目管理员权限；
同项目已有进行中的扫描时拒绝重复触发。触发走既有运维任务通道
`plugin_action`（节点侧扫描可达数十分钟，发现异步到账）。

## 显式不做（划出范围）

- **k8s 集群基线（kube-bench）**：不进 manage——kube-bench 标准姿势需要
  集群 RBAC/kubeconfig，违反控制面「类型上不持有集群凭据」的硬边界
  （manage-service k8s 域判据 2）；节点模式只能出残缺基线（worker 节点
  无控制面配置文件可查）且 manage 无 k8s API 连接无法选准 profile。
  若未来有"k8s 节点自身加固"诉求，最小可行面是 kube-bench node profile
  子集作插件可选 profile。
- **镜像扫描**：已在 CVE 能力划出范围（TuxBuddy#32），本页不重复。

## 与其他能力的关系

- **漏洞管理**：相邻页面（`/manage/security`）管软件漏洞；两页数据独立
  （漏洞走 OSV/OCSA 匹配，基线走插件上报），互不影响。
- **运维任务**：触发的 `plugin_action` 任务在「命令与运维 → 运维任务」
  可见；插件默认关时节点会如实在任务回执里报插件缺席。
- **运行时检测（二期）**：`security-sensor`（Falco tier A / auditd tier B /
  显式降级 tier C）与「安全事件」页为二期交付，见 TuxBuddy#35。
