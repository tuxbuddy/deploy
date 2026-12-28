# 第一次诊断（快速开始演示）

服务变慢时，主机总 CPU 使用率可能还很低。这里用 `cgroup-cpu-throttling` 场景练习两件事，先确认哪一个对象发生了节流，再对比调整前后的数据。脚本位于 `scripts/e2e/first-diagnosis.sh`。

- 已有隔离的演练环境时，使用四组回放，练习查看告警、寻找证据、复测和交班。
- 希望核对真实的 Linux 内核计数时，使用文末的 `verify --live`。它单独启动临时控制面和测试容器，结束后只留下演练结果。

## 场景与结论判据

回放模拟低配额下的周期性节流。`cpu.cgroup_throttled_ratio` 持续高于阈值，主机总 CPU 使用率 `cpu.host_usage_percent` 和运行队列延迟 `sched.runqlat_p99_ms` 保持低位。这些数据支持继续核对容器配额，还需排查单核热点、主机争用、超售等原因。

撤除回放限制后，A 组节流指标回落。告警的连续健康样本和复测任务的前后窗口分别判定。只有任务 `succeeded` 才说明这次选定的指标达到改善阈值。业务恢复需要在可比请求量下另查服务延迟和错误率。

## 从演示转到实际采集

| 要确认的事 | 回放场景 | Linux 真实采集 |
| --- | --- | --- |
| 是否出现 CPU 节流 | `cpu.cgroup_throttled_ratio`，每个节点模拟一个对象 | `container_cpu_throttled`，按同一节点的 `container_id` 分组 |
| 节流幅度 | 0 到 100 的百分数，45 表示 45% | 同单位，计算 `100 × Δnr_throttled / Δnr_periods`，使用相邻两次 `cpu.stat` 的计数差 |
| 容器负载 | 回放没有真实容器 CPU 数据 | `container_cpu_usage` 按配额归一，仍按同一 `container_id` |
| 主机负载 | `cpu.host_usage_percent` | `cpu_usage`，只看 `cpu_id=all` 的主机整体值 |
| 调度延迟 | `sched.runqlat_p99_ms` | 需独立采集调度延迟。容器 CPU 使用率不能代替它 |

真实节点启用 `os_monitor` 的容器采集，确认连续两轮有同一容器的有效样本。首轮只有计数基线、容器重建、计数回绕或没有周期增量时，先检查缺测和对象身份。节流周期占比衡量发生节流的周期比例，不能直接推算请求延迟、损失的 CPU 时间或业务恢复程度。

在告警规则中选择 `container_cpu_throttled`，以 60 秒窗口内高于 20% 为排查示例。打开告警，核对容器 ID、配额、请求延迟和主机整体 CPU。保持负载可比，采完基线后再在自己的测试容器中调整配额。复测时使用同一目标、平均值、下降至少 20%。这里的下降幅度相对基线计算，例如 50% 降至 40% 满足相对下降 20%。容器 ID 改变时应重新建立基线。

回放样本带 `source=first-diagnosis-replay`。请保留独立项目和演示节点，按告警来源选择相应指标。页面不会合并两个指标名，也不会用另一容器的数据填补缺测。未配置 AI 仍能查看曲线、认领、复测和分享记录。

## 启动已安装环境的回放

使用支持共享故障记录的配套前后端，在隔离环境打开 `ALERT_AUTO_RESOLVE=true` 以验证 D 组。该开关影响整个服务，避免为演示临时更改生产配置。使用同一个 shell，通过预先注入的 `FIRST_DIAG_ADMIN_PASSWORD` 或 `FIRST_DIAG_ADMIN_TOKEN` 鉴权。控制面的默认地址为 `http://127.0.0.1:18080`，也可设置 `FIRST_DIAG_SERVER`。

```bash
cd deploy
bash scripts/e2e/first-diagnosis.sh up
bash scripts/e2e/first-diagnosis.sh status
```

