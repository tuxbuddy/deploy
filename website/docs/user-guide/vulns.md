# 漏洞管理

`/manage/security` 展示 CVE 发现面（TuxBuddy#32 分期 1）：基于节点已上报的软件包
清单（`instance_packages`）在控制面集中匹配漏洞库（[OSV.dev](https://osv.dev)），
漏洞库本身**从不下发节点**——agent 零参与、relay 多跳场景不受影响。

## 工作方式

1. 节点 agent 上报包清单（既有 inventory 链路，rpm/deb 双格式）。
2. 控制面把每个包的 `(生态系统, 包名, 版本)` 三元组批量发给 OSV `querybatch`
   （≤500 条/批，429/5xx 自动退避重试），由 OSV 服务端做版本区间判定。
3. 结果与存量发现**对账**：新增插入、仍在刷新 last_seen、消失（包升级后）标记
   resolved——同一节点同一漏洞同一版本永远只有一行。

### 发行版支持面

| OS family | OSV 生态 | 说明 |
| --- | --- | --- |
| ubuntu | `Ubuntu:24.04` | os-release 完整版本号 |
| debian | `Debian:12` | os-release 完整版本号 |
| rocky | `Rocky Linux:9` | 取主版本号 |
| almalinux | `AlmaLinux:9` | 取主版本号 |
| centos / opencloudos / kylin / rhel | — | **显式不扫**（扫描记录里记 skip 理由，不是静默漏报） |

OpenCloudOS 的公告源（OCSA / CSAF v2 API）接入见
[tuxbuddy/manage-service#113](https://github.com/tuxbuddy/manage-service/issues/113)。

严重度取 OSV 公告的 `database_specific.severity`，归一为
严重 / 高危 / 中危 / 低危 / 未知五档；公告缺失时落「未知」，不做本地 CVSS 算分。

## 扫描开关（全部缺省关）

| 配置 | 环境变量 | 缺省 | 说明 |
| --- | --- | --- | --- |
| `vuln.scan_enabled` | `VULN_SCAN_ENABLED` | false | 扫描总开关；关闭时不外呼 OSV、零后台任务 |
| `vuln.scan_interval_hours` | `VULN_SCAN_INTERVAL_HOURS` | 0 | 定时扫描周期（小时）；0 = 仅手动。**热启用需重启**（多副本走领导门） |
| `vuln.osv_api_url` | `VULN_OSV_API_URL` | 官方地址 | 离线/代理部署可指向自建 OSV 镜像 |
| `vuln.max_packages_per_agent` | `VULN_MAX_PACKAGES_PER_AGENT` | 2000 | 单节点参与匹配的包数上限（超出截断并记入扫描任务） |

列表 / 统计 / 扫描历史接口不受开关影响；`立即扫描` 按钮在未启用时禁用并提示。
手动触发需要项目管理员权限；同项目已有进行中的扫描时拒绝重复触发。

## 修复下发（分期 2，全部缺省关）

「修复计划」按节点把未修复发现**按包聚合**（关联 CVE / 修复版本 / 等价命令预览，
dnf 系节点预览 `dnf install -y -- …`、deb 系预览 `apt-get install -y -- …`）。
确认后走既有运维任务通道 `package_install` 下发（安装仓库内最新可用包——固定版本
依赖软件仓已同步到含修复的上游，安全更新源可在「软件仓库 → 上游源」用多发行版
内置模板配置）。

| 配置 | 环境变量 | 缺省 | 说明 |
| --- | --- | --- | --- |
| `vuln.remediation_enabled` | `VULN_REMEDIATION_ENABLED` | false | 修复下发总开关；开启后仍需控制台对每次下发**显式确认**（双门控，照 `ALERT_AUTODIAG` 模式） |

门控语义：

- 下发需要项目管理员权限（运维任务通道内再校验一次）；
- 只接受选中节点自己的 open 发现（跨节点 / 已解决发现混入会被拒绝）；
- 包名与仓库域 `package_install` 同口径校验（防 shell 注入）。

## 与其他能力的关系

- **告警中心**：发现面当前不产生告警实例；如需「新发现 Critical 即告警」，走
  告警中心外部入站（`/integrations/alertmanager`）接自建扫描器即可。
- **运维任务**：修复任务在「命令与运维 → 运维任务」可见、可重试；下发后
  重新扫描，对应发现会自动转「已解决」。
- **软件仓库**：修复依赖节点可达含修复版本的上游源（内置模板已覆盖
  OpenCloudOS / CentOS Stream / Rocky / Alma / EPEL / 麒麟 V10 / Ubuntu / Debian）。
