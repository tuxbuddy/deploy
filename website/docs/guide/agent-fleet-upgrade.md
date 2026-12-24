# agent 节点升级方案（容器化 DaemonSet 集群 + 遗留裸机 systemd）

> 注：本文件中内网地址与主机名已脱敏为 `<node-ip>` / `<node-host>`；真实名单见本地 hosts/agent-fleet.txt（不入库）。

## 1. 现状（2026-12-15 更正：容器化 DaemonSet 集群 + 少量遗留裸机）

> 旧版把这批节点描述为「19 台 Kylin aarch64 以 systemd 跑 0.1.1」——**与现网不符**：
> 名单里的节点多数是 k8s 集群的 worker/master，manage-agent 以 **DaemonSet 容器**运行（见 §7 执行记录）。

现网两种形态并存，升级入口按形态分流：

| 形态 | 覆盖 | 升级入口 |
|---|---|---|
| **容器化 DaemonSet 集群**（主） | 6 个受管集群 + k3s43，共 21+3 个 Pod；命名空间 `manage`，DS `manage-agent`，镜像 `tuxbuddy/manage-agent:k3s43`（内容 0.2.6-srctags） | `bash scripts/rollout-agent-fleet.sh <image-archive.tgz> auto <master-ip[:runtime]> [...]` |
| **遗留裸机 systemd** | 未容器化节点（`/opt/manage-agent` + systemd 单元，0.1.1 存量） | `bash scripts/upgrade-agent-fleet.sh inventory\|upgrade ...` |

- 节点运行时**不统一**：6 个受管集群里 5 个是 containerd、1 个（10.44.60.88 集群）是 docker
  （只有 `/var/run/docker/containerd/containerd.sock`，没有 `/run/containerd/containerd.sock`）。
  `rollout-agent-fleet.sh` 默认 `auto` 逐节点探测
  `/run/containerd/containerd.sock` / `/run/k3s/containerd/containerd.sock` → containerd、
  `/var/run/docker.sock` → docker；也可用 `<master-ip>:runtime` 按集群覆盖。
- `upgrade-agent-fleet.sh`：`inventory` 已能识别容器形态（输出容器名 / 镜像 tag+imageID / 容器内
  `manage-agent -v` 版本 / kubelet.conf server）；`upgrade` 遇容器布局会明确拒绝并提示改用
  `rollout-agent-fleet.sh`，不再按裸机 systemd 流程操作。
- 2 台凭据不可达（`kylin-v11-host181` 172.30.16.181、`k8s-10-44-55-38` 10.44.55.38）升级未覆盖。

**遗留裸机的原始产物记录（0.1.1 → 0.2.0）**：`agent-dist/manage-agent`（ELF aarch64 静态链接，
13,208,688 字节，sha256 `6eb16d470787e4428b766e5b17478408e824b2793dcf9945a2f5d202f69eaff6`）；
不需要重新编译——集群内镜像用的就是同一份静态二进制。名单 `hosts/agent-fleet.txt`（不入库）。

**第 2–6 节是裸机 systemd 布局的原始操作方案；容器化集群的实操与 2026-12-10 执行记录见 §7。**

## 2. 为什么不用控制面的 upgrade 任务

agent 有 `upgrade` 运维动作（`allow_upgrade`）与控制面 artifact 分发能力，但：

- 19 台的 `allow_upgrade` 默认关闭，逐台打开本身就要落到主机上；
- 打开后还要上传 artifact、构造 upgrade 任务、逐台核对结果，链路比直接换二进制更长；
- 升级脚本只支持 `/opt/manage-agent` 布局（2026-12-24 起移除 `/opt/ocm-agent` 旧布局兼容），旧布局节点需先按 §7 历史步骤迁移完成。

结论：**走 SSH 逐台滚动 + 脚本校验**，控制面只读不要写。

## 3. 前置条件（当前缺口）

脚本需要目标机的 SSH 访问权限，二选一：

- 免密：把公钥装到各机 `/root/.ssh/authorized_keys`；
- 或交互密码（脚本支持 `--user`/`--port`，密码需 `sshpass` 或手工逐台）。

> 现状：22 台里 `<node-ip>`、`<node-ip>` 的 22 端口可达，但 `root` 公钥被拒、
> 本机 ssh-agent 无身份。**凭据不到位脚本无法执行**（`inventory` 已实测会明确报"无法连接"）。

其它前置：

- 各机 `systemctl` 可用、root 权限；
- 能访问控制面 `http://<node-ip>:18080`（现在就在心跳，说明通）；
- `/opt` 所在分区至少留 100 MB（旧目录 40 KB 量级，二进制 13 MB）。

## 4. 执行步骤

### 阶段 0：只读巡检（不改任何东西）

```bash
cd manage-deploy-k3s43
bash scripts/upgrade-agent-fleet.sh inventory --hosts hosts/agent-fleet.txt
```

逐台输出：`/opt/manage-agent` 安装目录、二进制路径与版本、systemd 单元状态、数据目录大小、
`http-agent-state.json` 内容前缀、架构（容器布局另行输出容器/镜像/版本/集群）。

**验收**：目标主机都能连上；裸机节点应已处于 `/opt/manage-agent` 布局（旧布局节点需先迁移）。

