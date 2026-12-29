# 面板候选 0.4.3-rc.1 的交付核验

**2026-12-28 UTC · 这次没有可新增分发的组合。** 两版服务镜像均未通过原锁检查。对已安装的面板保留原配置、可用镜像和停写备份，不据此升级或自动回退。没有引入新版本号，也没有修改两份锁、兼容配对或部署默认值。

[交付任务 #57](https://github.com/tuxbuddy/deploy/issues/57) · [版本与摘要](release.md) · [镜像复核及复跑](https://github.com/tuxbuddy/deploy/blob/cbbc92b001cfb4fd186023356f8e7cf2d3ea8f52/docs/reports/c03/rebuild.md) · [组织证据 C09](https://github.com/tuxbuddy/TuxBuddy/blob/bc9601f68bbedc834c1cc58d89f632df8a67c899/docs/plans/2027/phase-c-p0.md)

## 各种部署能交给谁使用

| 部署范围 | 结论 | 已验证的边界 | 再次评估的条件 |
| --- | --- | --- | --- |
| 无 AI 单机 | 仅限试点 | 已持有且核验过的 Linux ARM64、Compose、SQLite 隔离副本可复查 A10。缺失原镜像时停止 | 用独立编号重新锁定可复现镜像，补复测、权限和索引修复，同组重做新装、迁移与两种回退 |
| 集中部署 | 仅限试点 | 专用测试机可重放千节点模拟流量、核对三副本接管。两种数据库各两轮，另测失联 | 修复切换期写入失败与突发超标，补领取确认，核验实际告警渠道，补真实主机清点，换独立负载机复测 |
| 跨节点高可用 | 暂缓 | 独立卷上的文件在对端不可见，停机后须恢复。共用宿主目录不能证明机器失效后可用 | 用目标存储验证跨副本一致、恢复后一致、发布包可读、数据库最坏丢失窗口和稳定流量 |
| 可选联动 | 暂缓 | 演练只运行管理服务和控制台。新组合不承诺跨产品跳转、自动建议或安全事件采集 | 各项接口、身份、分发依据和实测分别通过后再议。停用时仍能人工诊断和复测 |

“仅限试点”指限定条件下的隔离验证。公开分发、生产变更和用户试用均未获放行。可以承诺的新安装组合为零。原组件独立维护和已有历史发布记录不变。

## 使用的是哪些字节

| 输入 | 历史重建 0.4.2-replay.1 | 候选 0.4.3-rc.1 |
| --- | --- | --- |
| 服务与控制台 | v0.4.2 / v0.6.0 | v0.9.0 / v0.7.0 |
| 宿主与插件 | 04c5d74 与树内采集器 | 3fd5fa4 与 manage-plugins v0.2.0，四个宿主模块各自固定 |
| 锁 SHA-256 | `b1e8bd2dab56ae231f280b5199baad8d99d2404f441f5fd66c05c01eb3c566a0` | `4269ca2d5758ad17aabdfade2ebcfb00e030672ca38259eb4c04a7f903e400ee` |
| BuildKit 0.34.2 服务配置摘要前 12 位 | 期望 `8404af521ea4`，得到 `c131419f2bdc` | 期望 `fada6cac1ee4`，得到 `7b57677111f6` |

[来源及输入记录](https://github.com/tuxbuddy/deploy/blob/cbbc92b001cfb4fd186023356f8e7cf2d3ea8f52/docs/reports/c03/inputs.json) 中 11/11 组源码归档和 8/8 份公开附件摘要相符。历史发布标签没有保存当时的 OCI 摘要。控制台配置摘要两组均相符，服务镜像 0/2。打包在服务镜像检查处拒绝。固定导出时间后，本机和独立 ARM64 作业各两次得到一致的新摘要，仍与旧锁不符。见[四轮构建记录](https://github.com/tuxbuddy/deploy/blob/cbbc92b001cfb4fd186023356f8e7cf2d3ea8f52/docs/reports/c03/rebuilds.json)。不要覆盖旧锁、重打历史标签或分发失败目录。

候选 `agent_control_plane` 与 `control_api` 仍是 HTTP v1，两个 `verified_pairs` 都为空。A10 仅覆盖下列小库路径。C01 与 C02 首轮固定同一个 v0.9.0 服务二进制，各自更换拓扑和数据库，不能拿来补录面板兼容表。v0.9.0 不包含[复测校正](https://github.com/tuxbuddy/manage-service/pull/163)及[上传包索引修复](https://github.com/tuxbuddy/manage-service/pull/171)。源代码上的测试不能替代交付版本复验。

## 遇到故障如何处理

1. **单机先保留回退点。** [A10](panel-recovery.md) 在停写副本上完成两套新装、旧库还原、0.4.2 到 0.9.0 直升、原 Agent 身份、插件新样本、历史与新任务、四组告警复测。仅证明当次输入和小型 SQLite 副本。迁移前保留原镜像、配置、注册状态及完整卷，先还原到另一空卷，检查完整性与写入，再操作演练副本。
2. **区分镜像故障与数据故障。** 在 A10 兼容副本上，只退镜像后 8.309 秒核实登录和历史数据，74.498 秒完成新任务。恢复升级前备份后分别为 8.021 和 74.713 秒。后者损失约 16 分 38 秒的快照后写入。遇到新旧模式不兼容，先隔离失败副本，切回保存的旧栈与对应数据。不能对未知新库强制降级。
3. **停主后先查业务操作。** [C01 首轮](https://github.com/tuxbuddy/manage-service/blob/dd844a17ecb51f2db8b56323d4a0f5fec19f690e/docs/reports/c01/README.md) 在 Linux ARM64 经入口停止调度主副本。MySQL 8.0.46 和 PostgreSQL 16.16 各有 151 个在途目标，模拟执行无丢失、无重复。接管分别用 77.659–78.985 和 74.226–75.534 秒。每组 825,899 个稳态请求均有一次指标失败。突发最高成功 P99 分别为 1,874.983 和 2,150.200 ms。先看尝试、隔离令牌、审计与迟到回执，状态未决时禁止盲重试。
4. **整节点失效后先核对内容。** [C02 原包](https://github.com/tuxbuddy/deploy/blob/92a838ec6a7333dc970674ae0c231d17fd6b7576/docs/reports/c02/README.md) 比对普通制品、会话附件、两级仓库索引和包体。独立卷对端 0/5，空卷还原后 5/5，共用目录对照 5/5。写入节点停止后到复验并恢复稳定流量分别为 51.018 和 41.547 秒。两组按索引取包各 0/5 个时点成功，写入端也返回 404。[修复已合入服务主线](https://github.com/tuxbuddy/manage-service/commit/860ffdb38456d6ba2cd488f972bb1fd8fcfdf74b)。旧版本不会自动改写，下一候选需重新发布索引，再验证 current 与固定版本的实际字节。
5. **数据库与缓存另计。** 两组另停 PostgreSQL 16.16 与 Redis 7.4.12 所在节点，从空库还原并冷启缓存。业务复核后流量稳定分别为 32.754 和 30.350 秒。两组各保住 2/3 条已确认任务，快照后的一条丢失且编号被重用。按载荷、时间、对象和外部结果核对，不能仅凭编号补发。快照距故障 8.362–8.819 秒，仅测两次备份相隔 60 秒的一个故障位置，不能推断最坏窗口。未测物理主机、分布式存储、连续归档或跨区故障。

本轮还在 SQLite 3.54.0 复现离线恢复副本转换后残留共享索引。修复只对新建目标加独占锁，关闭后禁止残留旁文件，检查头部，再以只读不可变模式重查完整性和行数。复核脚本与历史 A10 的计时分开看。

## 再次提交发行评审前

- 按 [A03](https://github.com/tuxbuddy/TuxBuddy/blob/059fd430f3a836c5a18264997ce76df843a35721/docs/LICENSE-AUDIT.md) 核对实际交付字节。分发依据未决的 ai-service、Ark、kubuddy-service 继续排除。面板离线包不加入可选 Agent、插件或额外镜像，另行验证的宿主组合不能自动进入安装范围。
- [C09 的 12 项门槛](https://github.com/tuxbuddy/TuxBuddy/blob/bc9601f68bbedc834c1cc58d89f632df8a67c899/docs/plans/2027/phase-c-p0.md) 中，03 仅在单独停主的模拟范围通过，7 项失败，4 项缺证据。容量、活跃中继开销、任务终态、审批、发布校验、容灾和模型引用质量均有反例。A09 保持暂停。C04、C07 缺完整归属与授权验证，C05、C08 缺接口评审及可靠的建议证据，C06 缺真实内核、性能及事件接收验证，均不进入本候选。
- 下一组需保留可获取的基础镜像描述符、平台、构建器、配置及有序层摘要，验证独立重建、离线安装、签名、SBOM、权限负例和回退。记录构建时的实际提交及运行环境。

## 如何解读后续验证

[原全链路作业](https://github.com/tuxbuddy/deploy/runs/161752595808) 未能下载服务构建依赖。[服务主线更新](https://github.com/tuxbuddy/manage-service/commit/6411dfe33a8ed7568bcbe71558faecca0a9ba675) 后，[同一交付提交的复跑](https://github.com/tuxbuddy/deploy/runs/161765729008) 通过了源码构建、安装、升级、备份和恢复。它使用了服务源码 6411dfe 和 CI 的升级样例，没有复现上述两个原锁镜像，不能用于批准分发。

## 复测后哪些操作仍需暂停

| 复测输入 | 与首轮相比 | 处理建议 |
| --- | --- | --- |
| [存活进程轮询与隔离监控](https://github.com/tuxbuddy/manage-service/blob/2e4b1050b84146c77d3d86ba0ecef94cfa5db7d8/docs/reports/c01/observed/README.md) | 停主快照核对 150/150、149/149。两档稳态审计队列均无积压或丢弃告警，但各丢一次遥测。突发最高成功 P99 为 3,871.371、4,377.546 ms | 不扩大容量承诺。MySQL 创建返回 500 时先查原任务是否落库。PostgreSQL 有两个目标在排空后仍未确认，先查节点结果 |
| [创建、领取和回执失联](https://github.com/tuxbuddy/manage-service/blob/2e4b1050b84146c77d3d86ba0ecef94cfa5db7d8/docs/reports/c01/delivery/README.md) | 两档只补发原回执均能完成。截断领取响应后，约 710 秒首次读到 unknown，重试被拒绝，两次对账仍未确认 | 保留未知状态与审计。不能凭 409 判定已执行，不能凭缺回执判定未执行。禁止盲重试 |
| [独立构建的索引修复](https://github.com/tuxbuddy/deploy/blob/5dce13c6c5216cd36dc5fe5227ff0e0158c41dbd/docs/reports/c02/retest/README.md) | 按索引读取及核对摘要，独立卷 3/5 个时点成功，共用目录 5/5。写入节点停机后，独立卷对端仍读不到五个对象。两种布局冷恢复仍各只保住 2/3 条已确认任务 | 不能把索引修复当作跨节点同步。新候选重发索引并复核存储与恢复窗口，原交付锁不变 |

[首轮评审](https://github.com/tuxbuddy/TuxBuddy/blob/059fd430f3a836c5a18264997ce76df843a35721/docs/plans/2027/phase-c-p0.md)中门槛 07 缺证据。新增的失联对照表明，两档都不能从已丢失的领取响应确定执行结果，按[复测评审](https://github.com/tuxbuddy/TuxBuddy/blob/bc9601f68bbedc834c1cc58d89f632df8a67c899/docs/plans/2027/phase-c-p0.md#gate-07)记为失败。未发现重复模拟执行。真实主机上的命令和探针残留仍未核验。
- 重新评估时以 [#57](https://github.com/tuxbuddy/deploy/issues/57)、[进程接管 #118](https://github.com/tuxbuddy/manage-service/issues/118) 和[节点恢复 #28](https://github.com/tuxbuddy/deploy/issues/28) 串起原记录。任一版本、基础层、权限或存储变化都需重审对应范围。

在本次提交的 deploy 根目录复核归档和恢复相关反例。下列命令不触发发布。

```sh
python3 -B docs/reports/c03/check.py
python3 -B scripts/ci/test_panel_review.py
python3 -B scripts/ci/test_panel_release.py
python3 -B scripts/ci/test_panel_recovery.py
python3 -B scripts/e2e/test_duty_restore.py
```