`up` 按固定标识复用项目、节点和规则，重复运行只启动一个 feeder。项目 `first-diagnosis-demo` 专供演练，避免在这个项目内创建其他资产。通知只使用受控的本地接收端。

## 四个演示节点（三组对照 + 一个反例）

| 节点 | 角色 | 回放形态 | 预期验证结论 |
|------|------|----------|--------------|
| demo-throttle-a | A 改善 | 限流 → `lift` 后健康 | `succeeded` |
| demo-throttle-b | B 保持不变（对照） | 一直限流 | `failed` |
| demo-throttle-c | C 缺测 | 验证基线采到后停止上报 | `inconclusive` |
| demo-throttle-d | D 反例 | 短暂回落让告警自行恢复，随后回到限流 | 非 `succeeded` |

D 组用来证明：**告警恢复 ≠ 处理有效**。D 的告警在指标短暂回落时自动恢复
（需要服务端 `ALERT_AUTO_RESOLVE=true`，缺省关），但服务随后仍然慢，验证结论
不是 `succeeded`。

![第一次诊断：D 组反例——告警自动恢复但服务仍慢（验证不成立）](../guide/images/first-diagnosis-alert-resolved.png)

> D 组需要在演示服务上开启 `ALERT_AUTO_RESOLVE=true` 后重新回放。关闭开关时，
> `verify` 会报告缺少新样本恢复记录。人工关闭记录为 `closed`，不能用来满足恢复断言。
> C 组在缺测期间应保持 `firing`，显示 `no_data` 和最近有效样本时间，恢复时间为空。

## 从告警到证据：区分「主机整体空闲」与「容器配额受限」

1. 控制台 → 项目 `first-diagnosis-demo` → 告警中心：四个节点各一条
   `demo-cpu-throttling` 告警（`cpu.cgroup_throttled_ratio` above 20%）。

   ![第一次诊断：告警中心四条演示告警](../guide/images/first-diagnosis-alerts.png)

2. 打开一条原始告警，核对触发窗口和节点，沿时间轴查看三条曲线。节流周期比例约 45%，主机 CPU 约 8%，运行队列 P99 约 0.8 ms。某条曲线出现空档时，先核对采样时间、对象和采集器。

   ![第一次诊断的告警详情与证据快照](../guide/images/first-diagnosis-alert-detail.png)

3. 认领故障，记录判断和待核对项。回放支持“该演示节点出现节流”这一判断。到了真实现场，还应查看 `cpu.max`、同窗负载、请求 P95 与其他容器的表现。调整后按原容器复测，另行记录服务是否恢复。

## 显式创建验证与撤除示例限制（lift）

验证窗口由人选定（告警详情 → 创建验证；演示短窗，约 3 分钟出结论）：

- 演示指标 `cpu.cgroup_throttled_ratio` 按节点统计，四组使用不同节点。按容器复测请使用带 `container_id` 的 `container_cpu_throttled`。
- 本演示选择聚合 avg，方向 decrease，min_pct 20；
- 基线窗 120s / verify_after 60s / 验证窗 120s。

操作顺序（A 组）：

```bash
# 在控制台为 A 创建验证（或直接运行 lift，脚本会补建并等基线采到）
bash scripts/e2e/first-diagnosis.sh lift    # 撤除示例限制：A 切健康回放
```

- `lift` 会等 A 的验证基线（限流态）采到后才切换，避免基线被健康数据污染；
- 切换后看 A 的新样本（实例详情曲线回落到 0）与验证任务的前后对比，
  约 `verify_after + verify_window` 后出 `succeeded`；
- B：在控制台随时创建验证即可（对照，结论 `failed`）；
- C：在控制台创建验证后，feeder 检测到基线已采即自动停止其上报（缺测），
  验证窗无新样本 → `inconclusive`；C 的告警**不会**因此被当成恢复——即使
  服务端开了自动恢复，缺测轮次也不计入「连续未命中」，告警保持告警中并在
  摘要末尾标注「数据缺失：评估窗口内无该指标样本，不计为恢复」
  （manage-service `cf359f2` 起；更早的版本会在停报后几分钟内把它误判为
  已恢复，见 manage-service#150）；