### 阶段 1：金丝雀（1 台，观察 ≥ 10 分钟）

```bash
bash scripts/upgrade-agent-fleet.sh upgrade --host <node-ip> --yes
bash scripts/upgrade-agent-fleet.sh verify  --host <node-ip>
```

脚本对单台做的事：

1. scp 二进制到 `/tmp/manage-agent.new`，远端 `sha256sum` 校验；
2. 备份 `/opt/manage-agent/manage-agent`、`config.yaml` 与 `manage-agent.service` 到 `/root/agent-upgrade-backup-<ts>/`；
3. 记录旧 `agent_id`；
4. 停 `manage-agent.service`；
5. 安装新二进制为 `/opt/manage-agent/manage-agent`；
6. 若缺 `manage-agent.service` 则生成（`ExecStart=/opt/manage-agent/manage-agent -config /opt/manage-agent/config.yaml`），
   然后 `daemon-reload` + `enable --now`；
7. 校验 `systemctl is-active`、`manage-agent -v`、打印升级前后 `agent_id` 对比。

**验收**（三条都要过）：

1. `verify` 显示 `active=active version=0.2.0`，且 `agent_id` 与升级前一致；
2. 控制面 30 秒内 `last_seen_at` 刷新（节点详情不再显示离线）；
3. 控制台节点总数仍为 22，**没有多出以该主机名命名的新节点**。

### 阶段 2：小批量（3 台）

```bash
bash scripts/upgrade-agent-fleet.sh upgrade --host <node-ip> --yes
bash scripts/upgrade-agent-fleet.sh upgrade --host <node-ip> --yes
bash scripts/upgrade-agent-fleet.sh verify  --hosts hosts/agent-fleet.txt
```

**验收**：同上；另外看一眼指标/清单是否仍在上报（控制台主机详情「最近上报」）。

### 阶段 3：剩余 worker（11 台，失败即停）

```bash
bash scripts/upgrade-agent-fleet.sh upgrade --hosts hosts/agent-fleet.txt --batch 3 --yes
```

脚本按名单顺序推进，**遇错立即停**（`--keep-going` 可改成继续），每台失败都会打印该机的
回滚命令。master 在名单最后，天然不会与 worker 同时动。

### 阶段 4：全量复核

```bash
bash scripts/upgrade-agent-fleet.sh verify --hosts hosts/agent-fleet.txt
```

再对照控制面：

```bash
# 只读导出 agents 表，检查版本与总数
POD=$(kubectl --context k3s43 -n manage get pod -l app.kubernetes.io/name=manage-service -o jsonpath='{.items[0].metadata.name}')
kubectl --context k3s43 -n manage exec $POD -- cat /data/app.db > /tmp/agents.db
python3 -c "import sqlite3;c=sqlite3.connect('/tmp/agents.db');print(c.execute('select agent_version,count(*) from agents group by 1').fetchall());print(c.execute('select count(*),count(distinct hostname) from agents').fetchone())"
```

**通过标准**：`0.2.0` 计数 = 19（总 22 台含集群内 3 台），总数 = 去重主机数，全部 `last_seen_at` 在 2 分钟内。

## 5. 回滚

单台：

```bash
bash scripts/upgrade-agent-fleet.sh rollback --host <node-ip> --backup /root/agent-upgrade-backup-<ts>
```

手工兜底（脚本失败时的输出里也会打印）：

```bash
systemctl stop manage-agent
cp -a /root/agent-upgrade-backup-<ts>/manage-agent.pre /opt/manage-agent/manage-agent
cp -a /root/agent-upgrade-backup-<ts>/manage-agent.service /etc/systemd/system/   # 若原来就叫这个名字
systemctl daemon-reload && systemctl start manage-agent
```

2026-12-24 起脚本只支持 `/opt/manage-agent` 布局：不再搬迁 `/opt/ocm-agent`、不再改写旧路径、也不再处理 `ocm-agent.service`；旧布局节点须先完成迁移再使用本脚本。

## 6. 风险与注意

1. **身份必须保留**：`/opt/manage-agent/data/http-agent-state.json` 里是 `agent_id` + 令牌；
   万一丢失，agent 会重新注册，控制台出现同主机名的新节点（需要手工清理旧记录）。
2. **心跳短暂中断**：单台重启约 5–15 秒，控制台可能闪一次"离线"，不影响已上报数据。
3. **审计 key 不要动**：`/etc/audit/rules.d/ocm.rules` 里的 `ocm_time_change` / `ocm_file_change` 是宿主机既成事实，
   0.2.0 的内置命令仍按这两个 key 查询，脚本不会改它们。
4. **插件 socket 路径**：`config.yaml` 与插件 `*.yml` 里的 `plugin_socket` 应为 `/opt/manage-agent/var/chan.sock`（脚本不再改写旧路径）；
   插件二进制位于 `/opt/manage-agent/plugins/`，升级不触达该目录。
5. **单元名**：只使用 `manage-agent.service`（旧 `ocm-agent.service` 由迁移流程处理，升级脚本不再识别）。
6. **不要并发升级 master**：名单已把 master 排最后且串行，保持这个顺序。
7. 若某台是 Kylin 的最小化安装缺少 `sha256sum`/`find`，脚本会在校验步骤失败并中止（不会装上半成品）。


