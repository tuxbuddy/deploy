# 发行流程与跨仓库版本兼容矩阵

TuxBuddy 是**多仓组合交付**：控制面（manage-service）、agent（manage-agent）、
控制台（manage-frontend）、AI 服务（ai-service / ai-agent / bianque）、深度诊断
（system-monitor）各自独立发版，由部署仓（manage）编排成完整套件。

[release.yaml](../release.yaml) 是唯一的**跨仓发行清单**：声明每个仓库的当前版本、
版本事实来源（VERSION 文件 / package.json / Cargo.toml / Chart.yaml / Makefile /
git tag）、组件角色，以及关键组件之间的**协议级兼容约束**。清单变更走 PR 评审，
CI 校验其结构与声明版本的可解析性。

## 清单结构

```yaml
schema: release-manifest/v1   # 清单自身格式版本
release: 0.1.0                # 组织级组合版本，与任一组件版本解耦
updated: "2026-12-14"         # 最近一次人工核对各仓版本事实的日期
repos:                        # 每个 tuxbuddy 仓库一条
  - repo: manage-agent
    role: agent               # control-plane | agent | frontend | ai | observability | docs
    version_kind: semver      # semver | rolling | none
    version_source: makefile  # 版本事实来自哪里
    version_file: Makefile    # version_source 对应的可机读文件
    version: 0.1.0            # 当前对外发布的版本
    image_tag: k3s43          # 镜像滚动 tag（如有）
    protocol: "TCP agent 协议 0x01"
compatibility:                # 协议级兼容矩阵
  - name: agent_protocol
    between: [manage-service, manage-agent]
    contract: ProtocolVersion (uint8)
    current: "0x01"           # 当前双侧锁定的契约版本（有代码出处）
    verified_pairs: []        # 实际验证过的组件版本组合，由发布流程补录
```

`version_kind` 的三种取值：

- **semver**：存在语义版本事实源，`version` 必须合法 semver，校验脚本会与
  事实源实际内容对拍。
- **rolling**：版本随构建注入（git short SHA）或跟随滚动 tag，不编造 semver
  占位；声明 `image_tag` 保持可追踪。
- **none**：无版本语义（组织文档站等）。

## 当前版本事实来源（2026-12-19 核对）

| 仓库 | 角色 | 版本来源 | 当前版本 | 备注 |
| --- | --- | --- | --- | --- |
| manage-service | control-plane | VERSION 文件 | 0.2.0（tag v0.2.0） | 2026-12-19 多渠道告警通知+规则模板、远程终端会话式 shell 控制面、空闲兜底/保留期（VERSION/CHANGELOG/tag 一致） |
| manage-agent | agent | Makefile `VERSION ?=`（ldflags 注入） | 0.4.0（tag v0.4.0） | 2026-12-19 远程终端会话式 shell worker（enable_terminal 双门控；含 v0.3.1 修复） |
| manage-frontend | frontend | package.json | 0.4.0（tag v0.4.0） | 2026-12-19 告警中心页/远程终端页/多机批量准入与终端入口（含 v0.3.1 修复）；VERSION/package.json/package-lock 一致 |
| ai-service | ai | git tag + 发布脚本 `APP_VERSION` | 0.2.0（tag v0.2.0） | 2026-12-18 诊断案例/评测/内核证据/Profile/审批流 + 会话编排 + oekit 原语收敛 |
| ai-agent | ai | VERSION 文件 | 2.2.0（tag v2.2.0） | 2026-12-18 VERSION/CHANGELOG/tag 三处一致 |
| bianque | ai | git tag + Go ldflags | 0.1.0（tag v0.1.0） | 2026-12-18 首个公开版（嵌入控制台二进制；含 OIDC/P2 Cookie 会话与迁移 0008） |
| system-monitor | observability | Cargo.toml workspace version | 0.15.0（tag v0.15.0） | MCP 2025-06-18 / bpf-event/v1 |
| manage | docs | k8s/manage/Chart.yaml | 0.7.0（tag chart-v0.7.0） | appVersion 暂为 latest，组件版本由 values.image.*Tag 决定 |
| ai | docs | — | — | AI Suite 部署与产品站集中仓 |
| TuxBuddy | docs | — | — | 组织介绍与品牌资源 |
| tuxbuddy.github.io | docs | — | — | GitHub Pages 静态站点 |

## 兼容矩阵

当前锁定契约（出处见 release.yaml 各条目的 `source`）：