- D：等 D 的告警显示「已恢复」且节流指标回到高位后再创建验证
  （`verify` 自动核对时会补建）。

## 自动核对（verify）与结论判读

```bash
bash scripts/e2e/first-diagnosis.sh verify
```

`verify` 是验收主命令（幂等，可反复跑）：

- 补建缺失的验证任务（与控制台同款 API，等价于「告警详情显式创建」；
  `--no-create` 关闭）、自动撤除 A 的限制（`--no-lift` 关闭）；
- 等诊断任务回报与四组验证结论（上限 600s，整轮约 8–10 分钟）；
- 对照项目、规则、节点 ID 和资源 UUID 确认唯一告警。每条验证用 `alert:<告警编号>` 绑定，详情页可直接复访。A 的手工诊断通过项目、节点和 UUID 单独核对，并记录尝试编号。规则未开启自动诊断，其他节点不引用 A 的任务。
- 核对 A 为 `succeeded`、B 为 `failed`、C 为 `inconclusive` 且告警仍打开。D 须有 `resolution_reason=observed` 的恢复记录，回到限流后有新样本且判定为 `failed`。如果 D 缺测，先保存证据、恢复上报，重试原任务后再验收。
- 已有绑定只复用已登记的复测编号。同一告警新增复测后，从历史列表核对原任务。补建前须核对完整列表、复测对象、指标、聚合方式和下降 20% 的门槛。旧演练的 `first-diagnosis:<组别>`、不完整的列表、多个匹配和错误的资源绑定会中止补建。先导出记录，在独立的演练环境重新开始。命令需配套使用同一提交下的回放程序与 `first_diagnosis_binding.py`。
- 产物：UTC 时间线 + 人读结论 + `first-diagnosis-summary.json`
  （`scripts/e2e/out/first-diagnosis-<ts>/`）。查不到的环节如实标注缺口，不硬凑。

## 已安装环境的历史回放记录

以下数据来自一次**已安装环境的实机复测**（k8s 部署的 20 集群，
manage-service b199e12，服务端以 YAML 临时开启 `alert.auto_resolve: true`，
测后还原；脚本为 `git archive` 隔离副本、未修改；同一环境跑了两轮，
deploy@583ff52 与 deploy@23dc8a3）。这两轮由熟悉系统的执行者操作，开始后 1 分钟内可读到证据。新用户能否在 10 分钟内独立找到并解释证据，需要按[独立计时流程](../guide/incident-duty.md)另行验证。

| 阶段 | 轮 1 | 轮 2 |
|------|------|------|
| 环境准备（脚本就绪、凭据、/health） | 2s | 2s |
| up：feeder 启动 → 四节点告警全部触发 | 41s | 10s |
| lift（等 A 基线采到 → 切健康回放） | 10s | 6s |
| 诊断任务创建 → 节点回报 succeeded | ≤10s | ≤5s |
| verify 总计 | 9m00s | 9m56s |
| — 其中等 D「告警自行恢复 + 回到限流」 | +5m46s | +6m20s |
| — 其中 D 的验证创建 → 出结论 | ~3m14s | ~3m36s |
| down（停 feeder + 清示例资源） | 4s | 6s |
| 端到端（up → 四组结论） | 9m58s | 10m21s |

两轮四组结论一致：A `succeeded` / B `failed` / C `inconclusive` / D `failed`
（非 succeeded，且其告警已恢复）；告警↔节点、验证↔节点、诊断↔节点的 ID
关联核对全部通过；summary `verdict=PASS, failures=0`。无失败项。

第三轮在 manage-service `cf359f2`（含 #150 修复）、deploy@e0543fa 上复跑，其余
条件相同：up 62s / lift 11s / verify 8m42s / down 6s，端到端 9m55s，四组结论与
前两轮一致；C 停报后其告警保持告警中并带「数据缺失」标注，D 的告警仍由
真实的数据回落自动恢复。