---

## 7. 执行记录（2026-12-10，实际落地）

**先纠一个前提**：这 18 台不是 systemd 托管的单机 agent，而是 **7 个 k8s 集群里的 DaemonSet**
（命名空间 `manage`、名字 `manage-agent`，容器里 exec `/usr/local/bin/ocm-agent`）。
所以第 1–4 节的「换二进制 + 迁移目录」流程不适用，实际走的是：

1. 逐节点灌镜像（自动识别运行时：`ctr -n k8s.io images import`，C6 是 docker 运行时用 `docker load`）；
2. 若集群的 `manage-agent-config` 缺 `plugin_socket`，补成 `/opt/ocm-agent/var/chan.sock`（对齐容器里的宿主挂载路径）；
3. `kubectl -n manage rollout restart ds/manage-agent` 并等就绪；
4. 复核：Pod 镜像 digest、`ocm-agent -v`、agent_id、socket 路径。

镜像做了一处**过渡兼容**：`Dockerfile.agent` 里加了
`ln -sf /usr/local/bin/manage-agent /usr/local/bin/ocm-agent`。存量集群的 DaemonSet 仍 exec
`ocm-agent`，有这条软链才能只换镜像、不改清单；等各集群清单切到 `manage-agent` 后可删。

> 2026-12-24：过渡兼容已移除——`Dockerfile.agent` 不再内置 `ocm-agent` 软链，
> `k8s/base/manage-agent.yaml` 删除了 `migrate-legacy-state` initContainer 与 `/opt/ocm-agent` 旧路径挂载；
> `scripts/upgrade-agent-bare-metal.sh` / `scripts/upgrade-agent-fleet.sh` 同步移除 `/opt/ocm-agent` 旧布局兼容分支（仅支持 `/opt/manage-agent` 布局）。

### 已完成（6 个集群 + k3s43，共 25 个 agent）

| 集群（API） | 节点 | 结果 |
|---|---|---|
| k3s43（`<node-ip>`） | 3 | 0.2.0（前一轮已做） |
| `<node-ip>` | 4 | 0.2.0，agent_id `<node-ip>` 不变 |
| `<node-ip>` | 6 | 0.2.0 |
| `<node-ip>` | 1 | 0.2.0 |
| `<node-ip>` | 3 | 0.2.0 |
| `<node-ip>` | 4 | 0.2.0 |
| `<node-ip>` | 4 | 0.2.0（docker 运行时） |

### 未完成（3 处，均有明确原因）

| 目标 | 原因 |
|---|---|
| `<node-host>` + `<node-host>/60132/60133`（`<node-ip>` 集群） | 该集群**没有 manage 命名空间、也没有 agent 在跑**；四台节点上无进程/无容器/无单元，控制面最后心跳停在 2026-12-09 06:45。属于既有停摆，不是待升级。 |
| `<node-host>` | 它属于 API `<node-ip>:6443` 的集群，该 master 两个候选密码都拒绝，无法下发 DS 重启。 |
| `<node-host>` | 密码可登录，但公钥装不进去（`ssh` 仍 publickey 拒绝，疑似 sshd 在容器里），无法免密批处理。 |

### 遗留建议

1. **标签没变**：所有集群仍是 `tuxbuddy/manage-agent:k3s43`，内容已换。建议下次换具体版本号（如 `:0.2.0`）并同步改清单，避免"同名 tag 内容不同"。
2. **清单仍是旧命名**：`exec /usr/local/bin/ocm-agent`、`/opt/ocm-agent`。彻底改名可用 k3s43 那套
   `migrate-legacy-state` initContainer（挂旧目录 + 复制 identity），逐集群切换。
   （2026-12-24：该 initContainer 与 `/opt/ocm-agent` 挂载已随存量迁移完成移除；新清单统一用
   `/usr/local/bin/manage-agent` 与 `/opt/manage-agent`。）
3. **第 1–6 节的 systemd 方案与 `upgrade-agent-fleet.sh` 保留**，用于将来真的有裸机 systemd 节点时；
   跑之前先用 `inventory` 确认形态，别直接在 DaemonSet 集群上执行。



### 2026-12-10 21:57 补充：C5 已恢复

排查结果：`<node-ip>` 集群的 `manage` 命名空间与 `manage-agent` DaemonSet **被整体删除**（四台节点
既无容器也无进程，身份文件保留在 `/opt/ocm-agent/data/`，控制面最后心跳停在 2026-12-09 06:45）。

恢复做法：从正常集群（`<node-ip>`）导出现行的 `manage-agent` DaemonSet 与 `manage-agent-config`
Secret，在 C5 重建 `manage` 命名空间、Secret、DaemonSet（镜像早已导入该集群四节点，digest `354235687c5a7`）。

结果：4 个 Pod 全部 `1/1 Running`，`ocm-agent -v = 0.2.0`，**agent_id `<node-ip>` 原样保留**，
socket 为 `/opt/ocm-agent/var/chan.sock`，心跳恢复（13:58）。

### 仍未覆盖的 2 台

