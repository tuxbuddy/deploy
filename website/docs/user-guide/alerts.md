# 告警中心

`/manage/alerts` 三组页签：告警实例 / 告警规则 / 通知渠道。规则由评估引擎按
`ALERT_EVAL_INTERVAL_SEC`（缺省 60s）周期评估；命中去重（同规则 + 同节点只保留
一条开口告警）、冷却防风暴（缺省 30 分钟，规则可配）。

## 规则

三类触发源：

- **metric**（指标阈值）：窗口内按比较符判定——`above`（超阈）/ `below`（跌破）/
  `growth`（末样本 − 首样本）。判定在存储层聚合（行数 = 节点数，无原始行数上限，
  全部窗口样本参与）。可选「持续成立」语义：`ALERT_METRIC_RULE_SUSTAINED=true`
  时 above 要求窗口内全部样本超阈、below 要求全部低于阈值（缺省关 = 任一样本
  命中即触发）。
- **event**（内核事件计数）：窗口内按 kind 聚合计数 ≥ 阈值。
- **histogram**（eBPF 直方图分位）：持续窗口切片全部命中 + 证据充分性下限。

规则可联动限时诊断（`auto_diagnose` + 全局 `ALERT_AUTODIAG_ENABLED` 双门控；
高危模板不允许自动下发），命中时挂结构化证据（指标样本 + 内核事件
event_id/artifact_ref）供控制台回溯。

## 自动恢复

`ALERT_AUTO_RESOLVE=true`（缺省关）时，规则型告警连续 2 轮评估未再命中即自动
resolved 并走恢复通知；外部入站告警不受影响。

## 通知渠道

超管在「通知渠道」页签管理（全局配置）：webhook / 邮件（SMTP）/ 钉钉 / 企微 /
飞书。触发与恢复都推送到全部启用渠道；`ALERT_WEBHOOK_URL` 继续作为额外 webhook。

- 邮件安全模式三态：`starttls`（缺省，587）/ `tls`（隐式 TLS，465）/ `none`；
  每封邮件 15 秒预算，黑洞服务器不会拖住服务。
- 通用 webhook 只看 HTTP 状态码；IM 渠道按业务码（`errcode`/`code`）判定。
- 密钥字段列表脱敏展示，更新时提交占位符 = 保留原值。

## 通知可靠性（全部缺省关 = 同步单次旧行为）

| 环境变量 | 缺省 | 说明 |
| --- | --- | --- |
| `ALERT_NOTIFY_ASYNC` | false | 通知走有界队列 + worker 池，渠道慢/挂死不拖住评估与页面操作 |
| `ALERT_NOTIFY_WORKERS` | 2 | worker 数（≤8） |
| `ALERT_NOTIFY_RETRY` | false | 失败指数退避重试（1s/2s/4s），仍失败落 `notify_error` |
| `ALERT_NOTIFY_RATE_PER_MIN` | 0 = 不限 | 每渠道每分钟上限（群机器人平台配额保护） |
| `ALERT_NOTIFY_AGGREGATE` | false | 同轮同规则多节点命中合并成一条通知（含节点数与前 10 主机名） |