补充实测：演示中断后直接 `down` 可清残留（含收敛开口告警）；同一服务端
连续 `up`/`down` 三次幂等。耗时受两个旋钮影响：告警触发段取决于评估周期
（`ALERT_EVAL_INTERVAL_SEC`，缺省 60s），D 组等待段取决于回落窗时长
（feeder 时间线 150s + 240s，为「连续两轮收到新的正常样本后自动恢复」留裕量）。

## 停止与清理（down）/ 复跑

```bash
bash scripts/e2e/first-diagnosis.sh down   # 停 feeder + 删示例资源（含中断残留）
bash scripts/e2e/first-diagnosis.sh up     # 复跑（幂等，从零再来一轮）
```

`down` 停止回放 feeder（只杀归属本演示的 feeder 进程）、人工关闭全部开口
告警、删除示例项目 / 4 个演示节点 / 演示告警规则，并移除状态文件
`state.json`；其下告警/验证/诊断记录随项目删除后不再可达。状态目录本身
（默认 `${TMPDIR:-/tmp}/manage-first-diagnosis-<--server 的 sha256 前 8 位>`，
可用 `FIRST_DIAG_STATE_DIR` 指定）与 feeder 日志会保留，不影响复跑；
确认不再需要时可整目录手动删除。

## 本机实测 CPU 配额

在同级目录准备 `deploy`、`manage-service` 和含 `v0.6.0` 标签的 `manage-agent`。安装 Bash、Python 3.9 或更高版本、Git、tar、满足源码要求的 Go 工具链和本机 Docker。Docker 需支持 Linux、cgroup v2、Unix 套接字、CPU 限额与本地目录挂载。先在本地准备与 Docker 架构一致的 `alpine:3.25.1`，也可用 `FIRST_DIAG_LIVE_IMAGE` 指定本地镜像摘要。首次构建可能需要获取 Go 依赖。

```bash
# 在 deploy 目录执行。仅在本命令的子 shell 里取消回放目标。
(unset FIRST_DIAG_SERVER && bash scripts/e2e/first-diagnosis.sh verify --live)
```

只接受单次 `verify --live`。不接受 `--server`、`FIRST_DIAG_SERVER`、`--no-lift` 或 `--no-create`。可以用 `FIRST_DIAG_SERVICE_BIN` 指向可信的本机服务二进制，用 `FIRST_DIAG_AGENT_SRC` 指定 Agent 源码目录。脚本核对采集器提交、固定本地镜像 ID，在随机回环端口启动临时 SQLite 服务，关闭 AI。

1. 无网络的非特权测试容器使用固定负载，从自身的 `cpu.stat` 与 `cpu.max` 取样。测试适配器把原始文件交给 v0.6.0 的容器采集器，用 HTTP 上报结果。主机 CPU 来自该 Linux 环境的 `/proc/stat`。Docker Desktop 中该主机是虚拟机。本次不运行完整 Agent 守护进程。
2. 脚本复算节流周期比例，核对告警所指的容器、三条曲线和认领记录。基线采集完才将同一个容器的限额从 0.10 核调为 0.80 核。前后窗口均要求至少 3 个样本且时间不重叠，平均节流比例相对下降至少 20%。
3. 确认告警由观测恢复、原任务和证据可回访、故障已关闭。实测阶段最多等待 540 秒，源码编译单独计时。失败时报告原因，不会切换到回放。正常结束后销毁临时服务、数据库和本轮容器。
4. 查看 `scripts/e2e/out/first-diagnosis-*-live-*/first-diagnosis-live.json` 中的原始增量、配额、版本摘要、前后窗和 `delta_pct`。`first_evidence_sec` 从启动负载算到接口返回首组有效曲线，`total_sec` 包含准备和清理。两者均为自动化时间。