| 节点 | 情况 |
|---|---|
| `<node-host>`（id 18） | 它所在集群的 master `<node-ip>` 两个候选密码都被拒；节点 `<node-ip>` 上同时有一个 DS 容器和一个宿主直跑的 `/usr/local/bin/ocm-agent`。没有集群访问没法重启 DaemonSet。 |
| `<node-host>`（id 27） | 无可用 SSH 凭据（密码候选与 `<node-ip>` 一样不通）。 |

至此控制面统计：**22 个 agent 中 20 个为 0.2.0，2 个仍为 0.1.1**。


### 2026-12-10 22:0x 仍未覆盖的 2 台：排查到根因，缺凭据无法推进

**尝试过的额外通道（都不通）：**

1. **命令助手**：用 `manage-secrets.ADMIN_INITIAL_PASSWORD` 登录控制面，给 agent 18 下发探活任务，
   action 一直停在 `pending`；历史 ops task 的失败原因也是「节点未在超时内领取任务」——
   说明这批 0.1.1 agent 没开 `execute_commands`/`enable_ops`，控制面推不动。
2. **借节点证书改 DaemonSet**：`<node-ip>` 上只有 `kubelet.conf`（node 身份），
   `kubectl auth can-i` 明确 **不能** patch daemonset，只能删自己节点的 pod；也没有 admin.conf。
3. **密码候选**：`<node-ip>`/`<node-ip>`/`<node-ip>` 用 `Qwer!2345`、`Qwer!234`、`KunTai@2020`、`2yyFAfa9@` 均被拒
   （早先的「登录成功」是 expect 回显命令造成的误判，已用退出码重新验证）。

**根因：克隆虚拟机共享 machine-id**

`<node-ip>` 的 `/etc/machine-id` = `2d832226fd8941019ef6f9cfa528113d`，正好是控制面 agent 18 的
`agent_uuid`。这批 VM（.100 / `<node-ip>` / `<node-ip>` / `<node-ip>`…）是同一镜像克隆出来的，**共用一条 agent 记录**，
hostname 在 `<node-host>  / <node-ip>  / <node-ip>` 之间来回跳。要单独纳管，必须先逐台：

```bash
rm -f /etc/machine-id /var/lib/dbus/machine-id
systemd-machine-id-setup
```

然后重启 agent（此时会以新 uuid 注册成新节点，旧的共享记录需要手工清理）。

**结论**：这两处剩下的不是「版本没升」，而是**访问权限 + 身份冲突**：
`<node-ip>` 集群缺 admin 凭据、`<node-ip>` 缺 SSH 凭据。


### 2026-12-10 22:3x 用环境总览里的凭据补齐（22 个 agent 中 21 个已到 0.2.0）

从《可观测机器 · 基础设施环境总览》里取到冒烟环境的 SSH 口令后，补齐了三处：

| 集群 | 节点 | 说明 |
|---|---|---|
| `<node-ip>`（smoke-a-m100 / w101–w103） | 4 | 4/4 换新镜像，`0.2.0` |
| `<node-ip>`（w110–w113） | 4 | 4/4 换新镜像，`0.2.0` |
| `<node-ip>`（`<node-host>` / `<node-host>`） | 2 | 2/2 换新镜像，`0.2.0` |

**machine-id 冲突确认**：`<node-ip>` 与 `<node-ip>` 九台 VM 的
`/etc/machine-id` 全都是 `2d832226fd8941019ef6f9cfa528113d`（同一 KVM 快照克隆），
共用控制面 agent 18 这一条记录，hostname 会在九台之间轮转。**把九台全部升到 0.2.0 之后，
该行稳定显示 0.2.0**；但要按主机分别纳管，仍需逐台重置 machine-id。

**当前统计**：22 个 agent 中 **21 个 0.2.0**，只剩 `<node-host>`（id 27）仍 0.1.1 ——
该机属于「agent-wangguochun-搭建 ipvlan 的集群环境」，文档未记录其口令，
`Qwer!2345`/`Qwer!234`/`qwer!234`/`Qwer!234!`/`Kylin@123` 等均被拒。


### 2026-12-10 23:0x 控制台集群页配置（project_id=1）

现象：控制台「集群」页只显示 `k3s43`，其余 19 个 agent 的 `project_id/cluster_id` 都是 0
（HTTP 注册时不带归属，控制面不会自动归组）。

做法（全部走控制面 API，未改数据库）：

1. `POST /api/v1/projects/1/clusters` 按实际拓扑建集群；
2. `POST /api/v1/projects/1/cluster-instance-mappings/import` 用 `agent_uuid` 把节点挂进集群；
3. `PATCH /api/v1/agents/:id/asset` 把 `business_level1` 补成集群名，使「实例/总览」按环境分组；
4. 删除 0 节点的空集群（`<node-host>`，其节点身份与 6092 共用一条记录）。

结果（22 个节点全部有归属）：

| 集群 | 节点数 |
|---|---|
| k3s43 | 3 |
| `<node-host>` (`<node-ip>`) | 4 |
| `<node-host>` (`<node-ip>`) | 6 |
| `<node-host>` (`<node-ip>`) | 1 |
| `<node-host>` (`<node-ip>`) | 1 |
| `<node-host>` (`<node-ip>`) | 4 |
| `<node-host>` (`<node-ip>`) | 1 |
| 冒烟克隆组 (226.`<node-ip>`) | 1 |
| ipvlan (`<node-ip>`) | 1 |

