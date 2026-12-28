# 安全事件演练与停用核对

值班时先确认节点是否具备观测能力，再判断台账为何没有记录。设备缺少引擎、当前人员无权、服务停用、时间窗内没有事件是四种不同状态。空表不能证明系统安全。

**当前候选未交付运行时检测。** [0.4.3-rc.1 的构件清单](https://github.com/tuxbuddy/deploy/blob/e24f4a341b906a82491f5e984f1968c95b9b1002/releases/candidate.json) 固定了 [manage-plugins v0.2.0](https://github.com/tuxbuddy/manage-plugins/tree/b32677ab576eef64aec79cc4867ed03dc6e16a34)。该版本源码中没有 security-sensor。下文使用后续插件、隔离容器和离线界面，不能据此修改生产配置或扩大支持范围。

## 从事件查告警

从 [C06 浏览器演练目录](https://github.com/tuxbuddy/manage-frontend/tree/cdcb5bd3fdf4e171572b13e85a1dce48b98c6a59/review/c06) 所在仓库打开 `review/c06/index.html`，保留上级目录的样式文件。无需连接集群或登录。

1. 选择“查看授权样例”，按规则 `fixture.alpha` 筛选。S101 与 S104 各有一条记录。S104 虽然晚到 60 秒，仍按发生时间排列。
2. 打开 S101，查看授权字段和关联告警。事件为 high，现有外部告警通道把它显示为 warning。回到原事件，再看 S102 和 S103，它们没有告警链接。
3. 切到无权限或未启用，原详情应清空。切到节点能力不足，node-d 应提示缺引擎。没有更多权限时只按既有流程查基线，不借告警编号越权查其他项目。

[同批输入](https://github.com/tuxbuddy/manage-plugins/blob/b658f60d116a057f1a1c890b5c0919df815367d0/security-sensor/testdata/c06/samples.json) 共 12 条，测试台账保留 5 条，去除 2 次重复，5 条无效。两项条件都满足才进入测试告警，即台账和告警开关均启用且原始级别至少为 high。既有服务产生 3 条告警，整批重投没有新增。ops 仅可见 4 条事件和 2 条告警。S105 属于另一个项目，浏览器输入已裁剪。

## 物料、开关和档位

| 核查对象 | 本轮依据与结果 |
| --- | --- |
| 插件和配置 | [后续插件 b658f60](https://github.com/tuxbuddy/manage-plugins/tree/b658f60d116a057f1a1c890b5c0919df815367d0/security-sensor) 清单 v1.0.0。外层 `enable` 关时不调度，内层 `security_sensor.enabled` 关时不探测、不采集。独立配置同样默认关。严格解析、未知键拒绝与四种组合已核对 |
| 构建物 | Go 1.27.5，Linux arm64 实验二进制 SHA-256 为 `62d5557efd1d9182088230e2574a0fd349c33b25ce4d438b8544f90b10bdc3a8`。amd64 只做交叉编译。摘要只指本次构建，未发布 |
| A 档 | 依赖 Falco，按插件配置选择显式路径、捆绑目录或可执行路径。需 BTF 与可执行程序。未提供可验收的引擎与规则版本、双架构制品和摘要 |
| B 档 | 依赖平台提供的 auditd、auditctl 和 ausearch。需确认进程、工具版本、实际格式及已批准规则。未验收发行版包、规则版本或摘要 |
| C 档与受限节点 | 缺少能力时说明原因，停止采集，等待复测。C 档状态不能伪造成事件。原生 Agent 未自动上报本样本，手工封装的 46 按 metrics 分类。现有服务拒绝该类型 |
| 服务和检索 | 仅在测试内模拟台账及告警两个独立开关。没有可部署的新键，保持现有服务配置，避免在严格解析时引入未知项。未开放产品路由 |

### 分档记录

[A、B、C 的选择依据](https://github.com/tuxbuddy/manage-plugins/blob/b658f60d116a057f1a1c890b5c0919df815367d0/security-sensor/testdata/c06/README.md) 与[原内核矩阵](https://github.com/tuxbuddy/deploy/blob/e24f4a341b906a82491f5e984f1968c95b9b1002/scripts/ci/kernel-matrix-tiers.yaml) 分开记录。B03 虚拟机的内核遥测结果不能代替安全引擎运行记录。

| 内核和架构 | 核验方式 | 结论 |
| --- | --- | --- |
| LinuxKit 7.0.14 arm64 | 断网、只读、低权限容器运行插件，两个状态各采 63 点 | 仅内层关闭及缺 Falco 降级，峰值 RSS 为 4.328 和 4.527 MiB。首次采样后五分钟 CPU 增量低于计量分辨率。输出 0 字节，正常退出 |
| Ubuntu 24.04，6.8，amd64 与 arm64 | A 档条件模拟，分别保留真机验收位 | 真实加载、规则效果与开销未测 |
| RHEL 8 系，4.18，amd64 | B 档条件模拟，含工具缺失与服务停止 | 真机、规则、格式及开销未测 |
| RHEL 8 系，4.18，arm64 | 待独立试验 | 未测，不从 amd64 推断 |
| 3.10 与未知版本 | C 档条件模拟，不推断架构 | 实机拒绝、回收和开销未测 |

## 升级、复核与退出

上线前逐架构核对宿主、插件、配置、引擎、规则及可信制品摘要。先校验发货清单和独立配置，再在获准的隔离节点验证三档、审计、去重、升级和回滚。记录信号数量、丢失、重复、积压、峰值内存、五分钟单核 CPU、已复核事件与误报分母。没有标注过的现场事件，误报率仍未测。

发现跨项目可见、重复告警、收不到停用或无法审计时，停止试验。停止新告警和入账，撤销排队任务，关闭调度与插件内开关，确认无残留子进程、无后续输出。清除临时视图和专用实验资源，按保留要求保存审计。核对原基线和告警入口仍可使用。不得删除平台已有规则或数据。

[宿主开销记录](https://github.com/tuxbuddy/manage-agent/blob/2f20a1d5f0c50f0c181cf167a7e024a999da3ca5/docs/reports/c06/README.md) · [服务端权限、审计与重复回放](https://github.com/tuxbuddy/manage-service/blob/c21315fd76807af4df52e2fb62aab287f4092354/internal/app/testdata/c06/README.md) · [实机跟踪 #52](https://github.com/tuxbuddy/deploy/issues/52)