| 契约 | 两侧 | 当前版本 |
| --- | --- | --- |
| agent_protocol | manage-service ↔ manage-agent | TCP 帧协议 `0x01` |
| control_api | manage-frontend ↔ manage-service | HTTP `/api/v1` |
| task_protocol | manage-service ↔ manage-agent | 幂等键 (task_id, attempt) + fencing 令牌，v1 |
| bpf_event_schema | system-monitor ↔ manage-agent | `bpf-event/v1`（黄金向量双语言同跑防漂移） |
| mcp_contract | system-monitor ↔ ai-agent / ai-service | MCP `2025-06-18` / JSON-RPC `2.0` |
| evidence_contract | system-monitor ↔ manage-service / ai-service | `evidence-contract/v1` |
| chart_images | manage ↔ manage-service / manage-frontend | chart 0.7.0 ↔ 镜像 tag（values.image.*Tag） |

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
  （产物目录即 `plugins/ebpf-sensor` 的 `build.sh` 输出；未传时自动探测兄弟仓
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

CI 接入：`.github/workflows/ci.yaml` 的 `release-manifest` job（结构校验）；
`scripts/ci/selftest.sh` 也会在本地自测时跑一遍。脚本零第三方依赖：有 PyYAML
用 PyYAML，没有则回退内置 MiniYaml（只支持 release.yaml 用到的结构）。

## 发版流程

1. **组件仓发版**：按各仓惯例打 tag / 更新版本文件（如 ai-agent 的 VERSION +
   tag、system-monitor 的 Cargo version、manage 的 chart-v* tag）。
2. **更新清单**：在本仓改 release.yaml（版本 + `updated` 日期），PR 评审。
   CI 校验结构与本地对拍；合并前可跑 `--remote` 核对远端 tag。
3. **组合验证**：用新组合装一套环境（docker compose / k8s / systemd 任一），
   跑安装冒烟 + 协议握手（agent 注册/心跳/任务）+ 控制台登录，验证涉及的
   契约把组合补录进 `verified_pairs`。
4. **组织级 Release**：递增 `release` 字段（组合版本），打组织级 tag，挂
   SBOM / 签名 / 校验和（见下节「供应链」）。

### 版本号约定

- 组件版本由各仓自治；清单只**如实登记**，不发明版本号。
- 组合版本（`release`）从 0.1.0 开始；契约有破坏性变更时升 major，
  新增组件/契约升 minor，修正登记错误升 patch。
- rolling 组件（manage-service / bianque）纳入语义版本管理前，清单里保持
  rolling，不占 semver 位。

## 供应链（SBOM / 签名 / Helm OCI）

对应 issue #3 中「CI / 脚本可执行」的部分已落地；离线安装包组装已脚本化
（见下表），断网冒烟与签名密钥策略仍需人工，见本节末尾。

### 已脚本化

| 能力 | 脚本 / 流程 | 前置 |
| --- | --- | --- |
| SBOM（SPDX / CycloneDX JSON） | [scripts/gen-sbom.sh](https://github.com/tuxbuddy/manage/blob/main/scripts/gen-sbom.sh)，支持镜像 / 目录 / 单二进制 | syft（推荐）或 trivy |
| 制品签名 / 验签（keyless） | [scripts/sign-artifacts.sh](https://github.com/tuxbuddy/manage/blob/main/scripts/sign-artifacts.sh)，文件 + 镜像，附 sha256 校验和清单 | cosign v2+ |
| Helm chart OCI 推送 | [scripts/push-helm-oci.sh](https://github.com/tuxbuddy/manage/blob/main/scripts/push-helm-oci.sh)，lint → package → push，版本可参数化 | helm v3.8+ |
| 离线安装包组装 | [scripts/build-offline-bundle.sh](https://github.com/tuxbuddy/manage/blob/main/scripts/build-offline-bundle.sh)：镜像 tar + chart tgz + agent 二进制 + 一键部署 install-offline.sh + sha256sums/verify.sh | docker（镜像在本地）+ helm（缺失自动跳过 chart） |
| 一键串联 | `.github/workflows/dist.yaml`（**仅 workflow_dispatch 手动触发**，每步 continue-on-error；`offline_bundle=true` 组装离线包并随 artifact 上传） | syft / cosign / helm 由 workflow 安装 |

dist.yaml 的签名步骤需要 workflow 带 `id-token: write`（文件里已配好）；
keyless 验签默认校验签名者身份 `^https://github.com/tuxbuddy/`（可用
`SIGN_IDENTITY_REGEXP` 覆盖）。ci.yaml 的 `publish-chart` job 在 chart-v* tag
上内联了同样的 package/push 步骤，push-helm-oci.sh 是其可手动复用的等价物。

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

- manage-service / bianque 尚无语义版本 tag，清单以 rolling 登记；建议
  manage-service 在下个发布周期引入 tag。
- 远端防漂移校验进 CI 需要跨仓读权限（PAT 或 GitHub App），当前为手动执行。
- `verified_pairs` 与 SBOM/签名/离线包属**组织级 Release** 步骤：43 等开发环境
  的部署验证不直接改写清单，待正式组织级发布时按「发版流程」第 3/4 步补录。