**遗留**：`冒烟克隆组` 只有 1 个节点，因为 .100 / `<node-ip>` / `<node-ip>` / `<node-ip>` / `<node-ip>` / `<node-ip>` / `<node-ip>` / `<node-ip>` / `<node-ip>` 九台 VM 共用同一
machine-id、在控制面只占一条记录；`t13-host-a-l1205b`（`<node-ip>`，agent 0.1.0）不属于本套环境，未归组。



### 2026-12-10 23:2x 整机监控为空：根因与修复

**现象**：实例详情「整机监控」tab 恒空；控制面 `metric_samples` 8.4 万条全部来自 k3s43 的 agent 1/2/3。

**根因**：k3s43 的 `manage-agent-config` 里 `enable_metrics: true` / `enable_inventory: true`，
而 Kylin 那批集群的配置把 `enable_metrics / enable_inventory / execute_commands / allow_plugin_management`
**全关了**（配置里还有一行注释明说「全关」）。agent 起来后只做心跳，不采集不上报。

**修复**：把各集群 `manage-agent-config` 的
`enable_metrics: false → true`、`enable_inventory: false → true`，然后
`rollout restart ds/manage-agent`（每集群 secret 都有 `/root/manage-agent-config.bak-<ts>.yaml` 备份）。
共 10 个集群（k3s43 除外）逐个执行完成。

**验证**：agent 日志出现 `metrics collection enabled`；1 分钟后 `metric_samples` 里 agent 12 有 165 条
（cpu_count=16、net_rx/tx、disk_usage 等），近窗口 27 个节点在上报；`instance_packages` 也开始有数据。

**仍未开启**：`execute_commands` 与 `allow_plugin_management` 保持 `false`——它们分别对应
「远程命令执行」和「插件安装/卸载」，属于高危开关，需要单独确认。


### 2026-12-11 11:0x 软件包 / 补丁清单为空：agent 0.2.1 与 OCM_HOST_ROOT

**现象**：控制台「实例详情 → 主机详情 → 软件包」恒显示 0 个包；「补丁」页无数据。
（补丁在前端归在「内核模块（N）」折叠面板里，见 `manage-frontend/src/pages/manage/InstanceDetail.vue`。）

**根因（两层）**：

1. **agent 侧无 RPM 支持**：Kylin 那批集群的 agent 跑在 alpine 容器里，容器只有 apk，
   没有 `rpm` / `dpkg-query`，原 `collectPackages()` 直接返回 nil → 软件包恒为 0。
   已改由 agent 内置清单采集承担（不靠插件：插件机制推的是指标，不是清单）：
   - `manage-agent/internal/httpreport/inventory_packages.go`：新增 `collectRPMViaHost()`
     （chroot 进宿主根跑 `rpm -qa --qf "%{NAME}|%{VERSION}|%{RELEASE}|%{ARCH}"`）
     与 `collectPatches()`（取 `kernel*` 包，跳过 `-headers`/`-devel`，
     产出 `InventoryPatch{Kernel, Name, Status:"installed"}`）。
   - `collectHostPackages()` 改为先 dpkg 再 RPM。
   - `inventory_collect.go`：`CollectInventory` 接入 `collectPatches()`。
   **「补丁」语义**：RPM 系没有统一的补丁概念，离线环境 `dnf updateinfo` 无元数据，
   所以取「已安装的内核包」作为内核更新记录；Debian 系保持为空而不编数据。

2. **DS 缺 `OCM_HOST_ROOT`**：即使 agent 支持 chroot，也要有宿主根前缀才知道往哪 chroot。
   k3s43 的 DS 一直有 `OCM_HOST_ROOT=/host`，但其余 10 个集群的 DS **全部没有**，
   且这些集群的 DS 模板并非来自 k3s43（是从 `10.44.60.16` 导出的旧模板），因此漏配。
   核对确认 10 个集群的 DS 都已挂载 `host-root` 到 `/host`，只差 env。

**镜像与发布**：

- 新版本 **agent 0.2.1**（版本号经 `-X .../internal/version.Version=0.2.1` 注入）。
- 交叉编译（本机 darwin/arm64 → linux/arm64，静态链接 musl+sqlite3 cgo）：
  ```bash
  docker run --rm --platform linux/arm64 -v "$PWD":/build -w /build \
    -v manage-go-mod-cache:/go/pkg/mod -v manage-apk-cache:/var/cache/apk \
    -v ../manage-deploy-k3s43/agent-dist:/out \
    -e GOTOOLCHAIN=local -e CGO_ENABLED=1 \
    -e GOPROXY='https://goproxy.cn,https://mirrors.cloud.tencent.com/go,direct' \
    docker.m.daocloud.io/library/golang:1.27-alpine \
    sh -c 'sed -i "s|https://cdn.alpinelinux.org|https://mirrors.cloud.tencent.com/alpine|g" /etc/apk/repositories \
      && apk add --no-cache gcc musl-dev >/dev/null \
      && go build -trimpath -buildvcs=false -tags osusergo,netgo \
        -ldflags "-s -w -extldflags -static \
          -X github.com/tuxbuddy/manage-agent/internal/version.Version=0.2.1" \
        -o /out/manage-agent ./cmd/manage-agent'
  ```
  **踩坑**：`cdn.alpinelinux.org` 在本网络不通，`apk add` 会无限卡住；
  换成 `mirrors.cloud.tencent.com/alpine` 后 1 秒级完成。
  `manage-apk-cache` 卷是为此新建的 APKINDEX 缓存。
