# 第一次诊断（快速开始演示）

> 配套脚本：`scripts/e2e/first-diagnosis.sh`（tuxbuddy/deploy#33）。
> 场景 = **容器 CPU 配额限流而主机整体空闲**，稳定故障编号
> `cgroup-cpu-throttling`（沿用 ai-service 故障夹具类别名，年度故障集可对应）。
> 演示回答的问题是：「服务很慢，但 CPU 使用率却不高——到底慢在哪，处理后有没有效？」

## 场景与结论判据

业务容器被压低了 cgroup CPU 配额（`cpu.max`），窗口内反复进入节流，进程被周期性
挂起——服务很慢；但**主机整体 CPU 空闲**（配额只限该容器），整机监控看不到异常。
判据链与 ai-service 故障夹具 `cgroup-cpu-throttling` 一致：

- **节流证据**：容器节流指标（演示用 `cpu.cgroup_throttled_ratio`，节流周期占比）
  持续高于阈值；
- **反证（排除主机级饱和）**：主机整体 CPU 使用率（演示用 `cpu.host_usage_percent`）
  与调度延迟（演示用 `sched.runqlat_p99_ms`）始终低位——两者任何一项打满都应
  优先怀疑主机级 CPU 饱和（confusable：`runq-saturation`）或温度墙/超售，而非配额。

复测判据：撤除限制后，节流指标回落至 0 且告警不再命中，验证任务给出
`succeeded`（前后对比 ≥ min_pct）。**反之，只凭告警「自行恢复」不得判定处理
有效**——见 D 组反例。

## 给首次使用者准备一套独立面板

