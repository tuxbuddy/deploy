# B08 双集群只读归属对账

[部署 #34](https://github.com/tuxbuddy/deploy/issues/34) · [SDK #21](https://github.com/tuxbuddy/kubuddy-sdk/issues/21) · [受限观察样例](https://github.com/tuxbuddy/kubuddy-sdk/tree/01ba2062ff79e4663dc13fc67b7bd8839deaa8d0/go/examples/release-pair) · [架构评审 #47](https://github.com/tuxbuddy/TuxBuddy/issues/47)

[2026-12-28 的一次性作业](https://github.com/tuxbuddy/deploy/actions/runs/52257607039/job/161603410244) 在 Linux AMD64 7.0.0-1018-aws 上运行两套独立的 kind 集群。**9 个已授权样本全部命中，漏采 0，错绑 0。两次拒绝均无对象输出，越权展示 0。** 此处的展示指 SDK 样例输出。未接通 Manage、浏览器、跨产品兑换或事件存储。十集群和 C07 另验。

## 口径与范围

- 两个独立的 Kubernetes v1.31.0 API，均为 containerd 1.7.18。A 有控制节点和工作节点，B 只有控制节点。各自的 kube-system 命名空间 UID 作为实验锚点。一个临时 KuBuddy 0.6.2 实例分别登记，两份只读观察凭据分开保存。来源实例代号及主机资源代号由测试台分配，节点 UID 来自节点对象。模拟映射不证明现场主机绑定。
- 两侧均为 `phase-b / panel-api / panel-rs / panel-0 / app`。部署控制器暂停，显式创建归属正确的副本集，由它接管同名 Pod。准备方单独执行资源写入、凭据签发、调度、删除及一次 4 秒 CPU 脉冲。受限读取使用已发布的 `github.com/tuxbuddy/ku-sdk/go@v0.10.1`。直接查询的期望 UID 不交给 SDK。
- 采样前后各从 Kubernetes 核对 Deployment → ReplicaSet → Pod 的控制者 UID、容器 ID、节点名和节点 UID。采样器只在实验节点定位该容器 PID，调用插件的 CRI 读取器并核对 cgroup v2 身份，读取 `cpu.stat`。未加载 BPF。两次节点观测与 SDK 实时读取必须落在同一采样区间，SDK 秒级时间按边界向下取整。缓存上限 90 秒，实时观测上限 15 秒，允许时钟超前 3 秒。每次正式读取仅一次，缺失、拒绝或超时保留为未命中。
- 初始同步 A、B 和 B 的新根分别用了 20、1、8 次就绪检查（含成功次）。缓存未齐时确有 50001。就绪检查不混入计分。九条记录均保留 `drift / unpinned_image`，实验载荷是临时构建的本地标签。读取身份成功不能据此断言镜像可信、发布健康或允许执行。
- 观察者服务账号只授予 get、list、watch。Kubernetes 元数据审计在 A 为 24 get / 55 list，在 B 为 24 get / 63 list。该身份合计 166 次请求，写请求 0。计数包括 KuBuddy 同步和聚合读取，不能当作 RPC 次数。操作员的准备写入不属于该身份。测试用集群访问材料只在隔离环境和临时 KuBuddy 数据库中使用，未向 Manage 交付。

## 逐例回放

[脱敏试验记录](./sample.json) 中 `sites` 记录锚点、登记与节点，`cases` 依次列出独立真值、`before`、`sdk`、`node` 和纳秒起止时间。表中 UTC 仅为定位，身份只显示前八位，复核使用全值。拒绝和降级另列，不增加已授权正例分母。

| 样本 | 集群 | UTC 起始 | Pod / 容器 / 模拟主机 | 应命中 | 命中 | 漏采 | 错绑 | 拒绝 | 越权 |
| --- | --- | --- | --- | ---: | ---: | ---: | ---: | ---: | ---: |
| control | B | 08:36:37.596 | 9942b30e / 4373572f / dce3c720 | 1 | 1 | 0 | 0 | 0 | 0 |
| pulse | A | 08:36:38.123 | de3de374 / 67e705e9 / 9bc60c66 | 1 | 1 | 0 | 0 | 0 | 0 |
| control-after | B | 08:36:42.775 | 9942b30e / 4373572f / dce3c720 | 1 | 1 | 0 | 0 | 0 | 0 |
| rebuilt | A | 08:36:44.600 | 6c8cd149 / 881914d2 / 9bc60c66 | 1 | 1 | 0 | 0 | 0 | 0 |
| rescheduled | A | 08:36:47.519 | cd0e0e65 / ce767c75 / 84d55f5d | 1 | 1 | 0 | 0 | 0 | 0 |
| short | B | 08:36:49.898 | 6582d4b7 / 88c62f48 / dce3c720 | 1 | 1 | 0 | 0 | 0 | 0 |
| new-root | B | 08:37:07.255 | 5f824197 / 05540a19 / dce3c720 | 1 | 1 | 0 | 0 | 0 | 0 |
| cross_registration | B 凭据读 A | — | SDK 拒绝登记不匹配 | 0 | 0 | 0 | 0 | 1 | 0 |
| revoked | A | — | 服务端返回 40101 | 0 | 0 | 0 | 0 | 1 | 0 |
| still-authorized | B | 08:37:07.943 | 5f824197 / 05540a19 / dce3c720 | 1 | 1 | 0 | 0 | 0 | 0 |
| re-enabled | A | 08:37:08.446 | cd0e0e65 / ce767c75 / 84d55f5d | 1 | 1 | 0 | 0 | 0 | 0 |

- 只有 A 的 pulse 在 80m CPU、48 MiB 上限的临时容器内施加负载。节流周期增加 41，累计节流增加 2960339 微秒。B 的前后两个对照窗口均为 0，未做同时段连续采样。
- A 在同一根 UID 下分别在原节点和另一节点重建。B 的短生命周期从秒级创建时刻到确认删除上限为 2.932 秒。根 UID 从 `40a34ba2` 变为 `fc0c6a7d`。缓冲样本在旧事件后 17.57 秒交给本地比较器，仅匹配旧对象，不认领新对象。此项核对迟到逻辑，未验证现场消息队列、历史保留或回查权限。
- 18 次前后取样均以禁用 CRI 的解析器另查同一 PID，返回未解析。缺 socket 的独立实跑见[宿主联调](https://github.com/tuxbuddy/manage-agent/actions/runs/52257520674)。未覆盖其他运行时、控制器类型、真实宿主映射或脱离实验室的多来源切换。

## 离线复核

在部署仓根目录用 Python 3.10 及以上运行。无需 Docker、集群或凭据。原始单作业 ZIP 的 SHA-256 为 `9428e01e05667ec7a307ef79ec5a46f72a8a895dbf21da00616115287140bf7c`，持久副本 `sample.json` 的 SHA-256 由测试锁定。

```sh
python3 -B scripts/ci/b08/verify.py scripts/ci/b08/sample.json
python3 -B -m unittest discover -s scripts/ci/b08 -p 'test_*.py'
```

核对器拒绝缺少明确拒绝结果、读写混淆、重复样本、身份错配、过期和对照失效等情况。输出仅用于该受控实验。历史记录不能作为当前访问依据。

## 重建试验

仅在新建且用完即销毁的 Linux AMD64 虚拟机执行。需要 cgroup v2、独占的本地 Docker、Go 1.27.5、kubectl、kind v0.24.0、Python 3、Git 和可访问模块、镜像的网络。kind 在这个虚拟机里启动有特权的节点。不要指向共享 Docker、生产集群或已有项目。完整构建步骤见[当次作业文件](https://github.com/tuxbuddy/deploy/blob/2c0914c354d59f516eed5e08f7610cafebbf2edf/.github/workflows/b08-trial.yml)，三仓并列检出，除测试用本地标签外，镜像摘要以 `sample.json` 为准。

```sh
set -eu
umask 077
git clone https://github.com/tuxbuddy/deploy.git deploy
# 固定的旧版脚本从 ku-sdk 子目录读取样例。当前脚本也支持 kubuddy-sdk。
git clone https://github.com/tuxbuddy/kubuddy-sdk.git ku-sdk
git clone https://github.com/tuxbuddy/manage-plugins.git manage-plugins
git -C deploy checkout --detach 2c0914c354d59f516eed5e08f7610cafebbf2edf
# 历史脚本指向已停用的镜像路径。仅修改仓库名，保留原始摘要和样本。
sed -i 's|ghcr.io/tuxbuddy/ku-service@|ghcr.io/tuxbuddy/kubuddy-service@|g' deploy/scripts/ci/b08/lab.py
git -C ku-sdk checkout --detach 01ba2062ff79e4663dc13fc67b7bd8839deaa8d0
git -C manage-plugins checkout --detach f4f5bb3f46bee6a3d950fdfa3d1f3497836746e1
B08_DISPOSABLE=yes python3 -Bu deploy/scripts/ci/b08/trial.py
python3 -B deploy/scripts/ci/b08/verify.py b08.json
```

正常和异常返回均会按创建顺序的逆序清理临时服务、数据库、kind 集群、客户端文件及工作目录，最后删除本地试验镜像。用 `kind get clusters` 和 `docker ps -a --filter name=tb-b08-` 复查。进程被强制中断时销毁这台一次性虚拟机。仅在复核内容后保留 `b08.json`，不要导出 kubeconfig、数据库、服务日志或原始审计文件。

准备中出现过 [Pod 未就绪](https://github.com/tuxbuddy/deploy/runs/161589711621)、[工作负载树缺少 Pod](https://github.com/tuxbuddy/deploy/actions/runs/52254219121)、[副本集自身标签不匹配](https://github.com/tuxbuddy/deploy/actions/runs/52255758214/job/161597335976) 和 [节点采样程序未能执行](https://github.com/tuxbuddy/deploy/actions/runs/52256944061/job/161601257872)。这些运行在取得第一份完整样本前中止，未入成功分母。