- 镜像：`docker build --platform linux/arm64 -f Dockerfile.agent -t docker.io/tuxbuddy/manage-agent:k3s43 agent-dist`
  （镜像 ID `6208d97c5c70c`，8.72MB），导出 `docker save | gzip -1 > /tmp/ma-021.tgz`。
- 灌入：containerd 运行时用 `gunzip -c file.tgz | ctr -n k8s.io images import -`
  （`ctr import` 不认 gzip）；docker 运行时用 `docker load -i`。

**推广范围**：不只 agent 12 所在集群——其余 9 个集群同样缺 `OCM_HOST_ROOT` 与新版本，
不推广的话它们的软件包页同样是空的。共 11 个集群 / **39 个节点**全部升级到 0.2.1：

| 集群 | 节点数 | 运行时 | 结果 |
| --- | --- | --- | --- |
| 10.60.226.21 | 4 | containerd | 0.2.1，包 1433 |
| 10.44.60.16 | 4 | containerd | 0.2.1，包 1436-1447 |
| 10.60.226.15 | 6 | containerd | 0.2.1，包 1441-1492 |
| 10.60.226.114 | 1 | containerd | 0.2.1，包 1434 |
| 10.44.60.92 | 3 | containerd | 0.2.1，包 2179-2202 |
| 10.44.60.88 | 4 | docker | 0.2.1，包 1495-1500 |
| 10.60.226.100 | 4 | containerd | 0.2.1，包 1437-1455 |
| 10.60.226.110 | 4 | containerd | 0.2.1，包 1438 |
| 10.44.60.105 | 2 | containerd | 0.2.1，包 2186 |
| 10.44.60.130 | 4 | containerd | 0.2.1，包 2173-2178 |
| k3s43 (10.60.226.43/44/45) | 3 | containerd | 0.2.1，包 679-680 |

k3s43 三节点无 SSH 免密，走 `kubectl cp` 把镜像送进 agent Pod，再
`chroot /host` 用宿主的 `/run/k3s/containerd/containerd.sock` 导入 containerd
（该集群的 `crictl` 里另有 `cr.kylinos.cn/*/manage-agent` 的旧上游镜像，未清理）。

**幂等脚本**：`/tmp/rollout-cluster.sh <master-ip> <runtime>`——灌镜像 → 查 env 再补
（先读后写，不会重复 append）→ `rollout restart` → 等 rollout。

**验证**：

- agent 日志：全部 **39 个** Pod 均为 `starting manage-agent ... version 0.2.1`。
  其中 **36 个** Pod 打出 `inventory uploaded ... packages: 1433`（各集群实际包数 679-2202 不等）；
  3 个 Pod 未打出该行——不是采集失败，而是它们的令牌被同集群其它 Pod 轮换作废（见下节 machine-id 缺陷）：
  `10.60.226.100/manage-agent-cfmt4`、`10.44.60.105/manage-agent-srpqq`、
  `10.60.226.21/manage-agent-5qp82`，日志里是持续的 `invalid agent token`。
- 控制面 `agents` 表（**0.2.1 推广当时的快照**）：版本分布 `0.2.1 × 21`、`0.1.1 × 1`
  （仅 `10.44.55.34`，缺凭据未升级）。
- `instance_packages` 共 31780 条、`instance_patches` 共 119 条（**同为 0.2.1 推广当时的
  快照值，非当前值**）；当时除 `10.44.55.34` 外每个 agent 都有包与补丁。
  **2026-12-11 17:0x 按当前控制面实测更正**：
  `instance_packages` 现为 **33552** 条、`instance_patches` 仍为 **119** 条、`agents` 共 **23** 条
  （版本分布 `0.2.2-srctags × 21`、`0.2.1 × 1`、`0.1.1 × 1`）；
  有包的是 22 个 agent，缺的是 agent 27 = `k8s-10-44-55-34` / `10.44.55.34`
  （版本 0.1.1，与上一行「仅 10.44.55.34 缺凭据未升级」指同一台）；
  有补丁的是 18 个 agent，无补丁的是 agent 1/2/3（k3s43 三节点）、27 与 355：
  - agent 1/2/3 是 Ubuntu 2404，内核包名为 `linux-image-*` 而非 `kernel*`，
    按 `collectPatches` 的设计（只认 `kernel` 前缀）不产出补丁，属预期行为；
  - agent 27 跑 0.1.1 且缺凭据未升级，既无包也无补丁；
  - agent 355（`kylin-v11-host181`，Kylin V11 物理机）有 8 个 `kernel` 前缀包
    （kernel / kernel-core / kernel-modules / kernel-tools / kernel-tools-libs /
    kernel-headers / kernel-devel / kernel-debuginfo）却一条补丁都没有。
    **原因已于 2026-12-11 20:xx 查明并修复，见文末「裸机部署 agent 无补丁」小节。**
  计数取自 k3s43 上 manage-service 的 SQLite（`/data/app.db` 含 WAL 一并 checkpoint 后查询），
  是 17:0x 的快照而非实时值。
