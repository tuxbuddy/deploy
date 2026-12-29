# 发行流程与跨仓库版本兼容矩阵

TuxBuddy 是**多仓组合交付**：控制面（manage-service）、agent（manage-agent）、
控制台（manage-frontend）、AI 服务（ai-service / ai-agent）、深度诊断
（system-monitor）各自独立发版，由部署仓（deploy）编排成完整套件。

告警中心由 manage-service 与 manage-frontend 提供，包含规则、通知和处置。组织内的轻量 CMDB `tuxbuddy/ark` 独立发布，接入方式见[架构说明](architecture.md)。Ark 的升级与回退按其仓库版本执行，不影响 Manage 基础套件的发行。

## 稳定版、候选与现场记录

**2026-12-28 · 暂缓新增分发。** [交付核验与回退条件](panel-readiness.md) 记录本次可用范围。历史重建与候选的服务镜像摘要均未通过原锁。下列命令用于核查原输入。若基础镜像不可取、摘要不符或打包失败，停止并保留记录，不执行安装。不得用新摘要覆盖原锁。

[稳定清单](https://github.com/tuxbuddy/deploy/blob/main/release.yaml) 保留 v1 读取入口，内容与 [release-v0.4.2 发布附件](https://github.com/tuxbuddy/deploy/releases/tag/release-v0.4.2) 逐字节相同。稳定清单记录历史组合，不表示今天可继续分发其中每项制品。历史附件中的 [组件校验表](https://github.com/tuxbuddy/deploy/blob/main/releases/component-artifacts.sha256) 只保存摘要。

[面板候选](https://github.com/tuxbuddy/deploy/blob/main/release.candidate.yaml) 单独编号，限定 Linux/arm64、SQLite、无 AI 单机演练。它是未发布的验证输入。限定组合已完成[单机安装、直升与恢复演练](panel-recovery.md)，其他数据库、架构和生产升级须独立评估。下表中两份 JSON 保存完整提交和 SHA-256。

| 输入 | [稳定来源重建](https://github.com/tuxbuddy/deploy/blob/main/releases/stable.json) | [面板候选](https://github.com/tuxbuddy/deploy/blob/main/releases/candidate.json) |
| --- | --- | --- |
| 组合与本地镜像标签 | 0.4.2，重建标签 0.4.2-replay.1 | 0.4.3-rc.1 |
| 服务端 | v0.4.2 · 4529f68 | v0.9.0 · 2ba7429 |
| 控制台 | v0.6.0 · d1dffe2 | v0.7.0 · 99c951d |
| Agent | v0.6.0 · 04c5d74，发布二进制 | Makefile 仍为 0.6.0，固定拆仓提交 3fd5fa4 |
| 采集器 | Agent 树内 plugins/ 和同版 collectors 压缩包 | manage-plugins v0.2.0 · b32677a，宿主引用独立模块标签 |
| 运行时 | 按公开二进制和静态包重建 | 同一套重建方法，与旧版分开校验 |

历史标签里的 `k3s43` 可移动，发布附件未记载当时的 OCI 摘要，因此 `published_oci_digest` 留空。两套镜像使用固定的 Alpine 和 Nginx 基础镜像，服务配置及反向代理由离线 Compose 挂载。锁中的 `image_config_sha256` 标识此次重建的镜像配置，配置包含分层内容摘要。它与注册表清单摘要不同。若构建器输出不同，先对照平台、基础层、镜像配置和文件时间，拒绝直接替换锁。

现场记录由部署者另存。记录环境代号、UTC 时间、所选输入锁摘要、平台、实际镜像 ID 与仓库摘要（本地构建可为空）、二进制与配置文件摘要、迁移版本、回退前后检查和未测项。保留脱敏结果，不把现场地址、令牌、配置原文或数据库副本写进清单。Agent 和插件独立验收，面板归档只收两份镜像。

### 重建与核验

先用 `python3 -B docs/reports/c03/check.py` 在[核验提交](https://github.com/tuxbuddy/deploy/blob/cbbc92b001cfb4fd186023356f8e7cf2d3ea8f52/docs/reports/c03/rebuild.md)复算历史结果。只在干净的演练机上重建，确保没有同名镜像。历史 Alpine 描述符无法直接拉取时，可在构建命令显式加 `--public-base` 核验等价 OCI 来源。`--builder` 可指定独立的 buildx 构建器。两者均保留导出时的原锁检查。诊断导出的新摘要不得用于下列打包命令。

在 deploy 根目录执行。校验只需 Python 3.10 以上。可选的源码核对要求四个管理仓带标签，位于同一父目录。源码摘要按 Git 默认 tar 格式对锁定提交计算，不使用当前检出的文件。构建与导出需要 Docker、BuildKit、Bash、gzip、sha256sum。每个通道使用独立的空目录，从相应仓的 Release 下载 JSON 指定的服务端二进制和控制台归档。

```bash
set -eu
python3 -B scripts/check-release-consistency.py --manifest release.yaml
python3 -B scripts/check-release-consistency.py
python3 -B scripts/panel_release.py
python3 -B scripts/panel_release.py --sources ..
python3 -B scripts/ci/test_panel_release.py

# 例中 artifacts/candidate/ 放入 manage-service-linux-arm64 和 manage-frontend-v0.7.0.tar.gz
python3 -B scripts/build-panel-images.py candidate --artifacts artifacts/candidate --registry local/tuxbuddy
bash scripts/build-offline-bundle.sh --registry local/tuxbuddy --tag 0.4.3-rc.1 --out dist/candidate
(cd dist/candidate && sh verify.sh)

# 旧版使用另一目录，放入旧二进制和 manage-frontend-v0.6.0.tar.gz
python3 -B scripts/build-panel-images.py stable --artifacts artifacts/stable --registry local/tuxbuddy
bash scripts/build-offline-bundle.sh --registry local/tuxbuddy --tag 0.4.2-replay.1 --out dist/replay
(cd dist/replay && sh verify.sh)
```

打包脚本校验实际导出的镜像标签、配置及每层内容，一致后才写入 `panel-inputs.json` 和校验表。失败目录请保留排查或删除后重建。工作流仅接受锁定标签。其他标签只供本地开发，不能声明为这两套组合。对外发行还须单独审查授权、签名、迁移和恢复记录。

## 清单结构

```yaml
schema: release-manifest/v1   # 清单自身格式版本
release: 0.4.2                # 组织级组合版本，与任一组件版本解耦
updated: "2026-12-27"         # 最近一次人工核对各仓版本事实的日期
repos:                        # 每个纳入组合发行的仓库一条
  - repo: manage-agent
    role: agent               # control-plane | agent | frontend | ai | observability | docs
    version_kind: semver      # semver | rolling | none
    version_source: makefile  # 版本事实来自哪里
    version_file: Makefile    # version_source 对应的可机读文件
    version: 0.6.0            # 当前对外发布的版本
    image_tag: k3s43          # 镜像滚动 tag（如有）
    protocol: "HTTP /api/v1"
compatibility:                # 协议级兼容矩阵
  - name: agent_control_plane
    between: [manage-service, manage-agent]
    contract: HTTP /api/v1 agent 端点族
    current: "v1"           # 当前双侧锁定的契约版本（有代码出处）
    verified_pairs: []        # 实际验证过的组件版本组合，由发布流程补录
```

`version_kind` 的三种取值：

- **semver**：存在语义版本事实源，`version` 必须合法 semver，校验脚本会与
  事实源实际内容对拍。
- **rolling**：版本随构建注入（git short SHA）或跟随滚动 tag，不编造 semver
  占位；声明 `image_tag` 保持可追踪。
- **none**：无版本语义（组织文档站等）。

## 各仓版本来源（2026-12-27 盘点，面板按候选列示）

| 仓库 | 角色 | 版本来源 | 当前版本 | 备注 |
| --- | --- | --- | --- | --- |
| manage-service | control-plane | VERSION 文件 | [0.9.0](https://github.com/tuxbuddy/manage-service/releases/tag/v0.9.0) | 分开记录诊断结果、观测恢复和人工关闭。按告警对象复测，分批评估全部启用规则。 |
| manage-agent | agent | Makefile `VERSION ?=` | 0.6.0（候选用 3fd5fa4） | 相同的版本字段不能区分拆仓前后的宿主。 |
| manage-plugins | agent | git tag（根 tag） | 0.2.0（tag v0.2.0；模块 tag protocol/v0.2.0、sdk/v0.1.0 等） | 自 manage-agent/plugins 拆出的独立插件仓：sdk / protocol / bpfevent / policy + 10 个内置插件；v0.2.0 移除未使用的 tms 来源旧协议包。 |
| manage-frontend | frontend | package.json | [0.7.0](https://github.com/tuxbuddy/manage-frontend/releases/tag/v0.7.0) | 告警详情显示最近样本、复测范围和关闭原因，规则页显示评估覆盖情况。 |
| ai-service | ai | git tag + 发布脚本 `APP_VERSION` | 0.3.0（tag v0.3.0） | 支持受授权的资产上下文查询和部门续查，修复 MCP 连接与附件处理。 |
| ai-agent | ai | VERSION 文件 | 2.2.0（tag v2.2.0） | 2026-12-18 VERSION/CHANGELOG/tag 三处一致 |
| system-monitor | observability | Cargo.toml workspace version | 0.15.0（tag v0.15.0） | MCP 2025-06-18 / bpf-event/v1 |
| deploy | docs | k8s/manage/Chart.yaml | 0.8.0（tag chart-v0.8.0） | 镜像版本由 values.image.*Tag 决定 |
| deploy/ai | 独立安装 | ai/k8s/ai/Chart.yaml | 0.2.0 | 与 Manage 分开升级，使用独立凭据和持久卷 |
| TuxBuddy | docs | — | — | 组织介绍与品牌资源 |
| tuxbuddy.github.io | docs | — | — | GitHub Pages 静态站点 |

### 告警中心升级

从旧版升级时先做一致性备份，在恢复副本上验证迁移和历史记录。先升级控制面，确认健康检查、规则覆盖率和告警详情可读，再切换控制台。新版本在 `alert_rules` 和 `alert_instances` 中增加评估、目标与关闭信息，保留历史状态。旧告警可能缺少目标或恢复依据。若从尚未建立 `idx_metric_rollup_step_bucket` 的版本升级，需为 `metric_rollups` 表首次建索引预留时间和空间。

核查时要同时查看诊断结果、目标的最新样本和复测结论。缺测时应保留最近一次有效样本的时间，人工关闭单独记录关闭人和原因。规则覆盖率统计最近两个评估周期内尝试过的启用规则，仍需单独关注缺测、无节点和评估失败。详见[告警中心](../user-guide/alerts.md)。本次的备份、迁移、可用性和隔离回放结果见 [20 环境记录](20-deploy-log.md)和 [43 环境记录](43-deploy-log.md)。

### Manage SDK 独立版本

Go 模块 `github.com/tuxbuddy/manage-service/sdk` 使用独立标签 [sdk/v0.2.0](https://github.com/tuxbuddy/manage-service/releases/tag/sdk/v0.2.0)。使用 `go get github.com/tuxbuddy/manage-service/sdk@v0.2.0` 安装。它与 manage-plugins 下的同名子模块分别发版。发行附件包括各平台的只读预检工具、校验和、OpenAPI 和 Thrift 文件。完整示例见 [SDK 接入手册](https://github.com/tuxbuddy/manage-service/blob/sdk/v0.2.0/sdk/README.md)。

| 调用方 | 身份与权限 | 上线前检查 |
| --- | --- | --- |
| Fuxi | 每项目单独签发 `agents:observe` | 由执行器保护 UUID、集群和架构绑定。复核整单最早失效时间，另外验证镜像与部署结果 |
| Ark | 每项目使用 `agents:read` | 核对项目、集群、主机数和归属。缺页或某项目失败时保留原台账 |
| AI Agent | 保留当前用户的登录态和出站访问检查 | 由服务端按项目和集群筛选。分页不完整时返回错误 |

新项目权限和服务端集群过滤需要 Manage v0.8.0 或更高版本。项目权限一次只签发一种，按项目分开挂载。旧 `read`、`write`、`admin` 凭据仍有原权限。升级服务和 SDK 不会为旧账号自动增加项目隔离。迁移时先验证新账号，再撤销旧凭据。消费端的合并、发版和运行环境切换分别记录。

首次联调使用 Manage v0.8.2、[AI Agent #17](https://github.com/tuxbuddy/ai-agent/pull/17) 和 [Ark #4](https://github.com/tuxbuddy/ark/pull/4) 的合并提交。在隔离环境中，AI Agent 从单项目的 203 页读取 20,253 台，未出现重号或缺页。Ark 分两个项目导入 206 台，错挂密钥后保留已有数据。Fuxi 预检同一组目标，HTTP 与 Kitex 的逐台结论一致。旧 SDK v0.1.0 在新版服务上的主机观察接口也通过了兼容检查。

20 环境在 Manage v0.9.0 上继续使用 SDK v0.2.0。Ark 通过[项目只读凭据](https://github.com/tuxbuddy/deploy/blob/main/k8s/examples/sdk-20/README.md)定时同步。[AI Agent #18](https://github.com/tuxbuddy/ai-agent/pull/18) 增加了[按需启动的个人终端](https://github.com/tuxbuddy/deploy/blob/main/ai-agent/README.md)所需的登录与无模型主机查询能力。20 的终端镜像按合并提交构建，组件发行版本仍按最近一次正式标签登记。实际镜像、验收与恢复步骤见[20 变更记录](20-deploy-log.md#ark)。

## 兼容矩阵

跨仓契约的历史出处见稳定清单中的 `source`。实际通过的候选组合以演练记录为准。

| 契约 | 两侧 | 当前版本 |
| --- | --- | --- |
| agent_control_plane | manage-service ↔ manage-agent | HTTP `/api/v1` 的注册、心跳、采集和运维端点 |
| control_api | manage-frontend ↔ manage-service | HTTP `/api/v1` |
| task_protocol | manage-service ↔ manage-agent | 幂等键 (task_id, attempt) + fencing 令牌，v1 |
| bpf_event_schema | system-monitor ↔ manage-agent | `bpf-event/v1`（黄金向量双语言同跑防漂移） |
| mcp_contract | system-monitor ↔ ai-agent / ai-service | MCP `2025-06-18` / JSON-RPC `2.0` |
| evidence_contract | system-monitor ↔ manage-service / ai-service | `evidence-contract/v1` |
| chart_images | manage ↔ manage-service / manage-frontend | chart 0.8.0 ↔ 镜像 tag（values.image.*Tag） |

`verified_pairs` 是「**实际验证过的版本组合**」登记表，语义：

- 每次组织级 Release 做完组合验证（安装冒烟 + 协议握手 + 升级路径），把
  通过的组合按 `component: 版本` 对补录进对应契约的列表。
- `current` 只声明「当前实现锁定的契约版本」；`verified_pairs` 为空的契约
  意味着该组合**尚未被验证过**，升级时需自行组合验证。
- 契约升级流程：两侧新版本落地 → 组合验证通过 → 补录 verified_pairs →
  更新 `current`。禁止只改一侧。

**eBPF 特性与内核矩阵（issue #4）**：ebpf-sensor 探针的行为强依赖目标内核
（版本 / BTF / ringbuf，见 [deploy-k8s.md](deploy-k8s.md) 第 10 节兼容表），
补录时同样以**实际运行证据**为准：

- 证据来源：`ebpf-kernel-matrix` workflow（nightly/manual，不在 PR 路径）产出的
  `matrix-report.md` / `matrix-result.json`——每档位含 doctor 能力决策、探针
  attach/降级的结构化事件、SIGKILL 后 `bpftool` 无残留断言；自有环境跑
  `scripts/ci/ebpf-kernel-matrix.sh` 所得等价证据亦可。
- 补录纪律：矩阵通过（降级档 + 全量档断言全绿）之前 `verified_pairs` 保持为空
  ——**不编造**；补录时覆盖的内核档位写在对应组织级 Release 的 PR 描述里，
  列表本身仍只登记版本对。
- 离线包可选纳入预编译探针：`./scripts/build-offline-bundle.sh --ebpf-sensor <产物目录>`
  （产物目录即插件仓 `manage-plugins/ebpf-sensor` 的 `build.sh` 输出；未传时自动探测兄弟仓
  产物，`--no-ebpf-sensor` 关闭）。BPF ELF 字节码随 Go 二进制一并进 sha256
  清单与签名流程（见「供应链」节），签名覆盖即覆盖探针；插件默认配置
  `enable: false` 随包携带（安全默认值）。

## 校验：check-release-consistency.py

```bash
python3 scripts/check-release-consistency.py                 # 结构 + 本地工作区对拍
python3 scripts/check-release-consistency.py --workspace /path/to/tuxbuddy
python3 scripts/check-release-consistency.py --remote        # 需 gh，跨仓 tag 防漂移
```

- **结构校验**（始终执行）：schema、角色枚举、semver 可解析、repo 唯一、
  compatibility 引用必须指向已声明仓库。
- **工作区对拍**（兄弟仓存在才逐仓生效）：读取各仓 VERSION /
  package.json / Cargo.toml / Chart.yaml / Makefile，与清单声明对拍，漂移即失败。
- **远端校验**（`--remote`，best-effort）：对 git_tag 型仓核对远端最新 tag，
  chart 仓核对 `chart-v*` tag。需要 gh 且具备跨仓读权限——**CI 的默认
  GITHUB_TOKEN 只能读当前仓库**，所以 CI 只跑结构与本地对拍；远端校验在
  本机或配置了跨仓凭据的环境执行。

CI 的 `release-manifest` 同时检查稳定快照、候选清单、输入锁和错误路径。
`scripts/ci/selftest.sh` 也会在本地自测时跑一遍。脚本零第三方依赖：有 PyYAML
用 PyYAML，没有则回退内置 MiniYaml（只支持 release.yaml 用到的结构）。

## 发版流程

1. **组件仓发版**：按各仓惯例打 tag / 更新版本文件（如 ai-agent 的 VERSION +
   tag、system-monitor 的 Cargo version、manage 的 chart-v* tag）。
2. **更新候选**。使用新候选编号，更新候选清单、制品锁和差异说明，通过 PR 评审。不得修改既有稳定号的制品集合。
   CI 校验结构与本地对拍；合并前可跑 `--remote` 核对远端 tag。
3. **组合验证**：用新组合装一套环境（docker compose / k8s / systemd 任一），
   跑安装冒烟 + 协议握手（agent 注册/心跳/任务）+ 控制台登录，验证涉及的
   契约把组合补录进 `verified_pairs`。
4. **组织级 Release**。另行批准后用新组合号及对应锁更新稳定入口，归档旧清单，保留旧标签，打组织级 tag，挂
   SBOM / 签名 / 校验和（见下节「供应链」）。

### 版本号约定

- 组件版本由各仓自治；清单只**如实登记**，不发明版本号。
- 组合版本（`release`）从 0.1.0 开始；契约有破坏性变更时升 major，
  新增组件/契约升 minor，修正登记错误升 patch。
- rolling 组件纳入语义版本管理前，清单里保持
  rolling，不占 semver 位。

## 供应链（SBOM / 签名 / Helm OCI）

对应 issue #3 中「CI / 脚本可执行」的部分已落地；离线安装包组装已脚本化
（见下表），断网冒烟与签名密钥策略仍需人工，见本节末尾。

### 已脚本化

| 能力 | 脚本 / 流程 | 前置 |
| --- | --- | --- |
| SBOM（SPDX / CycloneDX JSON） | [scripts/gen-sbom.sh](https://github.com/tuxbuddy/deploy/blob/main/scripts/gen-sbom.sh)，支持镜像 / 目录 / 单二进制 | syft（推荐）或 trivy |
| 制品签名 / 验签（keyless） | [scripts/sign-artifacts.sh](https://github.com/tuxbuddy/deploy/blob/main/scripts/sign-artifacts.sh)，文件 + 镜像，附 sha256 校验和清单 | cosign v2+ |
| Helm chart OCI 推送 | [scripts/push-helm-oci.sh](https://github.com/tuxbuddy/deploy/blob/main/scripts/push-helm-oci.sh)，lint → package → push，版本可参数化 | helm v3.8+ |
| 离线安装包组装 | [scripts/build-offline-bundle.sh](https://github.com/tuxbuddy/deploy/blob/main/scripts/build-offline-bundle.sh)：镜像 tar + chart tgz + agent 二进制 + 一键部署 install-offline.sh + sha256sums/verify.sh | docker（镜像在本地）+ helm（缺失自动跳过 chart） |
| 一键串联 | `.github/workflows/dist.yaml`（**仅 workflow_dispatch 手动触发**，`offline_bundle=true` 要求离线包组装成功，成功后随 artifact 上传） | syft / cosign / helm 由 workflow 安装 |

dist.yaml 的签名步骤需要 workflow 带 `id-token: write`（文件里已配好）；
keyless 验签默认校验签名者身份 `^https://github.com/tuxbuddy/`（可用
`SIGN_IDENTITY_REGEXP` 覆盖）。ci.yaml 的 `publish-chart` job 在 chart-v* tag
上内联了同样的 package/push 步骤，push-helm-oci.sh 是其可手动复用的等价物。

### 新增公开离线包的范围

按 [组织制品登记](https://github.com/tuxbuddy/TuxBuddy/blob/main/docs/LICENSE-AUDIT.md) 与 [组合验证 #57](https://github.com/tuxbuddy/deploy/issues/57)，公开离线包仅导出 Manage 服务端与控制台两份镜像，可另附已核对的主机 Agent、采集插件及 Chart。ai-service、Ark 和 kubuddy-service（原 ku-service）的制品暂不随包。离线 Nginx 配置同时核对两个仓名，避免引用未安装的服务。历史发行及独立部署方式保留。

在新输出目录执行 `bash scripts/build-offline-bundle.sh --tag <已验证标签> --out <空目录>`。先在该目录运行 `sh verify.sh`。离线 Compose 使用随包的 SQLite 配置与 Nginx 配置，仅用于新装。填写本次部署的三个独立密钥后运行 `bash install-offline.sh`，安装不构建、不拉取。服务端仅绑定本机，控制台使用 `CONSOLE_PORT`。未安装 AI 时旧的 `/ai/` 入口返回 503。不要将该包直接覆盖正在运行的同名 Compose 项目或旧数据库。

执行 `python3 -B scripts/ci/test_offline_bundle.py` 可离线复验镜像选择、混杂输入、旧目录拒绝、文件变化和无镜像矩阵模式。只有完整的断网安装记录才能证明目标环境可部署。

### 仍需人工（issue #3 剩余部分）

- **离线包断网冒烟**：build-offline-bundle.sh 的产物（images/ + chart + agent +
  install-offline.sh）在真实断网环境的安装验证需人工执行一次（拉起后控制台
  登录 + agent 注册冒烟）；CI 只能验证组装与校验和完整性。
- **正式签名密钥与策略**：keyless 验签依赖 GitHub OIDC 身份串，适合 CI 产出
  的制品；离线包 / 本地构建产物的签名需要托管 key-pair（KMS / HSM 或受控
  `cosign generate-key-pair`），并决定信任根的分发方式。当前仓库不含任何
  签名私钥——这是有意的。
- **registry 凭据策略**：dist.yaml 用 GITHUB_TOKEN 推 ghcr.io；正式对外发布
  需要专用 bot 账号 / PAT 与最小权限。
- **镜像统一基线**（非 root、只读根文件系统评估）：issue #3 第 5 点未在本次
  范围内，仅 ai-service 运行镜像已是非 root（用户 ai）。

## 遗留问题

- 远端防漂移校验进 CI 需要跨仓读权限（PAT 或 GitHub App），当前为手动执行。
- `verified_pairs` 与 SBOM/签名/离线包属**组织级 Release** 步骤：43 等开发环境
  的部署验证不直接改写清单，待正式组织级发布时按「发版流程」第 3/4 步补录。