此入口用于 [A09 首次诊断试用](https://github.com/tuxbuddy/manage-frontend/issues/40)。每位参与者从空白数据库和一个临时普通成员开始。试用只在本机运行，使用回放数据，AI 关闭。不要把真实主机、用户、凭据或已有控制面接到这套环境。

提前在主持人电脑上准备 Python 3.10 或以上、Bash、curl、Git、可下载公开发行包的 GitHub CLI 和可用的 Go 1.27.5 工具链。默认方式需要本机 Docker Unix 套接字及 Linux arm64 容器环境。Apple 芯片 Mac 也可用已安装的 nginx 直接启动。请用普通用户，保持电脑唤醒。

在 deploy 仓库根目录打开第一个终端，按本机条件选择一种方式。

```sh
# Docker
python3 -B scripts/e2e/first_diagnosis_lab.py serve

# 或在 Apple 芯片 Mac 使用本机 nginx，无需 Docker
python3 -B scripts/e2e/first_diagnosis_lab.py serve --native
```

首次运行自动准备 [前端 v0.7.0](https://github.com/tuxbuddy/manage-frontend/releases/tag/v0.7.0) 和包含 A07 修复的 [服务端 59c2816](https://github.com/tuxbuddy/manage-service/commit/59c28163dfc64295c74b9efa56780a615668dee0)。也可提前用同一命令把 `serve` 换成 `prepare`，先下载、校验和编译。复用缓存时显示首次准备耗时。工具验证前端归档摘要、服务端提交和本机二进制摘要，容器方式额外固定镜像摘要。缓存与本轮目录默认在 `~/.local/share/tuxbuddy/a09`，权限为 0700。需要改目录时，每条命令都传同一个 `--home`。

### 主持步骤

1. 保留启动窗口。按输出的 `participant.txt` 在独立浏览器窗口用临时成员登录，再打开输出的告警列表链接。密码仅供本次登录。不要把文件、日志、命令输出或本页展示给参与者。
2. 主持人在另一个普通浏览器窗口打开 [离线观察表目录](https://github.com/tuxbuddy/manage-frontend/tree/main/scripts/first-diagnosis) 中的 `index.html`，仅向对方展示 `participant.html` 和试用面板。先用“演练”练习。正式观察前确认首次使用和匿名记录同意。记录一次性准备耗时及每轮启动到就绪的秒数。
3. 按初始行号指向 A 组告警，先自行核对目标节点，避免列表刷新错位。不要提示对象、时间、指标或判断路径。对方看到列表并听完任务时开始计时，按说出的顺序打点。每次求助、误读、提前退出均按实际情况记录。
4. 定位结束后，用第二个终端在同一仓库运行 `verify`，同时点击“开始等复测”。这一步由主持人发起。只在结果刷新可见后停止等待计时。先听取四组解释，再执行 `close-control`，刷新 B 组，询问状态变化能否证明改善。
5. 归档观察结果后运行 `down`。关闭参与者的浏览器窗口，下一人重新 `serve`。观察表保存在独立的浏览器本机存储，面板清理不会擦除它。只在本机保留获准的匿名导出，公开议题只汇报汇总结果。

```sh
# 第二个终端，每一步按上文时机单独执行
python3 -B scripts/e2e/first_diagnosis_lab.py status
python3 -B scripts/e2e/first_diagnosis_lab.py verify
python3 -B scripts/e2e/first_diagnosis_lab.py close-control
python3 -B scripts/e2e/first_diagnosis_lab.py down
```

如果处理中断，先检查 `status`。同一轮成功后重复执行 `verify`、`close-control` 不会重复提交。回放中断、样本编号变化或服务不可用时，按“环境中断”归档，执行 `down`，重新开始一套空白数据。需要终止等待时先在复测窗口按 Ctrl+C。重复 `down` 不影响其他项目。不要把同一人的重试计成新的首次试用。

### 主持人核对表

| 组别 | 面板和复测任务 | 解释 |
| --- | --- | --- |
| A | 自行恢复，`succeeded` | 新样本支持改善 |
| B | 持续触发，`failed` | 仍在限流。人工关闭后告警为 `closed`，无自行恢复时间，原任务仍为 `failed` |
| C | 仍在触发，`no_data`，`inconclusive` | 缺少新样本，无法判定效果 |
| D | 曾自行恢复，`failed` | 短暂回落后再次限流，复测未改善 |

本流程真实启动控制台、服务端与复测任务。节点、指标和诊断回报由脚本合成，未在业务容器上改写 CPU 配额。安装准备、每次就绪、定位证据和等复测分别计时。技术演练不占用 5 个正式名额。

### 2026-12-28 技术演练

两次完整演练分别用 Linux arm64 容器和 Apple 芯片 Mac 本机程序。普通成员在 Chrome 的空白浏览器上下文登录，从 4 条告警中打开目标，看到节点、触发时间及 `cpu.cgroup_throttled_ratio` 为 45、阈值为 20。四组复测和人工关闭后均在浏览器重新打开详情，告警与复测接口全部返回 200，节点、项目、资源 UUID 和任务对应。未向 AI 发起请求。

| 环境 | 一次性准备 | 本次启动到可用 | 脚本复测等待 |
| --- | ---: | ---: | ---: |
| Docker，Linux arm64 | 587.3 秒 | 20.5 秒 | 422.1 秒 |
| Mac，本机 nginx | 1533.0 秒 | 19.1 秒 | 598.2 秒 |

容器方式有前端归档、基础镜像与部分 Go 缓存。本机方式复用前端归档和已检出的固定源码，准备时间为本机编译计时。两次机器负载、缓存和启用复测的时点不同，不能作为性能对比。另有一次容器演练在 23.6 秒就绪后遇到服务错误及 Docker 超时，按环境中断单列。独立面板仅对短时失败的 GET 额外重试至多两次，403 和写入失败不重试。本机方式复测及人工关闭各重复调用一次后，仍只有 4 台示例主机、1 个诊断任务和 4 个复测任务。两种方式均已验证重复清理。

## 一条开始命令

面向**已安装的 manage-service**（compose / k8s / 二进制部署均可），不自带栈。
凭据：环境变量 `FIRST_DIAG_ADMIN_PASSWORD`（或 `FIRST_DIAG_ADMIN_TOKEN`），
`--server` 指定控制面地址（默认 `http://127.0.0.1:18080`）。

```bash
cd deploy
FIRST_DIAG_ADMIN_PASSWORD=<你的 ADMIN_INITIAL_PASSWORD> \
  bash scripts/e2e/first-diagnosis.sh up        # 建 4 个演示节点 + 规则，等告警触发
bash scripts/e2e/first-diagnosis.sh status      # 阶段、feeder 存活、入口
```

`up` 幂等、可连续运行两次：项目/节点/规则按固定标识复用，feeder 只起一个。
全部资源落在独立示例项目 `first-diagnosis-demo`，**不修改已有规则或纳管节点**。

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

2. 打开任一告警详情 → 沿「同一资源」的指标证据看三条曲线：
   - `cpu.cgroup_throttled_ratio` ≈ 45%（持续超阈 → 节流成立）；
   - `cpu.host_usage_percent` ≈ 8%、`sched.runqlat_p99_ms` ≈ 0.8ms
     （主机整体空闲 → 排除主机级 CPU 饱和）。
   两条反证曲线任何一项走高，结论就应转向主机级饱和排查（另案），不是配额。

   ![第一次诊断：告警详情的证据快照与显式创建验证](../guide/images/first-diagnosis-alert-detail.png)

3. 证据区分要点：**容器内配额受限 = 节流指标高 + 主机指标低**；主机整体空闲时
   「CPU 使用率不高」与「服务很慢」同时成立，正是配额限流的特征。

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
- 已有绑定会复用。旧演练的 `first-diagnosis:<组别>`、不完整的列表、多个匹配和错误的资源绑定会中止补建。先导出记录，在独立的演练环境重新开始。命令需配套使用同一提交下的回放程序与 `first_diagnosis_binding.py`。
- 产物：UTC 时间线 + 人读结论 + `first-diagnosis-summary.json`
  （`scripts/e2e/out/first-diagnosis-<ts>/`）。查不到的环节如实标注缺口，不硬凑。

## 已安装环境实测（阶段耗时与结论）

以下数据来自一次**已安装环境的实机复测**（k8s 部署的 20 集群，
manage-service b199e12，服务端以 YAML 临时开启 `alert.auto_resolve: true`，
测后还原；脚本为 `git archive` 隔离副本、未修改；同一环境跑了两轮，
deploy@583ff52 与 deploy@23dc8a3）。**声明：这两轮由熟悉系统的执行者操作，
不是「新用户按文档操作」的计时**——后者的体验目标（10 分钟内看到第一条
可解释证据）达成：告警与告警详情证据视图在 `up` 开始后 1 分钟内即可读到。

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

## 回放档与实跑档差异

- **回放档（默认）**：脚本扮演演示节点，把标明来源的脱敏回放数据经 agent
  接入面 HTTP API 推给控制面；所有样本 tags 带
  `source=first-diagnosis-replay`。**回放数据 / 未启用 AI / 非现场实测**；
  不对任何真实节点施加载荷，全程不调用 AI 面。
- **实跑档（`--live`）**：在一台受管节点上对示例容器压低 `cpu.max` 制造真实
  节流，`lift` 恢复。需要容器运行时 + cgroup v2 + 提权；时长上限约 15 分钟。
  缺能力时打印缺失项并退出，**不静默退化成回放、不把回放标成现场实测**
  （当前版本实跑档未实现，见脚本内 `live_plan`）。