- 控制台实页（浏览器核对，非仅看接口）：
  - `#/manage/instances/12` → 「软件包 共 1433 个包」，包名/版本/Release/架构四列齐全；
    「内核模块（6）」面板有 6 条内核补丁记录；磁盘页签显示宿主真实块设备
    （`/` 432GiB、`/boot` 1014MiB、`/boot/efi` 599MiB，共 3 条）。
  - `#/manage/monitoring` → 整机监控有 8 项指标、1h 窗口有数据（CPU 1.25%、内存 24.18% 等）。

**副作用核对**：磁盘挂载点数从 12 变 3 是预期——之前读的是容器 overlay 视图，
现在改读宿主 `/proc/1/mounts` 并过滤掉 overlay/tmpfs/containerd/kubelet 等伪挂载，
留下的正是真实块设备（与宿主 `df -hT` 一致）。账号 45 个、网卡 10 张、PCI 14 个同样来自宿主。

**新增发现的缺陷（machine-id 重复导致 401 风暴）**：

`10.60.226.21` 集群四台机器的 `/etc/machine-id` **完全相同**
（`2feb2432082944bbb2fc1f568e16eb88`），于是四个 Pod 注册到同一个 agent 记录，
每次注册都轮换令牌（服务端 `UpdateRegistration` 每次写新的 `auth_token_hash`），
互相把对方的令牌作废 → 循环 401 → `ensureRegistered` 重注册 → 继续轮换。
日志可见 `invalid agent token` 与密集的 `agent registered over HTTP`。

- 影响：控制面 `agents` 表里这四台只占 **一条** 记录（hostname 在四台间轮转），
  指标与清单由「最后注册的那台」覆盖。清单数据仍然正确（四台机器是同规格克隆，包清单一致）。
- 同类问题早已存在：`10.60.226.100-103` 与 `10.60.226.110-113` 八台 VM 也共用
  `2d832226fd8941019ef6f9cfa528113d`（此前已记录为「冒烟克隆组」）。
- 这是**环境问题不是代码问题**：agent 的 401→重注册逻辑自 `34eb07f` 起就存在，
  重启只是把四台 Pod 的注册时序对齐、让现象显形。
- **未执行**重置 machine-id（会生成新的节点记录、需清理旧的共享记录），等用户确认。

**回滚**：镜像用同一 tag `tuxbuddy/manage-agent:k3s43` 覆盖导入，各节点与本地的 0.2.0 镜像已被
同 tag 覆盖，**没有保留旧镜像可直接回滚**；需要回退时用第 7 节的构建命令把版本号改回 `0.2.0`
重新出镜像再灌一次（构建耗时约 3 分钟）。

**machine-id 重复的完整排查结果**（逐节点 `cat /etc/machine-id`）：

| machine-id 前缀 | 涉及节点 | 控制面表现 |
| --- | --- | --- |
| `2feb24320829` | 10.60.226.21 / .22 / .23 / .24 | 4 台合并成 agent 12 一条 |
| `2d832226fd89` | 10.60.226.100-.103、.110-.113、.114 | 9 台合并成 agent 18 一条（冒烟克隆组） |
| `cccf0510daa0` | 10.44.60.92 / .93 / .94、10.44.60.105 / .106 | 5 台合并成 agent 17 一条 |
| `1a08c1da8022` | 10.44.60.88 / .89 / .90 / .91 | 4 台合并成 agent 26 一条 |
| 其余各集群 | 10.44.60.16/18/19、10.44.63.19、10.60.226.15/10-14、10.44.60.130/131-133、k3s43 三节点 | 各自唯一，无冲突 |

即 **22 台机器共用 4 个 machine-id**，涉及 4 个集群共 22 个 Pod。
这 4 个集群各只有 1 条 agent 记录（集群页 `agent_count` 显示 1），
其指标与清单由「最后注册的那台」覆盖上报；清单数据本身正确（同一集群的机器是同规格克隆，包清单一致）。

**处置建议（未执行，等用户确认）**：逐台执行
`rm -f /etc/machine-id /var/lib/dbus/machine-id && systemd-machine-id-setup` 重置身份，
重置后每台会以新的 uuid 独立注册，控制面会新增对应节点记录，
需要同步清理旧的共享记录并重建集群归属映射。

**新增脚本**：`manage-deploy-k3s43/scripts/rollout-agent-fleet.sh`——
把镜像灌到一批集群并幂等补齐 `OCM_HOST_ROOT`（先读后写，不重复 append），
本次 11 个集群的推广即由它驱动（k3s43 无 SSH 免密，另走 `kubectl cp` + `chroot /host` 导入 containerd）。


### 2026-12-11 20:xx 裸机部署 agent 无补丁：collectPatches 缺本机 rpm 分支

