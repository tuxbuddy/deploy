# 无 AI 单机面板的安装、升级与恢复

[跟踪 #57](https://github.com/tuxbuddy/deploy/issues/57) · 2026-12-27 UTC · 隔离的 Linux arm64 容器、Docker Compose、SQLite、单节点

**后续核验 · 2026-12-28**　[新环境重建未能通过原锁](panel-readiness.md)。下文只记录 12 月 27 日隔离副本的结果。缺少当时核验过的完整包时，停在输入核对，不执行升级或恢复。

**本轮决策**　在下表的小型数据副本上，服务端 0.4.2 可以一次迁移到 0.9.0。先迁服务，原 Agent 接通并上报，再换宿主和插件。无需中间版本。只验证这一对固定输入。候选尚未发布，升级前须在目标环境的离线副本上演练。其他组合、现场旧库、生产切流均未测。

| 输入 | 原组合的本地重建 | 面板候选 |
| --- | --- | --- |
| 面板包 | 0.4.2-replay.1 | 0.4.3-rc.1 |
| 服务端 / 控制台 | 0.4.2 / 0.6.0 | 0.9.0 / 0.7.0 |
| 宿主 / 采集器 | 04c5d74，树内编译 | 3fd5fa4，配 manage-plugins v0.2.0 |
| 全新空卷安装 | 50.853 秒 | 37.314 秒 |
| 输入锁 SHA-256 | `b1e8bd2dab56ae231f280b5199baad8d99d2404f441f5fd66c05c01eb3c566a0` | `4269ca2d5758ad17aabdfade2ebcfb00e030672ca38259eb4c04a7f903e400ee` |

两套包均由校验过的上游服务端二进制和控制台归档重建。固定基础镜像与配置 ID 见[发行输入](release.md)。历史标签未保存当时的 OCI 摘要。安装计时从启动离线安装脚本到健康检查结束，含导入镜像，不含构建、注册和浏览器。两端均实测 `/readyz`、`/manage/`、登录后项目列表为 200，`/ai/` 为预期的 503。每个面板仅有服务端和前端两个服务，Agent 在同一 Docker 主机的独立容器运行。

## 升级与恢复记录

| 环节 | 观察 |
| --- | --- |
| 原实例停写 | 17:09:27.860，完整数据卷归档 4,421,632 字节。13 个文件计算摘要，备份并核验 3.313 秒。旧库 99 张业务表，完整性通过 |
| 验证备份 | 在新的空卷还原 7.122 秒，原面板 8.811 秒就绪。原凭据登录、原节点、规则、任务和插件结果均匹配，63.0 秒观测到心跳和两路新样本 |
| 同卷迁移 | 在还原副本上只切换面板镜像和配套输入记录，`MIGRATION_MODE=auto` 到服务及登录检查 13.232 秒。旧 Agent 在新服务上 65.2 秒内出现两路新样本 |
| 再启动 | `MIGRATION_MODE=skip` 校验通过，11.121 秒就绪。换用候选采集组合 64.5 秒内心跳和两路事件推进。任务 1 未变，任务 2 新建成功 |
| 启动失败 | 17:26:05.937 开始，用临时空库和 `skip` 启动，0.680 秒后因结构不匹配退出，退出码 1，未覆盖面板库 |
| 只退镜像 | 原卷保留，换回原服务端与控制台，`skip` 启动。8.309 秒完成登录与数据核对，74.498 秒完成原 Agent 上报和任务 3。任务 1、2 及四组回放记录均在 |
| 从备份恢复 | 另建空卷，回到升级前的面板、配置、Agent 状态及完整数据。8.021 秒完成登录与数据核对，74.713 秒完成原 Agent 上报和新任务。原任务 1 保留，升级后的任务 2 不在。两条恢复路径均在 Chrome 重新登录 |

**数据窗口。** 原实例停写到注入故障间隔 998.077 秒（约 16 分 38 秒，含副本验收和回放）。只换镜像的样本中未发现已提交任务丢失，告警规则表仍有迁移后的 24 列。完整还原回到 20 列，快照后的任务、心跳、样本、诊断与复测写入不随备份恢复。恢复后新任务复用了编号 2，载荷和创建时间已不同，不能用最大 ID 证明原任务存在。故障前另存的候选副本可用于差异核对。

**告警复验。** 升级后的独立回放项目 2、规则 2 使用 `cpu.cgroup_throttled_ratio`，每个窗口 120 秒，间隔 60 秒。以下值来自清理演示项前的 API、浏览器与停机副本的原始采样按半开区间重算。清理后项目与演示节点已删除，库中仍保留回放历史行。只换镜像后再查，四组历史判定和样本仍相符。完整还原后该项目的复测行数为零。

| 节点 | 告警 / 复测 | 基线均值（样本数） | 后窗均值（样本数） | 结果 |
| --- | --- | --- | --- | --- |
| A | 1 / 3 | 45%（4） | 0%（12） | 已改善 |
| B | 2 / 1 | 45%（4） | 45%（12） | 未改善 |
| C | 3 / 2 | 45%（4） | 缺测（0） | 证据不足 |
| D | 4 / 4 | 7.5%（12） | 45%（12） | 告警曾自行恢复，处理仍未改善 |

上述 0.9.0 的结果只覆盖这四组样本。重复低值和诊断归属的额外修复见 [manage-service#163](https://github.com/tuxbuddy/manage-service/pull/163)，不在该候选二进制内。后续出包要按新摘要复测。

时间取自一次实测，含本地调度和轮询。恢复从各路径开始到登录、业务数据核对，以及到节点上报并完成新任务分别计时。不含人工决策、前一条路径、故障注入、后续浏览器复查和归档时间。不要当作服务等级承诺。

## 复跑准备

在独立 Docker 主机或一次性虚拟机操作。需要 Python 3.10+、Bash、Docker Compose v2 和预先准备的 Alpine 3.25.1。使用封闭网络和合成数据，不挂载主机根目录或 Docker 套接字。不要在现有 Compose 项目、生产数据卷或在线数据库上操作。各实验目录仅自己可读，保留操作时间和版本，禁止上传环境文件、原始响应、注册目录或数据库。

1. 按[重建与核验](release.md)分别生成两个未用过的离线包目录，每个目录独立校验。按 [Agent 配对实测](https://github.com/tuxbuddy/manage-agent/blob/6cbdcaaeda24407cf40fa15aad3294637fcff9a4/docs/collector-pair.md)构建两套完整宿主与插件树。使用对应标签和提交，不要仅凭宿主版本字符串选包。
2. 每个面板单独选取未占用的 Compose 项目名、回环端口和空卷。在包目录按 `.env.example` 创建 0600 的 `.env`，分别生成新的三项密钥。示例服务端 `SERVICE_PORT=28180`，控制台 `CONSOLE_PORT=127.0.0.1:28181`，第二套换端口。清除可能覆盖文件的同名环境变量。执行以下命令，检查发布端口仅绑定回环，并登录控制台核对版本。
3. 在每个新实例创建一个项目，导入一个拥有独立测试 MAC 的主机，签发一次性注册凭据。按[接入说明](agent-install.md)和上面的采集器步骤启动本机 Agent。保持主机名、MAC、配置和状态目录跨重启不变。将配置保存在 `agent-lab/config.yaml`，状态落在 `agent-lab/data/http-agent-state.json`。在同一项目网络里使用服务名，心跳 5 秒，库存 60 秒，显式开启 `enable_inventory`、`allow_plugin_management` 和 `enable_ops`，任务轮询 3 秒，关闭 `execute_commands`、`enable_terminal` 和 `apply_repositories`。仅向演练节点发插件状态查询。
4. 在旧实例的项目中只建一条启用的 `phase-a-cpu` 规则，条件为 `cpu_usage` 高于 90 持续 300 秒，不自动诊断。调用 `POST /api/v1/projects/1/ops-tasks`，使用独立幂等键和已登录的测试用户，提交下面的 JSON。等任务和唯一目标均为 `success`，结果含 `os_monitor` 和 `sysinfo_collector`。本轮项目和节点 ID 均为 1。编号变化时同步替换请求和比较参数。候选新装对照组也要独立注册和验证任务，完成后停用。

```bash
# 两套各执行一次，LAB 指向独立的面板包目录，NAME 是未用过的项目名。
umask 077
cd "${LAB:?}"
export COMPOSE_PROJECT_NAME="${NAME:?}"
sh verify.sh
bash install-offline.sh
docker compose -p "$NAME" -f compose.yaml ps
```

```json
{"action":"plugin_action","agent_ids":[1],"payload":{"action":"status","note":"A10-history"}}
```

## 先验证备份，再切换

停止新请求，等队列清空，停止 Agent、前端和服务端。以 `docker volume inspect` 核对 `com.docker.compose.project`、`com.docker.compose.volume` 与实际挂载，确认卷未被运行中容器使用。以下命令示例仅适用于本页的默认命名。对每个阶段使用新的绝对路径 `SNAP`。同时留存私有环境、部署文件、制品目录、签名材料（如有）和原镜像。Agent 身份、数据库和配置按同一时间点还原。

```bash
set -eu
umask 077
cd "${LAB:?}"
docker compose -p "${NAME:?}" -f compose.yaml stop -t 35 manage-frontend manage-service
VOL="${NAME}_manage-data"
test "$(docker volume inspect -f '{{index .Labels "com.docker.compose.project"}}' "$VOL")" = "$NAME"
test "$(docker volume inspect -f '{{index .Labels "com.docker.compose.volume"}}' "$VOL")" = manage-data
test -z "$(docker ps -q --filter "volume=$VOL")"
mkdir -m 700 "${SNAP:?}"
docker run --rm --pull=never --network=none -v "$VOL:/data:ro" alpine:3.25.1 \
  tar -cf - -C /data . > "$SNAP/data.tar"
cp .env compose.yaml manage-service.yaml manage-console.conf panel-inputs.json sha256sums.txt "$SNAP/"
mkdir "$SNAP/agent-lab"
cp -R agent-lab/config.yaml agent-lab/data "$SNAP/agent-lab/"
(cd "$SNAP" && sha256sum data.tar .env compose.yaml manage-service.yaml manage-console.conf \
  panel-inputs.json sha256sums.txt agent-lab/config.yaml agent-lab/data/http-agent-state.json > checksums)
mkdir "$SNAP/db"
tar -xf "$SNAP/data.tar" -C "$SNAP/db"
```

在另一个全新目录放入旧包，校验其文件，复制原配置及注册目录，仅更改宿主端口。以新的项目名创建但不启动容器。先核实待恢复卷确实为该项目新建且为空。只还原自己生成并验证过的备份，先在解出的副本上检查 `PRAGMA integrity_check` 返回 `ok`。解压完整目录，保留可能存在的 SQLite WAL、制品和发布树。旧面板以 `skip` 启动，先读后写，确认原身份、项目、规则、任务、心跳和两个插件样本。

```bash
# 在新的旧版包目录操作。FRESH 是经核实未使用的唯一项目名，SNAP 指向 base。
(cd "${SNAP:?}" && sha256sum -c checksums)
docker compose -p "${FRESH:?}" -f compose.yaml create --no-build --pull never
VOL="${FRESH}_manage-data"
test "$(docker volume inspect -f '{{index .Labels "com.docker.compose.project"}}' "$VOL")" = "$FRESH"
test -z "$(docker ps -q --filter "volume=$VOL")"
docker run --rm --pull=never --network=none -i -v "$VOL:/data" alpine:3.25.1 \
  sh -ec 'test -z "$(ls -A /data)" && tar -xf - -C /data' < "$SNAP/data.tar"
MIGRATION_MODE=skip docker compose -p "$FRESH" -f compose.yaml up -d --no-build --pull never
```

## 迁移、故障注入和两条恢复路径

1. 仅在还原成功的副本中停写。确认两套 Compose 除镜像引用外一致，服务配置和 Nginx 配置相同。保留原项目名、卷和环境，使用已校验候选包的 Compose、镜像和对应清单。执行上面的启动命令并将迁移模式改为 `auto`。对照 `/version` 的版本和提交、`/readyz`、登录及任务明细。先接回旧 Agent，再以 `skip` 重新启动服务并换用整套候选宿主和插件，保持原数据及身份。
2. 按原请求创建 `A10-post`。另开临时演练项目，在本次启动覆盖文件里设 `ALERT_AUTO_RESOLVE=true` 和 `ALERT_EVAL_INTERVAL_SEC=15`。按[四组回放](https://github.com/tuxbuddy/manage-service/blob/59c28163dfc64295c74b9efa56780a615668dee0/docs/verification-replay.md)设置回环服务地址、独立状态目录和临时凭据。依次运行 `bash scripts/e2e/first-diagnosis.sh up`、`verify`。核对告警与任务详情后运行 `down`。停写并制作 `after` 快照，保留故障前的候选数据。
3. 在已停机的候选项目运行以下一次性容器。特意给它一个临时空数据库且禁用迁移。应非零退出并明确报告结构不匹配。如正常启动、失败原因不符或仍有写入，停止演练。
4. **只退镜像**。仅对一次性副本尝试。使用原面板镜像及同卷候选数据，禁用自动迁移。登录并核对两条已有任务、项目、规则和原身份，然后接回旧宿主及插件。确认两路新数据，创建 `A10-afterimage`。停机，保存 `image` 快照。若校验或写入失败，禁止在该卷运行旧版自动迁移，改走完整还原。
5. **恢复升级前数据**。在另一个全新的空卷按前述流程恢复 `base`，接回原配置、凭据、旧版服务、静态包和旧 Agent。确认只剩原历史任务，再创建 `A10-recovered`，保存 `full` 快照。按业务记录核实快照后丢失的写入，先对账再决定是否补录。不要自动重放已在外部生效的操作。

```bash
# 预期失败。仅用于停机后的隔离演练，保留错误信息供本机核对。
docker compose -p "${FRESH:?}" -f compose.yaml run --rm --no-deps --pull never -T \
  -e MIGRATION_MODE=skip -e DB_NAME=/tmp/phase-a-deliberately-empty.db manage-service
```

## 自动对账和清理

切回 deploy 根目录，令 `D` 指向四份快照的私有父目录。对账工具按上述单节点样例设计，不读取环境文件。它只读打开解出的数据库，比较项目、注册身份、告警规则、心跳、两路插件时间、任务载荷、尝试、目标、插件结果及本地配置与状态文件。保留同目录的完整 SQLite 文件集。缺项、角色错配或只有旧心跳时返回非零。浏览器权限与告警判定仍需独立核验。

```bash
python3 -B scripts/ci/test_panel_recovery.py
python3 -B scripts/check_panel_recovery.py upgrade "$D/base" "$D/after"
python3 -B scripts/check_panel_recovery.py image "$D/after" "$D/image"
python3 -B scripts/check_panel_recovery.py restore "$D/base" "$D/full"
```

清理顺序为结束回放、撤销临时访问、停止演练 Agent、逐项核对项目名与卷标签，再移除本次新建的容器、网络、卷和私有目录。遇到真实数据或未知所有者时保留现场。未测 MySQL、PostgreSQL、ClickHouse、amd64、systemd、Kubernetes、多节点和高可用、外部身份服务、仓库内容恢复或 AI 联动。未覆盖真实硬件故障、断电和长时间积压。此前的[其他版本演练](upgrade-drill.md)单独记录。