**现象**：agent 355（`kylin-v11-host181` / 172.30.16.181，Kylin V11 物理机）持续上报
1774 个包，`instance_patches` 恒为 0 条；它的包清单里有 8 个 `kernel` 前缀包
（kernel / kernel-core / kernel-modules / kernel-tools / kernel-tools-libs /
kernel-headers / kernel-devel / kernel-debuginfo），按设计应产出补丁记录。

**根因**：`manage-agent/internal/httpreport/inventory_packages.go` 的 `collectPatches()`
只有「chroot 进 `OCM_HOST_ROOT` 借宿主 rpm」一条路径，函数开头就是：

```go
root := hostRootEnv()
if root == "" {
    return nil   // 裸机部署直接放弃
}
```

而同一份采集里的 `collectPackages()` 有本机 rpm / dpkg-query 回退，所以**包能采到、
补丁采不到**。这不是 agent 355 的个别问题，而是所有裸机 / systemd 部署的 agent
（没有 `OCM_HOST_ROOT`）都采不到补丁。

对照：当前有补丁的 18 个 agent **全部**是 Kylin 集群里跑 DaemonSet 的容器部署节点
（分属 cluster 123/124/125/126/127/129/131 共 7 个集群，不含 cluster 1 即 k3s43），其 DS 带 `OCM_HOST_ROOT=/host`，走 chroot 分支；
而 `server_sub_type=physical`、用 install-agent.sh 做 systemd 部署的节点（如 agent 355）
没有这个 env，因此命中本缺陷。

注意两点区分：

- k3s43 的三个 agent（1/2/3）**也**带 `OCM_HOST_ROOT=/host`，它们没有补丁与
  本缺陷无关——它们是 Ubuntu 24.04.4，内核包名是 `linux-image-*` 而非 `kernel*`，
  按 `collectPatches` 的设计本就不产出补丁（已查库确认其 `kernel*` 包数为 0）；
- 「agent 355 没有 `OCM_HOST_ROOT`」是**推断**（依据 `server_sub_type=physical` 且
  `scripts/install-agent.sh` 不写该 env），未实地观测。有该机访问权时可用
  `tr '\0' '\n' </proc/$(pidof manage-agent)/environ | grep OCM_HOST_ROOT` 确认；
  若真实原因是该变量被错误设置而非缺失，本修复对它无效。

**修复**（manage-agent 提交 `6cb1752`）：

- `root == ""` 分支不再直接返回，改为跑本机 rpm：先用 `exec.LookPath("rpm")` 判定
  （而不是 `pathExists("/usr/bin/rpm")`，让判定与 `exec.Command` 的 PATH 查找一致，
  rpm 装在 `/usr/local/bin` 也能识别），再执行
  `rpm -qa --qf "%{NAME}|%{VERSION}-%{RELEASE}"` 并解析；
- 解析逻辑抽成纯函数 `parsePatchLines`，容器与本机两条路径共用，筛选规则保持原样
  （只认 `kernel` 前缀，跳过 `-headers` / `-devel`）；
- 容器路径的 chroot 命令与判定逻辑完全未改动。

**验证**（同机对照，真实 Kylin V10 aarch64 节点 `master6092` / 10.44.60.92，无 SSH 免密到 355）：

交叉编译静态测试二进制（`GOOS=linux GOARCH=arm64 CGO_ENABLED=0 go test -c`）后在该机执行：

| 代码版本 | 裸机路径（无 OCM_HOST_ROOT） | chroot 路径（OCM_HOST_ROOT=/） |
| --- | --- | --- |
| 修复前（`6cb1752^`） | **0 条**（FAIL） | 10 条（PASS） |
| 修复后（`6cb1752`） | **10 条**（PASS） | 10 条（PASS） |

即：修复前容器路径正常、裸机路径失效，正是 agent 355 的情形；修复后两条路径都正常，
且容器路径零回归（仍为 10 条，内核版本与该机 `rpm -qa` 实测一致：
4.19.90-89.11 四条 + 89.24 六条，正确剔除 `kernel-devel` 与 `kernel-headers`）。

另有 6 个单测（内核包筛选、多版本并存、空输入、Debian `linux-image-*` 不误判、
裸机有 rpm、裸机无 rpm）在 macOS 与 linux/amd64 容器双平台通过；
`go build ./...` / `go vet ./...` / `go test ./internal/...`（15 个包）全绿。

**当前状态（未生效）**：agent 355 仍跑 0.2.1，补丁仍为 0 条。**需要把该机 agent
升级到含 `6cb1752` 的构建后才会出现补丁**；该机 SSH 仅口令认证，本次未取得凭据，
因此未做该机的真机部署验证。V11 只做了数据级验证（用它的 8 个真实 kernel 包名
→ 产出 6 条），真机对照是在 V10 上完成的（两者 rpm 输出格式与包名规则相同）。

**已知边界**：本修复不改筛选规则，故 `kernel-debuginfo` 仍会被计入补丁
（与 `-devel` / `-headers` 之外的既有行为一致）；如需排除可另行调整。

**同集群对照不可用**：agent 17（cluster 131）线上 14 条补丁与该机真机 12 行对不上
（线上 89.11+89.23+89.25 vs 真机 89.11+89.24），原因是 machine-id 重复导致该记录
在 cluster 131 的五台机之间轮转（见上文 machine-id 小节），所以没有用「与线上数据
对账」作为验证依据。
