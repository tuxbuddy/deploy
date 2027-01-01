# 43 环境（k3s43）部署套件与深测记录

> 本文件由原部署套件 README 迁出，保留 43 环境的构建、发布、深测与修复历史。

# manage 套件在 43 集群（k3s43）的部署套件

上游仓库：`tuxbuddy/deploy`（部署与文档）、`tuxbuddy/manage-service`（控制面 Go 服务）、
`tuxbuddy/manage-frontend`（Vue3 + TDesign 控制台）、`tuxbuddy/ai-service`（AI 助手）、
`tuxbuddy/manage-agent`（节点 agent）。本目录是 **43 环境的落地件**，上游 clone 保持原样未改。

> **2026-12-18 17:40 发布 v0.1.0 版本到 43（manage-service ddc5546 + manage-frontend 8741a76）**
>
> - **manage-service**：按 `scripts/release-service.sh` 从干净 HEAD `ddc5546` 交叉编译并注入版本（`/version` 实测 `version=ddc5546`、`git_commit=ddc554691b54…`、`build_time=2026-12-18T09:33:32Z`），镜像 `docker.io/tuxbuddy/manage-service:k3s43`（config `5f085794…`），三节点导入、2/2 滚动就绪、登录校验 `/api/v1/projects -> 200`；基线 `service-release.json` 更新为 `ddc5546` / pod imageID `6957edae…`，`service-image.tgz` 已刷新。
> - **manage-frontend**：发布 **v0.3.0**（tag `v0.3.0`，版本文件 `package.json`/`package-lock.json`/`VERSION` 对齐 0.3.0）；按 `scripts/release-frontend.sh` 构建 HEAD `722abb1`（入口 `assets/index-8a8d0fe7.js`，含 SSO 过渡/回调页），镜像 config `c33bd144…`/`f8e1cdc5…`（构建时因 Docker Hub metadata 超时，用本地留存镜像 tag 为 `alpine:latest`/`nginx:alpine` 作构建基座），三节点导入、滚动就绪；线上入口与 chunk 标记 `chat-sender-chip` 对拍通过；基线 `frontend-release.json` 更新为 `722abb1` / `assets/index-8a8d0fe7.js` / `deployed_tag=tuxbuddy/manage-frontend:k3s43`。
> - **踩坑与修复**：① 43 的 nginx 基座若是 openresty 编译前缀，`nginx -g daemon off;` 默认读 `/usr/local/openresty/nginx/conf/nginx.conf` 而忽略 `/etc/nginx/nginx.conf`（实弹 404）；`Dockerfile.frontend` CMD 改为显式 `nginx -c /etc/nginx/nginx.conf -g daemon off;`。② `release-frontend.sh` 原 `kubectl apply -k k8s/base` 会把线上 manage-service 的 OIDC/CA/hostAliases/ConfigMap 覆盖回仓库基线；脚本改为只更新 `manage-nginx` ConfigMap 与 `k8s/base/manage-frontend.yaml`。本次发布后 OIDC `status.enabled=true`、`issuer=https://zeus.10.60.226.44.nip.io` 已复核。
>
> **2026-12-10 23:25 全量回归（协议重构版）+ 基线对齐到并行会话的 -r13 构建**
>
> 1. **全量回归**：在 `ec73557` 这版上跑完 t1–t14 共 **575 项**：62+70+51+67+78+87+26+45+36+53。
>    首轮 t4 有两个 404（A34 恢复用户 / A36 删除用户），排查是 **23:15 服务被换版本时的瞬态**
>    （当时 Pod 正在滚动），单跑 t4 **67/67 通过**，不是回归。
> 2. **版本漂移**：并行会话又发了一版 `ec73557-r13`（build 15:14:45Z，commit 仍是 `ec73557`），
>    Pod imageID `c31bf5c5…` 与我 23:11 那版 `c7f6d1a4…` 不同，守卫按新策略只告警（每分钟一条 ALERT）。
>    已把 `.deploy-state/service-release.json` 与该镜像的 `service-image.tgz` 对齐到现状
>    （`commit=ec73557`、`image_config=c8544045…`、`pod_image_id=c31bf5c5…`），守卫恢复
>    `ok image=c31bf5c5… commit=ec73557`。
> 3. **agent 版本**：控制台里 22 台主机的 agent 版本是 `0.1.1` / `0.2.0`，**不是 dev**——
>    之前那批「Agent 版本 dev」是我自己的镜像用错了 `-X` 包路径所致，agent 仓自己的 Makefile
>    （`internal/version`）一直是正确的，无需改动。
> 4. 环境变化记录：项目 1 的主机数已从 3 台变成 22 台（并行会话把 10.44 集群的节点纳入），
>    项目列表里另有 `r13q5_*` / `r13p2_*` 等临时项目，均非本轮产生、未清理。

> **2026-12-10 23:12 协议重构落库并按新脚本发布；守卫改为只告警**
>
> 两个决定来自张易（截图式确认）：① 那 17 个未提交文件由我提交并发布；② 守卫改成只告警、不回滚。
>
> **一、17 个文件是什么（先摸清再提交）**
>
> 不是半成品，是一次重构：新增 `internal/protocol/`（`protocol.go` + `codec.go`，12 字节帧头
> magic/length/type/ver/seqid + 变长 payload），把原来依赖 `gitee.com/OpenCloudOS/ocmanager/tms/pkg`
> 的二进制帧契约收进本仓；`tcp/{bridge,gateway,large_data,metrics}.go`、`plugindata/decode.go`、
> `repository/access.go` 等只是 1~2 行的 import/符号切换；`go.mod` 去掉 gitee 那份间接依赖、
> 补上原先经它引入的 oekit/sqlite/compress 直接依赖；README/PARITY 同步前缀说明。
>
> 提交前独立复核：`go build ./...` 通过、`go vet`（protocol/tcp/plugindata）无输出、
> `go test ./internal/...` **22 个包全绿**。提交 `ec73557`（manage-service，main 与部署分支已同步）。
>
> **二、按新脚本发布**（`release-service.sh`，现在是干净树构建）
>
> ```
> HEAD: ec73557
> 工作区有未提交改动 → 已忽略，按干净 HEAD 构建
> ✓ version=ec73557 commit=ec7355797725…
> 镜像 config: 3fec7934… → 导入三节点 → 重启 → 登录校验 200
> 基线: pod_image_id=c7f6d1a4…
> ```
>
> 这次发布同时验证了上一轮的两个修复：干净树构建（工作区后来又冒出 4 个新 WIP 文件，未进镜像）、
> 全角括号与临时目录清理（脚本 exit 0，`.deploy-state` 无残留）。
>
> **三、`/version` 终于与内容一致**：`ec73557` + `build_time 15:11:08Z`，
> 镜像即该提交的干净构建，不再有「标签 4b7ccd6、内容 HEAD+WIP」的问题。
>
> **四、守卫改为只告警**（`scripts/watch-service.sh`）
>
> 默认不再自动回滚：检测到 Pod imageID 与基线不一致时，写日志 + 桌面通知 + 累计
> `service-guard.failures`，然后 `exit 1`；需要回滚必须显式 `--force`。
> 原因就是 22:51 那次——自动回滚把并行会话合法的新部署顶掉了。
> 已 `bash -n` 校验，launchd 每分钟跑的仍是同一脚本，无需重装。
>
> **五、顺手纠正一个我的错误**：推 `ec73557` 时我误给 `manage-service` 仓建了
> `deploy-k3s43` 分支（该分支约定只属于部署仓），已远端删除。
>
> **回归**：t1 62/62、t4 67/67、t6 87/87（命令通道走协议层，重点验证）、t13 36/36；
> `watch-service.sh --once` exit 0；`/trpc.manage.footstone.User/IdentifyAccount` → 200。

> **2026-12-10 22:55 守卫基线把我的旧镜像钉住，回滚了别人的部署——已修正并对齐**
>
> 并行会话反馈：他们每次把 service 发到 `9caec13`（tRPC 前缀 ocmanager→manage），几分钟内 Pod 就被重启回
> `a3724e0`，`/trpc.manage` 再次 404。查 guard.log 确认是本机守护在回滚：
>
> ```
> 22:51:08 [svc] DRIFT live=47ba3ec1… expected=e8721662… commit=a3724e0
> 22:51:08 [svc] ROLLBACK start (image backup: yes)
> ```
>
> **根因**：`scripts/watch-service.sh` 按 Pod `imageID` 与 `.deploy-state/service-release.json` 对拍，
> 不一致即从 `service-image.tgz` 重导并重启。我 21:25 修 `/version=dev` 时把基线写成了
> `a3724e0` 的 imageID，`.tgz` 也是那份旧镜像——于是之后任何人的部署都会被「拉回」旧版。
> 这不是随机重启，是守护按我的错误基线在自愈。
>
> **处置**
>
> 1. 先 `launchctl bootout` 停掉 `com.tuxbuddy.service-guard`，避免构建期间被回滚；
> 2. 用 `git archive HEAD`（HEAD=`4b7ccd6`）干净树 + `make build-linux-arm64` 重建
>    （`version=4b7ccd6`、`commit=4b7ccd64bb79…`，构建期 `verify-version` 通过）；
> 3. 导入三节点 → 重启 → 按脚本口径写基线并刷新 `service-image.tgz`；
> 4. 重载守卫，连续多次 `ok commit=4b7ccd6`，90 秒观察 Pod 未再被重启。
>
> **43 实测**：`/version = 4b7ccd6`；`POST /trpc.manage.footstone.User/IdentifyAccount` → 200；
> 旧前缀 `ocmanager` → 404（改名后预期）。之后并行会话又按发布脚本发了一次（image `bceccb8b…`），
> 基线由脚本自己刷新、守卫 `ok`——说明「部署后必须刷新基线」这条链路已经通了。
> 回归：t1 62/62、t13 36/36、t4 67/67（t4 首跑撞上发布瞬间 Pod 未就绪的 502，重跑通过）。
>
> **待决策**：守护目前是「按镜像自动回滚」，多会话并行部署时天然互相打架。建议改为**只告警不回滚**，
> 已向并行会话提出，等他们定。

> **2026-12-10 22:10 版本注入下沉到 Makefile：任何 `make build` 都自带 commit，不再依赖脚本纪律**
>
> `manage-service 762a329` + `manage-deploy-k3s43 90f7268`。
>
> 昨天那次的教训是「谁绕过发布脚本谁就丢版本」，光靠纪律不成立。这轮把注入点搬到构建系统的默认路径：
>
> - `manage-service/Makefile` 默认从 git 推导 `VERSION`(短 SHA) / `BUILD_COMMIT`(全长 SHA) /
>   `BUILD_TIME`(UTC)，合成 `BUILD_LDFLAGS`；`build` / `run` / `dev` 全部带上；
> - 新增 `build-linux-arm64` / `build-linux-amd64`，`OUT` 可覆盖（发布脚本据此直出 `service-dist/server`）；
> - 新增 **`verify-version`**：grep 产物里的全长 commit，缺失即非零退出。**版本注入被丢掉会在构建阶段失败**，
>   而不是等上线后发现 `/version=dev`；
> - `scripts/release-service.sh` 不再自己写一份 `-ldflags`，改为调用 `make build-linux-arm64`
>   并在编译后立刻 `make verify-version`——一份来源，两处不打架。
>
> **验证（构建阶段，未触发线上发布）**
>
> - `make build` / `make build-linux-arm64 OUT=/tmp/svc-test/server` → 产物含
>   `a3724e02d1e4…`，`file` 显示 `ELF 64-bit ARM aarch64`；
> - 正向 `make verify-version` → `✓ version=762a329 commit=762a32949a2a…`；
> - 负向（喂一个不存在的 commit）→ `exit 2` + `✗ 未注入 commit deadbeef…`，如预期拦下。
>
> 线上的 `/version` 仍是 `a3724e0`（与守卫基线一致）；`762a329` 只改构建脚本，
> 下次走发布脚本时会自然带出。**没有用发布脚本做端到端发布**，因为工作区里还有另一条工作流的
> 21 个未提交文件（bootstrap / plugindata / legacytrpc / go.mod），脚本从工作区编译会把它们带上。
>
> **顺带发现（未改，属另一条在途工作）**：`manage-agent` 的版本注入曾是错的——镜像构建用了
> `-X github.com/oekit/core/version.Version`，而 agent 读的是
> `github.com/tuxbuddy/manage-agent/internal/version`，所以控制台「Agent 版本」显示 `dev`。
> 该仓当前正在把 `cmd/ocm-agent` 改名为 `cmd/manage-agent`（未提交，145 个改动），
> 我没碰，建议由那条工作流把 `Makefile` 的 `build-linux-arm64` 一并补上并提交。

> **2026-12-10 21:25 追到 `/version=dev` 的真根因：发布脚本没带 ldflags + 守卫按基线回滚**
>
> 上一段的「用干净树重建」部署后 `/version` 又变回 `dev`，且 ReplicaSet 每 1~2 分钟就换一个。
> 继续查下去，不是别人在抢 tag，而是**我们自己的发布链路有两个问题**：
>
> 1. **`scripts/release-service.sh` 编译时没带 ldflags**（`go build -buildvcs=false -trimpath -o server ./cmd/server`），
>    二进制自报 `version=dev`。对照：`release-ai-service.sh` 一直是带 `-ldflags "$LDFLAGS"` 的，
>    只有 service 这条漏了——所以任何走「正规发布脚本」的部署，`/version` 都不可辨识。
>    **已修**：补 `-X version.Version/BuildCommit/BuildTime`（短 SHA + 全长 SHA + UTC 构建时间）。
> 2. **`scripts/watch-service.sh` 守护按基线回滚**：它把 Pod 的 `imageID` 与
>    `.deploy-state/service-release.json` 里的 `pod_image_id` 对拍，不一致就回滚。
>    我前两次是手动 `docker tag + import + rollout`，**没有更新基线**，于是每次部署后几十秒内
>    就被守卫拉回旧镜像——看起来像「有人反复覆盖」，实际是守护在自愈。
>
> **正确姿势**（这次按它做）：`docker save` 刷新 `.deploy-state/service-image.tgz` → 灌入 → 重启 →
> 读回新 Pod 的 imageID 写进 `service-release.json`。这样基线与实际一致，守卫自检 `ok`。
>
> **43 实测**：`bash scripts/watch-service.sh --once` 输出
> `ok image=e8721662… commit=a3724e0`；90 秒后 `/version` 仍为
> `{"version":"a3724e0","build_time":"2026-12-10T13:10:29Z","git_commit":"a3724e02d1e4…"}`，
> 期间无新重启事件。白名单准入仍在新构建里；回归 t1–t14 575 项全绿在上一轮同一份代码上已跑过。
>
> **留给后续**：以后任何人发布 service 都必须走 `scripts/release-service.sh`（它会写基线），
> 手动 `kubectl rollout restart` 而不更新基线，一定会被守卫回滚。

> **2026-12-10 21:25 用干净树 + SHA ldflags 重建 manage-service，`/version` 恢复可辨识**
>
> 先与并行会话确认（`mvs_d0f9864e`，动 org/plugin/ops 的那条线）：「已不影响，按你的方案用干净 HEAD 重建即可」。
> 对方同时纠正了我的一个前提判断：`enforceAllowlist` 已在 HEAD，干净树重建**不会**丢白名单准入。
>
> 做法与理由：
>
> - 用 `git archive HEAD`（= `a3724e0`）取干净树再构建，**不碰工作区**——那里有另一条工作流的
>   未提交改动（README / bootstrap / plugindata / legacytrpc / go.mod），不该进 43 的镜像；
> - 候选镜像先打独立 tag `manage-service:k3s43-sha`，确认前不占用线上 `:k3s43`，避免又一次无声覆盖；
> - 确认后 `docker tag` 转正 → `import-images.sh` 灌三节点 → `rollout restart`。
>
> **43 实测**：`/version` = `{"version":"a3724e0","build_time":"2026-12-10T13:10:29Z",
> "git_commit":"a3724e02d1e4…"}`（此前是 `dev` / unknown）。白名单准入仍在新构建里：
> `git show HEAD:internal/app/agent/service.go` 有 `enforceAllowlist` 且注册路径第 172 行调用；
> 当前白名单为空（不限制注册），探针 agent 注册成功（id 270）后已删除。
>
> 回归：t1–t14 **575 项全绿**（62+70+51+67+78+87+26+45+36+53），在新构建上复跑。
>
> **教训**：镜像 tag 共享时，每次部署后必须核对 `/version` 是否为自己的 commit；
> 想验证新构建又不影响线上，先用独立 tag + 确认再转正，别直接覆盖 `:k3s43`。

> **2026-12-10 21:15 事故复盘：t14 遗留白名单条目锁死全局注册；同期线上服务被换成 dev 构建**
>
> 跑全量回归时 t4/t6/t7/t8/t13 集体失败，症状都是「agent 未创建 → 后续 id 为 0」。
> 排查结论与处置如下（**根因是我的测试数据没清干净，不是产品缺陷**）：
>
> 1. **t14 造的垃圾白名单条目没删**（`not-a-pattern-xxx` × 3），而白名单匹配是
>    `dao.NewAllowlistRepository().ListAll()` —— **全局跨项目**的；只要库里有任意条目，
>    不匹配的注册一律 403 `agent is not in the registration allowlist`。于是所有新 agent
>    （包括其它测试套件）都注册不上。
>    处置：删掉 3 条条目 + 3 个残留临时项目；t14 的清理逻辑改成
>    「先删白名单 → 按项目重列并删仓库/节点 → 删项目 → **复查项目确实不在**」，
>    Z 用例从「记录」升级为断言。修完后 t4/t6/t7/t8/t13 重跑全绿。
> 2. **删除项目返回 409 是正确行为**：`project still has repositories`。之前 t14 漏跟踪
>    批量导入创建出来的仓库 id，导致项目删不掉、又没检查返回值——这才是残留的原因。
>
> **同期发现：线上服务不是我的构建**。`/version` 变成 `dev`（build_time/commit 均 unknown），
> 说明有人用未打 ldflags 的方式重建并覆盖了镜像。
> **更正（21:20）**：我先前判断「白名单准入是并发会话的未提交改动」是错的——`enforceAllowlist`
> 已在 HEAD（`94b4e89`）里且在注册路径被调用；未提交的是另一条工作流（bootstrap / plugindata /
> legacytrpc / go.mod 那批）。归属由并行会话确认：那条线只动 org/plugin/ops，白名单准入的提交作者另查。
> 逐个验证我这几轮的修复仍在生效：单查统计 `{package_count:1, content_bytes:64}`、
> 包 `origin=upload`、`created_at=1796907810` —— 都在，说明对方构建自带了 main 上的提交。
>
> **给白名单功能的建议（属并发会话的在途改动，我只记录不改）**
>
> - 匹配范围应**按项目**收敛，全局 `ListAll` 会让 A 项目的条目影响 B 项目的准入；
> - pattern 需要做格式校验（当前任意字符串都能存），否则一条手误就能锁死整个环境的注册；
> - 建议对「列表为空」与「有列表但都不匹配」给出不同文案，便于运维判断是没配置还是被拒。
>
> **t14 结果**：53/53 全绿（对抗输入无一穿透：间隔 0/负数、乱码 GPG、非法 kind、非 http(s) URL、
> 越界分片、缺分片完成、重复完成、跨项目预检、批量空名称等；幂等删除按 REST 语义保留）。

> **2026-12-10 20:55 新增 t14 仓库运维域深测（53 项）：对抗输入全过，另发现两处「存了不用」**
>
> 换域深测，覆盖 RepositoryOps 背后的接口面：定时同步、GPG 密钥、隔离区、预检、安装源、
> 注册白名单、批量导入、分片上传、revision GC、清单/分发导出、上游源。打法是对每个接口灌
> 对抗输入，断言「该拒的必须拒、拒绝时不能是 500、成功了要真落库」。临时项目/仓库/节点用完即删。
>
> **结论：校验面是扎实的，53/53 全绿，没有 500、没有越权通过。**
> 已正确拒绝的包括：间隔 0/负数、空报文与乱码 GPG 密钥、缺名称、非法 kind 的节点、
> 非 http(s) 的安装源与上游源、越界分片索引、缺分片时完成、重复完成、隔离/解除隔离/删除
> 不存在的包、对不存在仓库预检与暂停、批量导入空名称条目（走 failures[]）等。
> 幂等删除（安装源/白名单/上游源不存在时回 success）按 REST 语义保留。
>
> **本轮发现（未修，需要产品决策）**
>
> 1. **注册白名单只存不校验**：全仓 `CreateAllowlist` / `ListAllowlist` / `DeleteAllowlist`
>    三个方法之外**没有任何引用**，接入令牌注册路径完全不受它约束。运维在「注册白名单」页加了
>    条目会以为已经限制了准入，实际一点作用没有。要修得先定义 pattern 语义（IP / CIDR / 主机名？）
>    以及闸口放在哪一步（enroll 还是 register），属于产品口径问题，不擅自改。
> 2. **分片上传接受空分片与重复分片**（都回 200）。最终校验在于 complete 的分片齐全性，
>    影响有限，记录备查。
>
> 另：`GET /sync-schedule` 未配置时回 404，前端 `loadSchedule` 显式 catch 后保持默认，
> 属既定语义，不算缺陷。
>
> 新增 `.deeptest/t14_ops_extras.py`（53 项）并并入 `.deeptest/run-all.sh`。

> **2026-12-10 17:40 新增 t13 主机资产深测（36 项）并修掉「资产字段不截断」**
>
> 主机资产四类上线后一直没有自动化护栏，这轮补上 `.deeptest/t13_host_assets.py`：
> 用一次性注册令牌造假 agent（`X-Register-Token` 注册 → 项目内 `X-Agent-Token` 上报），
> 覆盖上报读回、整表替换、脏数据清洗、鉴权越权、幂等与批量边界，用完即删。
>
> **深测发现的真缺陷（已修，`manage-service a3724e0`）**
>
> 控制面直接用上报值入库，不做长度收敛：300 字符的用户名、301 字符的挂载点原样进库。
> SQLite 不校验 varchar 所以看不见，换 MySQL 会整条 INSERT 失败，**该节点本轮四类资产整体丢失**
> ——与之前插件快照写回是同一类问题。修复：
>
> - `truncateRunes` 按字符截断到列宽（用户 name/group 128、uid/gid 32、home/shell/last_login 255；
>   网卡 name 128、mac 64、state 16；磁盘 mount_point/device 255、filesystem 64；PCI slot 64、type 128、vendor 255）；
> - `capInventoryRows` 单类上限 5000 条，防止异常 agent 用超大数组撑爆库。
>
> **43 实测**（`/version` = `a3724e0`）：t13 **36/36 全绿**。其中值得记的几条：
> 二次上报只带 1 块盘时旧盘消失、缺省段落清空；空姓名用户/空名网卡/空挂载点/空 PCI 被丢弃；
> 300 字符用户名读回 128、301 字符挂载点读回 255；200 条磁盘、500 条用户全部入库；
> 连续两次相同上报不翻倍；非项目成员读资产被拒、blocked agent 上报被鉴权层拦下。
>
> **两处断言修正（是我的脚本预期错，不是产品缺陷）**：重复用户名上报本来就该存 2 条；
> 不存在/被 block 的 agent 会先在令牌校验处返回 401，语义合理（只要不是 500 或写入成功）。
>
> 另新增 `.deeptest/run-all.sh`：一次跑 t1–t8 + t13，末尾汇总 pass/fail。

> **2026-12-10 17:25 修复「详情页概览显示软件包 0 / 尚未发布」**
>
> `manage-service 798a306`。A/B 清单的第 5、6 项本轮先做了可行性结论（见下），
> 转而修掉深测中撞到的一个真缺陷。
>
> **问题**：仓库列表里同一个仓库显示「软件包 1、内容大小 128 B」，点进详情页概览却是
> 「软件包 0、当前发布 尚未发布」。根因：`List` 用 `RepositoryStatsRepository` 聚合了
> 包数量/内容大小/最近同步/当前发布版本，而单查 `Get` 只回来源数——**同一个 View 两种口径**。
>
> **改动**：抽出 `enrichStats(ctx, views)`，列表与单查共用；`Get` 补齐四项统计。
>
> **43 实测**（`/version` = `798a306`）：上传 1 个 128 B 的包后，
> 单查 `{package_count: 1, content_bytes: 128}`、列表同样 `{1, 128}`（修复前单查是 0/0）。
> 测试仓库已删除，项目仓库回到 0。单测在 `TestListPackagesExposesOrigin` 里比对单查与列表一致。
> 浏览器会话在此期间过期，页面侧未复验；页面读的就是这个接口字段。
>
> **第 5、6 项的可行性结论（本轮不做，非技术债而是缺能力）**
>
> - 「发布版本 / 签名」（包级）：库里签名只在 **revision** 上（`Signed` / `SigningKeyID`），
>   包与 revision 之间没有映射表（一个包可以同时存在于多个 revision），也没有 rpm/deb 包头解析。
>   硬加两列只能造假数据。
> - 节点「架构 / 磁盘已用-总量 / 实际占用」：需要 repository-node worker 上报，
>   而**该 worker 不在本工作区**（全仓 grep 不到任何发送 `/api/v1/repository-node/heartbeat` 的代码），
>   控制面单方面加列只会永远显示 `-`。

> **2026-12-10 17:05 剩余 A/B 第四项：软件包「入库时间」（B 类，加字段）**
>
> `manage-service cbcfbe4` + `manage-frontend 1e12584`。原版软件包列表有「入库时间」，
> 包模型上根本没有时间字段，属于真·B 类。
>
> - 模型增 `RepositoryPackage.CreatedAt`（AutoMigrate 自动加列；历史数据零值）；
> - 写时间集中在 dao 的 `stampPackageCreatedAt`：`Replace` / `Create` 两个入口统一补写，
>   同步、上传、导入、批量应用四条路径全覆盖，零值才填不覆盖已有时间——避免以后新增入口漏写；
> - `PackageView` / PB 扩展字段透出，零值输出 0（前端显示 `-`，不显示 1970 年）。
>
> **43 实测**（`/version` = `cbcfbe4`）：分片上传一个包（`ab-ct-pkg-2.0.1-1.x86_64.rpm`），
> 列表返回 `created_at=1796893177`（2026-12-10 16:59:37），页面「入库时间」列显示同一时间。
> 测试仓库与包已删除，项目仓库回到 0、主机仍 3 台。
> 单测：`TestListPackagesExposesOrigin` 增断言（读回 created_at 非零）、
> `TestToPackagePBMapsOrigin` 增断言（epoch 映射、零值输出 0）。
>
> **教训记录**：本轮改 dao 时误把「读前 14 行」的内容整体写回文件，导致 `repository.go`
> 被截断；`git checkout --` 恢复后重做。局部读只能配合 edit，不能当整体重写的内容源。

> **2026-12-10 16:40 修复「仓库详情直接打开整页空白」**（`manage-frontend b556533`）
>
> 上一段发现的问题这轮修掉了（并行会话把前端改动提交后，该文件回到干净状态，可以安全修改）。
>
> - 问题：访问 `#/manage/repositories/:id` 时 URL 上没有 `project_id`（直接打开、书签、刷新后
>   query 丢失），详情页整页静默空白：仓库名/创建时间全空、软件包 0 条、无任何报错。
> - 根因：`loadRepo()` 用 `route.query.project_id` 拉列表再 find，缺参数时 `projectId=0`
>   请求失败并抛出，`reloadAll()` 被中断，包/任务/发布/定时同步全部不加载。
> - 改动：`api.ts` 增加 `repositoryApi.get(id)`（走后端已有的 `GET /api/v1/repositories/:id`）；
>   `loadRepo` 优先单查，失败再回退「按 project_id 列表扫描」，并吞掉异常不再打断后续加载。
>
> **43 实测**：带 `project_id` 与不带 `project_id` 两种 URL 各打开一次，
> 后者现在能显示 `ab-blank-163242 / rpm / x86_64 / mirror`、镜像路径、允许上传=是、
> 创建时间 `2026-12-10 16:32:42`；软件包页签列表也正常请求。测试仓库已删除（项目仓库回到 0）。

> **2026-12-10 16:25 剩余 A/B 第二项：仓库详情「来源」列**
>
> `manage-service f9bb0fc` + `manage-frontend 3e2921b`。字段一直在 `RepositoryPackage.origin`，
> 但 app 层 `PackageView` 没有它、PB 也没有，序列化时被丢弃。现在 PackageView 透出、
> PB 按惯例补控制台扩展字段、前端列按中文显示（同步 / 上传），缺失显示 `-`。
>
> **43 实测**（`/version` = `f9bb0fc`）：用分片上传造一个包（`begin → PUT chunk → complete`，
> 文件名 `ab-src-pkg-1.0.1-1.x86_64.rpm`），接口返回 `"origin": "upload"`；
> 仓库详情「软件包」页签列表显示 `ab-src-pkg / 1.0.1-1 / x86_64 / 上传 / f5a5fd42 / 64 B`。
> 测试仓库与包已删除，项目仓库回到 0。单测：`TestListPackagesExposesOrigin`、
> `TestToPackagePBMapsOrigin`。
>
> **本轮新发现（未修，下一项）**：直接打开或刷新 `#/manage/repositories/:id`（URL 上没有
> `project_id`）时，详情页整页静默空白——仓库名、创建时间全空，软件包列表也是 0，
> 但没有任何报错。原因：`loadRepo()` 用 `route.query.project_id` 拉列表再 find，
> 缺参数时 `projectId=0` 请求失败并中断 `reloadAll()`，后续包/任务/发布全部不加载。
> 修法：优先用已有的 `GET /api/v1/repositories/:id` 单查，失败再回退列表扫描，
> 并让 `loadRepo` 不再抛出打断后续加载。该文件当前正被并行会话改动（AI 分析面板），
> 为避免把对方在途改动卷进提交，本轮未动。

> **2026-12-10 15:55 逐页复核剩余 A/B 差异并修第一项（仓库节点三张子表）**
>
> **本轮把 18 条路由重新逐页核了一遍**（按承载表格的组件配对，列级比对），剩余 A/B 差异只有两处，
> 其余页面已对齐或属于 C 类重设计：
>
> | 页面 | 剩余差异 | 分类 | 状态 |
> | --- | --- | --- | --- |
> | 仓库节点 | 该节点的「仓库分发 / 空间检查 / 最近任务」三张子表 | A（数据与 dao 都有，缺按节点聚合的出口） | **本轮已修** |
> | 仓库节点 | 「架构 / 磁盘已用-总量 / 仓库实际占用」 | B（repository-node worker 心跳只报 node_id+version，无架构与容量字段） | 未做 |
> | 仓库详情 | 软件包「来源」列 | A（`origin` 在库里，但 PackageView / PB 未透出） | 未做 |
> | 仓库详情 | 软件包「入库时间 / 发布版本 / 签名」 | B（包模型无 CreatedAt、无 revision 关联、无签名字段） | 未做 |
> | 仓库列表 | 原版「源仓库 / 目标仓库」列 | C（新版放到仓库运维页：逐节点分发 + 分发导出） | 不回退 |
>
> 已确认无剩余的页面：环境、主机列表、主机详情、整机监控（原版纯图表）、命令助手、仓库任务、
> 上游源、操作记录（请求BODY = 详情）、部门总览、项目设置。AI 助手页正被并行会话改动，本轮未碰。
>
> **本轮修复**（第一项，A 类）
>
> - `manage-service 377ee73`：dao 补三个 by-node 查询；`NodeOverview(ctx, operator, projectID, nodeID)`
>   校验节点归属、回填仓库名、跳过跨项目记录；新增
>   `GET /api/v1/projects/:project_id/storage-nodes/:node_id/overview`。
> - `manage-frontend a3212a8`：节点行操作列新增「详情」，弹窗内分三段展示，空态分别说明原因。
>
> **43 实测**（`/version` = `377ee73`）：建本地节点 + 仓库 → 对该节点执行预检 →
> 打开「详情」弹窗：仓库分发（0，显示「该节点还没有仓库分发记录」）、空间检查（1，
> `ab-repo-153536 / 通过 / node reachable / 2026-12-10 15:35:36`）、最近任务（0）。
> 分发段无法造数（`POST /storage-distributions` 需要先有 revision，返回 `revision not found`），
> 该段映射由集成测试 `TestStorageNodeOverview` 覆盖（含仓库名回填与节点隔离）。
> 测试节点与仓库已删除（项目内剩余 1 个仓库是并行会话的 AI 面板验证数据，未动）。

> **2026-12-10 15:35 「最近登录」补齐（宿主 lastlog 二进制解析 + 宿主时区）**：上一轮把主机资产四类补齐时，
> 「最近登录」只能显示「未知」——agent 镜像里没有 lastlog/lastlog2，容器内也 exec 不到宿主命令。
> 这轮把它做完。
>
> **做法**（`manage-agent 87273b3` + `bb06e0d`，前端 `f12347c`）
>
> - 读宿主 `/var/log/lastlog`（按 UID 索引的定长记录）。记录长度按文件大小对齐推断：
>   64 位 glibc 是 `int64 time + line[32] + host[256] = 296` 字节，32 位是 292 字节；
>   布局用 43 上的真实文件核对过（`00 16 1a 6b` + `pts/0` + `10.60.64.11`）。
> - 区分三种情况：有记录 → 终端/来源/时间；记录时间 0 或该 UID 不在文件里 → **「从未登录」**；
>   文件读不到 → 留空显示「未知」。不编造时间。
> - **时区**：容器是 UTC，直接格式化会和页面上其它时间差 8 小时。先按宿主 `/etc/timezone`
>   取时区；alpine 镜像没有 `/usr/share/zoneinfo`，所以二进制里 `import _ "time/tzdata"`
>   嵌入时区库，再退一步还能读宿主自己的 zoneinfo 文件；全失败才退回 UTC 并显式标注 ` UTC`。
>
> **踩坑**：第一版没嵌 tzdata，43 上实测显示成 `2026-12-10 01:48 UTC`——时区回退了，
> 说明「按宿主时区」的代码在镜像里根本没生效。补嵌入后同一台节点变成 `09:48`。
>
> **43 实测**
>
> - worker02（agent 1）：root → `pts/0 10.60.64.11 2026-12-10 09:48`，其余 31 个账号「从未登录」；
> - master01（agent 3）：root → `pts/0 10.60.64.11 2026-12-10 11:01`，其余 31 个「从未登录」；
> - 与文件里的原始 epoch 对得上（UTC 01:48 / 03:01 + 8 = 09:48 / 11:01）。
> - 单测：`TestParseLastlog`（296/292 两种记录长度、时区换算、全零记录、文件外 UID）、
>   `TestHostLocationFromHostTimezone`（临时宿主根写 `etc/timezone` 断言解析出 Asia/Shanghai）。
>
> 至此主机详情与原版的「用户/用户组/最后登录、网卡/MAC、PCI、磁盘」四块全部对齐。

> **2026-12-10 14:05 软件包清单修复（同一个「容器 vs 宿主」根因）**：上一轮补主机资产时提到
> 「主机详情软件包恒为 0」，这轮接着修掉。
>
> **问题**：agent 跑在 alpine 容器里，容器只有 apk，没有 `rpm` / `dpkg-query`，
> `collectPackages` 直接返回 nil，控制台「软件包」页永远是「共 0 个包」——不是没装包，是没采到。
>
> **改动**（`manage-agent 61e27e9`）：k8s 部署（`OCM_HOST_ROOT` 非空）时改读宿主
> `/var/lib/dpkg/status`，按 RFC822 stanza 解析；只收 `Status: install ok installed` 的包
> （config-files / deinstall 的残留记录不算安装）；Version 按与容器内 `dpkg-query` 分支同一规则
> 拆成 version + release，并去掉 epoch 前缀（否则版本列会显示成 `1:8.5.0`）。裸机 / systemd
> 部署没有 `OCM_HOST_ROOT`，仍走本地命令，行为不变。
>
> **43 实测**：三台节点软件包 **679 / 680 / 679** 条，形如
> `adduser 3.137ubuntu1 all`、`apparmor 4.0.1really4.0.1 0ubuntu0.24.04.7 arm64`；
> 主机详情页显示「共 679 个包」并列出真实行。单测 `TestParseDpkgStatus` 覆盖
> config-files 残留被跳过、epoch/release 拆分、畸形行忽略。
>
> **仍然不支持**：RPM 系主机（CentOS/OpenCloudOS）在 k8s 部署下取不到包清单——rpmdb 是
> sqlite / BerkeleyDB 二进制，解析 rpm 头部需要 rpm 库，不在镜像里硬啃。取不到时保持 0 个包，
> 不编造数据；该场景需要给镜像装 rpm 客户端或改由宿主机侧采集。

> **2026-12-10 13:40 主机资产四类（用户 / 网卡 / PCI / 磁盘）——B 类最后一块**：原版主机详情有这四个页签，
> 新版一直没有。根因不在控制台：agent 的清单上报只有「软件包 / 补丁 / 插件 / 内核参数」四类，
> 这四类资产从来没采过（sysinfo-collector 插件里有类似采集，但该插件在 43 上没跑，plugin-data 表是空的）。
>
> **链路**：agent 采集 → `Inventory` 载荷新增 `users/nics/disks/pci` → 控制面 4 张表
> （`instance_users` / `instance_nics` / `instance_disks` / `instance_pci`，一个事务内整表替换）
> → `InventoryView` 下发 → 主机详情四块卡片 + 锚点。
>
> | 仓库 | 提交 | 内容 |
> | --- | --- | --- |
> | manage-agent | `cc0ac41` | 新增 `internal/httpreport/inventory_assets.go`（纯标准库采集）并接入清单上报 |
> | manage-agent | `1f6ae9a` | 改读宿主根 `OCM_HOST_ROOT`、PCI sysfs 兜底、过滤容器挂载噪声 |
> | manage-service | `f3d1794` | 四张资产表 + `ReplaceAssets` + 载荷/视图 + 集成测试 |
> | manage-frontend | `9cc7f70` / `5b4cc34` | 详情页四个区块与说明文案 |
> | manage-deploy-k3s43 | `88d93cf` | DaemonSet 增加 `OCM_HOST_ROOT=/host` |
>
> **踩到的两个坑（都已修）**
>
> 1. **采到的是 Pod 自己的数据，不是宿主机。** 第一版按容器内绝对路径读，43 实测上报
>    27 个 alpine 账号（shell 全是 `/bin/ash`）、根盘是 `overlay`、PCI 为空，全是 Pod 的。
>    DaemonSet 本来就把宿主 `/` 挂在 `/host` 且开了 hostNetwork/hostPID，只是采集没用上。
>    现在 `/etc/passwd`、`/etc/group` 走宿主根；挂载表读 **`/proc/1/mounts`** ——
>    `/proc/mounts` 是 `/proc/self/mounts` 的软链，无论通过 `/host/proc` 打开，反映的都是
>    **读取进程**所在挂载命名空间，所以 `/host/proc/mounts` 拿到的仍容器的；hostPID 下 `/proc/1`
>    才是宿主 init。statfs 也改用量宿主路径。
> 2. **磁盘被容器噪声挤满。** 宿主机 `/proc/1/mounts` 里有几十条 containerd overlay/tmpfs 与
>    kubelet 的 Pod 卷 bind，第一版直接命中 100 条上限，真实数据盘被挤出视野。现在过滤伪文件系统
>    与 `/var/lib/k3s|kubelet|rancher`、`/run/k3s`、`/snap` 前缀。
>
> **43 实测（`/version` = `f3d1794`，agent `1f6ae9a`）**
>
> - 三台节点：用户 **32**、网卡 **78/55/50**（hostNetwork，含 cali* veth）、磁盘 **3**、PCI **22**。
> - 磁盘：`/dev/mapper/k3sguest-ubuntu--lv` ext4 292 GiB（42% 已用）、`/dev/vda2` /`/boot`、
>   `/dev/vda1` `/boot/efi`。
> - PCI：`00:00.0 Bridge / Red Hat (QEMU) [1b36:0008]` 等 22 条（镜像无 lspci，走 sysfs 兜底）。
> - 页面：主机详情锚点出现「用户 / 网卡 / PCI / 磁盘」，四张表有真实行；空态文案区分
>   「agent 未上报」与「lspci 与 /sys/bus/pci 都取不到」。
> - 单测：agent `TestParsePasswd`（畸形 passwd 行）、`TestShouldSkipMount`（容器挂载过滤）；
>   service `TestInventoryAssetsRoundTrip`（上报→读回、整表替换、老 agent 不带字段时清空）。
>
> **仍然受限 / 未做**
>
> - 「最近登录」恒为「未知」：agent 镜像里没有 lastlog/lastlog2，容器内也 exec 不到宿主命令；
>   想补需要按 lastlog 二进制格式读宿主 `/var/log/lastlog`（32/64 位记录长度不同），风险高未做。
> - **相邻缺陷（本轮未修）**：主机详情「软件包」在新版恒为 0 —— 同一个原因，
>   agent 在容器里跑 `dpkg-query`/`rpm -qa`，容器里没有这些命令；要修得读宿主
>   `/var/lib/dpkg/status` 或 `/var/lib/rpm`，是另一件事。

> **2026-12-10 12:40 仓库节点补「节点组件版本 / 最近心跳」+ 状态词表修复**：按约定先补这两列
> （数据本就在库里，只是列表没展示），顺手挖出一个连带缺陷。
>
> | 问题 | 改动 | 提交 |
> | --- | --- | --- |
> | 仓库节点表没有原版的「节点组件版本 / 最近心跳」 | `StorageNode` 类型补 `worker_version`/`last_heartbeat_at`；节点表在「状态」后插入两列，心跳走 `formatTime`（local 节点无 worker 恒显示 `-`） | `8529bea` |
> | 节点状态词表缺 `online`/`failed`：心跳把状态写成 online、探测失败写 failed，前端只认 success/ok/error/unknown → 在线节点显示「未探测」、统计「在线/正常」恒 0、按「正常」筛选筛不出机器 | `isOkStatus` 增 online；新增 `isFailedStatus`(failed/error) 替换三处字面 `'error'` 比较；`online` 显示「在线」；筛选项文案改「在线/正常」 | `29a1527` |
>
> **43 实测**：建 remote 节点 `ab-node-122821` → `/storage-nodes/:id/register` 取节点令牌 →
> `POST /api/v1/repository-node/heartbeat`（`version=9.9.9-abtest`）→ 列表返回
> `status=online, worker_version=9.9.9-abtest, last_heartbeat_at=2026-12-10T04:28:21Z`；
> 页面状态列显示绿色「在线」，两列分别为 `9.9.9-abtest` / `2026-12-10 12:28:21`；
> 统计 在线/正常 1、异常 0、未探测 0，按「在线/正常」筛选仍 1 行。测试节点已删除，
> `/storage-nodes` 回到空列表。`npm run typecheck:manage` 通过。
>
> 仍未做：节点「架构 / 磁盘已用 / 总量 / 空间检查」——节点心跳协议只上报 `node_id + version`，
> 没有容量与架构字段，需要给 repository-node worker 加采集与上报，控制台单方面补列只能显示 `-`。

> **2026-12-10 11:45 原版逐页对比收尾（A 类 + B 类）**：新版控制台 `manage-frontend/src/pages/manage/*`
> 与原版 `ocmanager/manager/frontend` 逐页比对（按承载表格的组件精确配对，避免把子组件词条算进来）。
> 结论：**18 条路由全部对齐**，只差命名（原版 `/ocai/chat`「OCAI 智能助手」→ 新版 `/ai/chat`「AI 智能助手」）；
> 页面内差异分三类——A 类「数据有、界面没显示」、B 类「后端缺字段/缺表」、C 类「新版重新设计」。
> 本轮把 A 类和 B 类里**数据确实存在**的部分全部补齐，共 4 个提交。
>
> | 差异 | 类型 | 处理 |
> | --- | --- | --- |
> | 环境列表缺「创建人」 | B（无字段） | `Cluster.CreatedBy` 落库 + 列表按 ID 批量回填用户名 + 创建响应直接带名字；前端补列（`a6d1334`、`d75c9b2`） |
> | 任务总览缺「开始时间 / 触发方式」 | B（无字段） | `RepositoryTask.StartedAt`/`TriggerSource`（列名 `trigger_source` 规避 SQL 保留字），6 处创建点分别写 manual/schedule/node；前端补列并中文化（`a6d1334`、`d75c9b2`） |
> | 任务总览缺「结束时间 / 执行节点 / 失败摘要」 | A（数据已有） | `finished_at`/`storage_node_name`/`failure_summary` 接口早就有，只缺列配置；并行会话补了执行节点与失败摘要，本轮补结束时间 |
> | 操作记录「请求BODY」 | 非差异 | 新版对应「详情」列（`detail_display`），只是改名 |
>
> **关键发现一：字段加在 app 层却被 IDL 吞掉。** `a6d1334` 把 `started_at`/`trigger` 加在
> `app/repository.TaskView` 上，但 HTTP 层 `toTaskPB` 返回的是 IDL 生成的
> `gen/http/model/repository.RepositoryTask`，该结构体没有这两个字段，序列化时整段丢弃——
> 43 实测 `GET /api/v1/repositories/87/tasks` 只回 `id/type/status/created_at/finished_at`，
> 前端两列恒为空。修复 `083878b`：按仓库既有惯例（`storage_node_id` 等「控制台扩展字段」）给该结构体补
> `StartedAt`/`Trigger` 并映射；`started_at` 在视图里可空（pending 任务尚未开始），nil 时输出 0、
> 前端渲染 `-`，不做假值填充。
>
> **关键发现二：手动同步被标成「定时」。** `TriggerSync` 同时服务接口/重试/异步同步与 30s 定时调度，
> 上一轮一律写 `TriggerSource=schedule`，实测 `POST /repositories/87/sync` 落库就是 `schedule`。
> 修复 `997e835`：拆出 `triggerSync(ctx, operator, id, trigger)`，`TriggerSync` 固定 manual、
> 调度循环显式传 schedule；`failedRemoteTask`（异步兜底失败任务）同时补 `started_at` 与 manual。
> 新增 `TestTaskTriggerSourceReflectsCaller` 覆盖手动检查/手动同步/调度同步/重试/列表回填五条路径。
> 另加 `gen/http/handler/repository/task_view_test.go`（`TestToTaskPBMapsConsoleFields`）把
> `toTaskPB` 的字段映射钉住——这些扩展字段是手工加在 hz 生成文件里的，重跑 `hz` 会冲掉；
> 有了这个测试，字段被吞掉时会编译失败而不是线上悄悄少列。
>
> **43 实测（镜像 `997e835`，前端 `283dceb`）**
>
> - 接口：`{"id":176,"type":"repository_sync","trigger":"manual","started_at":1796874047}`（手动同步），
>   同一仓库缺陷版本产生的旧任务是 `trigger":"schedule"`，与修复一致；
>   列表接口 5 条任务全部带 `started_at`/`trigger`。
> - 环境页：新建 `ab-check-113016` 返回 `created_by=1, creator_name=Administrator`，表头出现「创建人」，
>   该行显示 Administrator；老环境 `k3s43`（`created_by=0`）显示空——历史数据无创建人，符合预期。
> - 任务总览页：表头「创建时间 / 开始时间 / 结束时间 / 触发方式 / 执行节点 / 失败摘要 / 耗时」齐全，
>   行内 手动 / 定时 分别正确，开始=结束=创建时间（`no enabled sources` 秒结）。
> - 清理：测试仓库 `ab-repo-113021`（5 条任务）与测试环境 `ab-check-113016` 已删除；
>   顺手删掉昨日 t6 遗留的两台假 agent 主机（157/158）；业务基线为 1 项目 / 1 环境（k3s43）/
>   **3 台真实主机**（10.60.226.43–45，均 online）/ 0 仓库 / 1 用户 admin。
>   注：第 7 轮记的「22 主机」含当时未清的历史测试夹具（t1-/t6-/t9-/t11- 前缀的假 agent），
>   后续轮次清掉后归零；三台真实节点始终在线，业务数据无损。
> - 回归：t1–t8 共 **486 项全绿**（62+70+51+67+78+87+26+45，0 失败）。
>
> **仍未对齐（明确不做，避免假字段）**
>
> - 主机详情「用户/用户组/最后登录、网卡/mac、PCI、磁盘（挂载点/总大小/剩余/文件系统）」：新版库存模型只有
>   `packages/patches/plugins/system_args` 四类，没有这四类采集与存储，需 agent 采集 + 4 张表 + 接口 + 4 个页签。
> - 仓库节点「架构、磁盘已用/总量、节点组件版本、最近心跳、最近错误、空间检查」：`worker_version` /
>   `last_heartbeat_at` / `message` 库里有值，但节点心跳协议只上报 `node_id + version`，
>   架构与容量无上报通道；`RepositoryNodes.vue` 此刻正被并行会话修改，本轮不碰以免冲突。
> - 仓库列表「源仓库/目标仓库」：新版放到「仓库运维」页（逐节点分发 + 分发导出），功能等价、位置不同，
>   属 C 类重设计。
> - C 类（主机列表多「负责人/最后心跳」、操作记录列重构、节点页改用接入/轮换令牌等）：新版有意增强，未回退。
>
> 本轮镜像从工作区干净树构建（提交前确认 `git status` 为空），部署后 `/version` = `997e835` 与本提交一致。

> **2026-12-09 23:20 深测（插件快照写回健壮性，9 项）**：新增 `.deeptest/t12_snapshot_robust.py`，
> 用假 agent 回传「重复名 / 空名 / 超列宽 / 脏字段 / 300 条」快照，验证 `persistPluginSnapshot`。
> 修复前 4 项失败，修复后 **9/9** 通过，t11 回归仍 44/44。
>
> | 问题 | 修复前 | 改动 |
> | --- | --- | --- |
> | 快照重复名 | 同名条目全部入库（dup/dup/other → 3 行），前端 row-key 是 `agent_id-name`，重复 key 会让行状态串位 | 同名只保留最后一条（后出现的视为最新状态） |
> | 空名 / 纯空白名 | 入库后列表出现一行空白，既不能看也不能操作 | 直接丢弃 |
> | 字段超列宽 | `name` 200>128、`description` 400>255、`version/cron` 200>64、`last_message` 800>512 原样入库；SQLite 不校验，MySQL 会让整条快照事务失败并被静默丢弃（控制台一直显示旧清单） | 按**字符**截断到列宽，pid 负值归零 |
> | 全非法快照 | 会把清单清空 | 有内容但全部被清洗时保留原清单 |
>
> 单测 `internal/app/ops/snapshot_test.go`（`normalizePluginSnapshot` / `truncateRunes`）。
> 43 实测：回传 dup(v1)/dup(v2)/空名/空白名/200 字名/正常名 → 接口 3 行（dup 折叠为 2.0.0、空名丢弃、长名 128 字），
> 页面 3 行无空白行、统计 3/1/2/0、控制台无重复 key 警告；测试数据按 id 删净（插件 0 条）。
>
> 提交 `d18bb8d`（已 push origin/main）。本轮镜像从 `git archive HEAD` 的干净树构建——工作区里另有并行会话
> 未提交的 `internal/app/instance/service.go`（`operatorDisplayName` 未定义，导致该包暂时编译不过），与本轮无关。

> **2026-12-09 21:10 深测（插件管理域，44 项）**：新增 `.deeptest/t11_plugins_deep.py`，用假 agent 走
> 「控制面下发 plugin_action → agent 领取 → 回传快照 → 控制台读回」整链路，并对照 `manage-agent/internal/httpreport/ops_exec.go`
> 的 agent 契约逐条核对控制面校验。接口 **44/44** 通过。
>
> **一、缺陷与修复（3 个接口 + 2 个页面）**
>
> | 位置 | 问题 | 改动 |
> | --- | --- | --- |
> | `parity/instance.go` | 插件名不校验：`install`/`uninstall` 传 `我的插件`、`../evil`、200 字符都能下发 200，任务到节点才失败 | 按 agent 同一正则 `^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$` 前置校验；所有动作限制名称 ≤128（与 `instance_plugins.name` 列宽一致） |
> | `parity/instance.go` | 插件 YAML 不校验：`a: [1`、YAML 列表都能下发，agent 写 `name/exec_path` 时才失败 | 必须是 mapping、≤64KB，非法直接 400；校验顺序调整为「名称 → config → 物料」，不再被物料 404 掩盖 |
> | `parity/instance.go` | `filename` 原样进 payload：`../escape.sh` 出现在任务参数里（agent 才做 basename） | 控制面归一为 basename，空/`.`/`..` 回落 `<plugin>.bin` |
> | `Plugins.vue` | 运行/卸载确认框在下发后不关，`waitForTask` 最长轮询 40s，期间整页被模态挡住 | 下发成功后立即 `dialog.hide()`，轮询在后台继续 |
> | `Plugins.vue` | 「插件条目」统计用 `rows.length`，其余三卡用筛选结果，筛选后 4 条数据配 1 行表格 | 统一用 `filtered.length`；安装前按后端规则预校验插件名；插件类错误按码表中文化 |
>
> 单测 `parity/plugin_action_test.go`（插件名规则、YAML 校验、文件名归一）；`go test ./internal/...` 全绿。
>
> **二、43 实测（浏览器 + 假 agent）**：造 4 个插件（running / idle / failed / disabled），统计 4/1/3/1；
> 状态筛选「失败」→ 表格 1 行且「插件条目」同步为 1；关键字命中与空态文案正常；安装填非法名 → 前端拦截、
> 无请求；合法名 → 200 +「已下发安装任务 #220」+ 弹窗立即消失；假 agent 回传快照后行状态刷新为「run ok」；
> 卸载确认 → 409/200 正确、回传后行消失；控制台无报错。测试数据按 id 删净（插件 0 条、t11 agent 0 个）。
>
> **三、提交与部署**：`manage-service` 3cc9ab9、`manage-frontend` e3039ec，均已 push 到 origin/main
> （该提交一度被并行会话的 `reset --hard` 从本地分支抹掉，已从悬空对象恢复并 push 固化）。
> 镜像按该提交 arm64 重建、导入三节点并 rollout restart；当前线上 Pod 为同源重建。

> **2026-12-09 20:20 修复（组织架构：业务层级 / 部门新增链路，12 项）**：上一轮只修了「部门改名空白」与
> 「删父留孤儿」，这轮按源码逐条核对 `POST /projects/:id/business-hierarchies` 与 `POST /departments`，
> 把新增链路上的 6 个接口问题、6 个页面问题一起修掉。验收脚本 `.deeptest/t10_org_fix_verify.py`（22 项）全通过。
>
> **一、接口层（`manage-service`）**
>
> | 问题 | 修复前实测 | 改动 |
> | --- | --- | --- |
> | 名称不裁剪 | 传 `"  名称  "` 原样入库；更新接口反而会裁剪 | 新增与更新统一 `strings.TrimSpace`，负责人同样裁剪 |
> | `parent_id` 不校验 | 传 `99999999` 返回 200，库里多出挂不上父节点的孤儿 | `parent_id` 必须存在；业务层级还要求与子节点同项目 |
> | 层级由客户端决定 | 前端不传 level 就是 1，挂到二级节点下的子节点仍是 1 级 | 层级改为「父层级 + 1」推导，根节点固定 1 |
> | 同级重名 | 同名可无限重复 | 同项目同父（业务层级）/ 同父（部门）下重名 409，更新时排除自身 |
> | 自引用与成环 | `parent_id` 指向自身或子孙都成功，之后取树会成环 | 拒绝自引用；更新时沿祖先链检测成环 |
> | 删父节点留孤儿（业务层级） | 上一轮只保护了部门树，业务层级删父仍 200 | 与部门一致：有子节点返回 409 |
>
> 新增集成测试 `internal/app/integration/org_tree_test.go`（5 个用例：名称裁剪、父节点校验、同级重名、
> 删父保护、更新成环），`go test ./internal/...` 全绿。
>
> **二、页面层（`src/pages/manage/Organization.vue`）**
>
> | 问题 | 改动 |
> | --- | --- |
> | 新增成功无任何提示 | 新增/删除成功弹 toast；空名称弹「请输入…」，不再静默 `return` |
> | 看不到父子关系、也建不出层级 | 两处工具条各加「上级」下拉（按层级缩进），层级由后端推导；名称列按层级缩进 |
> | 错误提示是英文原文 | 按码表把重名、父节点不存在、有子节点不能删等翻成中文，未收录的原样透出 |
> | 删除一步生效 | 加 `t-popconfirm` 二次确认（TDesign 确认按钮文案是「确定」） |
> | 业务层级名称不省略 | 名称列启用 `ellipsis`：42 字名称 clientWidth 200 / scrollWidth 600，行高 41px 不换行 |
> | 业务层级输入框回车无效 | `名称`/`负责人` 补 `@enter`，与部门输入框一致 |
>
> **三、43 环境实测（浏览器真实操作）**：新增一级 → `业务1` 行 + 「新增成功」；选上级后新增 → `业务2`、
> 名称缩进 14px；同名再建 → 409 +「同一上级下已存在同名业务层级」；空名点新增 → 无请求 +「请输入业务层级名称」；
> 删除有子节点的父节点 → 确认框「删除后不可恢复…」→ 409 +「该业务层级下还有子层级，请先删除子层级」，行仍在；
> 先删子再删父 → 两条「删除成功」；部门同套行为一致。控制台无报错、无 5xx，测试数据按 id 删净
> （部门 0 条 / 业务层级 0 条）。
>
> **四、提交与部署**：`manage-service` 改动（`internal/app/org/service.go`、`dao/organization.go`、
> `org_tree_test.go`）与同批其他改动一起落在 `a6e20a1`，gofmt 收尾在 `069ae55`；前端在 `368637f`。
> 镜像按本轮源码 arm64 重建并 `import-images.sh` 导入三节点，`rollout restart` 后 Pod 全 Running；
> 当前线上 Pod 是同一批源码之后的重建镜像，t10 在该镜像上复跑仍 22/22。

> **2026-12-09 21:00 修复「失败看不出原因」**：控制台反馈「很多报错、各种失败、详情不详细」。
> 排查结论是**功能没坏、展示没解释**：运维任务列表 13 条里 10 条红着「失败」，只有「失败」
> 二字；详情里 target 状态还是英文 `failed`、消息被截断成 `restart is disabled by …`；
> 命令执行记录的收割文案是英文。更麻烦的是「节点没开开关、任务根本没被领取」与「真执行失败」
> 在列表里长得完全一样。
>
> **一、改动**
>
> | 层 | 改动 |
> | --- | --- |
> | 后端 `b381e1c` | ops View 增加 `reason`（任务级失败原因）：列表按页一次 IN 查询取每个任务第一个非成功 target（新增 `dao.FailureTargets`，避免 N+1），详情从 targets 推导；节点没给消息时按状态兜底一句 |
> | 后端 `9205718` | 兜底要用到 target 的 status：`FailureMessages` → `FailureTargets` 返回整行，修掉「节点回空消息时原因列空白」 |
> | 后端 `b381e1c` | 命令执行记录两条收割文案中文化：等待超时 / 执行超时 |
> | 前端 `bda03b9` | `utils/ops-labels.ts` 新增 `statusLabel`（含 sent/timeout/canceled）与 `failureReason`：把 `X is disabled by control_plane.Y` 翻成「X 被节点开关禁用（control_plane.Y=false）」，缺参数类原因给出可操作提示，未知原因原样保留；运维列表加「原因」列、详情原因置顶为 alert、target 状态与消息中文化；执行记录加「原因」列；`command-action.ts` 的「没人领取」判定同时认中英文文案（否则改中文会让新记录退化成「执行超时」） |
>
> **二、43 环境实测**
>
> - 列表：`#218` 显示「重启被节点开关禁用（control_plane.allow_restart=false）」；
>   `#208/#207` 显示「agent 未在超时内领取任务（可能离线，或未开启 control_plane.enable_ops）」；
>   `#202/#203`（节点回空消息）由「失败但原因空白」变为「节点未在超时内领取任务（可能离线或未开启相关开关）」
> - 详情：原因以红色 alert 置顶，target 状态显示中文「失败」，消息列也是中文（悬停看全文）
> - 执行记录：新增「原因」列，成功记录显示 `-`；未执行/超时记录显示「节点未领取（未开启 execute_commands 或节点离线）」
> - 列宽：原因列不设固定宽度吃掉剩余空间，修掉「摘要被压成插件操…、操作列被顶出屏幕」
>
> **三、验证**：`go test ./internal/...` 全绿（新增 `TestOpsTaskListExposesFailureReason`：
> 有消息用消息、空消息用兜底）；前端 operations vitest **98/98**；
> `/version` → `9205718`，6 个 Pod 全 Running。
>
> **四、注意**：本轮改中文的是「未来新写入」的收割文案，历史记录仍是英文原文，
> 由前端 `failureReason` 映射成中文展示，两种口径都能读。

> **2026-12-09 17:30 深测（插件管理域 + 组织架构域 + 审计日志域）**：新增
> `.deeptest/t8_plugins_org_audit.py`（**45 项**）。插件走「控制面下发 plugin_action →
> 假 agent 领取 → 回传插件快照 → 控制台读回」完整链路（假 agent 只做 HTTP 协议层交互，用完即删）；
> 组织覆盖部门树、业务层级、项目档案；审计覆盖权限、分页归一、过滤与浏览事件落库。
>
> **一、缺陷与修复（2 个，同一提交 `67a382e`）**
>
> | 问题 | 改动 | 43 实测 |
> | --- | --- | --- |
> | **部门改名可以改成空白**：`PATCH /departments/:id` 把请求里的 name 直接写库，传 `"  "` 返回 200，部门名变成空白，组织树里出现看不见名字的节点；首尾空白也不裁 | name 先 `TrimSpace`，为空返回 400 `name is required` | 修复前 t8 B5/B6 失败（`name: "  "` 被接受、改名后仍带首尾空白），修复后通过 |
> | **删父部门留下孤儿**：`DELETE /departments/:id` 对「有子部门的父节点」直接成功，子部门留在库里、`parent_id` 指向已删除的父节点——既不在根下也挂不到父节点 | 先 `CountChildDepartments`，有子部门返回 409 `department still has child departments; delete them first`（控制台已有错误提示位，会以 toast 展示）；dao 新增该方法 | 修复前 t8 B7/B8 失败（删父 200、实测出现 `orphans=[(38, 't8子-…', 37)]`），修复后 409 且部门树无孤儿 |
>
> 两个修复都补了集成测试（`TestUpdateDepartmentRejectsBlankName` /
> `TestDeleteDepartmentRejectsParentWithChildren`），修复前分别报
> `blank name was accepted` / `deleted a department that still has children`。
>
> **二、本轮覆盖到、未发现缺陷的部分**：节点插件列表与项目插件聚合；插件动作白名单
> （非法动作 400、`list` 可不带 plugin、其余动作缺 plugin 400、`install` 缺 artifact_id 400）；
> **插件快照回写链路**——回传 `{"plugins":[…]}` 后 `GET /agents/:id/plugins` 能读到 2 个插件，
> 含被禁用（`enabled=false`）的那个，任务聚合成 success；未归入项目的节点不能下发（400）。
> 部门/业务层级 CRUD 与空名校验、项目档案读写、非超管建部门 403；审计分页归一
> （`page_size=500` 回显 200）、非法分页回落 1/20、非法 user_id 400、浏览事件落库并可被
> 关键字命中（口径为 用户/路径/详情，与控制台提示一致）、普通用户读审计 403。
>
> **三、部署与回归**：manage-service 以 `67a382e` 交叉编译，`/version` → `67a382e`，
> 6 个 Pod 全 Running、0 重启。回归 t1–t8 见下方合计；假 agent、测试部门、测试用户均已按 id 删除，
> 本轮运维任务已清理。

> **2026-12-09 15:50 新增能力（历史归档清理）**：命令执行记录与运维任务此前没有任何删除入口，
> 深测与日常使用产生的记录只能无限累积（43 环境实测已积到 **55 条 command_actions /
> 118 条 ops_tasks**，运维任务还连带 `ops_task_targets`）。本轮补上归档清理能力，
> 并把「在途记录不可删」作为硬约束。
>
> **一、接口（均需项目管理员或超级管理员）**
>
> ```
> POST /api/v1/projects/:project_id/command-actions/cleanup
> POST /api/v1/projects/:project_id/ops-tasks/cleanup
> body: { "before"?: <unix 秒>, "statuses"?: ["success", ...], "dry_run"?: bool }
> resp: { "matched": n, "deleted": n, "dry_run": bool, "statuses": [...] }
> ```
>
> | 约束 | 说明 |
> | --- | --- |
> | 只删终态 | 命令：`success/failed/timeout`；运维：`success/partial_success/failed/canceled`。`pending/running` 一律保留——那是在途状态，删掉会让 agent 的回传落空 |
> | 非终态直接拒 | `statuses` 里传 `pending`/`running` 返回 400，而不是静默忽略 |
> | dry_run 默认 true | 破坏性操作默认只统计：先看 `matched`，显式传 `dry_run: false` 才真删 |
> | before 可选 | 只清理该时间之前的记录，便于做「保留最近 N 天」的归档策略 |
> | 级联 | 运维任务在事务内先删 target 再删 task，按 500 条分批取 id，不留孤儿、不撑爆 IN |
> | 幂等 | 空命中返回 0，重复调用不报错 |
>
> 提交：`eee9402`（manage-service，含 3 个集成测试）、`5a52c18`（manage-frontend，
> 「命令助手 → 执行记录」与「运维任务」工具条各加「清理历史」，先 dry-run 出数再弹确认框）。
>
> **二、实测**
>
> 新增 `.deeptest/t7_cleanup.py`（**26 项**）——全部在**临时项目**里做，不触碰 43 既有历史：
> 建临时项目 → 造 3 条终态 + 1 条在途执行记录、1 条终态 + 1 条在途运维任务 →
> dry-run 只统计不删除（`matched=3 deleted=0`）→ `statuses:["pending"]` 400 →
> `before` 过滤命中 0 → 真删只删终态（`deleted=3`）→ 在途记录仍可查 →
> 二次清理命中 0 → 列表只剩在途 → 运维侧同套断言（含已删任务 404、在途任务 target 保留）→
> 非成员与普通成员清理均 403 → 清理完删自建命令再删临时项目（项目删除对自定义命令有 409 保护）。
> **26/26 通过**。
>
> 控制台实测（未点确认，只看 dry-run 计数）：执行记录「将永久删除 **50** 条终态记录」
> （总 55 条，5 条在途被排除），运维任务「将永久删除 **116** 条终态任务」（总 118 条，2 条在途）。
> 口径正确。
>
> 回归：t1 62 + t2 70 + t3 51 + t4 67 + t5 78 + t6 87 + t7 26 = **441 项全通过**；
> `go test ./internal/...` 全绿；前端 operations vitest 80/80、`typecheck:manage` 通过。
> `/version` → `eee9402`。
>
> **三、已在 43 执行清理（获使用方确认后）**：清理前 `command_actions` 63 条（终态 58）、
> `ops_tasks` 125 条（终态 120）。执行 `POST .../cleanup {"dry_run": false}` 后
> 删除 **58 条执行记录 + 120 条运维任务**，剩余 5 + 5 条全是 `pending` 在途记录（按设计保留）。
> 清理后再次 dry-run 命中 **0 / 0**；业务数据完好：1 项目（43集群）/ 22 主机 / 1 用户 admin /
> 自定义命令 0 条。
>
> **四、清理暴露并修掉的缺陷**：清理后盯着剩下的 5 条在途任务才发现——任务 #131（14:43 创建）
> 与 #136（14:51 创建）到 15:52 仍是 `pending`，而它们的 target 早就全是 `timeout`。
> 根因：`ReapLeased`（已下发但超时未回传）只返回影响行数、不返回任务 id，没有任何代码刷新
> 任务聚合状态；`ReapUnclaimed`（从未领取）此时也找不到 pending target。于是「已下发 →
> 租约超时」这条路径上的任务永久停在「等待执行」，而清理接口只删终态，这类任务既不动也删不掉。
>
> 修复 `fcd13c1`：dao 新增 `ListUnconvergedTasks`（target 已全终态、任务仍 pending/running），
> reap 抽出 `reapTargets` 把两类收割返回的任务 id 与兜底扫描结果合并去重后统一 `refreshTask`；
> 新增 `ReapNow` 绕过节流供测试使用。兜底扫描同时能自愈存量脏数据。
> 实测：新增 2 个集成测试（租约超时后必须收敛为 failed 且写 finished_at；target 已 timeout、
> 任务仍 pending 的存量形态被纠正），修复前分别报 `task stayed "pending" with all targets terminal`
> 与 `stuck task was not healed`，修复后通过。
> 部署后 40 秒内 5 条全部收敛为 failed（含卡了一小时的 #131/#136），随后被清理。

> **2026-12-09 15:00 深测（命令执行域 + 运维任务域）**：新增 `.deeptest/t6_command_ops.py`
> （**87 项断言**），用一次性注册令牌造两个假 agent（用完即删），把「模板 → 渲染 → 下发 →
> agent 租约 → 回传 → 记录查询」与「运维任务扇出 → 领取 → 回传 → 状态收敛 → 取消 / 重试」
> 整条链路走通，并覆盖权限边界与参数边界。**不打开宿主机执行权限**：假 agent 只做 HTTP
> 协议层交互（`GET /agents/:id/command-tasks`、`POST .../result`），不执行任何命令。
>
> **一、缺陷与修复（4 个）**
>
> | 提交 | 问题 | 改动 | 43 实测 |
> | --- | --- | --- | --- |
> | `8f4d1db`（manage-service） | **PATCH 命令不支持部分更新**：`type/domain/params` 省略会沿用原值，`title/content` 省略却直接 400「title is required / command content is required」——同一接口两套语义，「只改描述」「只改超时」根本做不了 | Update 里 title/content 为空时沿用库中原值再走统一校验；注释写明 detail 仍是整体替换（IDL 字段非 optional，请求层无法区分「没传」与「传了空串」，要支持需先把 IDL 改成 proto3 optional） | 新增 `TestUpdateAcceptsPartialPatch`：修复前 `partial update: biz_code:1001 http_code:400 title is required` **失败**，修复后通过；43 上 `PATCH {"timeout_sec":45}` → 200 且 title/content 不变 |
> | `f949e9d`（manage-service） | **运维任务 payload 不校验形状**：只校验 `json.Valid`，`"string"` / `123` / `true` / `[]` / `null` 都能建任务成功；而所有动作在 agent 侧都按对象取字段，必然解析失败——等于把注定失败的任务推到节点上 | 新增 `isJSONObject`，payload 必须是 JSON 对象（允许前后空白），否则 400 | 新增 `TestOpsTaskRejectsNonObjectPayload`（5 种非对象 + 3 种对象）：修复前 `payload "just-a-string" was accepted` **失败**，修复后通过 |
> | `4c0ce0e`（manage-frontend） | **运维列表动作列被操作链接顶掉**：表格用 `<template #action>` 渲染「详情/取消/重试」，而「动作」列 colKey 也是 `action`——TDesign 插槽按 colKey 匹配且优先于字段，结果动作列显示一堆链接、真实动作名一列都不显示，「操作」列（`action_op`，无对应插槽）恒空白。同时动作与摘要都是未翻译的机器值（`restart`、`restart to 2 agents`） | 插槽改名 `#action_op` 与操作列对齐；动作列改渲染 `actionLabel()`、摘要列改渲染 `summaryLabel()`（新增 `utils/ops-labels.ts`，8 种动作中文名）；详情抽屉同步本地化 | 列表由「动作列=详情|重试、操作列空白」变为动作「重启（restart）」「插件操作（plugin_action）」「配置回取（config_fetch）」、摘要「重启 → 2 台主机」、操作「详情 | 取消 / 重试」按状态出现；历史任务 #110~#137 同样生效。新增 9 项单测，operations vitest **80/80** |
>
> **二、本轮深测覆盖到、未发现缺陷的部分**（都实际跑过）：内置命令 11 条与命令类型；命令 CRUD
> 与重名 409、占位符必须已定义、参数名/list 选项/default 校验、timeout 上限与缺省回落到 120；
> 内置命令只读（改/删 403）；预览渲染 shell 单引号转义（`a b; rm -rf /` 被安全转义）；
> 多节点下发共享 batch、重复节点去重、空/不存在节点 400/404、跨项目 404；
> agent 租约幂等（二次拉取不重复下发）、exit_code≠0 自动转 failed、重复回传不覆盖终态、
> **他节点不能改写他人执行记录**、非法状态 400、超大输出截断并标记（262166 字节，末尾
> `...[output truncated]`）、执行超时 `timeout_sec=1 + 60s grace` 被收割为 timeout；
> 运维任务扇出/领取/回传/状态收敛（success / partial_success / failed）、取消幂等、失败目标重试生成新任务、
> 全成功任务不再可重试、按 action 过滤；权限：非成员建命令/下发/读记录/建运维任务全部拒绝、
> 用户令牌不能冒充 agent 领任务、成员可建命令但不能改他人命令、取消运维任务需项目管理员。
>
> | `51add27`（manage-frontend） | **后端 8 种运维动作里 2 种在控制台不可达**：新建任务下拉只列了 6 种，缺 `file_pull` 与 `plugin_action`，而控制台没有别的入口能创建这两类任务（插件管理页不建 ops 任务）——「从节点拉文件」「插件操作」只能绕到 API 才能下发 | 下拉补齐两个动作，载荷示例补上 `{"local_path":...}` 与 `{"plugin":..,"action":..}`（后者还依赖 `control_plane.allow_plugin_management`，页面既有提示已说明同类前置开关） | 43 环境下拉由 6 项变 **8 项**，载荷占位符含两者；operations vitest **80/80** |
>
> **三、部署与回归**：manage-service 以 `f949e9d` 交叉编译（`/version` → `f949e9d`）、
> 与前端镜像一并逐节点离线导入后滚动重启，6 个 Pod 全 Running、0 重启。
> 回归：t1 **62/62**、t2 **70/70**、t3 **51/51**、t4 **67/67**、t5 **78/78**、t6 **87/87**（共 **415 项**）。
> manage-service `go test ./internal/...` 全绿；前端 operations vitest **80/80**、`typecheck:manage` 通过。
>
> **四、已知边界**：`command_actions` 与 `ops_tasks` 都没有删除/归档接口，深测产生的执行记录
> 与运维任务会留在库里（命令模板、假 agent、测试用户均已按 id 删除，自定义命令残量为 0）。
> 实测库内现有 **55 条 command_actions / 118 条 ops_tasks**，全部是历轮深测残留
> （状态多为 failed / canceled / 等待执行），不影响业务；需要清理的话建议后续补一个按时间或
> 批次归档/清理的接口，而不是直接改库。

> **2026-12-09 13:40 深测（AI 助手域 + 监控指标域）**：新增 `.deeptest/t5_ai_metrics.py`
> （**78 项断言**），覆盖 agent 接入链路（一次性注册令牌 → 注册 → 心跳 → 指标/插件数据上报 →
> 鉴权边界）、监控指标查询域（原始样本 / 聚合 / 标签 / 元数据 / 越权 / 参数边界）、
> `/api/v1/ai/*` 与 `/api/v2/ai/*` 契约层。本轮实测出 3 个真缺陷（1 后端 + 2 前端展示层）
> 与 1 个测试自身构建缺陷，均已修复、部署验证并推送。
>
> **一、缺陷与修复**
>
> | 提交 | 问题 | 改动 | 43 实测 |
> | --- | --- | --- | --- |
> | `115a6f1`（manage-service） | **宽时间窗口指标查询丢最新数据**：采样点查询用 `ORDER BY ts ASC LIMIT` 截断，3d/7d 窗口内采样点数量超过 10000 条上限时只取到最旧的一段，图表右侧（最近时段）整段缺失 | DAO 改为 `ts DESC` 取 limit 条后反转回时间升序（对外时间序契约不变），ClickHouse 路径同步 | 新增集成测试造 12000 个采样点：修复前 `last bucket = 1796790120, want >= 1796791861` **失败**，修复后通过；`go test ./internal/...` 全绿 |
> | `cfdea9a`（manage-service） | `internal/app/instance/cluster_test.go` 残留未使用导入，该包 `go test` **构建失败**（上一轮 `404478e` 遗留） | 删除未使用的 `agentsvc` 导入 | 该包测试恢复通过 |
> | `bc0d8c2`（manage-frontend） | **聚合模式「最新值」表格恒为空**：仅选中具体节点时才调 `/agents/:id/metrics/latest`，默认「全部节点（项目聚合）」时直接把数据源置空 → 表格显示「暂无数据」，而上方的同名指标图表有数据 | 新增 `refreshLatest()`：聚合模式用各指标序列末点回填；抽出 `latestRowsFromSeries()` 并补单测；表格标题标注数据来源 | 聚合模式表格由空变 **8 行**，时间戳与「最近刷新」一致；切节点后仍显示该节点 13 项快照 |
> | `33e803c`（manage-frontend） | **累计计数器被当瞬时值**：`net_rx_bytes`/`net_tx_bytes`（及插件的 `rx_bytes`/`tx_bytes`）是自开机累计计数，页面按 `_bytes` 做 GB 换算后显示「当前 16214.28 GB」，还参与最大/最小/平均与 KPI 卡 | 新增 `metric-format` 计数器工具：速率 = 相邻采样差分 / 真实时间间隔（空桶按实际间隔）、回绕按 0；**关键口径：先按节点差分成速率再跨节点平均**——三节点累计基线实测 17.4TB / 2.15TB / 24.1TB 相差十倍，若先跨节点平均累计值再差分，「每桶参与聚合的节点集合变化」会被放大成假尖峰 | 聚合模式 `net_rx_bytes` 由「16214.28 GB」变为「当前 11.41 MB/s 最大 27.32 MB/s 最小 354.13 KB/s 平均 10.78 MB/s」，单位 `B/s`，曲线与 KPI 卡同步；单节点模式为「当前 27.03 MB/s」。**反例留档**：第一版先平均后差分，实测出现 `446.36 GB/s` 假尖峰，据此改为按节点差分。新增 22 项前端单测（跨节点量级差异、回绕、缺桶、乱序、字符串时间戳等） |
> | `718ec76`（manage-frontend） | 查询范围只按所选区间展示，服务端受采样点上限约束时实际覆盖明显更短，用户无从得知 | 筛选条新增「实际覆盖 起 ~ 止」（序列首末点，末桶追加一个桶宽） | 1h 显示「12:43 ~ 13:40」、6h 显示「12:42 ~ 13:40」；选 3d 时如实显示「12:30 ~ 13:42」——指标刚开启时不再掩盖数据缺口 |
> | `f9431f5`（manage-frontend） | 上一行的覆盖终点用「末桶起点 + 桶宽」，7d 桶宽 42 分钟（`step = range/240`），末桶 13:48 加完变成 14:30——显示到**未来时间** | 记录本次查询结束时间 `queryEnd`，终点取 `min(末桶起点 + 桶宽, queryEnd)` | 7d 由「12:24 ~ 14:30」变为「12:24 ~ 13:56」与「最近刷新」一致；1h/6h/24h/3d 同样正确 |
>
> **二、agent 指标采集开启（部署配置变更）**：`k8s/agent-config.template.yaml` 的
> `control_plane.enable_metrics` 由 `false` 改为 `true`（`metrics_interval_sec: 60`）。
> DaemonSet 是 `hostPID + hostNetwork + privileged`，内置采集器读 `/proc/stat`、`/proc/meminfo`、
> `/proc/net/dev`，拿到的是**宿主机真实指标**；关闭时整机监控页恒为空（页面会提示
> 「节点需开启 control_plane.enable_metrics」），该域无法深测。`enable_inventory` 等其余开关保持关闭。
>
> **三、部署与回归**：manage-service 以 `cfdea9a` 交叉编译（`-X ...version.Version=cfdea9a`），
> 与前端镜像一并逐节点离线导入后滚动重启；`/version` → `cfdea9a`，6 个 Pod 全 Running、0 重启。
> 回归：t1 **62/62**、t2 **70/70**、t3 **51/51**、t4 **67/67**、t5 **78/78**（共 328 项）。
> 前端 operations vitest **71/71**、`typecheck:manage` 通过；manage-service `go test ./internal/...` 全绿。
> 业务基线经 API 核对完好：1 项目（43集群）/ 22 主机 / 1 用户 / 13 类指标持续上报；
> 每轮临时节点与用户已按 id 删除（`GET /agents/73`、`/users/81` 均 404）。
>
> **注**：`/api/v1/metrics` 只保留窗口内最新 limit 条（上限 10000），因此 3d/7d 的实际覆盖
> 取决于采样密度——单节点 60s 间隔时约 7 天，项目聚合 3 节点时约 2.3 天。页面已用「实际覆盖」明示。

> **2026-12-09 13:05 深测第 6 轮（仓库域 + 并发写缺陷）**：
>
> **一、先给上一轮遗留的 9 项失败定性**：在改动前基线 `3ef7a61` 的 worktree 上复跑
> `vitest.repository.config.mts`，失败集合与 HEAD **完全一致**（3 文件 / 9 项 / 129 通过）
> → 属**上游既有失败**，与本轮 AI 页改动无交集。顺手把其中 4 个真问题修掉：
>
> | 提交 | 问题 | 改动 | 验证 |
> | --- | --- | --- | --- |
> | `d654b05` | **测试环境没有可用 localStorage**：Node 22+ 内置 Web Storage 全局在未指定 `--localstorage-file` 时取值为 `undefined`，覆盖了 jsdom 的 `window.localStorage` → repository 域 8 项用例在 `beforeEach` 的 `localStorage.clear()` 就崩（队列用例从未真正执行过） | 新增 `scripts/vitest.setup.storage.ts`：setup 阶段把 jsdom 自己的 Storage 实例挂回全局对象，jsdom 缺失时退化为内存实现 | repository vitest **138 → 139 项全绿**（operations 42/42） |
> | `d654b05` | **上传队列在浏览器存储不可用时整体崩掉**：`RepositoryUpload.vue` 直接调 `window.localStorage.setItem/getItem` 且无任何保护（禁用 cookie / 无痕窗口 / 沙箱 iframe 抛错时，中断整个上传流程） | 抽出 `readUploadStorage` / `writeUploadStorage`，存储不可用时只放弃本地持久化、不影响上传 | 新增回归用例：存储不可用时上传仍走完。旧代码上如实报 `storage blocked`，修复后通过 |
> | `d654b05` | **组件文件名大小写与引用不一致**：磁盘上是 `RepositoryaiAnalysisPanel.vue`，而 `detail.vue` 按 `RepositoryAIAnalysisPanel.vue` import —— macOS 大小写不敏感所以没暴露。真实影响是 **`typecheck:repository` 失败**（TS1261「文件名仅大小写不同」把同一文件当成两个），构成 Linux 上的潜伏路径风险 | 重命名为 `RepositoryAIAnalysisPanel.vue`（与引用方口径一致） | 容器内 ext4 实测：旧名时大写路径 MISSING、新名 EXISTS；`typecheck:repository` 由 FAIL 转 **PASS**。**注意**：对照实验证明旧名在 Linux 上 `npm run build` 仍成功、产物字节相同（该组件只被 `typeof` 类型引用，运行时被 tree-shake），故未造成构建失败，仅消除类型检查失败与路径隐患 |
> | `d654b05` | 契约用例仍断言上游 `863c4fb` 已废弃的文案「由 旧系统 重试」 | 更新为「由服务端重试」（该按钮实际走管控面 API，与用例意图一致） | — |
>
> **二、复跑回归时撞出 ai-service 的并发写真实缺陷**（此前一直存在，只是被前面的失败项掩盖）：
>
> | 提交 | 问题 | 改动 | 43 实测 |
> | --- | --- | --- | --- |
> | `0c7aa5c` | **同会话并发两轮必有一轮失败**：`persist user message: database is locked (5) (SQLITE_BUSY)`。根因是 WAL 下事务「先 SELECT MAX(seq) 再 INSERT」—— deferred 事务先拿读快照再升级写锁，别处一旦已提交，升级即 `SQLITE_BUSY_SNAPSHOT`，而 **busy_timeout 对该错误无效**（不能靠等待解决），表现为瞬时失败 | sqlite DSN 补 `_txlock=immediate`（写锁在事务开头排队获取）；在途轮注销改为按轮实例比对，同会话并发两轮不再互相摘掉登记（否则 steer/cancel 对在途轮失灵） | 修复前探针稳定复现（40 次并发追加 **7 次**冲突）；修复后线上两轮并发均 200 且都有正文 |
> | `ea66390` | 同一缺陷类在管控面（manage-service，DAO 里大量「读后写」事务：用户/资产/任务/运维） | 同样补 `_txlock=immediate` | `/version` → `ea66390`，`/ready` 200 |
>
> **三、本轮部署（三个组件重建 → 逐节点离线导入 → 滚动重启 → 线上回归）**：
>
> | 组件 | 提交 | 容器内产物 SHA-256（== 本地构建） | 其他 |
> | --- | --- | --- | --- |
> | manage-service | `ea66390` | `/app/server` `fcb52bdb517aa287…` | `/version` → `ea66390`，build_time `2026-12-09T04:47:50Z` |
> | ai-service | `0c7aa5c` | `/usr/local/bin/ai-service` `20aaf82e587a8af5…` | 并发两轮均 200 有正文 |
> | manage-frontend | `d654b05` | `index.html` `2988569feccd429e…` | 新包 `assets/index-2fff19b3.js`，欢迎区 4 条推荐问题正常渲染 |
>
> 回归：t1 **62/62**、t2 **70/70**、t3 **51/51**、t4 **67/67**、t5 phase1 **24/24**、t5 phase2 **39/39**
> （共 **313 项全通过**；修复前 phase2 为 38/39，失败项正是「同会话并发两轮均成功」）。
> t4（用户与权限域 + 主机资产与清单域）在本轮修复部署后补跑，67/67 通过，临时用户/临时项目
> 全部删除、基线未污染（1 项目 / 1 用户 / 0 仓库；22 个 agent 全部在线，三个上线节点为 0.1.2）。
> manage-frontend 质量门禁：repository vitest 139/139、operations vitest 71/71（含并发会话新增用例）、
> `typecheck:manage` 通过、`typecheck:repository` 通过、eslint 通过；
> 注释/行宽/复杂度门禁的违规数回到上游基线（13 项，与 `3ef7a61` 逐项一致，本轮增量为 0）。
> ai-service 19 个包单测全通过。
>
> **2026-12-09 12:05 深测第 5 轮（ai-service v2 域）**：新增 `.deeptest/t5_ai_v2_phase1.py` + `t5_ai_v2_phase2.py`（共 **63 项断言**，
> 覆盖能力/健康域、会话域、对话域（流式 + 非流式）、多轮连续性、工具域与工具失败分类、
> 鉴权、边界输入（超长 / emoji / 非法模型）、并发与分页），并实测 `diaglite` / `diagagent`
> 两个二进制的可运行性（此前从未被运行过）。实测出 3 个真缺陷，均已修复、部署验证并推送
> `ai-service`（`ca93b94`）：
>
> | 提交 | 问题 | 改动 | 43 环境实测 |
> | --- | --- | --- | --- |
> | `ca93b94` | **集群内出站被 netguard 拦掉**：guardx 默认拦截后缀含 `.local`，而 K8s 服务名恒为 `*.svc.cluster.local` → 拨号层名字层直接拒，**ocm_* 管理面工具在 43 上全部不可用** | 放行名单改为主机名匹配并**在拨号层生效**；bootstrap 把配置里的集成端点（管控面/诊断端点/消息旁路/LLM 网关）登记进名单 | 修复前 `tool_result` 报「出站主机名 manage-service.manage.svc.cluster.local 命中拦截名单（后缀 .local）」；修复后工具返回真实部门/主机数据，AI 回答含 10.60.226.43/44/45 |
> | `ca93b94` | **空闲取消一次即把会话永久毒化**：取消标记是会话行上的持久字段，只有在途轮会消费并清除它；空闲期取消后标记残留 → 之后每轮开头即判为已取消（无任何回复） | `Cancel` 先查活跃轮：无在途轮时清掉残留标记并返回 `cancel_requested=false`；轮次开始前再清一次（双保险） | 修复前第 2/3/4 轮全部 `finish_reason=cancel`；修复后同会话下一轮正常作答 |
> | `ca93b94` | `GET /sessions/summary` 缺 `session_id` 返回 404，应为 400（同族接口一律 400） | 补缺参校验 | 400 `MISSING_SESSION_ID` |
>
> 另补 `AGENT_SUGGESTED_QUESTIONS` 环境变量（43 此前未配，`/suggested-questions` 返回
> `questions: null`，控制台首屏无推荐问题），现返回 4 条。
>
> 回归：t5 **63/63**（phase1 24/24、phase2 39/39）、t1 62/62、t2 70/70、t3 51/51、t4 67/67。
>
> `diaglite` / `diagagent`：两个二进制在 Pod 内均能正常启动（diaglite 完成语料索引并监听
> `:8787`，diagagent 监听 `:8788`）。43 上未安装插件（三节点 plugin 列表均为空），
> 故 agent 侧插件 cron 收编 `timex/cron` 这条路径在本环境无法触发（未验证）。
>
> **2026-12-09 11:36 全量重建部署（四个组件全部跟到上游最新）**：
> 先把五个仓同步到远端最新（`git fetch` + 快进），再从**已提交的 SHA** 重建全部四个组件镜像，
> 逐节点离线导入后滚动重启。构建上下文放在 `/tmp` 隔离目录，**不写共享部署仓的产物路径**，
> 避免与并发会话的构建互相覆盖；manage-service 从 `git worktree` 的 detached HEAD 构建，
> 完全不碰他人工作区。
>
> | 组件 | 提交 | 本轮变化 | 容器内产物 SHA-256（== 本地构建） |
> | --- | --- | --- | --- |
> | manage-service | `117d2b5` | 上游新增 3 提交（集群重名 409 / IP 格式校验 / 删节点级联清理） | `/app/server` `06b70e3e2911a895…` |
> | ai-service | `4ffbe2b` | 领先 17 提交：接入 oagentkit `guardx`/`toolfail`/`textx`、context budget、steer/deadline/drain | `/usr/local/bin/ai-service` `c9d38d7189682d81…` |
> | manage-frontend | `3ef7a61` | 无新提交，镜像与线上**字节一致**（`index.html` 哈希相同） | `index.html` `057c8cae922d8fb7…` |
> | manage-agent | `395931e` | 领先 2 提交：插件 cron 收编 `timex/cron`，robfig/cron 退役 | `/usr/local/bin/manage-agent` `97a39ff0918bdc4f…`（三节点一致，cgo 静态） |
>
> manage-service 重新注入版本三元组（`Version` / `BuildCommit` / `BuildTime`），
> `GET :30897/version` 现返回 `{version: 117d2b5, git_commit: 117d2b5acf06…, build_time: 2026-12-09T03:34:07Z}`——
> 修掉了并发构建带来的 `build_time=unknown` 漂移（`oekit/core/version` 未注入时默认 `dev`/`unknown`）。
>
> 回归：t1 62/62、t2 70/70、t3 51/51（183 项全通过）；六 Pod 全 Running、`/ready` 200、
> 四组件「容器内哈希 == 本地构建哈希」逐一核对通过。
> 另清理并发会话遗留的 21 个 `k8s-*` 项目（删前已双份备份数据库），
> 现库内只剩 43 基线：**1 项目 / 3 主机（全在线）/ 1 环境**。
>
> **manage-agent 是这轮真正升级的组件**：上一版 agent 镜像从未重建，线上跑的还是旧 `ac6390c`；
> 本轮重建后代码到 `395931e`。agent 必须 **cgo** 构建（依赖 `mattn/go-sqlite3`，
> `CGO_ENABLED=0` 会把 sqlite3 驱动编成 stub，真用到时直接报错），
> 且 `go.mod` 要求 go1.26 而构建器镜像是 go1.25 → 容器内 `GOTOOLCHAIN=auto` 自动拉 1.26 工具链。
> 版本串由 `github.com/tuxbuddy/manage-agent/internal/version` 提供（**不是** `oekit/core/version`），
> 注入 `Version=0.1.2` / `Commit=<full sha>` / `BuildDate=<UTC>` 后，
> agent 日志与控制台「Agent 版本」列均显示 `0.1.2 (commit: 395931e…, built: 2026-12-09T03:45:55Z)`。
>
> **2026-12-09 11:30 深测第 4 轮（用户与权限域 + 资产与清单域）**：
> 新增 `.deeptest/t4_users_assets.py`（67 项），覆盖此前从未深测的两块：
> 普通用户越权矩阵（用户/审计/菜单/路径授权/项目成员可见性/主机 CSV 导出），
> 以及主机资产与清单域（集群 CRUD、主机批量导入导出、inventory/插件/IP 映射/指标）。
> 实测出 3 个真缺陷，均已修复、部署验证并推送 `manage-service`：
>
> | 提交 | 问题 | 改动 | 43 环境实测 |
> | --- | --- | --- | --- |
> | `404478e` | 集群重名撞唯一索引 → 500「create cluster failed」 | dao `NameTaken` + 创建/改名预检 → 409 | 重名 409、改名撞名 409、跨项目同名允许 |
> | `e9961d5` | IP 映射不校验 IP 格式，`999.9.9.9` 直接落库 | 复用 agent 包的 `ValidateIP` → 400 | 非法 IP 400、合法 IP 正常 |
> | `117d2b5` | 删节点不清理 IP 映射/资产清单；`user_permissions` 存 5 条幽灵授权 | 删节点事务级联清理 + AutoMigrate 幂等清孤儿 | 孤儿 user_permissions 5→0、ip_mappings 1→0 |
>
> 回归：t1 62/62、t2 70/70、t3 51/51、t4 67/67；
> 数据基线未受影响（22 项目 / 22 主机 / 1 用户 / 22 集群，无测试残留）。
> 本轮只改了 manage-service 镜像（`/app/server` sha256 `fdbd597f2ade86b1…`，
> 容器内 == 本地），未重建 frontend / ai-service，也未动 manage-agent（避免节点重新注册）。


> **2026-12-08 19:54 版本可溯源重建**：线上此前是 `dev` 构建（`version=dev`、无 commit）。
> 以 `ea069b4`（= origin/main）交叉编译并注入
> `-X github.com/oekit/core/version.Version=ea069b4`、`BuildCommit=<full sha>`、`BuildTime=<UTC>`，
> 重建 `manage-service:k3s43` 并滚动重启。`GET :30897/version` 现返回
> `{version: ea069b4, git_commit: ea069b4c1ac6..., build_time: 2026-12-08T11:53:35Z}`。

> **2026-12-08 16:20 深测修复批次**（已构建镜像、逐节点导入并重启 frontend / ai-service）：
> - `manage-frontend` → `65b4e6b`：物料删除补二次确认（原先误点即永久删除）；
>   主机列表/按 IP 跳转保留 `project_id`（此前详情页项目作用域回落到默认项目）；
>   仓库详情「仓库配置」对已发布仓库挂载即加载；创建仓库前端校验镜像路径以 `/` 开头；AI 对话请求携带当前 `project_id`。
> - `ai-service` → `6240140`：跳过历史里的空 assistant 消息（严格上游会 400，导致同一会话第二轮起无法继续）；
>   新增 `ocm_list_projects` / `ocm_list_instances` 只读工具。
> - **nginx Host 头**：`proxy_set_header Host` 由 `$host` 改为 `$http_host`（NodePort 访问会丢端口，
>   导致 node-config 生成的 `baseurl` 为 `http://IP/repo/...` 而不可用）。两处副本均已修改：
>   `k8s/base/manage-console.nginx.conf`、`frontend-context/nginx/manage-console.conf`。

> **2026-12-08 15:30 升级批次**：`manage` 重置到 `bd6d2d6`（本地旧历史弃用，该仓无本地改动）；
> `manage-service` → `eb56c3d`；`ai-service` → `73f2077`；`manage-frontend` → `6cc9796`
> （在 v0.2.0 上 rebase 了 SSE 补丁，已推送到 origin/main）；
> `manage-agent` 无变化。
>
> 上游这次的两个要点：
> 1. **chart 0.3.0 自带 ai-service 反代**（`k8s/manage/files/manage-console.conf`、`nginx/manage-console.conf`），
>    但仍只代理 `/ai/` 与 `/api/v1/ai/`，**没有** `/api/v2/ai/` —— 新前端同源直连 `/api/v2/ai/*`
>    会落到 `location /api/` 打给 manage-service（无此路由）而 404。43 版 nginx 先本地补上
>    `/api/v2/ai/` 段，并把过时的 `/api/v1/ocai/` 改为上游口径的 `/api/v1/ai/`；该补丁已于
>    15:45 提交并推送到 `tuxbuddy/deploy` 的 `origin/main`（`fe8257f`），之后升级按新基线拉取
>    即自带这段，不必再在 43 覆写。
> 2. 前端 `fix: drop stale prepare script` 修掉了 `npm ci` 报 `is-ci: command not found`
>    （husky prepare 钩子），本机构建不再需要绕过。

> **2026-12-08 上游历史重写**：`manage-service` / `manage-frontend` / `manage-agent` /
> `ai-service` 四个仓的远端 main 都被改写过（提交信息相同但 hash 全变，主要是敏感字符串
> 清洗与 AI 域改名）。因此本地旧历史无法快进合并，本套件的做法是：
> **以重写后的 `origin/main` 为新基线，重放本地补丁并提交推送**。
> 旧历史在本地保留为分支 `k3s43-pre-rewrite-20261208`（仅本地，未推送）。
>
> 本次推送（均为 origin/main 快进）：
>
> | 仓库 | 新 main | 说明 |
> | --- | --- | --- |
> | manage-service | `1a830a9` | status_count 语义修正 + 注册上报内核/设备类型 |
> | manage-agent | `ac6390c` | 采集并上报 os_kernel / server_sub_type |
> | manage-frontend | `65d3d81` | 设备类型中文展示 |
>
> `patches/` 下的 5 个补丁文件保留作为变更记录，但**已全部进入 origin/main**，
> 后续不需要再 `git apply`。

**当前状态（2026-12-09 13:05，仓库域 + 并发写缺陷修复后重建部署）**：

| 组件 | 版本 | 镜像 | 形态 |
| --- | --- | --- | --- |
| manage（部署仓） | `fe8257f`（chart 0.3.0 + `/api/v2/ai` 反代） | — | — |
| manage-service | `ea66390`（含 Version/BuildCommit/BuildTime 注入；集群重名 409 / IP 映射校验 / 删节点级联清理；+ sqlite `_txlock=immediate` 修并发写 SQLITE_BUSY） | `docker.io/tuxbuddy/manage-service:k3s43` | Deployment（NodePort 30897） |
| manage-frontend | `d654b05`（v0.2.0：主机作用域/仓库配置/物料确认/权限数组/指标浮层 + 仓库 AI 分析 180s；+ 欢迎区推荐问题修复 / 测试环境 localStorage 修复 / 上传队列存储加固 / 面板文件名大小写修正） | `docker.io/tuxbuddy/manage-frontend:k3s43` | Deployment（NodePort 30896） |
| ai-service | `0c7aa5c`（oagentkit guardx/toolfail/textx 接入、context budget、steer/deadline/drain；+ 43 三缺陷修复：集群内出站放行 / 取消不毒化会话 / summary 缺参 400；+ 并发写 SQLITE_BUSY 与并发轮注销修复） | `docker.io/tuxbuddy/ai-service:k3s43` | Deployment（ClusterIP 18000，nginx `/ai/` 反代） |
| manage-agent | `395931e`（插件 cron 收编 `timex/cron`；版本串 `0.1.2`，cgo 静态构建） | `docker.io/tuxbuddy/manage-agent:k3s43` | DaemonSet（每节点 1 个） |

## 版本标签 `deploy-2026-12-08`

以 **2026-12-08 20:1x（UTC 12:1x）** 的线上状态打标签，三组件均从对应仓库的 `origin/main` 干净工作区重建，
并用「容器内文件哈希 == 本地构建产物哈希」逐组件核验（镜像 tag 固定且 `imagePullPolicy: Never`，
docker 本地 `.Id` 是 manifest list 摘要，与 containerd 记录的 config digest 不同属正常现象）。

| 组件 | 提交 | 二进制/产物 SHA-256（pod == local） | 其他 |
| --- | --- | --- | --- |
| manage-service | `c73b28bd9ae2c213bca2c0b51cc600d116aa33a1` | `/app/server` `0e9a20f8beeaac18…` | `/version` → `c73b28b`，build_time `2026-12-08T12:08:41Z` |
| manage-frontend | `3ef7a614168f73763fac16f2e032b2a04cb9441a` | `index.html` `057c8cae922d8fb7…` | SPA 资源 `index-9046781c.js`（由 `3ef7a61` 构建，与线上一致） |
| ai-service | `62401402047ed3f9f3f12c2114649dc4146c2dbc` | `/usr/local/bin/ai-service` `b18a23bcd7b6b29c…` | ClusterIP 18000 |
| manage-agent | `ac6390c606e66382b2606da49524dd2ffe2bd3e4`（版本串 `0.1.1`） | — | DaemonSet，镜像未重建 |

重建与部署命令见「重新构建与部署」；三组件一起 `rollout restart`，Pod 全部 Running，`/ready` 200，
核心 API 回归 62/62 通过。
### 2026-12-08 21:00 清库重建（43 基线）

按需求清空控制面数据库并只重建 43 基线。旧库未被删除，保留在两处：

- 本地：`.deeptest/backup/app.db.20261208-205637`（含 `-wal`/`-shm`，`PRAGMA integrity_check` = ok）
- 集群：PVC `manage-data` 的 `/data/_backup_20261208-205840/app.db`

清空前：22 个项目（21 个 `k8s-*` + 43集群）、22 台节点、2405 条审计、0 个仓库。
清空方式：`scale deploy/manage-service --replicas=0` → 用一个挂 PVC 的临时 Pod 把 `app.db*` 移入备份目录 → 恢复副本。
`/data/artifacts`、`/data/publish` 保留未动。

重建结果（新库自增 ID 从 1 开始）：

| 对象 | 值 |
| --- | --- |
| 部门 | `43集群`（en_name `k3s43`），id=1 |
| 环境 | `k3s43`，id=1，agent_count=3 |
| 主机 | 10.60.226.43 / .44 / .45，UUID 与清库前一致（machine-id 不变），已批量映射 |
| 内置命令 | 启动时自动补齐 11 条（project_id=0） |
| admin | 由 `ADMIN_INITIAL_PASSWORD` 重新播种，口令不变 |

节点自动回归依赖 agent 的 401 重注册逻辑（`internal/httpreport/runner.go` 的 `ensureRegistered`）：
旧 agent_token 失效后一个心跳周期内自动用共享注册令牌重新注册，无需重灌 agent 数据。
其余 19 台其它集群的 agent 也会自动重注册但保持未归属（`project_id=null`），按本次要求不恢复其项目。

验收：`/projects/1/overview` → `machine_count=3 / online_count=3 / cluster_count=1`；控制台仪表盘与主机列表各 3 行在线。
集群里 4 个工作负载全部就绪，控制面已登记 3 个受管节点
（`ubuntu-2404-k3s-master01/worker01/worker02`，上报真实节点 IP/MAC 与 Ubuntu 24.04 系统版本）。

上游仍在活跃推送，判断是否最新要用 `git ls-remote` 直接比远端 HEAD
（浅克隆 + SSH 超时会让 `git fetch` 静默漏更新）。

## 为什么需要这一套定制

43 集群（kubectl 上下文 `k3s43`，三台 aarch64 节点 10.60.226.43/44/45）的硬约束：

1. **节点拉不到任何镜像**：docker.io / ghcr.io 都不可达，也没有镜像仓库
   （连 `alpine:3.20` 拉取都 ImagePullBackOff）。
   → 镜像只能本机构建后 **逐节点离线灌入 containerd**。
2. **办公网到集群只有「节点 IP + NodePort」可达**：ingress-nginx 的 ClusterIP
   （10.43.141.192）不可达，`*.k3s.local` 在办公网也不解析。
   → 不用 Ingress，改 NodePort。
3. **Pod 内无 DNS 出网**：镜像、apt/apk 源都不能在集群里现取。

## 本目录内容

| 文件 | 说明 |
| --- | --- |
| `Dockerfile.service` | manage-service **运行时**镜像（上游是 golang 多阶段构建，见下方「为什么不用上游构建」） |
| `Dockerfile.frontend` | manage-frontend 构建（基础镜像 `nginx:alpine`，含 Asia/Shanghai 时区） |
| `Dockerfile.ai-service` | ai-service 运行镜像（三个二进制：server / diaglite / diagagent） |
| `Dockerfile.agent` | manage-agent 运行镜像（alpine + 静态二进制） |
| `frontend-context/` | 前端构建上下文（`dist/` + 43 版 `manage-console.conf`） |
| `service-dist/` | 后端构建上下文（`server` 二进制 + `configs/`） |
| `ai-dist/` | ai-service 构建上下文（三个 arm64 二进制） |
| `agent-dist/` | manage-agent 构建上下文（arm64 静态二进制） |
| `k8s/base/` | 43 适配清单：镜像名换成本地 tag、Service 改 NodePort、去掉 catch-all Ingress、43 版 nginx 配置、agent DaemonSet |
| `k8s/secret.yaml` | 本机 openssl 生成的密钥（JWT / admin 口令 / agent 注册令牌），**勿外传**（已被 .gitignore 排除） |
| `k8s/agent-config.template.yaml` | agent 配置模板（`__AGENT_REGISTER_TOKEN__` 由 deploy.sh 渲染进 Secret） |
| `import-images.sh` | 逐节点离线导图（docker save → kubectl cp → k3s ctr images import） |
| `deploy.sh` | `apply` / `restart` / `status` / `logs` |

## 部署形态

- 命名空间：`manage`
- 控制面：`manage-service`（NodePort **30897**），SQLite 落在 PVC `manage-data`（20Gi，local-path）
- 控制台：`manage-frontend`（NodePort **30896**），nginx 反代 `/api`、`/repo`、`/ai/` 到后端
- AI 助手：`ai-service`（ClusterIP 18000），与控制面共用同一个 `AUTH_JWT_SECRET`
- 节点 agent：`manage-agent` DaemonSet，**每节点一个 Pod**，三节点全部 Running 并已注册
- 镜像：`docker.io/tuxbuddy/manage-{service,frontend,ai-service,agent}:k3s43`，
  `imagePullPolicy: Never`（离线镜像，绝不回源）
- 选 SQLite 而非 MySQL overlay：overlay 需要 mysql:8.4 镜像，43 拉不到（基线 SQLite 无外部依赖）

### manage-agent 的容器化适配

上游把 agent 设计成「宿主机级组件」（systemd 常驻、需要看到宿主机的网卡/进程/文件系统）。
43 没有可用 registry，镜像只能离线导入，因此用 privileged DaemonSet 承载：

| 手段 | 作用 |
| --- | --- |
| `hostNetwork: true` | agent 看到宿主机网卡，上报真实节点 IP/MAC |
| `hostPID: true` | 任务/运维能看宿主进程 |
| `unshare --uts` + `hostname $NODE_NAME` | 新建 UTS 命名空间把 hostname 设成**真实节点名**（否则上报的是 Pod 名）。busybox 自带 unshare/hostname，Alpine 基础镜像即可 |
| 挂载宿主 `/etc/os-release`、`/etc/machine-id` | 上报真实 OS（Ubuntu 24.04）与稳定 uuid |
| 挂载宿主 `/opt/manage-agent`、`/`→`/host` | 数据目录持久化；仓库配置落到宿主机 `/host/etc/...` |
| `control_plane.enabled: true` | 走 HTTP 控制面（`http://manage-service.manage.svc.cluster.local:18080`），不建 TCP 帧连接 |

高危开关**全部保持关闭**：`execute_commands`、`enable_ops`、`allow_upgrade`、`allow_restart`、
`allow_package_install`、`allow_plugin_management`、`enable_metrics`、`enable_inventory`。

## 访问

- 控制台：<http://10.60.226.43:30896/>
- 控制面 API：<http://10.60.226.43:30897/api/v1/...>
- 公开镜像源：<http://10.60.226.43:30897/repo/...>
- 登录账号 `admin`，初始口令见 `k8s/secret.yaml` 的 `ADMIN_INITIAL_PASSWORD`（首次登录后请改密）

## 为什么不用上游构建方式

| 上游做法 | 43 环境的问题 | 本套件做法 |
| --- | --- | --- |
| `FROM golang:1.27-alpine` 多阶段构建 | 本机 docker.io 拉 golang 基础镜像长时间停滞，构建卡死 | 本机直接交叉编译：`GOOS=linux GOARCH=arm64 CGO_ENABLED=0 go build`（sqlite 驱动是纯 Go 的 glebarez/sqlite，不需要 cgo） |
| agent 用 `CGO_ENABLED=1` + musl 编译（依赖 mattn/go-sqlite3） | 本机没有 linux/arm64 交叉 C 工具链 | 在 `golang:1.27-alpine` 容器里原生构建（容器本身就是 arm64），产出 `-extldflags -static` 静态二进制 |
| `GOPROXY` 默认 proxy.golang.org | 本机 proxy.golang.org 不通；`direct` 回源 github.com 也会卡住 | manage-service 用 `GOPROXY=https://mirrors.aliyun.com/goproxy,direct`；agent 用 `https://goproxy.cn,https://mirrors.cloud.tencent.com/go,direct` |
| 前端基础镜像 `opencloudos9-minimal` + `dnf install nginx` | arm64 可用性与 dnf 源可达性都未验证；其 `entrypoint.sh` 会 `cp` 覆盖 `k8s` 用 ConfigMap subPath 只读挂载的 `nginx.conf` | `nginx:alpine`（arm64 官方镜像）+ 镜像内置同一份 43 版 `manage-console.conf`；k8s 仍用 ConfigMap 覆盖 |
| 上游已改为 Helm chart（`k8s/manage`，chart-v0.2.0） | chart 的主 Service 固定 ClusterIP、没有 NodePort 开关；本机无 helm；既有 PVC/Service 无 helm 归属标签，helm install 会拒绝接管（删 PVC 会丢 SQLite 数据） | 继续用本套件适配清单，把 chart 的配置/模板变化同步进来 |
| `k8s/base/ingress.yaml`（无 host 的 catch-all） | 会抢占整集群默认入口，且 ingress-nginx ClusterIP 在办公网不可达 | 删除该文件，Service 改 NodePort |

## 重新构建与部署

```bash
cd ../manage-frontend
npm ci && npm run build                       # 出 dist/
rm -rf ../manage-deploy-k3s43/frontend-context/dist
cp -R dist ../manage-deploy-k3s43/frontend-context/dist
docker build --platform linux/arm64 \
  -f ../manage-deploy-k3s43/Dockerfile.frontend \
  -t docker.io/tuxbuddy/manage-frontend:k3s43 ../manage-deploy-k3s43/frontend-context

cd ../manage-service
GOOS=linux GOARCH=arm64 CGO_ENABLED=0 GOTOOLCHAIN=local \
GOPROXY=https://mirrors.aliyun.com/goproxy,direct GOSUMDB=sum.golang.google.cn \
  go build -ldflags "-s -w \
    -X github.com/oekit/core/version.Version=ec68092 \
    -X github.com/oekit/core/version.BuildCommit=ec68092b2304c993b78b7db4a823d247e45b0ad4" \
  -o ../manage-deploy-k3s43/service-dist/server ./cmd/server
cp -R configs/. ../manage-deploy-k3s43/service-dist/configs/
docker build --platform linux/arm64 \
  -f ../manage-deploy-k3s43/Dockerfile.service \
  -t docker.io/tuxbuddy/manage-service:k3s43 ../manage-deploy-k3s43/service-dist

# ai-service：三个二进制
cd ../ai-service
for b in server:ai-service diaglite:diaglite diagagent:diagagent; do
  GOOS=linux GOARCH=arm64 CGO_ENABLED=0 GOTOOLCHAIN=local \
  GOPROXY=https://mirrors.aliyun.com/goproxy,direct GOSUMDB=sum.golang.google.cn \
  go build -trimpath -o ../manage-deploy-k3s43/ai-dist/${b#*:} ./cmd/${b%%:*}; done
docker build --platform linux/arm64 \
  -f ../manage-deploy-k3s43/Dockerfile.ai-service \
  -t docker.io/tuxbuddy/ai-service:k3s43 ../manage-deploy-k3s43/ai-dist

# manage-agent：musl + cgo 静态二进制（容器即 arm64，无需交叉工具链）
cd ../manage-agent
docker volume create manage-go-mod-cache   # 复用模块缓存，避免每次重下依赖
docker run --rm --platform linux/arm64 -v "$PWD":/build -w /build \
  -v manage-go-mod-cache:/go/pkg/mod \
  -v ../manage-deploy-k3s43/agent-dist:/out \
  -e GOTOOLCHAIN=local -e CGO_ENABLED=1 \
  -e GOPROXY='https://goproxy.cn,https://mirrors.cloud.tencent.com/go,direct' \
  -e GOSUMDB=sum.golang.google.cn \
  docker.m.daocloud.io/library/golang:1.27-alpine \
  sh -c 'apk add --no-cache gcc musl-dev && go build -trimpath -tags osusergo,netgo \
    -ldflags "-s -w -extldflags -static -X github.com/tuxbuddy/manage-agent/internal/version.Version=0.1.0" \
    -o /out/manage-agent ./cmd/manage-agent'
docker build --platform linux/arm64 \
  -f ../manage-deploy-k3s43/Dockerfile.agent \
  -t docker.io/tuxbuddy/manage-agent:k3s43 ../manage-deploy-k3s43/agent-dist

bash ../manage-deploy-k3s43/import-images.sh   # 四个镜像灌到三个节点
bash ../manage-deploy-k3s43/deploy.sh apply    # 应用清单（ConfigMap 变更在这里生效）
bash ../manage-deploy-k3s43/deploy.sh restart  # ⚠ 必须：镜像 tag 固定 + pullPolicy Never，需显式重启
```

**镜像 tag 固定（`:k3s43`）时，重新导入镜像不会自动触发滚动更新**（Pod 模板没变），
必须显式 `deploy.sh restart`；ConfigMap / Secret 变更同样需要重启才会被进程读到。

## 踩坑记录（43 环境特有）

1. **containerd 会 GC 掉没被容器引用的镜像**：`alpine:3.20` 就这么消失过，导致导入 Pod 退回
   registry 拉取 → ImagePullBackOff（节点无出网）。`import-images.sh` 因此改为
   **强制 `imagePullPolicy: Never` + 候选基础镜像逐个快速回退**
   （`manage-service:k3s43` → `nginx:1.27-alpine` → `postgres:16-alpine` → `busybox:1.36` → `alpine:3.20`），
   缺失时立即 ErrImageNeverPull，而不是干等 registry 超时。
2. **浅克隆会漏提交**：`manage` 仓用 `--depth` 克隆时，`git fetch` 偶尔被 SSH 超时打断而
   没更新 `origin/main`。判断是否最新要用 `git ls-remote` 直接比远端 HEAD。
3. **导图包必须带镜像 ID**：早期按镜像名固定包名（`..._k3s43.tar.gz`），镜像重建后
   `[ -f "$tgz" ]` 命中上一轮的旧包 → 节点 tag 没更新、Pod 仍跑旧镜像，而且 `imageID`
   看不出差别（同一 Dockerfile 的 config digest 会变，容易被误判）。现在包名带镜像 ID
   （`..._<id12>.tar.gz`），镜像一变必然重新导出。
4. **验证导入是否真的生效**：比对节点 containerd 的 digest 与本机镜像 digest，
   而不是只看 Pod 的 `imageID`：
   ```bash
   kubectl --context k3s43 -n manage exec <导入Pod> -- \
     /usr/local/bin/k3s ctr images ls 2>/dev/null | grep manage-frontend | awk '{print $1, $3}'
   docker image inspect docker.io/tuxbuddy/manage-frontend:k3s43 --format '{{.Id}}'
   ```
   两边 digest 一致才算导到位；随后 `deploy.sh restart` 才会让 Pod 用上新镜像。
5. GitHub SSH 通道时通时不通（本次多次 `Connection to ... port 22: Operation timed out`），
   克隆/拉取要带重试；判断是否最新要用 `git ls-remote` 直接比远端 HEAD。
6. **agent 的 `tms/proto` 依赖曾经拉不到**：`github.com/tuxbuddy/manage-agent/plugins/protocol` 报
   `invalid version: unknown revision 10fa3415a2cc`。真实原因是 **goproxy.cn / 腾讯云 / 华为云
   代理都能取到该模块**（gitee 仓库本身也是公开可匿名 clone 的），当时是瞬时网络故障叠加代理回退策略不对。
   现在统一用 `GOPROXY=https://goproxy.cn,https://mirrors.cloud.tencent.com/go,direct`。
   万一代理仍失败：`git clone https://github.com/tuxbuddy/manage-agent.git` 后用 `replace` 指向本地路径。
7. **agent 需要 cgo（mattn/go-sqlite3），本机没有 arm64 交叉 C 工具链**：
   在 `golang:1.27-alpine` 容器里构建（容器本身就是 arm64），`-extldflags -static` 产出静态二进制，
   同一份产物可跑在 glibc（Ubuntu 24.04 节点）与 musl 上。
8. **容器里的 hostname 不是节点名**：agent 用 `os.Hostname()` 上报资产名，Pod 名会带 hash 后缀。
   解法是容器内 `unshare --uts` 新建 UTS 命名空间再 `hostname $NODE_NAME`（Downward API 取 `spec.nodeName`），
   busybox 自带这两个 applet，无需额外镜像依赖。
9. **agent 不能用 `CGO_ENABLED=0` 构建**：`mattn/go-sqlite3` 在无 cgo 时会编成 stub，
   `ongoing_tasks` 等 SQLite 能力在真用时才报错（构建期无任何提示，很容易漏过去）。
   43 环境没有 linux/arm64 交叉 C 工具链，仍须在 arm64 容器里 `CGO_ENABLED=1` + `-extldflags -static` 构建。
10. **agent 的版本串注入路径不是 `oekit/core/version`**：它来自
   `github.com/tuxbuddy/manage-agent/internal/version`（字段 `Version` / `Commit` / `BuildDate`），
   注错包路径时二进制照常构建、启动也照常，但日志与控制台永远显示 `dev (commit: unknown, built: unknown)`。
   2026-12-09 起三个服务统一到 **go 1.27**（`go.mod` 的 `go` 指令），构建器镜像也随之换成
   `golang:1.27-alpine`；镜像内加 `GOTOOLCHAIN=local` 就够，不再依赖自动拉工具链。

## 把节点关联进控制台（部门 / 环境 / 主机）

控制台的三层归属是：**部门（= project）→ 环境（= cluster）→ 主机（= agent）**。
注意控制台界面上叫「创建部门」，实际调的是 `POST /api/v1/projects`；
`/api/v1/departments` 是另一套「组织架构」树，与主机列表无关。

本环境已执行过的完整流程（可复现）：

```bash
# 令牌：admin 登录控制台拿 JWT
TOKEN=$(curl -sS -X POST http://10.60.226.43:30896/api/v1/auth/login \
  -H 'Content-Type: application/json' -d '{"username":"admin","password":"<口令>"}' \
  | python3 -c 'import sys,json;print(json.load(sys.stdin)["data"]["token"])')

# 1) 建部门（=project）→ 返回 project id
curl -sS -X POST http://10.60.226.43:30897/api/v1/projects \
  -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
  -d '{"name":"43集群","en_name":"k3s43","description":"k3s43 三节点集群"}'

# 2) 建环境（=cluster）→ 返回 cluster id
curl -sS -X POST http://10.60.226.43:30897/api/v1/projects/1/clusters \
  -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
  -d '{"name":"k3s43","description":"Ubuntu 24.04 aarch64 三节点"}'

# 3) 把 agent 关联进环境（用完整 agent_uuid，不能用截断的前缀）
curl -sS -X POST http://10.60.226.43:30897/api/v1/projects/1/cluster-instance-mappings \
  -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
  -d '{"cluster_id":1,"instance":{"agent_uuid":"<完整 uuid>"}}'
```

`agent_uuid` 取自 `GET /api/v1/agents` 的 `agent_uuid` 字段（32 位），
截断会报 `code:1004 agent not found`。

本环境结果：部门「43集群」(id=1)、环境 `k3s43`(id=1)，三台节点全部 online，
主机页显示 3 条、Agent 覆盖率 100%。

## 本地补丁（相对上游 main）

| 补丁 | 目标 | 说明 |
| --- | --- | --- |
| `patches/0001-overview-status-count.patch` | `manage-service` | 修 `/api/v1/projects/:id/overview` 的 `status_count` 语义，使控制台「在线/离线/初始化」正确显示 |
| `patches/0002-agent-hardware-fields.patch` | `manage-service` | 注册接口接收并落库 `os_kernel` / `server_sub_type`（IDL + 生成模型 + handler + service 三处落库） |
| `patches/0003-manage-agent-hardware.patch` | `manage-agent` | agent 采集宿主内核版本与设备类型（physical/virtual）并在注册时上报 |
| `patches/0004-manage-frontend-device-type-label.patch` | `manage-frontend` | 「设备类型」列显示中文（虚拟机/物理机/容器），映射统一收敛到 `@/manage/terms` |
| `patches/0005-manage-frontend-ai-delta-compat.patch` | `manage-frontend` | SSE 增量字段 `content/delta` 双兼容，修复助手回复不显示（提交 `6cc9796`，已推送） |

应用方式（在上游 clone 里）：

```bash
cd ../manage-service
git apply ../manage-deploy-k3s43/patches/0001-overview-status-count.patch
gofmt -w internal/app/instance/service.go
```

补丁只改后端，**不需要重建前端镜像**。版本号编成 `ec68092-p1`
（`/version` 可查），以便与纯上游的 `ec68092` 区分：

```bash
GOOS=linux GOARCH=arm64 CGO_ENABLED=0 GOTOOLCHAIN=local \
GOPROXY=https://mirrors.aliyun.com/goproxy,direct GOSUMDB=sum.golang.google.cn \
  go build -ldflags "-s -w \
    -X github.com/oekit/core/version.Version=ec68092-p1 \
    -X github.com/oekit/core/version.BuildCommit=ec68092b2304c993b78b7db4a823d247e45b0ad4+p1" \
  -o ../manage-deploy-k3s43/service-dist/server ./cmd/server
```

> 升级上游代码时注意：`git pull` 前先确认这个补丁是否已被上游修复，
> 若已修复就 `git checkout -- internal/app/instance/service.go` 丢弃本地改动。

### AI 助手接口前缀变更（新基线踩坑）

新基线把 AI 助手接口从 `/api/v2/ocai/*` 改名为 **`/api/v2/ai/*`**，而且前端是**同源直连**
（不再走 `/ai/` 前缀）。43 的 nginx 必须显式反代这个前缀，否则请求会落到
`location /api/` 打到 manage-service（那里没有该路由）→ 页面报 404、控制台 console 有
`请求失败（404）`：

```nginx
location /api/v2/ai/ {
    proxy_pass http://ai-service:18000;   # 注意不要带结尾斜杠，保持路径原样
    proxy_buffering off;                  # SSE 流式
    proxy_read_timeout 600s;
}
```

该段已加进 `k8s/base/manage-console.nginx.conf` 与镜像内置的
`frontend-context/nginx/manage-console.conf`（两份保持一致）。


## AI 助手已接入办公网 LLM 网关

| 项 | 值 |
| --- | --- |
| Base URL | `https://tokens.kylinos.cn/v1`（APISIX 3.12 网关） |
| 默认模型 | `cec-ds-flash`（网关侧路由到 DeepSeek-V4.1-Flash），控制台显示名 CEC DeepSeek Flash |
| 追加模型 | `cec-glm5.3`（经 `LLM_EXTRA_YAML` 注册，控制台显示名 CEC GLM-5.3） |
| 凭据 | `k8s/secret.yaml` 的 `LLM_API_KEY` / `LLM_EXTRA_YAML`（**不入库**，经 Secret 注入） |
| 管控面工具 | `MANAGER_BASE_URL=http://manage-service.manage.svc.cluster.local:18080`，`MANAGER_TOKEN` 留空 = 转发登录用户 JWT |

**踩坑一：域名解析只在办公网/集群内可用。**
`tokens.kylinos.cn` 在集群 Pod 内解析到 `10.44.100.108`，但在本机 macOS 上三个 DNS
（内网 10.10.40.254 / 8.8.8.8 / 223.5.5.5）全部返回 **NXDOMAIN**。
所以「本机 curl 测不通」不代表集群不通——务必在 Pod 里验证：

```bash
kubectl --context k3s43 -n manage exec deploy/ai-service -- \
  sh -c 'getent hosts tokens.kylinos.cn && wget -q -S -O /dev/null https://tokens.kylinos.cn/v1/models'
```

证书链合法（Pod 内不跳过校验即 200），**不需要** `insecure_skip_verify`。

**踩坑二：前端与 ai-service 的 SSE 字段不一致（已修）。**
ai-service 对 `text` / `thinking` 事件发 `{"delta": "..."}`，而控制台流式消费端只读
`jsonData.content`，症状是**助手气泡里只有「第 N 轮次」标题、正文和思考过程都不显示**，
但接口 200、事件流本身完全正常。补丁 `0005` 改为 `content ?? delta` 双字段兼容。

**验证过的链路**（均为真实调用）：

| 检查 | 结果 |
| --- | --- |
| `GET /api/v2/ai/models` | 200，返回 cec-ds-flash + cec-glm5.3 |
| `GET /api/v2/ai/health` | 200，`oc_manager.enabled=true` |
| 非流式 `/chat` | 200，内容正常，cec-ds-flash 约 0.6s |
| SSE 流式 `/chat` | `text` 增量 → `token_usage` → `done` 正常 |
| 工具调用 | 模型自动调 `ocm_describe_instance(ip=10.60.226.43)`，返回真实资产（主机名/内核/设备类型） |
| 控制台界面 | 发消息后正文与「已完成思考」均正常渲染，无 console 错误、无失败请求 |

### 仓库运维「AI 分析」接入（manage-service 侧）

仓库 AI 分析**不走 ai-service**，而是 manage-service 自己直接调 OpenAI 兼容接口
（`internal/app/ai`，请求 `{AI_BASE_URL}/v1/chat/completions`）。因此需要给
manage-service 单独注入 `AI_*` 环境变量，复用 ai-service 的同一个上游网关：

| 变量 | 值 | 说明 |
| --- | --- | --- |
| `AI_BASE_URL` | `https://tokens.kylinos.cn` | **不带 `/v1`**（代码会自己拼 `/v1/chat/completions`；写成 `.../v1` 会变成 `/v1/v1/...`） |
| `AI_API_KEY` | Secret `manage-secrets/LLM_API_KEY` | 与 ai-service 共用同一把密钥，不落明文 |
| `AI_MODEL` | `cec-ds-flash` | 网关路由到 DeepSeek-V4.1-Flash |
| `AI_TIMEOUT_SEC` | `60` | 单次分析后端超时 |

两点实测结论：

1. **前端必须放宽超时**：全局 axios 超时是 20s，而一次真实分析耗时 **28~32s**，
   UI 会直接报 `timeout of 20000ms exceeded`（后端其实成功了）。前端已对
   `/repositories/:id/ai-analysis` 单独设置 180s 超时。
2. **删除仓库要级联清理分析历史**：`repository_ai_analyses` 每行含问题+回答全文，
   早期仓库删除不会清它，会一直留孤儿数据；现在 `Service.Delete` 会级联删除。

未配置时接口返回 `503 AI is not configured (set AI_BASE_URL)`，控制台会提示
「控制面未配置仓库 AI 分析服务…；AI 智能助手走 ai-service，不受影响」。


## 已知边界

- **控制台「主机」页需要部门归属才会显示节点**：控制台主机页按「部门/项目」作用域取数
  （`HostList.vue` 里 `if (!projectId.value) return;`），全新安装时 `/api/v1/projects` 为空
  ⇒ 页面显示「暂无数据」，即使 agent 已注册成功。**已在本环境创建并关联**（见下节）。
- **控制台「在线/离线/初始化」恒为 0 —— 已修复**：上游后端 `Overview.StatusCount`
  填的是**准入状态**聚合（`{allowed, blocked}`），而前端 `HostList.vue` 与老版
  `list.vue` 都读 `status_count.online` / `.offline` / `.init`，key 对不上 ⇒ 恒渲染 0。
  已打本地补丁 `patches/0001-overview-status-count.patch`（版本号记作 `ec68092-p1`）：
  `status_count` 改为 `{init, online, offline}`，并新增 `init_count` 字段与老页面约定对齐
  （`init` = 已录入但未安装 agent，等价 `agent_missing_count`）。修复后控制台显示
  「初始化 0 / 在线 3 / 离线 0」。
- **物理机/虚拟机与内核版本 —— 已修复**：agent 0.1.1 起在注册时上报 `os_kernel` 与
  `server_sub_type`。探测方式：
  - 内核：读 `/proc/sys/kernel/osrelease`（容器内即**宿主内核**，等价 `uname -r`），兜底解析 `/proc/version`；
  - 设备类型：`/sys/hypervisor/type` → DMI `sys_vendor`/`product_name` 关键词（kvm/qemu/vmware/…）
    → `/proc/cpuinfo` 的 `hypervisor` 标志；都读不到时返回 `unknown`（宁可不填，不误判成物理机）。
  本环境三节点上报 `virtual` + `6.8.0-134-generic`，控制台显示「虚拟机 3 / 占比 100%」。
  控制台「设备类型」列已按中文展示（虚拟机/物理机/容器），映射统一在
  `src/manage/terms.ts` 的 `deviceTypeLabel()`，主机列表与主机详情共用，避免两处文案漂移。
  ⚠ 后端为接收这两个字段改了 `gen/` 生成代码（`RegisterAgentReq` 加两个仅用于 HTTP 绑定的字段）
  与 `idl/http/agent.proto`。若上游重新生成 pb，这里的字段需要重新补齐。
- **接口时间格式变化**：新基线把 `last_seen_at` / `created_at` 等字段从 Unix 秒改成
  RFC3339 字符串（带纳秒）。控制台 `formatTime` 兼容两种形态，页面正常；
  但自己写脚本读接口时要按字符串解析。
- **ai-service 未配置 LLM 上游**：`LLM_BASE_URL` / `LLM_API_KEY` / `LLM_MODEL` 为空，
  服务与页面可用，但对话接口返回「未配置」。要在 `k8s/base/ai-service.yaml` 的 ConfigMap 里补。
  manage-service 自身的 OCAI（`ocai.base_url` / `api_key`）同样为空。
- **agent 的仓库刷新命令在容器内执行**：仓库配置文件能正确落到宿主机（`/host/etc/yum.repos.d/...`），
  但 `dnf makecache` / `apt-get update` 跑在容器里，刷不了宿主机的包缓存（容器化固有限制）。
  仓库下发链路目前**只做过代码级核对**（路径白名单在 join root 之前校验），未在 43 上实际下发过仓库。
- **agent 配置文件热加载失效**：agent 启动时 DEBUG 级别报 `fsnotify.NewWatcher err: too many open files`。
  实测宿主 inotify 实例已达 **135 个**（`/proc/sys/fs/inotify/max_user_instances=128`，按 UID 计数，
  k3s/containerd/kubelet 等 root 进程占满），fsnotify 拿不到新实例 → 文件监听没起来。
  该报错非致命（注册与心跳正常），但**改 agent 配置后必须 `deploy.sh restart`**，不能等自动重载。
- **登录防爆破 / OCAI 限流已生效**：manage-service `ec68092` 实现了
  `auth.login_lockout_*`（5 次 / 10 分钟窗口 / 锁 15 分钟）与 `ocai.rate_qps`，
  配置已随 ConfigMap 下发。⚠ 连续输错 5 次会把 admin 锁 15 分钟。
- **仓库元数据未签名**：服务日志有 `REPOSITORY_SIGNING_KEY_FILE is not set` 告警，
  发布出来的仓库元数据**未签名**。要签名需挂载签名密钥文件并设 `REPOSITORY_SIGNING_KEY_FILE`。
- **overlays/mysql、overlays/clickhouse 在 43 不可用**（依赖 registry 镜像）。
- 节点重启或 k3s 重装后需重跑 `import-images.sh`（镜像只存在于 containerd 的本地 content store）。
- 容器时区：**前端**为 Asia/Shanghai（与上游一致）；**服务端**为 UTC（上游 Dockerfile 同样未设 TZ）。
  接口返回的时间戳是 Unix 秒（如 `created_at: 1796650736`），控制台按浏览器本地时区渲染，不受影响。

## 审计（auditd）链路

命令助手的「查看审计事件 / 监控文件修改 / 监控系统时间修改」需要宿主机 auditd。43 上的落地方式：

- **宿主机装包**：`apt-get install -y --no-install-recommends auditd`（Ubuntu 24.04 arm64，ports.ubuntu.com 可达）。
  ⚠ **装包时必须带 `NEEDRESTART_SUSPEND=1 NEEDRESTART_MODE=l`**：Ubuntu 的 needrestart 默认会
  `systemctl restart k3s.service ...`，实测会让 **API Server 掉 ~50 秒**（三台都是 control-plane）。
  节点解析不到外网域名时，可从已装好的节点取 `libaudit-common/libaudit1/libauparse0t64/auditd` 的 deb
  用 `dpkg -i` 离线装（版本要对齐，否则 `depends on libaudit1 (= x)` 报错）。
- **规则**：`/etc/audit/rules.d/ocm.rules`

  ```
  -w /etc/localtime -p wa -k ocm_time_change
  -w /etc/os-release -p wa -k ocm_file_change
  ```

  然后 `augenrules --load`。命令助手运行时用 `auditctl -w ... -k ...` 加的规则只在内核里，重启即失效。
- **容器里怎么拿到工具**：agent 镜像是 alpine，没有 `ausearch/aureport/auditctl`。DaemonSet 的
  `prepare` initContainer 会在宿主 `/opt/manage-agent/bin` 下生成 `chroot /host /usr/sbin/<tool>` 包装
  脚本，容器 PATH 首位加上该目录；`/var/log/audit` 以只读方式挂进容器，供直接 `grep` 日志。
  这样不用为几个命令重打 agent 镜像。
- **执行开关**：`control_plane.execute_commands: true`（agent 不开启时命令只会停在「等待执行」，
  60 分钟后被控制面收割成「未执行」）。
- **内置命令**：「查看审计事件」= `ausearch -k {key} -ts recent -i`，无事件时退回
  `aureport -k --start recent` 的 key 汇总。不要再写成 `aureport --summary -k`（会报
  `Unimplemented option`），也不要写成 `ausearch | tail || aureport`（管道退出码取自 tail，
  回退分支永远进不去）。

## 2026-12-10 全量更新：协议层自研化 + `ocm-agent` → `manage-agent` 改名后的整体发布

背景：`manage-service` / `manage-agent` 原先直接依赖 GPL-2.0 的 `gitee.com/OpenCloudOS/ocmanager` 模块
（帧协议、任务/指标 protobuf）。已改为仓内自有实现：帧编解码在 `manage-service/internal/protocol`、
`manage-agent/internal/protocol`，protobuf 契约与生成代码在 `manage-agent/plugins/protocol`（字段号保持不变，
线上字节兼容）。运行时标识统一为 `manage-agent`（二进制、`/opt/manage-agent`、`manage-agent.service`）。

本次发布内容：

- 四个镜像按 arm64 全量重建并逐节点离线导入：`manage-service`（commit a3724e0）、`manage-frontend`
  （入口 `assets/index-4b8ff118.js`）、`manage-agent`（0.2.0）、`ai-service`（0.1.0+3e4df0f）。
- agent 宿主路径迁移：DaemonSet 新增 `migrate-legacy-state` initContainer，幂等把 `/opt/ocm-agent` 的
  `data/http-agent-state.json`、`bin`、`var`、`plugin-conf` 复制到 `/opt/manage-agent`。迁移后三节点仍是
  原 `agent_id`(1/2/3)，控制面无重复节点（22 个 agent / 22 个去重主机名）；旧目录保留可回滚。
- tRPC 前缀 `/trpc.ocmanager.*` → `/trpc.manage.*`：服务端路由表与前端调用同步切换。旧前缀现在返回 404，
  浏览器里缓存的旧控制台需要刷新到新版本。
- 命令助手的审计 key **保持** `ocm_time_change` / `ocm_file_change`：各节点 `/etc/audit/rules.d/ocm.rules`
  已按这两个 key 落地，改成 `manage_*` 会让 `ausearch -k` 查不到事件。

踩坑记录：

1. **frontend-guard 会把旧镜像灌回线上**。`com.tuxbuddy.frontend-guard`（launchd，每 60s 对拍入口 hash）在
   镜像重建后判定「漂移」，用 `.deploy-state/frontend-image.tgz` 把旧镜像重新 load + 导入 + 重启，日志是
   `RECOVERED live=assets/index-9f5a51f8.js`，表现为「发布成功但线上还是旧产物」。全量发布前先
   `launchctl bootout gui/$(id -u)/com.tuxbuddy.{frontend,ai}-guard`，发布完再 `bootstrap`，并用
   `scripts/release-frontend.sh` / `scripts/release-ai-service.sh` 刷新基线（两个脚本会写 release.json 与镜像备份）。
2. **macOS bash 3.2 + `LANG=C.UTF-8` 会切错变量名**：脚本里 `echo "…（$FRONTEND）"` 的全角括号被并入变量名，
   报 `FRONTEND: unbound variable`。跑发布脚本加 `LC_ALL=C`。
3. 镜像 tag 固定（`:k3s43`）+ `imagePullPolicy: Never`，所以导入新镜像后必须 `deploy.sh restart`；
   只 `apply` 不会让 Pod 换镜像。


## 2026-12-10 集群外节点 agent 全量升级（0.1.1 → 0.2.0）

18 台「集群外」节点实测都是 **7 个 k8s 集群里的 DaemonSet**（ns `manage`、ds `manage-agent`），不是 systemd。
做法：镜像加 `ocm-agent -> manage-agent` 兼容软链 → 逐节点灌镜像（containerd 用 `ctr import`，C6 是 docker 运行时用
`docker load`）→ 缺 `plugin_socket` 的集群补上 `/opt/ocm-agent/var/chan.sock` → `rollout restart ds/manage-agent`。

完成：`10.44.60.16`(4)、`10.60.226.15`(6)、`10.60.226.114`(1)、`10.44.60.92`(3)、`10.60.226.21`(4)、`10.44.60.88`(4)，
加 k3s43(3)，共 25 个 agent 到 0.2.0，全部 `1/1 Running`，agent_id 未变（抽查 14/15/16、7/10）。

未完成：C5(`10.44.60.130`) 四台根本没有 agent 在跑（最后心跳 2026-12-09 06:45）；`10.60.226.103` 所属 master
`10.60.226.100` 密码被拒；`10.44.55.38` 公钥装不进去。详见 `docs/agent-fleet-upgrade.md` 第 7 节。

踩坑：① `ctr images import` 不认 gzip，要先 `gunzip -c | ctr import -`；② 写 authorized_keys 时把 `$PUBKEY`
放在单引号里导致落盘成字面量，表现为「密码能登、公钥进不去」；③ 各集群 tag 都是 `:k3s43` 但内容已不同，下次应换版本号。


## 2026-12-11 11:00 遗留临时项目清理 + 「整机监控为空」修复独立复核

本轮两件事：**清理**我上一轮深测（t13）遗留的临时对象；**独立复核**并行工作流提交的
「整机监控为空」修复。两件都已完成，结论与残留如下。

### 一、遗留临时项目清理（已完成）

线上 `GET /api/v1/projects` 共 8 个项目，其中 `t13-proj-l1205b`(id=237) 是 t13 深测遗留。
按「先子后父」顺序清理，全部 HTTP 200：

| 对象 | ID | 删除接口 | 结果 |
| --- | --- | --- | --- |
| 假 agent `t13-host-a-l1205b` | 288 | `DELETE /api/v1/agents/288` | 200 |
| 项目成员 `t13uml1205b` | 254 | `DELETE /api/v1/projects/237/members/254` | 200 |
| 测试用户 `t13uml1205b` | 254 | `DELETE /api/v1/users/254` | 200 |
| 测试用户 `t13uol1205b` | 255 | `DELETE /api/v1/users/255` | 200 |
| 临时项目 `t13-proj-l1205b` | 237 | `DELETE /api/v1/projects/237` | 200 |

清理后复核：**7 个项目**（业务项目「43集群」+ 并行会话的 6 个 `r13*` 临时项目）、
**22 个 agent 全部归属 project_id=1**、**8 个用户**（admin + 并行会话 7 个 `r13u*`）。
业务基线完好，未触碰并行会话的临时项目。

**遗留（未清理，有接口缺口）**：`agent-register-tokens` 表里有约 100 条历史深测令牌
（`t13-a-*` / `t5 深测-*` / `t7-*` 等），当前 IDL **只有 GET/POST，没有 DELETE 路由**，
无法通过 API 删除。它们只是历史令牌记录，不参与注册白名单匹配
（注册白名单 `GET /api/v1/projects/1/registration-allowlist` 实测为空列表），
不影响 agent 注册，但确实无法清理——**如需清理得先补删除接口**。

### 二、「整机监控为空」修复的独立复核结论

修复由并行工作流提交，记录在 `docs/agent-fleet-upgrade.md`「2026-12-10 23:2x」一节，
其根因判断是：Kylin 那批集群的 `manage-agent-config` 里 `enable_metrics` 等开关被全关，
agent 起来只做心跳不采集，恢复方式是改配置 + `rollout restart ds/manage-agent`。

**已确认有效的部分（43 环境实测）**：

- 控制台 `#/manage/monitoring` **渲染正常**：8 张指标图全部有折线，KPI 卡显示
  CPU 14.96%、内存 40.73%、磁盘 41.61%、网络接收 9.00 MB/s，
  「实际覆盖 2026-12-11 10:15 ~ 11:15」、「最近刷新 11:15」，空态提示未出现。
- `GET /api/v1/agents/{id}/metrics/latest`：21 个 agent 各有 13 项指标，
  最新采样时间在 3 分钟内，**「整机监控为空」在 43 上确实已解决**。
- 接口层复核 `/api/v1/projects/1/metrics/series`（项目聚合）返回真实分桶，
  `/api/v1/projects/1/metrics`（实例详情用）返回原始采样点，均正常。

**本会话无法确认的部分（据实说明）**：本机 kubectl 只有 `k3s43` 一个 context
（`kubectl config get-contexts` 只有一项），**其余 9 个集群的
`enable_metrics: true` 改动我无法直接核对**，只能通过控制面侧「这些集群的节点
确实在持续上报指标」间接印证。

**残留（未修复，明确列出）**：

1. **agent 27（`10.44.55.38`，hostname `k8s-10-44-55-38`）仍是 0.1.1**：
   `GET /api/v1/agents/27/metrics/latest` 返回 `list: []`，
   `GET /api/v1/agents/27/inventory` 九个资产类目（packages/users/nics/disks/pci…）**全为空**，
   即该节点既没有指标也没有资产数据。核对 `docs/agent-fleet-upgrade.md` 第 7 节，
   它是当时唯一未升级到 0.2.0 的节点，原因是**该集群无 SSH 凭据**（多组口令候选均被拒），
   属环境权限问题而非代码缺陷，控制面侧无法自行修复。
2. **该节点的 hostname/IP 在两分钟内轮转**（`10.44.55.34` ↔ `10.44.55.38`，
   agent_uuid 不变）：与其余节点同属「克隆虚拟机共用 machine-id」现象，
   要按主机分别纳管必须逐台重置 machine-id，同样卡在 SSH 凭据。
3. **克隆机共用 agent 记录导致网络速率严重失真**（本轮新发现，见下节）。

### 三、新发现：克隆机共用 agent 记录 → 累计计数器交织 → 速率假尖峰

复核时在整机监控页看到**互相矛盾的两个数**：网络接收速率「当前 9.00 MB/s」
但「最大 83.48 GB/s」「平均 15.63 GB/s」。查线上原始采样点定位到根因：

```
agent 18（hostname k8s-10-60-226-100，冒烟克隆组）net_rx_bytes，1 小时窗口 468 个采样点：
  02:16:59  289003791849      <- 机器 A 的累计基线
  02:17:21  177293957016      <- 机器 B 的累计基线（更小）
  02:17:22  581333874458      <- 机器 C
  02:17:23  366777205506      <- 机器 D
  ...
```

这些是**多台克隆虚拟机的累计计数器交织在同一条 agent 记录里**——它们共用 machine-id，
注册到控制面同一条 agent，各机开机累计基线不同、采样在时间轴上交错。
按时间相邻差分，「从 A 机基线跳到 B 机基线」会被当成一次流量爆发：

| agent | 原始差分峰值 | 交织的基线数（按值域间隙推断） |
| --- | --- | --- |
| 12 | 433.60 GB/s | 4 |
| 17 | 2051.17 GB/s | 5 |
| 18 | **728.18 GB/s** | 9 |
| 26 | 1416.41 GB/s | 4 |

**与既有文档的关系**：`docs/agent-fleet-upgrade.md` 第 7 节明确记录 agent 18
对应「冒烟克隆组（226.100/110/114 等九台 VM 共用同一 machine-id）」，
**基线数 9 与文档吻合**；agent 12/17/26 的基线数（4/5/4）是**我从值域间隙推断的，
文档未记载**，其机器身份需按主机重置 machine-id 后才能确认。

**注意**：这是**展示层的速率换算缺陷**，不是采集缺陷——原始采样点本身是正确的
（每台机器的累计值各自单调递增），只是无法从数据里还原「哪个点属于哪台机器」。
落库的采样点仍是交织状态，后端与 AI 侧看到的是同一份交织数据，**本轮不改存储层**。

## 2026-12-11 12:00 克隆机交织速率假尖峰：算法收敛 + 43 实测

上一节记录了缺陷现象与根因（一条 agent 记录承载多台克隆机的上报，累计计数器交织）。本节记录**算法从「按值域切分」换成「按同源前驱配对」**的推导、部署与实测。

### 一、上一版为什么没收敛（值域切分的失效条件）

在 43 上抓 3 小时 net_rx_bytes 原始采样点（6803 行）逐 agent 统计：

| agent | 采样点数 | 值域跨度 | 负差分数 | 原始差分峰值 |
| --- | --- | --- | --- | --- |
| 1-11、13-16、22-25（单机） | 164-198 | 极窄 | 0-2 | 3-60 MB/s |
| 12 | 760 | 7.5e11 ~ 1.2e12 | 363 | 489,997 MB/s |
| 17 | 868 | 1.9e11 ~ 2.3e12 | 413 | 2,051,166 MB/s |
| 18 | 1469 | 8.3e10 ~ 8.2e11 | 691 | 728,181 MB/s |
| 26 | 648 | 3.8e11 ~ 2.2e12 | 309 | 1,822,384 MB/s |

三条结论：

1. **交织确实是多源**：单机 agent 每小时约 165 条（60s 一次、值域极窄），而 12/17/18/26 是 760/868/1469/648 条，且近一半相邻差分为负——同一台机器的累计计数器不可能自己变小。
2. **时间相位不可用**：各 agent 的 ts mod 60 均匀分布（agent 18 每个相位 17-32 条），说明各克隆机的上报时刻互不对齐，无法用「上报相位」区分来源。
3. **值域切分必然失效**：agent 18 里两条序列基线相差 2.5 GB，而 3 小时窗口内单台机器的累计增长就有 2.9 GB——**两台机器的值域在窗口内重叠**。上一版按「排序后相邻值的间隙 > 30x中位数」切分，重叠的两台被切进同一组，组内相邻差分就是基线差，残留尖峰 1587.6 MB/s 正是这么来的。

### 二、新算法：同源前驱配对

放弃一切值域启发式，改用时间维度的局部判据：

- 对每个采样点，在时间上向前回溯（<=900s、<=30 个样本），取候选中**「值不超过当前值且值最大」**的那个作为前驱，速率 =（当前值 - 前驱值）/ dt。
- 依据：同一台机器的累计值单调递增、相邻增量极小（agent 18 实测约 0.02 GB/次），它的前驱必然落在候选集里且最贴近当前值；跨机器的基线差远大于同机增量，不会抢占前驱。**即使两台机器的值域重叠，该规则依然成立**（增量小者胜出）。
- 前驱缺失（窗口起点、采样丢失、计数器回绕）时**不产出速率**，而不是退化成与别的机器做差分。
- 残留的少量跨源错配用「正候选速率的**下侧中位数 x 1000**」剔除（并设 1 GiB/s 绝对下限）。实测分离度极大：单机 agent 的「最大/中位」<= 75，而跨源假尖峰 >= 12 万倍，阈值取 1000 两侧都有 10 倍以上余量。
- 配套：原始采样点按时间切片分批拉取（接口单次上限 10000 条，超出会从最早的数据截断），每片额外取 900s 预热历史，保证 6h/24h 窗口覆盖完整区间，且窗口起点也能配到同源前驱。


### 三、43 实测（回放 + 线上页面）

同一份线上原始采样点、同一口径回放新旧两种算法：

| 指标 | 旧算法 | 新算法 |
| --- | --- | --- |
| 1h 窗口 项目级峰值 | 171,193 MB/s | 54.31 MB/s（降低 3152 倍） |
| 1h 窗口 项目级均值 | 27,741 MB/s | 3.52 MB/s |
| 6h 窗口 覆盖桶数 | 176（被 10000 条截断） | 241（分片拉取后完整） |

线上页面（#/manage/monitoring，发布后实测）：

- **1h**：网络接收 当前 4.95 MB/s、**最大 51.79 MB/s**、最小 916.57 KB/s、**平均 3.31 MB/s**；网络发送 当前 4.25 MB/s、最大 6.98 MB/s、平均 2.93 MB/s。（修复前同一页面是「最大 83.48 GB/s、平均 15.63 GB/s」。）
- **24h**：网络接收 当前 3.13 MB/s、**最大 13.29 MB/s**、平均 6.58 MB/s；覆盖 2026-12-10 12:18 ~ 2026-12-11 12:19（完整区间）。
- **单机 agent 速率不变**：agent 1 峰值 18.29 MB/s、agent 3 39.91 MB/s、agent 7 49.07 MB/s，与修复前逐点一致（说明新算法对单机场景等价于相邻差分）。
- 页面无控制台报错，8 张指标图正常渲染（36 个 SVG / 2429 条折线 path）。
- 回归：vitest 104 项全绿，vue-tsc --noEmit -p tsconfig.manage.json 通过。

发布记录：

- 入口 assets/index-3dbca1ff.js，Monitoring chunk Monitoring-33da8259.js（sha256 edc0a93fa6e0d14950e5357287f5e0c27d725ff8018d74095b777f7dae9d04cf，与本地产物**逐字节一致**，可确认线上跑的就是这版算法）。
- 镜像 docker.io/tuxbuddy/manage-frontend:k3s43，config sha256:0802470ec9f2df72e2e59f0522afef725ebdcb9310fff3c8dd6a71105f464616，Pod imageID sha256:3c99e76fee23d843297d3b3bd6257c3334d339f61b08148bf581f094df1a89cd。
- 守卫基线已刷新（frontend-release.json + frontend-image.tgz），com.tuxbuddy.frontend-guard 重新装载后首次对拍 ok live=assets/index-3dbca1ff.js。
- 前端提交：manage-frontend 5ad7af9（已推 main）。发布用的工作区还包含并行会话当时未提交的 api.ts/notify.ts/Audit.vue 改动，本次提交**只包含** metric-format.ts、metric-format.test.ts、Monitoring.vue。


### 四、顺带修复：发布脚本在 bash 3.2 + UTF-8 locale 下不可用

执行 scripts/release-frontend.sh 时直接失败：

    scripts/release-frontend.sh: line 26: FRONTEND: unbound variable

原因：macOS 自带 bash 3.2 在 LANG=C.UTF-8 下会把变量后面紧跟的全角字符并进变量名，脚本开了 set -u，于是直接报未绑定变量。全仓扫描命中 4 个脚本、11 处：release-frontend.sh（5 处，第 26 行在每次执行时必失败）、release-ai-service.sh（3 处，第 53 行是必经路径，在本机 locale 下必然失败）、upgrade-agent-fleet.sh（2 处，仅提示信息）、reset-cloned-machine-id.sh（1 处，未提交文件）。已把前三个（已提交文件）统一改成大括号形式，任何 locale 下都正确；第 4 个未提交文件由并行会话自行改成了大括号形式，复扫已 0 命中。（前一条提交 9378af9 的说明里把命中数写成了 10 处，实际 11 处，以本节为准。）

### 五、已知边界（本轮未解决，明确列出）

1. **落库数据仍是交织状态**：本次修的是展示层。后端与 AI 侧看到的仍是交织的原始采样点。要根治，需要 agent 上报时带上来源标识（hostname/boot-id）并落到 metric_samples.tags，前端按 tag 分源即可完全消除启发式猜测——这需要改 agent、重建镜像并逐节点灌入，影响面大于本轮方案。
2. **3d / 7d 窗口的累计计数器仍是部分覆盖**：切片数上限 12 片，超过后单片会被接口按「保留最新」截断（1h / 6h / 24h 不受影响）。
3. **两台机器的值域在窗口内重叠时仍可能错配**：同源前驱规则取「值不超过当前值且值最大」的候选，
   当两台克隆机的基线差小于窗口内单台的累计增长时，个别采样点仍会配到另一台机器，
   产生一个量级偏大的单点速率（回放中 agent 18 残留 16 MB/s 量级，真实值约 0.35 MB/s）。
   该类错配不产生 GB/s 级尖峰，且会被中位数×1000 的离群阈值之外的中间档漏过；
   要彻底消除需要 agent 侧带来源标识（第 1 条）。
4. **主机详情页的指标图仍画累计值本身**（InstanceDetail.vue），不是速率；多源 agent 在该图上仍是锯齿状，本轮未改。
5. agent 27（10.44.55.38）仍无指标与资产数据，原因是该集群无 SSH 凭据，与本轮改动无关。

### 六、并行会话并发发布与守卫基线刷新（12:20-12:35）

12:20 左右并行会话也发了一版前端（线上入口变为 assets/index-a2ac3b40.js，
部署 tag 用了 -rNN 递增系列里的 :k3s43-r19），但没有刷新守卫基线，
于是守卫按既定策略判定漂移并反复回滚，出现两个问题：

1. **守卫回滚不收敛**：守卫的备份镜像在 :k3s43 通道，而部署引用的是
   :k3s43-r19，回滚把 :k3s43 灌回节点后重启，跑起来的仍是 r19，
   日志连续出现 ROLLBACK did not converge，每 5 分钟重启一次前端 Pod。
2. **页面被反复重启打断**：守卫重启窗口内控制台整页加载失败（标签页退化为
   about:blank），影响线上验证。

处置（不改并行会话的代码与提交，只对齐发布通道与基线）：

- 把当前线上实际运行的镜像内容（:k3s43-r19，config
  sha256:a0d72d6674410f21ea0a42df4d9ef5f962b0f7c5895db8b0b612faef56ac0d43）
  重新打成 :k3s43 标签并灌入三节点，apply k8s/base 后部署引用回到 :k3s43，
  Pod imageID 保持 sha256:dd7e551b5ea6db763ef6845b60be12aea24fe5d2fde84293d8f7bd55799d12e7
  不变——即**内容完全一致，只统一了 tag**，并行会话的改动没有丢。
- 守卫基线刷新为线上实际内容（index=assets/index-a2ac3b40.js，
  mark_chunk=ChatToastHost.vue_vue_type_style_index_0_lang-13ebd28b.js，
  image_config=sha256:a0d72d66...），镜像备份 frontend-image.tgz 同步重建，
  回滚路径恢复可用。
- 12:32 守卫恢复 ok live=assets/index-a2ac3b40.js commit=5ad7af9，回滚循环停止。

线上复测（当前实际运行的 a2ac3b40 构建）：网络接收 当前 10.27 MB/s、
最大 10.27 MB/s、平均 2.70 MB/s；网络发送 当前 10.11 MB/s、平均 2.76 MB/s；
覆盖 11:32 ~ 12:32 完整，图表 2429 条折线 path 正常渲染。
说明该构建是在包含本轮改动的工作区上打的，速率修复确实在线。

**给后续发布者的约定（务必遵守）**：发布前端后必须同步刷新
.deploy-state/frontend-release.json 与 frontend-image.tgz，并把部署 tag 保持在
:k3s43（或同步改 watch-frontend.sh 的 IMAGE 与回滚逻辑），否则守卫会持续回滚且不收敛。

### 七、最终复核（12:38）

- **当前线上版本（并行会话 12:20 构建 a2ac3b40，含本轮速率修复）逐窗口复测**：
  1h 覆盖 11:32 ~ 12:32、网络接收 当前/最大 10.27 MB/s、平均 2.70 MB/s；
  6h 覆盖 06:37 ~ 12:38、网络接收 最大 9.33 MB/s；
  24h 覆盖 2026-12-10 12:36 ~ 2026-12-11 12:38（完整）、网络接收 最大 13.29 MB/s；
  三档窗口均无 GB/s 级尖峰，图表 2429 条折线 path，控制台无 error。
- **镜像备份可用性已实测**：docker load .deploy-state/frontend-image.tgz 后
  得到的 :k3s43 config 为 sha256:a0d72d66...，与基线一致，守卫回滚路径可用。
- **业务数据完好**：项目仍只有「43集群」（id=1），agent 20 个全部 project_id=1、
  status=allowed，用户 2 个（admin、kylin）。此前统计里的 7 个项目 / 22 个 agent /
  8 个用户是并行会话的 r13* 临时数据，已由其自行清理。
- **前端临时资产已清理**：.deeptest/.tok（含有效 admin token）已删除、
  隔离构建用 git worktree 已移除、本轮分析脚本已删除。

### 八、43 全量回归（12:40）

改动落地后跑完 t1-t14 全量回归：**575 项全部通过、0 失败**
（t1 62 + t2 70 + t3 51 + t4 67 + t5 78 + t6 87 + t7 26 + t8 45 + t13 36 + t14 53；
run-all.sh 的末行只累加了 JSON 汇总格式的 392 项，t1-t3 的 183 项在各自 SUMMARY 行）。
回归自带清理（临时项目/用户/假 agent 均已删除），回归后复核：
项目只剩「43集群」（id=1），agent 20 个且全部 project_id=1，用户 2 个（admin、kylin）。

## 2026-12-11 13:00-13:35 根治落库数据交织：agent 上报来源标识 + 前端按标签分源计算速率

上一轮（12:20-12:40）只在前端加了启发式算法兜底：按「同源前驱」配对找相邻采样点，
再用正候选速率的下侧中位数 × 1000 剔除离群点，能压住假尖峰，但**根因没解决**——
落库的 `metric_samples.tags` 依然是空的，下游拿不到「这个采样点属于哪台物理机」的信息，
只能靠数值形状猜。本轮从 agent 侧补上来源标识，把速率计算从启发式升级为精确分源。

### 一、问题定位

- **控制面无需改动**：`manage-service/internal/app/metric/service.go` 的 `Sample.Tags`
  已解析并经 `encodeTags` 以 `k=v,k=v` 落库（`metric_samples.tags` 列宽 512），
  缺的只是 agent 侧不上报 tag。
- **克隆机分组**（`docs/agent-fleet-upgrade.md:446-450`）：agent 12 = 226.21-.24（4 台）、
  18 = 226.100-.103/110-.113/114（9 台）、17 = 44.60.92-.94/105-.106（5 台）、
  26 = 44.60.88-.91（4 台）。这些机器共用 machine-id、注册到控制面是同一条 agent 记录，
  但 **boot_id 互不相同**（每次启动重新生成）→ boot_id 是可靠的分源键。
- **20 个 agent 不在 43 集群的 3 个节点上**，而是以其他集群的 DaemonSet 运行，
  所以必须逐集群灌镜像，不能只改 43。

### 二、agent 侧改动（manage-agent，commit 26a692d）

- 新增 `internal/httpreport/source_tags.go`：
  读 `/proc/sys/kernel/random/boot_id` → tag `boot_id`；
  节点名优先取 `NODE_NAME`（各集群 DaemonSet 已注入 `spec.nodeName`），
  其次 `os.Hostname()` → tag `node`。
- `metrics_collect.go` 的 `Collect()` 给每个采样点挂上这些 tag。
- 新增 `source_tags_test.go`（3 项：node 标签必在、boot_id 优先、NODE_NAME 优先）。

**镜像构建**：仓库 `Dockerfile` 用 `golang:1.25-alpine` 而 go.mod 要求 1.27（必失败），
且 go.mod 有指向本地 `plugins/protocol` 的 replace，`go mod download` 前必须先 `COPY . .`。
本轮用自建 `Dockerfile.agent`（1.27 builder + aliyun GOPROXY + `-extldflags -static`），
版本戳 `0.2.2-srctags`、commit `26a692d`、build 2026-12-11T04:56:26Z；
运行镜像保留 `ocm-agent → manage-agent` 符号链接（现有 DS 命令依赖它）。

### 三、前端改动（manage-frontend，commit b528945）

- `metric-format.ts` 新增 `parseCounterSource()`：按第一个 `=` 切分解析 `k=v,k=v`，
  优先 boot_id 其次 node（控制面 encodeTags 遍历 map，顺序不定）。
- 新增 `counterRatesBySource()`：带标签的采样点按来源分组后各自相邻差分，回绕丢弃。
- `toCounterRates()` 改为两档并行：**有标签走精确分源**，**无标签（历史数据/
  未升级 agent）走原有启发式**，两档之间不交叉差分。
- `metric-format.test.ts` 补 8 项单测。`npx vitest run --config vitest.operations.config.mts`
  **123 项全绿**。
  （注：`npx vue-tsc --noEmit` 全仓有 **118 个既有类型错误**，分布在 osportrait /
  permission_manage / searchInput / http.test.ts 等**本轮未改动**的文件里；
  本轮改动的 `metric-format.ts` 与 `metric-format.test.ts` 无任何类型错误。）

### 四、舰队滚动（43 本机 + 9 个集群，共 39 个 agent 节点）

| 集群 | master | runtime | 节点数 |
|---|---|---|---|
| 226.21 | 10.60.226.21 | containerd | 4 |
| 226.100 | 10.60.226.100 | containerd | 4 |
| 226.110 | 10.60.226.110 | containerd | 4 |
| 226.114 | 10.60.226.114 | containerd | 1 |
| 44.60.92 | 10.44.60.92 | containerd | 3 |
| 44.60.105 | 10.44.60.105 | containerd | 2 |
| 44.60.16 | 10.44.60.16 | containerd | 4 |
| 226.15 | 10.60.226.15 | containerd | 6 |
| 44.60.130 | 10.44.60.130 | containerd | 4 |
| 44.60.88 | 10.44.60.88 | docker | 4 |
| **43 本机** | k3s43 | containerd | 3 |

- 镜像归档 `ma-tags.tgz`（8.5M，tag `docker.io/tuxbuddy/manage-agent:k3s43`），
  经 `scripts/rollout-agent-fleet.sh` 逐节点 scp + `ctr -n k8s.io images import`
  （docker 集群用 `docker load`），再 `rollout restart ds/manage-agent`；
  43 本机集群走 `import-images.sh`（imagePullPolicy=Never）。
- **逐 Pod 核对 imageID**：39 个节点的 agent Pod（舰队 36 + 43 本机 3）全部为
  `sha256:b43afd81a762a12fd3935f9d35ab6bce1b000fe743632f7535cad2c031b7d554`
  = 本次构建的 config digest，无一例外。
- 踩坑：`rollout-agent-fleet.sh` 用同一个路径做本地源和远端目标，
  mac 的 `/Users/...` 路径在 Linux 节点不存在 → 改用 `/tmp/ma-tags.tgz`（两端同名）。
  该脚本 import 失败时仍打印「镜像就绪」，所以镜像核对以 Pod imageID 为准。

### 五、标签落地实测

`/api/v1/projects/1/metrics?metric=net_rx_bytes` 拉最近 30 分钟原始采样：

- **tags 非空条数从 0 变为大量存在**，形如 `boot_id=...,node=...`。
- **各 agent 来源数与文档分组完全一致**：
  agent 12 = 4 台、17 = 5 台、18 = 9 台、26 = 4 台，其余单台 agent 各 1 台。
- **boot_id 与物理机一一对应**：每个 node 下 boot_id 唯一（无一台机器出现两个 boot_id），
  反向看一个 boot_id 也只对应一个 node，**跨 agent 冲突数 0**。
- **速率复算（按标签分源）**：1h 网络接收 **最大 18.85 MB/s、平均 2.10 MB/s**，
  超过 1 GiB/s 的假尖峰点数 **0**（分源前该口径会出现数百 GB/s 假值）。

### 六、线上页面复测（内置浏览器实测，非 agent 自身数值）

| 窗口 | 实际覆盖 | 网络接收 当前/最大/最小/平均 |
|---|---|---|
| 1h | 12:23 ~ 13:23 完整 | 3.97 / 9.15 MB/s · 832.45 KB/s · 3.08 MB/s |
| 6h | 07:24 ~ 13:24 完整 | 3.75 / 9.33 MB/s · 2.62 MB/s · 3.45 MB/s |
| 24h | 12-10 13:30 ~ 12-11 13:30（网络类指标完整） | 3.14 / 17.58 MB/s · 2.87 MB/s · 6.24 MB/s |

三档窗口均无 GB/s 级尖峰，图表正常渲染，控制台无 error。

**关于「实际覆盖」的准确口径**：24h 窗口里**网络类指标**（net_rx_bytes / net_tx_bytes）
确实覆盖满 24 小时（12-10 13:30 ~ 12-11 13:30）；而 **CPU / 内存 / 磁盘 / 负载**这类
瞬时量指标只覆盖到 2026-12-11 09:06 ~ 13:30 —— 这是接口单次返回条数上限
（10000 条，超出按时间倒序保留最新）所致，属于既有行为，不是本轮引入。
本轮关心的两个网络计数器口径是完整的。

### 七、守卫基线再次对齐（并行会话把线上部署到了 :k3s43-r20）

并行会话 13:02 构建 `:k3s43-r20` 并把 Deployment 的 image 改成该 tag，
但守卫 `watch-frontend.sh` 只管 `:k3s43`，于是：

- 守卫判定漂移 → 每 5 分钟回滚一次 → 回滚把 `:k3s43` 灌回节点，但 Deployment 引用
  仍是 `:k3s43-r20`，跑起来的还是 r20 → 日志连续
  `ROLLBACK did not converge (attempt 1..4)`，**回滚循环不收敛且反复重启前端 Pod**。
  这与 12:20 那次是同一个坑（详见上文第六节）。

处置（只对齐发布通道与基线，不动并行会话的代码与提交）：

- 从 43 节点 containerd 用 `ctr images export` 导出线上实际运行的镜像
  （config `sha256:3ef45381…`，index `sha256:31c82b29…`），
  重新打成 `:k3s43` 与 `:k3s43-r20` 两个 tag，重建 `.deploy-state/frontend-image.tgz`，
  使回滚目标与线上部署一致。
- 守卫基线刷新为线上实际内容：index=`assets/index-dc706f68.js`、
  mark_chunk=`ChatToastHost.vue_vue_type_style_index_0_lang-8c0ea34f.js`、
  image_config=`sha256:3ef45381…`，并补记 `deployed_tag`。
- 守卫恢复 **ok live=assets/index-dc706f68.js commit=b528945+srctags**，回滚循环停止，
  前端 Pod 重启次数不再增长。

**线上这版确实含本轮算法**：Monitoring chunk `Monitoring-58c3b7bd.js` 内可见
`boot_id` / `node` 解析与按来源分组的差分函数（`Ue` / `jt`），
与本轮 metric-format.ts 的实现一致——并行会话是在包含本轮改动的工作区上构建的。

### 八、43 全量回归（13:24-13:26）

agent 滚动 + 前端上线后跑完 t1–t14：**575 项全部通过、0 失败**
（t1 62 + t2 70 + t3 51 + t4 67 + t5 78 + t6 87 + t7 26 + t8 45 + t13 36 + t14 53；
run-all.sh 末行只累加 JSON 汇总格式的 392 项，t1–t3 的 183 项在各自 SUMMARY 行）。

回归后复核：项目只剩「43集群」（id=1），agent 20 个、用户 2 个（admin、kylin），
业务数据完好。

### 九、提交与推送

- `manage-agent`：`26a692d`（本地）→ cherry-pick 到 origin/main 为 **`2538ed0`**
  （远端 main 期间被并发会话推进到 `84c29da`，两者无文件重叠，
  故在独立 worktree 里 cherry-pick 后推送，**主工作区 148 个在途改动完好未动**）。
- `manage-frontend`：`b528945` → 推 `origin HEAD:main`。
- 本文件写入 manage-deploy-k3s43，提交后推 `HEAD:deploy-k3s43`。

### 十、本轮已知边界

1. **插件路径不含来源标签**：`plugins/os-monitor/worker.go` 走 `sdk.PushMetricsData`，
   不带 tags，其 `rx_bytes/tx_bytes` 仍无来源标识（控制面当前也没有这些数据）。
   本轮未纳入。
2. **部分节点 agent 持续报 `invalid agent token`**（226.21 的 `manage-agent-cfmt4`/`5qp82`、
   44.60.105 的 `srpqq`），这些节点本就不上报数据，升级后仍无标签数据。
   属既有缺陷，非本轮引入。
3. **历史数据仍无标签**：升级前的采样点 tags 为空，页面仍走启发式档；
   该档与精确分源档并行、不交叉差分。
4. **主机详情页的指标图仍画累计值本身**（InstanceDetail.vue），不是速率；
   多源 agent 在该图上仍是锯齿状，本轮未改。

### 十一、守卫回滚路径的修复（13:37-13:39）

基线对齐后守卫恢复 `ok`，但回滚路径本身仍有个隐患：
`watch-frontend.sh` 的 `IMAGE` 固定是 `docker.io/tuxbuddy/manage-frontend:k3s43`，
回滚时只 `IMAGES="$IMAGE" bash import-images.sh` 导入这一个 tag；
而线上 Deployment 引用的是 `:k3s43-r20`。若哪天 `:k3s43-r20` 被 containerd GC，
回滚只会把 `:k3s43` 灌进节点，Deployment 根本不会引用它 → 回滚无效。

修复：

- 基线新增 `deployed_tag` 字段，记录线上 Deployment 实际引用的 tag；
- `watch-frontend.sh` 回滚时把 `deployed_tag` 与 `:k3s43` **一起**导入
  （`IMPORT_TAGS="$IMAGE $DEPLOYED_TAG"`），保证回滚目标与线上引用一致。

实测：`bash -n` 语法检查通过；用 `--force` 演练了一次回滚，
回滚后 Pod 正常起来且 imageID 仍为 `sha256:3ef45381…`（线上实际内容），
线上入口仍是 `assets/index-dc706f68.js`，守卫恢复 `ok`。

另清理了各 fleet 节点上遗留的 `/tmp/ma-tags.tgz` 镜像归档（10 个 master、36 个节点）。

### 十二、构建路径的复核与记录补正（13:47-13:52）

本轮镜像用的是临时 `Dockerfile.agent`（已随临时资产清理），但部署仓里其实**已有规范的两步构建路径**，
为避免记录指向已删除的临时文件，本节复核了规范路径确实能复现同一份产物：

```
# 1) 编译（golang 1.27 builder，go.mod 要求 1.27.0）
docker build --platform linux/arm64 -f Dockerfile.agent-builder -t tuxbuddy/agent-builder:1.27-test .
docker run --rm --platform linux/arm64 -v ../manage-agent:/build -w /build \\
  -v ./agent-dist:/out -v manage-go-mod-cache:/go/pkg/mod \\
  tuxbuddy/agent-builder:1.27-test \\
  go build -trimpath -tags osusergo,netgo \\
  -ldflags '-s -w -extldflags -static -X .../internal/version.Version=0.2.2-srctags \\
            -X .../internal/version.Commit=26a692d -X .../internal/version.BuildDate=...' \\
  -o /out/manage-agent ./cmd/manage-agent

# 2) 打运行镜像（alpine:3.19 + ocm-agent 符号链接）
docker build --platform linux/arm64 -f Dockerfile.agent -t tuxbuddy/manage-agent:k3s43 agent-dist
```

实测：按上述路径编译出的二进制含 `boot_id`（2 处）、版本戳 `0.2.2-srctags`、
commit `26a692d`，`ocm-agent → manage-agent` 符号链接保留 —— **与本轮线上镜像等价**
（config digest 不同仅因构建元数据/时间戳不同，内容一致）。

另需记录一个上游缺陷：`manage-agent/Dockerfile` 的 builder 是 `golang:1.25-alpine`，
而 `go.mod` 要求 `go 1.27.0`，**直接用该 Dockerfile 必然构建失败**；
且该 Dockerfile 在 `go mod download` 前只 `COPY go.mod go.sum`，
而 go.mod 有指向本地 `plugins/protocol` 的 replace，会因缺少 `plugins/protocol/go.mod` 而失败。
该文件本轮由并发会话在改（工作区状态 `M`），**本轮未擅自改动**，留待其自行处理。

**后续发布者请用部署仓的两步路径**（Dockerfile.agent-builder → Dockerfile.agent），
不要依赖上游仓库那个 Dockerfile。

### 十三、补齐发布脚本的 deployed_tag 缺口（15:10-15:14）

上一节只修了守卫（watch-frontend.sh）会读 `deployed_tag`，但**写这个字段的发布脚本没写**——
`release-frontend.sh` 生成的基线 JSON 里没有 `deployed_tag`，
下一个发布者跑一次发布脚本，字段就被覆盖没了，守卫的修复随之失效、回滚循环会回来。

改动（`scripts/release-frontend.sh`）：

- 校验步骤里读出线上 Deployment 实际引用的 tag：
  `DEPLOYED_TAG=$(kubectl -n manage get deploy manage-frontend -o jsonpath='{...image}')`；
- 备份镜像时把该 tag 一并打上并 `docker save`（两个 tag 同一镜像），
  保证回滚导入的镜像正是 Deployment 会引用的那个；
- 基线 JSON 增加 `"deployed_tag": "$DEPLOYED_TAG"`。

实测：`bash -n` 语法检查通过；当前线上 Deployment 引用的 tag 取值为
`docker.io/tuxbuddy/manage-frontend:k3s43-r20`，脚本能正确读到。

### 十四、最后一处数据核实：页面上 17.40 MB/s 的尖峰是真实流量（15:08）

复核时看到 1h 窗口网络接收「当前 17.40 MB/s = 最大 17.40 MB/s」，
数值明显高于 6h 窗口的 9.33 MB/s，需要排除是跨源错配造成的假尖峰。
拉最近 10 分钟原始采样、按 boot_id 分组后逐组做相邻差分，结果：

- 10 分钟内 316 条采样、37 个来源、271 个分源速率点；
- 最大 6 个速率**全部来自同一个来源**（43 本机 master01，boot_id `ed6e8d39…`），
  形如 `27638448111979 → 27649403358157`，**累计值单调递增**，
  是该机自身 58~59 秒间隔内的真实增量（~19~25 MB/s）；
- 各来源累计值检查：仅 worker22613 出现 1 次下降（计数器回绕/重启），
  该点在分源算法里因差值为负被丢弃，不参与速率。

**结论：17.40 MB/s 是 43 本机 master01 的真实网络流量，不是跨源交织产生的假尖峰。**

另：各 fleet 节点上的 `/tmp/ma-tags.tgz` 已逐节点清理（10 个 master、36 个节点）。

## 2026-12-18 最新版发布（manage-service v0.1.0 / manage-agent v0.3.0 / manage-frontend v0.3.0）

### 发布内容

| 组件 | 提交 | 线上镜像 | 说明 |
|---|---|---|---|
| manage-service | `ddc5546`（v0.1.0，含 OIDC 加固、1f0dbf2 配置加载重构） | `tuxbuddy/manage-service:k3s43` | 从 `git archive ddc5546` 干净树构建（保留工作区事件多副本 WIP）；三节点导入 → 2 副本 rollout restart |
| manage-agent | `370c60a`（v0.3.0，含 e46d1fa 依赖重构） | `tuxbuddy/manage-agent:k3s43` | builder 容器编译主程序（注入 Version=0.3.0 / Commit=370c60a），插件复用同源构建；三节点导入 → DS rollout restart |
| manage-frontend | `722abb1`（v0.3.0） | `tuxbuddy/manage-frontend:k3s43` | 用部署仓最新 `scripts/release-frontend.sh` 发布（只更新 manage-nginx ConfigMap 与 manage-frontend Deployment，不再 apply 整份 k8s/base） |

部署仓已快进到 `58d34d9`：同步 nginx `X-Forwarded-Proto` 透传 map、`Dockerfile.frontend` 显式 `nginx -c`、`release-frontend.sh` 仅发布前端资源。

### 验收结果

- service：`/version` = `ddc5546`（git_commit 全量匹配），登录/`/api/v1/projects`/`/api/v1/auth/oidc/status` 均 200（OIDC enabled=true）；OIDC 特化配置保留（`AUTH_OIDC_CLIENT_SECRET`、`zeus-ca` 卷、`oidc` 配置段、`upstream_proto` map），副本 2/2。
- agent：3/3 Pod imageID 统一更新为 `sha256:abe70641…`，`manage-agent -v` = `0.3.0`；三节点 `relay.yaml` 哈希与升级前一致，relay 子进程正常，链入口 `http://10.60.226.43:18090/` 返回 200 且入口为 `assets/index-8a8d0fe7.js`；控制面 agent 1/2/3 均 online、版本 `0.3.0`。
- relay API：`/api/v1/relay/nodes/1` 返回新字段且生产默认关闭（`e2e.enabled=false`、`ha.enabled=false`、`bandwidth_mbps=0`、`idle_timeout_ms=0`）。
- frontend：线上入口 `assets/index-8a8d0fe7.js`，守卫连续收敛 `ok live=assets/index-8a8d0fe7.js commit=722abb1`；无残留锁。
- 基线：`.deploy-state/{service,agent,frontend}-release.json` 已更新，镜像备份 `.deploy-state/{service,frontend}-image.tgz`、`agent-image-before-370c60a.tgz`。

### 备注

- `scripts/watch-service.sh` 在 manage-service 多副本（2 个 Pod）时按“滚动中”跳过校验，因此 service 基线与线上 imageID 不一致不会告警；本次已手工重建并更新基线。
- `k8s/base/manage-service.yaml` 仍不含线上 OIDC env/`zeus-ca` 卷特化配置，后续不要对全量 `k8s/base` 执行 apply。

## 2026-12-19 PostgreSQL 数据库切换（manage-service fe16481）

### 选型评估
- 代码同时支持 `mysql` / `postgres`；评估后选 **PostgreSQL**：`postgres:16-alpine` 已在 k3s43 全部 3 节点（无需导镜像），MySQL 8.0.33 仅在 master01/worker01；现有 raw SQL 只需修复反引号 `index` 引用（4 处），MySQL 的审计分批 `DELETE ... IN (SELECT ... LIMIT)` 存在方言风险。
- manage-service main 提交：`fe16481`（PG 反引号引用改 GORM map/clause.OrderByColumn；PG migration lock 建表用事务级 advisory lock 消除并发建表 ERROR）；此前 `a77a594` 事件多副本修复、`c732cd4` SQLite 并发启动修复。

### 实施
- 新增独立 PostgreSQL：StatefulSet `manage-postgres`（`postgres:16-alpine`、PVC `data-manage-postgres-0` 20Gi local-path、Service `manage-postgres:5432`），凭据存 Secret `manage-postgres-secret`（POSTGRES_USER/POSTGRES_DB/POSTGRES_PASSWORD）；清单现位于 `k8s/overlays/k3s43/manage-postgres.yaml`。
- 停写窗口：`kubectl scale deploy/manage-service --replicas=0` → helper Pod 挂 `manage-data` 取最终 `app.db`（integrity_check=ok）→ 备份 `.deploy-state/manage-sqlite-before-pg.tar.gz` → 临时迁移工具按模型逐表拷贝到 PG 库 `manage`（95,717 行 / 83 张模型表 / 82 序列重置；跳过 leader_leases；`users.username` 1 行 300 字符历史测试数据截断到 64；旧 `ocai_*` 空表不迁移）。
- Deployment patch（保留 OIDC env/volumes 与 2 副本）：`DB_DRIVER=postgres DB_HOST=manage-postgres DB_PORT=5432 DB_USER=manage DB_PASSWORD<secret manage-postgres-secret/POSTGRES_PASSWORD> DB_NAME=manage DB_SSL_MODE=disable`，镜像 `fe16481`，恢复 `replicas=2`。切换前 Deployment 清单备份 `.deploy-state/manage-service-deploy-before-pg.yaml`。

### 验收
- `/version` = `fe16481`；两 Pod 2/2 同 imageID `sha256:af52f8cc…`；日志 `driver=postgres`、startup migration 正常、无 ERROR/panic。
- admin 登录、项目 1、agents 23（18 online，核心三节点 00:27 心跳刷新）、relay nodes 4 enabled、OIDC status enabled、OIDC login 302、`manage-nginx` upstream_proto map + `manage-service-config` oidc 段、前端入口 `assets/index-8a8d0fe7.js`、relay chain 200 均通过。
- PG 实时写入正常：`user_sessions` 71（登录新增）、`leader_leases` 3 个 gate 由单 Pod 持有；本地 PG 双副本分布式场景（并发启动/迁移、跨副本会话/登出、事件多副本 seq/去重、故障接管、leader）全通过。

### 回滚
1. `kubectl scale deploy/manage-service --replicas=0` 后 `kubectl replace -f .deploy-state/manage-service-deploy-before-pg.yaml`（恢复 SQLite env；节点上 `:k3s43` 镜像为 fe16481，兼容 SQLite），再 scale 回 2；原 `manage-data` PVC 未被修改，最终快照另存 `.deploy-state/manage-sqlite-before-pg.tar.gz`。
2. PG 资源 `manage-postgres`/PVC/Secret 保留，确认稳定后再决定清理。

## 2026-12-19 manage-service 20897b6 发布（#87 AI 上游 4xx 业务语义）

- 提交：manage-service main `20897b6`（`internal/app/aisvc/client.go` 新增 `upstreamHTTPError`，400/401/403/404/409/429 等映射为对应业务码，5xx/其他保持 503/1007；普通请求与 `ChatStream` 统一使用）。
- 发布流程：`scripts/release-service.sh`（`git archive HEAD` 干净树交叉编译 arm64 → 镜像 config `sha256:a8037075…` → 三节点导入 → 2 副本滚动重启），保留 PostgreSQL env、OIDC env 与 `zeus-ca` 卷、`AI_ATTACHMENT_DIR=/data/ai-attachments`。
- 验收：`/version` = `20897b6`（build_time `2026-12-19T05:00:47Z`）；两 Pod 2/2 同 imageID `sha256:921f5a95…`；`GET /api/v1/ai/sessions/999999` → HTTP 404 `{code:1004, message:"ai-service HTTP 404: SESSION_NOT_FOUND"}`；`GET /api/v1/ai/sessions/search` 无参数 → HTTP 400 `{code:1001, message:"ai-service HTTP 400: MISSING_KEYWORD"}`；登录与 `/api/v1/projects` 200。
- 守护基线 `.deploy-state/service-release.json` 已更新（commit `20897b6`、pod_image_id `sha256:921f5a95…`、保留 database/db_service 字段）；`guard.log` 输出 `[svc] ok image=921f5a95… commit=20897b6`。

## 2026-12-19 nginx /api/ 关闭请求体临时文件缓冲（#25）

- 现象：`manage-frontend` 日志每几秒出现 `a client request body is buffered to a temporary file`（agent metrics POST，默认 8k/16k 缓冲）。
- 修复：`k8s/base/manage-console.nginx.conf` 的 `location /api/` 增加 `proxy_request_buffering off;`；ConfigMap `manage-nginx` 同步更新后，因 Deployment 使用 `subPath` 挂载（ConfigMap 更新不热同步），执行 `rollout restart deploy/manage-frontend`（单副本，镜像未变）生效。
- 验证：Pod 内 `nginx -t` 通过且配置含 `proxy_request_buffering off`；重启后 45s 观察窗口内 `buffered to a temporary file` 告警 0 条，metrics 上报 200 正常，前端入口 200、`/api/v1/auth/login` 路由正常（未登录 401）。

## 2026-12-19 manage-service 0053450 发布（#88 克隆 machine-id 身份隔离）

- 现象：k3s43 控制面旧节点（17/18/26 等共享 `agent_uuid` 的克隆机）令牌互踢，`manage-frontend` 每分钟约 90~130 条 401，`POST /api/v1/agents/register` 每 2 分钟约 28 次（大量 429）；同一 agent ID 的 hostname/mac/token_prefix 每隔几秒轮换。
- 修复：`internal/app/agent/service.go` 注册身份解析重构——同一 `agent_uuid` 下 MAC 相同视为同一台机器（沿用原行），MAC 不同则按 `(uuid, hostname, mac)` 派生稳定身份 `<base47>#<hash16>` 建独立节点行并签发独立 token；被 blocked 的原 uuid 行不允许克隆另起新行。
- 发布流程：`scripts/release-service.sh` 干净树构建 `0053450`（含远端 main 的告警/终端功能与迁移）→ 三节点导入 → 2 副本滚动重启；发布前备份 `.deploy-state/service-image-before-88.tgz` 与 `service-release-before-88.json`。
- 验收：`/version` = `0053450`；两 Pod 2/2 同 imageID `sha256:e038d756…`；admin 登录与 `/api/v1/projects` 200，agents 列表 35（含 12 个 `uuid#hash` 派生行）；旧节点行 hostname/mac/token 稳定；前端 401 从每 30 秒约 100+ 条降为 0；注册请求从每 2 分钟 28 次降为每 60 秒 2 次且均 200；service 日志 2 分钟内无 WARN/ERROR/panic；`guard.log` 输出 `[svc] ok image=e038d756… commit=0053450`。

## 2026-12-19 manage-agent v0.4.0 发布（含 #109/#108/#112 修复）

- 构建：用部署仓 `tuxbuddy/agent-builder:1.27`（linux/arm64）从 `manage-agent@98b495b`（v0.4.0）干净树编译主程序（`CGO_ENABLED=1` 静态 musl 链接，注入 Version=0.4.0/Commit=98b495b/BuildDate）与全部 8 个插件（os_monitor、sysinfo_collector、kernel_monitor、kmsg_monitor、exporter_bridge、relay、disk_health、ebpf_sensor）及插件配置；构建产物落在 `agent-dist/`，旧上下文备份为 `agent-dist.bak`（发布后清理）。
- 镜像与发布：`Dockerfile.agent` 构建 `tuxbuddy/manage-agent:k3s43`（config `sha256:ae5d3412…`），`IMAGES=... bash import-images.sh` 三节点导入，`rollout restart ds/manage-agent`；当前镜像备份 `.deploy-state/agent-image-before-v040.tgz`。
- 验收：3/3 Pod 同 imageID `sha256:36b199b2…`，`manage-agent -v` = `0.4.0`；控制面 agent 1/2/3 版本均为 `0.4.0` 且 online；#112 生效——`refresh relay CRL failed` 每 Pod 仅启动首轮 1 条（错误体只含稳定的 `HTTP 400: agent certificate authority is not configured`，不含 trace_id），后续 30s 周期不再重复告警；新 Pod 未见插件首跑 exit status 1 等错误。

## 2026-12-19 manage-frontend v0.4.0 发布

- 版本：manage-frontend main `d61cd80`（v0.4.0，含 #19 空库引导修复、告警中心/远程终端页面与主机列表批量操作入口）；发布前基线备份 `.deploy-state/frontend-release-before-v031.json`。
- 发布：`scripts/release-frontend.sh`（`npm run build` → 入口 `assets/index-e71db586.js` → arm64 镜像 config `sha256:0dfe7b74…` → 三节点导入 → 更新 `manage-nginx` ConfigMap + apply `k8s/base/manage-frontend.yaml` → 滚动重启并校验线上 chunk 标记）。
- 验收：单副本 1/1 Running；线上入口 `assets/index-e71db586.js`；Pod 内 `nginx -t` 通过且保留 `proxy_request_buffering off`；前端日志 60s 内无 warn/error（含 `buffered to a temporary file`）；guard `ok live=assets/index-e71db586.js commit=d61cd80`；admin 登录与 `/api/v1/projects` 200。
- 同期整体回归：service `/version=0053450`（2/2）、agent 3/3 v0.4.0 online、frontend v0.4.0、postgres/ai-service 正常；旧节点 401 近 60s 为 0；agent CRL 告警近 90s 每 Pod 为 0。

## 2026-12-19 manage-service 2ab8fb1 发布（#89/#90/#91 性能修复）

- 背景：1000 节点 ×60s PG16 压测发现 #89（`bpf_histogram_rollups` upsert 全部 42702 失败、日志放大 4.58MB/2min）、#90（Overview 每次全量 `SELECT * agents`）、#91（perf1000 脚本未设 `METRICS_TOKEN` 观测全 0）。
- 修复内容：
  - #89：`dao/bpf_telemetry.go` PostgreSQL 累加表达式加目标表限定（`bpf_histogram_rollups."count" + excluded."count"` 等）；新增方言单测；GORM logger 截断超长 SQL 到 1024 字节（保持真实 DAO caller，`database.go`）。
  - #90：`AgentRepository.OverviewCounts` 单条聚合 SQL 替代全量加载（SQLite 用 epoch 秒比较保持跨格式一致），`Overview` 改用该聚合；新增 `RepositoryRepository.CountByProject`；新增 `TestOverviewAggregatesWithoutLoadingAgents`。
  - #91：`scripts/e2e/perf1000.sh` 默认导出 `METRICS_TOKEN`；`cmd/perf1000` 校验 /metrics HTTP 200、统计抓取失败并在报告/JSON 标注。
- 修复后本地 PG16 1000 节点 ×60s 复测：rollup 失败 0（`bpf_histogram_rollups` 13744 行、samples 2000、buckets 6000），ERROR 0，slow SQL 1120→7（均为 200ms 级点查，无 Overview 慢 SQL），日志 5.4MB→4.5KB；全部门槛 PASS：`dispatch/pull` p99 859ms→38.6ms、`query/overview` p99 137.9ms→57.8ms（p50 16.7→3.1ms）、整体 QPS 62→72；`goroutines_max` 398→99、`rss_max` 115.1MiB、`bpf_items_delta=2000`（默认脚本下观测生效）。
- 发布：`scripts/release-service.sh` 从 `2ab8fb1`（含远端 main 的 metric 分层 rollup 功能）构建，备份 `.deploy-state/service-image-before-89.tgz` / `service-release-before-89.json`；2 副本滚动就绪，imageID `sha256:418a2aa7…`，`/version=2ab8fb1`，登录与 `/api/v1/projects` 200，启动迁移正常；基线 `.deploy-state/service-release.json` 保留 database/db_service 字段。

## 2026-12-19 manage-service 6f76d39 发布（#103/#104 阶段 0/1 接入优化）

- #103 审计：`audit.Service.RecordBatch` + `AuditRepository.CreateBatch`（50 行/批）；中间件队列容量 1024→8192，2 个 worker 按「最多 64 条或 100ms」攒批落库；perf1000 报告移除 `/1024` 硬编码。新增 `TestRecordBatchCreatesRows`。
- #104 指标：新增 `internal/app/metric/cache.go` 进程内 TTL 缓存（`agentStateTTL=5s` 状态/项目、`catalogCacheTTL=10min` 已登记指标名；绑定当前 `*gorm.DB`，上限 500k），Ingest 与 registerCatalog 去掉每请求 `agents`/`metric_catalog` 查库，新指标仍会登记；新增 `TestIngestCachesAgentStateAndCatalog`。
- 验证：本地 PG16 1000 agents ×60s 压测——审计丢弃 setup/total 均 0、`audit_depth_max=0`（此前 setup 丢弃 471）、`audit_logs` 落库 3030 行；`metric_samples` 24000 行、`metric_catalog` 6 行；全部门槛 PASS、0 ERROR；全量 `go test ./...` 通过。
- 发布：`scripts/release-service.sh` 构建 `6f76d39`，备份 `.deploy-state/service-image-before-103.tgz` / `service-release-before-103.json`；2 副本就绪 imageID `sha256:8096ae86…`，`/version=6f76d39`，登录/projects 200；k3s43 ClickHouse 指标继续写入（`manage_metrics` 18,772,148 行，max ts 正常增长），服务日志仅标准启动告警；guard `[svc] ok image=8096ae86… commit=6f76d39`。

## 2026-12-19 manage-service 65e2eb6 发布（#105 热点路径窄查询与告警项目复用）

- 修复：DAO 新增 `AuthStateByID`/`AccessStateByID`/`GetForHeartbeat`/`AgentIDsByProject`/`ProjectIDByID`/`AgentUUIDByID`/`ListBriefByProject`；`Authenticate`、心跳、`ops.Pull/Report`、`diagnosis.Pull/Report`、`plugindata.Ingest`、仓库配置/回执、`k8s.Ingest`、`metric.Latest`、metric/bpf 项目节点解析改用窄字段查询；`alert.EvaluateOnce` 每轮按项目复用一次窄字段节点列表（O(规则数×N) → O(项目数×N)），入站告警匹配同样复用。
- 验证：相关包单测 + parity + 全量 `go test ./...` 通过；发布为 `scripts/release-service.sh` 构建 `65e2eb6`（备份 `service-image-before-105.tgz`/`service-release-before-105.json`），2 副本就绪 imageID `sha256:393a6102…`，`/version=65e2eb6`，登录/projects 200，agent 心跳/plugin-data/ops-tasks 均 200；k3s43 ClickHouse `manage_metrics` 继续增长（19,241,696 行），无 ERROR；guard 收敛至 `commit=65e2eb6`。

## 2026-12-19 新增 manage-redis 并发布 manage-service 901204c（#106 Redis 鉴权缓存）

- Redis 部署：新增 `k8s/base/manage-redis.yaml`（Deployment 1 副本 + ClusterIP Service `manage-redis:6379`，镜像 `docker.m.daocloud.io/library/redis:7.2.3-alpine` 经 `import-images.sh` 灌入三节点，`imagePullPolicy: Never`；纯缓存关闭 RDB/AOF，`--maxmemory 256mb --maxmemory-policy allkeys-lru`，emptyDir，无持久化）；同步加入 `k8s/base/kustomization.yaml`。
- manage-service：Deployment JSON patch 追加 `REDIS_ADDR=manage-redis:6379`（保留 PostgreSQL/OIDC/CA/`AI_ATTACHMENT_DIR` 等 env）；`scripts/release-service.sh` 发布 `901204c`（备份 `service-image-before-106.tgz`/`service-release-before-106.json`）。
- #106 代码：新增 `internal/app/agent/auth_cache.go`（Redis 共享键 `agent:auth:<id>` TTL 5min，鉴权成功快照；`Authenticate` 命中即校验 hash/状态/过期并免 DB 查询，异常回落 DB；`finishRegister/RevokeAgentToken/UpdateStatus(For)/Assign/Delete(For)/BatchDeleteFor` 全部主动 DEL 实现多副本即时失效）；`repo/redis.Close` 清空全局 client；新增 `TestAgentAuthCacheRedis`（真实 Redis 下已验证命中免 DB、blocked 即时 DEL、重新注册重建缓存）。
- 验收：全量 `go test ./...` 通过；`/version=901204c`，2 副本就绪同 imageID `sha256:e3101c2f…`；启动日志 `redis connected addr=manage-redis:6379`；30s 后 Redis 中 `agent:auth:*` 已写入 30 个键（例：TTL 244s，value 为 project_id/status/auth_token_hash 快照）；agent 心跳/指标/plugin-data/ops-tasks 均 200，无 ERROR；基线已补 database/db_service 字段。

## 2026-12-19 manage-service 70e28e3 发布（#107 心跳 Redis 节流）

- 修复：`internal/app/agent/auth_cache.go` 新增 `claimHeartbeatPersist`（`SETNX agent:hb:persist:<id> EX offlineThreshold/2`，默认 90s），`Heartbeat` 仅在竞争到键时执行 `repo.Touch` 写 DB；响应仍按当次心跳时间/版本构造 View；Redis 未配置或异常回落每次写库。
- 验证：真实 Redis 7.2.3 下 `TestHeartbeatPersistThrottleRedis` 通过（首跳写库、窗口内心跳 DB 不变但响应版本更新、删键后恢复写库）；无 Redis 回落路径与全量 `go test ./...` 通过。
- 发布：`scripts/release-service.sh` 构建 `70e28e3`（备份 `service-image-before-107.tgz`/`service-release-before-107.json`），2 副本就绪 imageID `sha256:ad319bfd…`，`/version=70e28e3`，登录/projects 200；上线 35s 后 Redis `agent:hb:persist:*` 29 个键（TTL 30~62s 递减中），三台真实节点 DB `last_seen_at` 年龄 32~59s 仍在线；guard `[svc] ok image=ad319bfd… commit=70e28e3`。

## 2026-12-19 manage-service 2d6ed36 发布（#108 Redis 熔断降级 + miniredis 测试）

- 修复：`internal/repo/redis/redis.go` 用 `oekit/concurrency/breaker` 统一包裹全部便捷操作（1 次失败开闸、冷却 5s、半开探活；`redis.Nil` 不计失败）；`Init` Ping 失败不再 fail-fast，保留 go-redis 客户端并 Warn 降级运行（DB 回落）；`repo/redis.Close` 清空 client/重置 breaker，新增 `ResetBreakerForTest`；`app/auth/revocation.go` 改走统一 helper；测试改用 `github.com/alicebob/miniredis/v2 v2.41.0`（不再依赖 `REDIS_TEST_ADDR`/外部容器），覆盖鉴权缓存 TTL/失效/Redis 故障回落 DB（旧令牌拒绝、新令牌成功、恢复重建）、心跳节流 TTL 到期/故障期每次写库/恢复、启动不可达降级与熔断快速失败恢复；`go.mod` 提升 miniredis 与 go-redis 为直接依赖。
- 验证：全量 `go test ./...` 通过；`scripts/release-service.sh` 构建 `2d6ed36`（备份 `service-image-before-108.tgz`/`service-release-before-108.json`），2 副本就绪 imageID `sha256:06ef7226…`，`/version=2d6ed36`；日志 `redis connected addr=manage-redis:6379`；`agent:auth:*` 30 键、`agent:hb:persist:*` 23 键正常；登录/projects 200，无 ERROR；guard `[svc] ok image=06ef7226… commit=2d6ed36`。

## 2026-12-21 manage-service 1d64db6 发布（同步远端 main + PostgreSQL 迁移修复）

- 同步远端：本地 fast-forward 到 `be9944c`（v0.3.0 之后 16 个提交，含依赖升级、安全基线与漏洞域、OIDC back-channel logout 适配等）；首次发布 `be9944c` 时新 Pod CrashLoopBackOff：启动迁移 data-repair `backfillTerminalInputAcks` 执行 `UPDATE terminal_inputs SET acked_at = created_at WHERE delivered = 1 AND acked_at IS NULL` 在 PostgreSQL 上报 `operator does not exist: boolean = integer`（PG `delivered` 列实际为 boolean）。
- 修复：`internal/repo/db/migrate.go` 改为方言通用的 `WHERE delivered = TRUE AND acked_at IS NULL`，补 sqlite 回归测试 `TestBackfillTerminalInputAcksBoolDialect`；提交 `1d64db6` 已推送远端 main。
- 发布：备份旧基线 `.deploy-state/service-image-before-be9944c.tgz` / `service-release-before-be9944c.json`；`scripts/release-service.sh` 从干净 HEAD `1d64db6` 构建 arm64 镜像（config `sha256:50fda1b9…`），三节点导入，2 副本滚动就绪；`.deploy-state/service-release.json` 已补回 `database=postgres` / `db_service=manage-postgres`。
- 验收：`/version=1d64db6`（git_commit `1d64db6ade77…`）；两 Pod 2/2、同 imageID `sha256:f134bcb1…`；admin 登录 200、`/api/v1/projects` 200、`/api/v1/agents` 200、`/api/v1/auth/oidc/status` enabled=true（issuer zeus），启动迁移 mode=auto 完成、无 ERROR/panic；postgres/redis/frontend/agent 均正常。

## 2026-12-21 manage-service 5d67626 发布（8 轮持续改进）

- 改进内容：查询正确性（严重度语义排序/分页归一）；跨副本登录节流事务化与缓存代际原子自增；PDF 提取管道排空与 UTF-8 截断；验证 worker 单任务错误隔离；制品跨项目内容去重隔离；事件/验证/中继审计分页边界与响应回显统一；并发种子测试改用 WAL 文件库；补齐多副本协调台账。
- 验证：全量 `go test ./...` 与 `go test -race -count=1 ./...` 通过（exit 0）；`check-doc-paths.sh`、`check-oekit-drift.sh` 通过。
- 发布：备份旧基线 `.deploy-state/service-image-before-5d67626.tgz` / `service-release-before-5d67626.json`；`scripts/release-service.sh` 从干净 HEAD `5d67626` 构建 arm64 镜像（config `sha256:cd203d48…`），三节点导入，2 副本滚动就绪；`.deploy-state/service-release.json` 已补回 `database=postgres` / `db_service=manage-postgres`。
- 验收：`/version=5d67626`（git_commit `5d67626fdee8…`）；两 Pod 2/2、同 imageID `sha256:bf8e6ef8…`；启动日志 driver=postgres、redis connected、server ready，无 ERROR/panic；admin 登录成功、`/api/v1/projects` 200（total=1）、`/api/v1/agents` 200（total=35）、`/api/v1/auth/oidc/status` enabled=true（issuer zeus）。

## 2026-12-21 全量最新版发布（service 5d67626 / agent v0.5.0 / frontend v0.5.0 / ai-service v0.2.0）

- 拉取远端：manage-service 远端 main 无新增（仍为已部署的 `5d67626`）；manage-agent 快进到 `8ae3b60`（v0.5.0）；manage-frontend 快进到 `a20a683`（v0.5.0）；ai-service 快进到 `52ecc62`（v0.2.0 标签基线）；部署仓同步到 `442ec92`。
- manage-service：复核 `/version=5d67626`，线上两 Pod 2/2 同 imageID `sha256:bf8e6ef8…`，本次未重复重建。
- manage-agent：按两步路径在 arm64 builder 容器编译主程序（Version=0.5.0 / Commit=8ae3b60）与全部 10 个插件（含新增 baseline_scanner / vuln_scanner），捆绑 Lynis 3.1.7；trivy v0.77.0 arm64 下载超时未捆绑（可选组件）。备份 `.deploy-state/agent-image-before-v050.tgz` / `agent-release-before-v050.json`；镜像 config `sha256:04ab3d26…`，三节点导入并 `rollout restart ds/manage-agent`，3/3 Pod 同 imageID `sha256:e9a6a3ec…`，`manage-agent -v` = `0.5.0`；宿主持久目录已落位 baseline_scanner / vuln_scanner 等插件与 Lynis。
- manage-frontend：`npm ci` 后执行 `release-frontend.sh`；备份 `.deploy-state/frontend-image-before-v050.tgz` / `frontend-release-before-v050.json`；镜像 config `sha256:856e52ff…`，线上入口与标记 chunk 校验通过，线上入口 `assets/index-7ff8ca60.js`。
- ai-service：`release-ai-service.sh` 构建 `0.2.0+52ecc62`（镜像 config `sha256:4407e09b…`）；发布脚本已收窄为只 apply `k8s/base/ai-service.yaml`（此前 `apply -k k8s/base` 会覆盖线上 manage-service 的 OIDC/PG/CA 特化配置）；备份 `.deploy-state/ai-service-image-before-v020.tgz` / `ai-release-before-v020.json`；1/1 Running，`/api/v2/ai/health` status=ok、build.commit=52ecc62。
- 验收：admin 登录成功，`/api/v1/projects` 200（total=1）、`/api/v1/agents` 200（total=35）、`/api/v1/auth/oidc/status` 200（enabled=true，issuer zeus）、`/api/v2/ai/health` 200（commit=52ecc62）；前端入口 `assets/index-7ff8ca60.js`；四组件近 10 分钟日志无 ERROR/panic/FATAL；service-release.json 保留 database/db_service 字段，四组件发布基线均已更新。

## 2026-12-21 manage-service a86c17b 发布（8 轮持续改进·第 5 批）

- 改进内容：仓库包分片上传合并校验实际大小并拒绝 `..` 文件名；终端唤醒池保留等待者/关闭会话即时唤醒/输出按 UTF-8 边界截断；漏洞发现对账按来源（osv/ocsa/plugin-trivy）隔离；仓库源/安装源/事件订阅统一校验 http(s) 绝对地址；事件投递订阅读取瞬时错误保留重试（仅缺失/停用置 dead）；制品与仓库包分片合并改为会话 CAS 原子抢占（open → completing → completed，失败退回 open 可重试）；自升级事件列表分页统一归一并回显实际分页；多副本协调台账同步更新。
- 验证：全量 `go test ./...` 与 `go test -race -count=1 ./...` 通过（exit 0）；`check-doc-paths.sh`、`check-oekit-drift.sh` 通过；提交 `a86c17b` 已推送远端 main。
- 发布：备份旧基线 `.deploy-state/service-image-before-a86c17b.tgz` / `service-release-before-a86c17b.json`；`scripts/release-service.sh` 从干净 HEAD `a86c17b` 构建 arm64 镜像（config `sha256:4f991f72…`），三节点导入，2 副本滚动就绪；`.deploy-state/service-release.json` 已补回 `database=postgres` / `db_service=manage-postgres`。
- 验收：`/version=a86c17b`（git_commit `a86c17bc6207…`）；两 Pod 就绪、同 imageID `sha256:288db96c…`；admin 登录成功、`/api/v1/projects` 200（total=1）、`/api/v1/agents` 200（total=35）、`/api/v1/auth/oidc/status` 200（enabled=true，issuer zeus）；近 3 分钟日志无 ERROR/FATAL/panic。

## 2026-12-21 manage-service 8f00423 发布（8 轮持续改进·第 6 批 / 5 轮）

- 改进内容：存储节点 `base_url` 创建/更新校验为 http(s) 绝对地址，探测对历史非法地址兜底为 failed（旧实现忽略 `NewRequest` 错误后 `Do(nil)` panic）；指标/BPF/运维/服务账号/事件流查询统一校验 from/to、agent_id、project_id，非法值返回 400（旧实现静默退化或溢出）；仓库包上传暂停/恢复加状态守卫，不再覆盖合并中（completing）会话；仓库节点任务完成/取消改 CAS 状态转换（迟到上报不覆盖已取消/已回收重派任务，已完成任务不可再取消）；事件投递重试改条件更新，避免并发送达后被覆盖回 pending。
- 验证：全量 `go test ./...` 与 `go test -race -count=1 ./...` 通过（exit 0）；`check-doc-paths.sh`、`check-oekit-drift.sh` 通过；提交 `8f00423` 已推送远端 main。
- 发布：备份旧基线 `.deploy-state/service-image-before-8f00423.tgz` / `service-release-before-8f00423.json`；`scripts/release-service.sh` 从干净 HEAD `8f00423` 构建 arm64 镜像（config `sha256:4396208c…`），三节点导入，2 副本滚动就绪；`.deploy-state/service-release.json` 已补回 `database=postgres` / `db_service=manage-postgres`。
- 验收：`/version=8f00423`（git_commit `8f0042306250…`）；两 Pod 就绪、同 imageID `sha256:eb555d9b…`；admin 登录成功、`/api/v1/projects` 200（total=1）、`/api/v1/agents` 200（total=35）、`/api/v1/auth/oidc/status` 200（enabled=true，issuer zeus）；线上回归非法 `agent_id`（ops-tasks）、`project_id`（service-accounts）、`from`（metrics/series）均返回 400 及统一错误文案；近 3 分钟日志无 ERROR/FATAL/panic。

## 2026-12-21 全组件深度评测改进（manage-agent 7c76cc7 / ai-service 3f8f74d / manage-frontend 043b0be）

- 范围：manage-service 无新改动（保持 `8f00423` 已发布状态），本轮对 manage-agent、ai-service、manage-frontend 各做 3 轮不同方向修复并全量验证后统一发布（含 3 个节点上的 agent）。
- manage-agent（`5484b8c` / `c98228a` / `7c76cc7`）：Outbox 去重键纳入 kind（修复命令与运维任务同 task_id 互相冲突/错误去重）；升级包下载修复 416 重试后读已关闭响应体、校验 206 Content-Range 并按期望大小限制写入；run_artifact 解包增加 100k 条目 / 1GiB 总量上限，防止归档炸弹写满宿主磁盘。全量 `go test ./...` 通过；用 `tuxbuddy/agent-builder:1.27` 重新编译主程序与全部 10 个插件并复用 Lynis 3.1.7，镜像 config `sha256:44aee669…`，三节点导入并 `rollout restart ds/manage-agent`，3/3 Pod 同 imageID `sha256:c779988a…`、`manage-agent -v`=0.5.0；控制面 3 台 k3s43 节点 agent_version 均为 0.5.0 且 online；宿主持久目录含全部 10 插件与 lynis。备份 `.deploy-state/agent-image-before-7c76cc7.tgz` / `agent-release-before-7c76cc7.json`，基线已更新。
- ai-service（`a286937` / `73b9c85` / `3f8f74d`）：MCP HTTP/SSE 响应体读取加 4KiB 错误体 / MaxMessageBytes 上限；错误信息、附件正文、确认参数截断改为 UTF-8 安全，并修复 4096 字节探测边界误判文本为二进制；LLM 非流式响应加 8MiB 上限，流式错误事件发送响应 ctx 取消。全量 `go test ./...`（GOTOOLCHAIN=auto）通过；`release-ai-service.sh` 发布 `0.2.0+3f8f74d`（镜像 config `sha256:3035125f…`），1/1 Running，`/api/v2/ai/health` code=0、build.commit=3f8f74d；`ai-release.json` 基线已更新（上一版 v0.2.0 备份保留于 `.deploy-state/ai-service-image-before-v020.tgz` / `ai-release-before-v020.json`）。
- manage-frontend（`4a43f55` / `93a8d05` / `043b0be`）：AI SSE 解析支持跨分片/末尾无换行/多行 data 并重置事件类型，`aiApi.chatStream` 网络异常必回调 onError 并结束 Promise；进展组件改用模板 ref，消除多实例固定 DOM id 串 Shadow DOM 或空引用；失效/不可见项目 id 回退默认选择。全量 `npm run test`（87 文件 / 683 用例）与 `npm run typecheck` 通过；`release-frontend.sh` 发布 `043b0be`（镜像 config `sha256:8e23ee4b…`，Pod imageID `sha256:95ddac8b…`），线上入口 `assets/index-7ff8ca60.js`、标记 chunk `ChatToastHost-ad88ce14.js` 校验通过；基线已更新。
- 统一验收：全部核心 Pod Running（manage-service 2/2、manage-agent 3/3、manage-frontend 1/1、ai-service 1/1、postgres/redis/clickhouse 正常）；manage-service `/version=8f00423`；agent 三节点 0.5.0 online；ai-service health commit=3f8f74d；admin 登录成功，`/api/v1/projects` 200（total=1）、`/api/v1/agents` 200（total=35）、`/api/v1/auth/oidc/status` 200（enabled=true，issuer zeus）；前端入口/chunk 200；近 5 分钟四组件日志 ERROR/FATAL/panic 均为 0；三组件代码已推送远端 main。

## 2026-12-21 全组件深度评测改进·第 2 批（manage-agent 3ce0179 / ai-service e38d5db / manage-frontend 576123a）

- 范围：manage-service 无新改动（保持 `8f00423` 已发布状态）；对 manage-agent、ai-service、manage-frontend 各做 3 轮不同方向修复，全量验证后推送远端 main 并统一发布（含 3 个节点上的 agent）。
- manage-agent（`60fd294` / `673dd63` / `3ce0179`）：taskrunner 输出预览按 UTF-8 边界截断，避免切坏多字节字符；终端输出缓冲截断保留完整 UTF-8 字符并丢弃不完整尾字节；selfupdate 的 CA 文件读取/解析失败改为记录告警并回退系统根证书（不再静默吞错）。全量 `go test ./...` 通过；用 `tuxbuddy/agent-builder:1.27` 重新编译主程序（Version=0.5.0 / Commit=3ce0179）与全部 10 个插件并复用 Lynis 3.1.7；备份 `.deploy-state/agent-image-before-3ce0179.tgz` / `agent-release-before-3ce0179.json`；镜像 config `sha256:6203e5dc…`，三节点导入并 `rollout restart ds/manage-agent`，3/3 Pod 同 imageID `sha256:6b57c4a2…`、`manage-agent -v`=0.5.0，持久目录含全部 10 插件与可执行 lynis；基线已更新。
- ai-service（`82e9d33` / `1cb4538` / `e38d5db`）：MCP HTTP transport 的 SendAndWait 加锁读取连接状态，消除与 Close/IsConnected 的数据竞争；PDF 内容流解压增加总字节预算（16MiB），防止多流累计内存放大；MCP stdio stderr 改为有界逐行读取（4KiB/行），避免无换行输出无限占用内存。全量 `go test ./...`（GOTOOLCHAIN=auto）及 `go test -race -count=1 ./internal/app/mcp/...` 通过；`release-ai-service.sh` 发布 `0.2.0+e38d5db`（镜像 config `sha256:3bd28b9b…`，Pod imageID `sha256:e9549e3a…`），1/1 Running，`/api/v2/ai/health` status=ok、build.commit=e38d5db；基线已更新。
- manage-frontend（`c387bb4` / `cca6779` / `576123a`）：基线扫描页轮询在首次 summary 返回后补启动（修复进行中扫描永不刷新），并在卸载时清理定时器、对卸载后才返回的轮询请求不再续期或刷新；AI 历史侧栏关键词搜索防抖在卸载时清理，避免销毁后补发列表请求；本地恢复的上传队列元数据改为完整校验（状态枚举、非负且不超过总量的字节数、必填字段），过滤损坏条目并归一可选字段。全量 `npm run test`（89 文件 / 690 用例）与 `npm run typecheck` 通过；`release-frontend.sh` 发布 `576123a`（镜像 config `sha256:6e2201a5…`，Pod imageID `sha256:b7addc0c…`），线上入口 `assets/index-28017222.js`、标记 chunk `ChatToastHost-4d218bc2.js` 校验通过；基线已更新。
- 统一验收：核心 Pod Running（manage-service 2/2、manage-agent 3/3、manage-frontend 1/1、ai-service 1/1）；manage-service `/version=8f00423`；三节点 agent_version=0.5.0（status=allowed）；ai-service health commit=e38d5db、capabilities 正常；admin 登录成功，`/api/v1/projects` 200（total=1）、`/api/v1/agents` 200（total=35）、`/api/v1/auth/oidc/status` 200（enabled=true，issuer zeus）；近 6 分钟四组件日志 ERROR/FATAL/panic 均为 0；三组件代码已推送远端 main。

## 2026-12-21 ai-service main 合并与重发（06562d8）

- 合并：将 ai-service 本地 `main` 上未入远端的 `9edbd12`（SchemaObject 空 `required` 序列化为 `[]` 而非 null，避免 qwen3.8-flash-2 严格校验 400）与 `deploy/ai-main` 合并为 `06562d8`，解决本地 main 与远端 main 分叉；全量 `go test -count=1 ./...`（GOTOOLCHAIN=auto）通过，已推送远端 main（`e38d5db..06562d8`）。
- 发布：`release-ai-service.sh` 发布 `0.2.0+06562d8`（镜像 config `sha256:f585bec7…`），1/1 Running，`/api/v2/ai/health` status=ok、build.commit=06562d8、capabilities 正常；`ai-release.json` 基线已更新。
- 其余组件无需重发：manage-agent `3ce0179`、manage-frontend `576123a`、manage-service `8f00423` 均已与远端 main 同步并在线，线上入口/agent 镜像/版本校验与上一批次一致。

## 2026-12-21 全组件深度评测改进·第 3 批（manage-agent 4f9b27d / ai-service a8bf181 / manage-frontend 9bd13a1）

- 范围：按「5-10 轮不同方向」继续补充三个组件各 2 轮修复（累计各 5 轮）；manage-service 保持 `8f00423`。三组件全量验证通过后推送远端 main 并统一发布。
- manage-agent（`af2ea4d` / `4f9b27d`）：selfupdate 上报器 journal 读取改为有界逐行（1MiB 上限，超长脏行只计数不保留内存），跳过坏行/超长行后同样持久化偏移推进；journal.Read 遇到超长行不再以 ErrTooLong 中断，跳过该行并保留后续有效事件。全量 `go test ./...` 通过；用 `tuxbuddy/agent-builder:1.27` 重编译主程序（0.5.0 / 4f9b27d）与全部 10 个插件并复用 Lynis 3.1.7；备份 `.deploy-state/agent-image-before-4f9b27d.tgz` / `agent-release-before-4f9b27d.json`；镜像 config `sha256:cf7497fc…`，三节点 Pod 同 imageID `sha256:73482d72…`，`manage-agent -v`=0.5.0，持久目录 10 插件 + lynis 可执行；基线已更新。
- ai-service（`94afc2d` / `a8bf181`）：MCP stdio `Close` 不再与 `monitorProcess` 并发调用 `cmd.Wait`，改为释放锁后等待 `processDone`（5s 兜底）并保持幂等；MCP `Client` 在 `Close` 或连接连续错误放弃后取消上下文，等待中的 `Call` 立即返回不再永久挂起。全量 `go test ./...`（GOTOOLCHAIN=auto）与 `go test -race -count=1 ./internal/app/mcp/...` 通过；`release-ai-service.sh` 发布 `0.2.0+a8bf181`（镜像 config `sha256:57c28b62…`），1/1 Running，`/api/v2/ai/health` status=ok、build.commit=a8bf181、capabilities 正常；基线已更新。
- manage-frontend（`b581d54` / `9bd13a1`，已 rebase 至远端 `d133792`）：AI 对话流结束时冲刷 TextDecoder 并处理末尾无换行的 SSE 事件，避免 done/session 事件丢失；`usePolling` 增加代际号，stop/restart 后在途请求返回不再回写失败态或误触发 onExhausted。全量 `npm run test`（89 文件 / 694 用例）与 `npm run typecheck` 通过；`release-frontend.sh` 发布 `9bd13a1`（镜像 config `sha256:0099f300…`），线上入口 `assets/index-3ebb6e22.js`、标记 chunk `ChatToastHost-91cc84b8.js` 校验通过；基线已更新。
- 统一验收：核心 Pod Running（manage-service 2/2、manage-agent 3/3、manage-frontend 1/1、ai-service 1/1）；manage-service `/version=8f00423`；三节点 agent_version=0.5.0（status=allowed）；ai-service health commit=a8bf181；前端入口 `assets/index-3ebb6e22.js`；admin 登录成功，`/api/v1/projects` 200（total=1）、`/api/v1/agents` 200（total=35）、`/api/v1/auth/oidc/status` 200（enabled=true，issuer zeus）；近 4 分钟四组件日志 ERROR/FATAL/panic 均为 0；三组件代码已推送远端 main。

## 2026-12-22 拉取最新代码后的迭代测试与改进（agent 639e9c2 / ai 98a590e / frontend c085838）

- 基线同步：主业务四仓均与远端 main 一致（manage-service `8f00423`、manage-agent `4f9b27d`、ai-service `a8bf181`、manage-frontend `9bd13a1`）；根仓库 `manage` 与部署仓先 fast-forward 到 `68e7396`。四组件全量测试与前端类型检查、Go vet 均通过（前端 89 文件 / 694 用例）。
- 迭代发现并修复：
  - ai-service（`98a590e`）：`SSETransport.connectOnce` 此前持有互斥锁期间调用 `waitForEndpoint` 再次加锁，导致 MCP SSE 连接必死锁且 `Close` 无法取消；改为拨号/等待阶段不持锁、在写入 resp/frames 与设置 connected/postURL 时加锁，`Close` 可取消并关闭迟到响应体；补 SSE 连接/Send/Close 与关闭取消测试。全量 `go test ./...` 与 `-race ./internal/app/mcp/...` 通过。
  - manage-agent（`639e9c2`）：`UploadArtifact` 在请求构造失败时已启动流式写入协程并泄漏管道；改为先构造请求再启动协程、失败关闭管道并在整个函数关闭 reader；补测试验证失败时不消费源 reader。全量 `go test ./...` 通过。
  - manage-frontend（`c085838`）：`downloadFile` 点击后同步 `revokeObjectURL` 在 Safari/iOS 可能取消下载；改为延迟 1s 释放并补测试。全量 `npm run test`（90 文件 / 695 用例）与 `npm run typecheck` 通过。
- 发布：manage-agent 备份 `.deploy-state/agent-image-before-639e9c2.tgz` / `agent-release-before-639e9c2.json`，镜像 config `sha256:3d7b330a…`，三节点 Pod 同 imageID `sha256:e0393fe5…`、版本 0.5.0；ai-service 发布 `0.2.0+98a590e`（镜像 config `sha256:445a376b…`），health commit=98a590e；manage-frontend 发布 `c085838`（镜像 config `sha256:fe12d529…`），线上入口 `assets/index-21c68491.js`，标记 chunk `ChatToastHost-407bf876.js` 校验通过；三组件基线已更新。
- 统一验收：核心 Pod Running（manage-service 2/2、manage-agent 3/3、manage-frontend 1/1、ai-service 1/1）；manage-service `/version=8f00423`；三节点 agent_version=0.5.0（status=allowed）；ai-service health status=ok、commit=98a590e；admin 登录成功，`/api/v1/projects` total=1、`/api/v1/agents` total=35、OIDC enabled=true（issuer zeus）；近 4 分钟四组件日志 ERROR/FATAL/panic 为 0；三组件代码已推送远端 main。

## 2026-12-22 拉取最新代码后的继续迭代（service a8efcb0 / frontend a5b328c）

- 基线同步：前端快进到 `a5b328c`（10 个新提交：会话隔离、上传边界、依赖与 Vitest/ESLint 升级、Ark 入口等），需 `npm ci` 安装新依赖；manage-service 快进到 `1cb3342`（含 `8c82258` / `4ab1721` / `1cb3342`）；部署仓与根仓库快进到 `21398f5`。
- 验证：manage-service 全量 `go test ./...` 通过；最新前端 `npm run test`（98 文件 / 769 用例）、`npm run typecheck`、`npm run build` 通过（`npm run lint` 仍有大量既有基线规则错误，未纳入本轮）。
- 修复：manage-service（`a8efcb0`）上游错误文案、仓库失败摘要、插件文件名改为 UTF-8 安全截断（`stringx.TruncBytes`），补单元测试；全量 `go test ./...` 通过并已推送远端 main。
- 发布：manage-service 备份 `.deploy-state/service-release-before-a8efcb0.json` / `service-image-before-a8efcb0.tgz`，发布 `a8efcb0`（镜像 config `sha256:1134b7d0…`，Pod imageID `sha256:715924f7…`）；manage-frontend 备份 `.deploy-state/frontend-release-before-a5b328c.json` / `frontend-image-before-a5b328c.tgz`，发布 `a5b328c`（镜像 config `sha256:78d28967…`，线上入口 `assets/index-2710c209.js`，标记 chunk `ChatToastHost-876b0cea.js`）；`service-release.json` 已补回 `database=postgres` / `db_service=manage-postgres`；基线已更新。
- 统一验收：核心 Pod Running（manage-service 2/2、manage-agent 3/3、manage-frontend 1/1、ai-service 1/1）；manage-service `/version=a8efcb0`；`/api/v1/projects` total=1、`/api/v1/agents` total=35、三节点 agent_version=0.5.0（status=allowed）；OIDC enabled=true（issuer zeus）；`/api/v2/ai/health` status=ok、commit=98a590e；近期四组件日志 ERROR/FATAL/panic 为 0。

## 2026-12-23 全组件同步最新 main 并发布 43（service 4e6e5c0 / agent 740eb31 / ai 99f87f0 / frontend 49b5504）

- 同步：所有主业务仓与部署/文档仓快进到远端最新 main（service `4e6e5c0`、agent `740eb31`、ai-service `99f87f0`、frontend `49b5504`、deploy/根仓 `dd8db96`），本地无待提交改动或冲突。
- 验证：service / agent / ai-service 全量 `go test ./...`（GOTOOLCHAIN=auto）通过；前端 `npm ci` 后 `npm run test`（103 文件 / 800 用例）、`npm run typecheck` 通过。
- 构建环境：磁盘仅余 3.6Gi，先执行 `docker builder prune -af` 清理 36.21GB 构建缓存后恢复空间；agent 构建容器默认 proxy.golang.org 超时，改用 `GOPROXY=https://goproxy.cn,direct` 完成主程序与全部 10 个插件编译并复用 Lynis 3.1.7。
- 发布：manage-service `4e6e5c0`（config `sha256:e41e86bc…`，Pod imageID `sha256:9b185ff8…`，基线保留 database/db_service）；ai-service `0.3.0+99f87f0`（config `sha256:c905d153…`，health commit=99f87f0）；manage-frontend `49b5504`（config `sha256:dc053828…`，线上入口 `assets/index-f18ca444.js`，标记 chunk `ChatToastHost-4526af78.js`）；manage-agent `740eb31`（config `sha256:b6c6ad49…`，三节点 Pod 同 imageID `sha256:099cc0c3…`，版本 0.5.0，10 插件 + lynis 可执行）。备份分别为 `.deploy-state/*-before-4e6e5c0/99f87f0/49b5504/740eb31*, 基线均已更新。
- 统一验收：核心 Pod Running（manage-service 2/2、manage-agent 3/3、manage-frontend 1/1、ai-service 1/1）；`/version=4e6e5c0`；`/api/v1/projects` total=1、`/api/v1/agents` total=35、三节点 agent_version=0.5.0（status=allowed）；OIDC enabled=true（issuer zeus）；`/api/v2/ai/health` status=ok、commit=99f87f0；近期四组件日志 ERROR/FATAL/panic 为 0。

## 2026-12-23 继续测试修复：ai-service quick-search 精确 IP 匹配（85f1157）

- 问题：`internal/app/tools/manager.go` 的 `resolveAgentID` 用 `rowIP != "" && rowIP != ip` 过滤 quick-search 结果，缺少 `ip` 字段的行会绕过精确匹配被当作命中，可能把实例查询派到错误主机。
- 修复：统一 trim 输入，要求结果行 `ip` 非空且与目标 IP 完全一致；补充 `manager_ip_test.go` 覆盖缺失 IP、近邻 IP、带空白匹配。ai-service 全量 `go test ./...`（GOTOOLCHAIN=auto）通过；提交 `85f1157` 已推送远端 main。
- 发布：备份 `.deploy-state/ai-release-before-85f1157.json` / `ai-service-image-before-85f1157.tgz`；`release-ai-service.sh` 发布 `0.3.0+85f1157`（镜像 config `sha256:fe0e46f3…`），1/1 Running，`/api/v2/ai/health`（鉴权后）status=ok、build.commit=85f1157；近 3 分钟日志 ERROR/FATAL/panic 为 0。

## 2026-12-23 继续自主改进：manage-service upstream 超限响应修复与最新 OIDC 发布（c19af1c）

- 基线同步：manage-service 快进到远端最新（`68e9c66` / `705a90a`：标准 RP-Initiated Logout、UserInfo sub 核对、移除自研 peer 退出、issuer 尾斜杠归一化）；全量 `go test ./...`（GOTOOLCHAIN=auto）通过。
- 修复：`internal/pkg/upstream/upstream.go` 的 `Call` 此前用 `io.LimitReader(resp.Body, limit)` 静默截断超限响应并返回成功，调用方会拿到残缺数据；改为读取 `limit+1` 字节，超限成功响应返回明确错误（非 2xx 仍返回 `StatusError` 且错误体截断）；新增超限/恰好上限/超限错误响应测试。提交 `c19af1c` 已推送远端 main。
- 发布：备份 `.deploy-state/service-release-before-c19af1c.json` / `service-image-before-c19af1c.tgz`；`release-service.sh` 发布 `c19af1c`（镜像 config `sha256:17fee5a2…`，Pod imageID `sha256:df288c8f…`）；`service-release.json` 已补回 `database=postgres` / `db_service=manage-postgres`；基线已更新。
- 验收：`/version=c19af1c`；admin 登录成功、`/api/v1/projects` total=1、`/api/v1/agents` total=35、三节点 agent_version=0.5.0（status=allowed）；`/api/v1/auth/oidc/status` enabled=true、issuer 已归一化为 `https://zeus.10.60.226.44.nip.io`；非法 logout state 回调返回 400；`/api/v2/ai/health` status=ok、commit=85f1157；滚动期间前端出现旧 Pod 连接拒绝的瞬时错误，新 Pod 就绪后 1 分钟日志四组件 ERROR/FATAL/panic 均为 0。

## 2026-12-24 拉取最新 main 并发布 manage-service v0.6.0（deca7b5）

- 同步：manage-service 快进到 `deca7b5`（v0.6.0，含独立 Go SDK/Fuxi 主机预检、`agents:observe` 服务账号、OIDC 去兼容与热路径优化等 18 个提交）；部署仓/根仓库快进到 `0998411`；manage-agent `740eb31`、ai-service `85f1157`、manage-frontend `49b5504` 已与远端 main 一致且线上最新。
- 验证：manage-service `go test -count=1 ./...` 与 `sdk` 模块 `go test -count=1 ./...`（GOTOOLCHAIN=auto）全部通过。
- 发布：备份 `.deploy-state/service-release-before-deca7b5.json` / `service-image-before-deca7b5.tgz`；`release-service.sh` 完成 `deca7b5` 发布（镜像 config `sha256:e2edcef5…`，Pod imageID `sha256:81833ead…`）；`service-release.json` 已补回 `database=postgres` / `db_service=manage-postgres`；基线已更新。
- 验收：`/version=deca7b5`，2/2 Pod Running；admin 登录成功、`/api/v1/projects` total=1、`/api/v1/agents` total=35、三节点 agent_version=0.5.0（status=allowed）；OIDC enabled=true（issuer `https://zeus.10.60.226.44.nip.io`）；`/api/v2/ai/health` status=ok、commit=85f1157；前端入口 `assets/index-f18ca444.js`；近 3 分钟四组件日志 ERROR/FATAL/panic 均为 0。



## 2026-12-25 拉取最新 main 并发布全组件（service 644bea6 / agent d99c183 / frontend c3ec964 / ai 2fe0e92）

- 同步：manage-service `deca7b5` → `644bea6`（23 提交：配置严格解码 #147、YAML 键面对齐 #148、告警行为开关入配置面 #149、验证窗锚定 #117 等）；ai-service `85f1157` → `2fe0e92`（11 提交：配置严格解码与 fail-fast、死键清理、SSE Last-Event-ID 续传、评测夹具扩至 30 类等）；manage-frontend `49b5504` → `c3ec964`（13 提交：告警详情处理效果验证 #29、只读下钻关联诊断、诊断任务已取消标签修复等）；manage-agent `59d0e7f` → `d99c183`（12 提交：插件仓升至 v0.2.0、gofmt 格式化、CI 证照/漂移门禁与文档清理，无运行时功能变更）；部署仓 `734ed01` → `23dc8a3`；新增构建依赖 manage-plugins `v0.2.0`（`../manage-plugins`）。
- 升级前预检：现网 YAML 过不了新版严格解码——`ai-service-config` 的 `auth.token_ttl_hours`、`manage-service-config` 的 `agent_tcp:`。先快照到 `.deploy-state/43-upgrade-20261225/`（ConfigMap/Deployment/DaemonSet/StatefulSet/Pod 列表），再只删除该死键，两仓 `TestLiveYAMLStrict` 均通过。踩坑：`release-ai-service.sh` Step 4 的 `kubectl apply -f k8s/base/ai-service.yaml` 会连带把仓库基线 ConfigMap 覆盖回现网，重新带回 `auth.token_ttl_hours`，导致首个新 Pod CrashLoop；已立即重新删键并删除该 Pod 重新拉起。比对 apply 前后 Deployment 环境变量零差异。
- 验证：manage-service、ai-service、manage-agent 全量 `go test -count=1 ./...`（GOTOOLCHAIN=auto）通过；前端 `npm ci` 后 `npm run typecheck` 通过，`npm run test` 817/818 通过，唯一失败为新增 `AlertVerification.test.ts` 的时间炸弹用例（硬编码 `verify_at=2026-12-25T10:10:00Z`，当前时刻已过验证窗，组件按逻辑渲染「即将出结果」而非「分钟后出结果」），非功能回归。
- 构建网络受限：本机容器访问 Docker Hub 与 `cdn.alpinelinux.org/dl-cdn` 超时，`release-service.sh` 直接 docker build 失败在 `apk add`。处理：基础镜像改由 `docker.m.daocloud.io` 拉取（alpine:3.25 digest `deacde40…` 与 Dockerfile.service 钉版一致；nginx:1.31.11-alpine digest `25a0ee12…` 与 Dockerfile.frontend 钉版一致），构建 layer 临时把 apk 源切到 `mirrors.aliyun.com` 并在装完后恢复 `/etc/apk/repositories`；agent 用 `tuxbuddy/agent-builder:1.27` 派生镜像（从 bash:5 拷入 bash + libncursesw 以便执行插件 build.sh）在干净 `git archive` 树编译主程序（0.6.0 / d99c183）与 manage-plugins v0.2.0 全部 10 插件，复用 Lynis 3.1.7。
- 发布：备份 `.deploy-state/*-before-{644bea6,2fe0e92,c3ec964,d99c183}.json` 与四份镜像 `*-image-before-*.tgz`。
  - manage-service `644bea6`：image config `sha256:5b776f58…`、Pod imageID `sha256:5faaea5d…`；`service-release.json` 手工补回 `database=postgres` / `db_service=manage-postgres`。
  - ai-service `0.3.0+2fe0e92`：image config `sha256:ab53bbf6…`，`/api/v2/ai/health` status=ok、commit=2fe0e92。
  - manage-frontend `c3ec964`：image config `sha256:d324c80c…`，线上入口 `assets/index-229abcff.js`、标记 chunk `ChatToastHost-f30f28cb.js`。
  - manage-agent `d99c183`（0.6.0）：image config `sha256:0f051220…`，三节点 Pod 同 imageID `sha256:23ae34bd…`，`manage-agent -version` = 0.6.0 (commit: d99c183)。
- 验收：核心 Pod Running（manage-service 2/2、manage-agent 3/3、manage-frontend 1/1、ai-service 1/1）；`:30897/version=644bea6`；admin 登录成功、`/api/v1/projects` total=1、`/api/v1/agents` total=35、三节点 `agent_version=0.6.0`（status=allowed）；OIDC enabled=true（issuer `https://zeus.10.60.226.44.nip.io`）；前端入口 `assets/index-229abcff.js`；守卫日志三组件均 ok、failures=0；近 3 分钟四组件日志 ERROR/FATAL/panic 均为 0。
- 边界：未应用仓库里 manage-service/manage-redis 改 StatefulSet + per-replica PVC（issue deploy#28 存量切换需预灌旧 `manage-data` 与真机演练，43 保持现有 Deployment 拓扑）及 manage-agent 清单清理（线上 DS 保留 migrate-legacy-state init 与 OCM_HOST_ROOT 等现场配置），本次仅做镜像滚动。

## 2026-12-25 晚复测与修复：ClickHouse 部署指标告警不触发（service f016a2c）+ 前端 ETA 用例时间炸弹（frontend 650ac3a）

- 同步：各组件与部署仓均已与远端 main 一致，本轮无新上游提交；以现网功能/端到端测试为主。
- 测试（43 e2e，deploy#33 first-diagnosis）：首次 up 在「等告警触发」300s 超时——四个演示节点持续 45% 超阈，ClickHouse `msg_etl.manage_metrics` 有样本，但 PG `metric_samples` 为 0 行、`alert_instances` 为 0。根因：#94 聚合下推后 `evalMetricRule`、growth 边界与命中证据回查直连关系库 repo，而 ClickHouse 部署指标只写 CH 镜像面，指标规则恒无样本、告警永不触发。
- 修复（manage-service `f016a2c`，已推送 main）：`metric.Service` 新增存储感知的 `AgentMetricAggregates` / `AgentMetricBoundaries`（CH 启用时走 GROUP BY / argMin/argMax 下推，否则保持关系库聚合下推）；告警判定、growth 边界与证据回查统一走 metric 服务内部面；新增回归用例 `TestMetricRuleUsesClickHouseStoreWhenEnabled`，并补 `bpftelemetry.ResetClickHouseMirrorForTest` 消除测试间 CH 单例串扰。全量 `go test -count=1 ./...` 通过。
- 发布：备份 `.deploy-state/service-release-before-f016a2c.json` / `service-image-before-f016a2c.tgz`；image config `sha256:8ae2bd1d…`、Pod imageID `sha256:ec524848…`、`:30897/version=f016a2c`；`service-release.json` 保留 `database=postgres` / `db_service=manage-postgres`。
- 复测：为覆盖 D 组临时在现网 ConfigMap 追加 `alert.auto_resolve: true`（严格解码通过，测后已从备份逐字节恢复并重启，现网 `auto_resolve` 仍为关闭）。e2e `up` 成功（四节点告警 4 条 firing，约 2 个评估周期内触发）→ `verify` 全过：A succeeded、B failed、C inconclusive、D failed（非 succeeded），A/B/C/D 告警↔节点↔验证↔诊断任务 ID 关联核对全过；summary：`scripts/e2e/out/first-diagnosis-20261225T143813Z/first-diagnosis-summary.json`；`down` 已清理演示项目。
- 前端用例修复（manage-frontend `650ac3a`，已推送 main，仅测试文件）：`AlertVerification.test.ts` 的 ETA 断言依赖真实 `Date.now()`，滑过硬编码 `verify_at` 窗口后误报「即将出结果」；钉住 `Date.now()` 后全量 `npm run test` 818/818 通过、`npm run typecheck` 通过。无产品代码变更，前端镜像未重新发布（线上仍为 `c3ec964`，入口 `assets/index-229abcff.js`）。
- 验收：核心 Pod Running（manage-service 2/2、manage-agent 3/3、manage-frontend 1/1、ai-service 1/1）；projects total=1、agents total=35、三节点 `agent_version=0.6.0`；OIDC enabled=true；ai health ok、commit=`2fe0e92`；四组件近 5 分钟日志 ERROR/FATAL/panic 均为 0；守卫 ok、failures=0。

## 2026-12-27 告警中心前后端升级

20 环境验收通过后，43 在 15:22（UTC+8）执行数据库迁移，15:25 完成[控制面 v0.9.0](https://github.com/tuxbuddy/manage-service/releases/tag/v0.9.0)（`2ba7429`）滚动升级，15:29 完成[控制台 v0.7.0](https://github.com/tuxbuddy/manage-frontend/releases/tag/v0.7.0)（`99c951d`）切换。保留原有 Deployment、副本数、存储和业务开关。

| 检查项 | 实测结果 |
| --- | --- |
| PostgreSQL 备份与恢复 | 初次备份和切换前的第二份备份都在隔离库恢复，分别核对 99 项表数据。先在恢复副本连续执行两次迁移，正式迁移用时 3.562 秒。告警相关表新增 15 个字段，迁移后表结构和索引与演练一致。 |
| ClickHouse 备份与恢复 | 备份 5 张表和物化视图定义，逐表保存压缩 Native 数据，在独立实例恢复并比对 143,745,019 行的行数与内容校验值。各表有独立的读取时点。升级没有改变线上 ClickHouse 表定义。 |
| 历史数据 | 4 条告警、4 条复测和 4 条诊断记录校验值未变。四条已恢复告警关联的项目和节点在两份升级前备份中就已不存在。当前项目看不到这些告警，逐条查询均返回 404。保留原记录。 |
| 可用性 | 15:21:58 至 15:30:48 集群内采样 266 次，健康检查、后端版本和前端入口均可用。后端 2/2、前端 1/1 就绪，新 Pod 重启次数为 0。升级前活跃的 25 个节点均已重新上报。 |
| 前后端 | 两个副本的程序与 Linux arm64 正式附件一致，216 个前端文件与发布包一致。验证了登录、会话 Cookie、CSRF、退出、规则覆盖率、登录页和 SSO 入口。通过远程转发冷启动时出现后台版本检查超时，重新打开后自动检查成功，集群内复测该请求 16 次均成功。 |
| 隔离回放 | 使用同一发布镜像和独立的 PostgreSQL、ClickHouse，通过 Agent API 投递模拟样本和诊断回执。诊断成功后仍越界的告警保持打开。复测只统计原容器，A 未改善、B 按观测恢复、C 缺测，人工关闭与恢复分开记录。9 轮各覆盖 502 条规则，第 501 条只触发一次。 |

现场没有启用的业务规则。测试规则、样本和任务只写入隔离库，测试 Pod 已清理。两类数据库的备份保存在同集群另一节点。三个节点都保留升级前后的镜像引用，回退命令已通过服务端预演。回退前须核对各节点本地镜像摘要和当前部署代次，仅回退 Deployment 历史无法恢复指向新镜像的滚动标签。

## 2026-12-28 拉取最新 main 并全组件升级（service 8ca33a8 / frontend 8afbc8b / ai 1d5b72b / agent 6cbdcaa）

- 同步：所有主业务仓与部署/根仓快进到远端最新 main（service `2ba7429` → `8ca33a8`：v0.9.0 后 6 个提交，含验证证据去重与跨节点诊断排除、原始样本清理批量上限、OpenAPI 错误 schema 与 SDK 发布契约校验；frontend `99c951d` → `8afbc8b`：v0.7.0 后补首次诊断离线任务卡、匿名计时与复测记录脚本及文档，无产品运行时改动；ai-service `2fe0e92` → `1d5b72b`：快速开始构建参数与 bash 3.2 变量修复，无运行时改动；manage-agent `d99c183` → `6cbdcaa`：采集器兼容测试与脚本变量修复，版本仍 0.6.0；deploy/根仓 `414fe06` → `58896d5`；manage-plugins 保持 v0.2.0 `b32677a`）。
- 升级前状态：43 现网 manage-service 实际已在 12-27 单独升级到 v0.9.0（`2ba7429`），但 `.deploy-state/service-release.json` 仍为 `f016a2c`；manage-frontend 同日已升级 v0.7.0（`99c951d`），基线仍为 `c3ec964`，当日 11:20 前端守护因基线未更新把线上回滚到 `c3ec964`（入口 `assets/index-229abcff.js`）。本轮统一升级到最新 main 并刷新四组件基线。
- 快照：升级前资源快照 `.deploy-state/43-upgrade-20261228/`（Deployment/DaemonSet/ConfigMap JSON 与 Pod 列表）；旧基线备份 `*-release-before-{8ca33a8,8afbc8b,1d5b72b,6cbdcaa}.json` 与镜像 `*-image-before-*.tgz`。
- 验证：manage-service、manage-agent、ai-service 全量 `go test -count=1 ./...` 通过；前端 `npm run test`（107 文件 / 834 用例）与 `npm run typecheck` 通过。
- 发布：
  - manage-service `8ca33a8`：按干净 git archive 树 `make build-linux-arm64`（注入 Version/Commit 并 verify），arm64 镜像导入三节点后滚动重启现有 Deployment（保持 43 现有 Deployment 拓扑，不应用仓库已改为 StatefulSet 的清单）；image config `sha256:0a38cc1b…`、Pod imageID `sha256:ac068d95…`、`:30897/version=8ca33a8`；`service-release.json` 保留 `database=postgres` / `db_service=manage-postgres`。
  - manage-frontend `8afbc8b`：`release-frontend.sh` 发布；image config `sha256:af762f3c…`，Pod imageID `sha256:656f5c9f…`，线上入口 `assets/index-71dfc427.js`、标记 chunk `ChatToastHost-67880889.js` 校验通过。
  - ai-service `1d5b72b`：交叉编译三件套 `0.3.0+1d5b72b`，仅导入镜像并滚动 Deployment（未 apply 仓库 `ai-service.yaml`，现网 `ai-service-config` 逐字节未变）；image config `sha256:170b50e5…`，Pod imageID `sha256:0ee0b625…`，`/api/v2/ai/health` status=ok、build.commit=1d5b72b。
  - manage-agent `6cbdcaa`（0.6.0）：`tuxbuddy/agent-builder:1.27-bash` 容器内从干净树编译静态主程序（Version=0.6.0 / Commit=6cbdcaa）与 manage-plugins v0.2.0 全部 10 插件，复用 Lynis 3.1.7；image config `sha256:f42513e1…`，三节点 Pod 同 imageID `sha256:8106c79a…`，`manage-agent -version`=0.6.0 (commit: 6cbdcaa)。
- 验收：核心 Pod Running（manage-service 2/2、manage-agent 3/3、manage-frontend 1/1、ai-service 1/1）；admin 登录成功、`/api/v1/projects` total=1、`/api/v1/agents` total=35、三节点 `agent_version=0.6.0` online；OIDC enabled=true（issuer `https://zeus.10.60.226.44.nip.io`）；`manage-service-config` / `ai-service-config` / `manage-nginx` 与升级前快照一致；近 3 分钟四组件日志 ERROR/FATAL/panic 均为 0；三项守护均 ok、failures=0。

## 2026-12-29 拉取最新 main 并全组件升级（service 96a18e8 / frontend 732add8 / ai 594f317 / agent 5f96642）

- 同步：所有主业务仓与部署/根仓快进到远端最新 main（service `8ca33a8` → `96a18e8`：33 个提交，含接警值班 incidents/duty/silence/delivery、Zeus SDK v0.2.0 统一登录与退出迁移、数据库连接预算、指标双层历史保留、仓库手工上传索引修复及 C04/C05/C06 回归测试；frontend `8afbc8b` → `732add8`：15 个提交，含接警队列/交班历史/目标对比、指标 rollup 清理延迟提示与 C06/C08 回放测试；ai-service `1d5b72b` → `594f317`：16 个提交，含 p1 接警建议与证据引用校验、B09 盲测校准及 MCP 配置保护/诊断临时文件清理；manage-agent `6cbdcaa` → `5f96642`：9 个提交，含原始制品下载守卫、打包配置替换校验与 C06/B02 测试；deploy/根仓 `762cfc7` → `d6a5f67`；manage-plugins 保持 v0.2.0）。
- 升级前准备：快照 `.deploy-state/43-upgrade-20261229/`（Deployment/DaemonSet/ConfigMap/Secret/Pod 列表与旧基线 `*-release-before-{96a18e8,732add8,594f317,5f96642}.json`）；PostgreSQL `pg_dump` 压缩备份 `manage-db.sql.gz`（99 张表）；用最新代码对现网 `manage-service-config` / `ai-service-config` 跑 `TestLiveYAMLStrict` 通过；在隔离 PostgreSQL 16 上恢复备份并运行新镜像完成迁移预演（99→106 张表，新增 `incidents` / `incident_events` / `duty_policies` / `alert_silences` / `alert_deliveries` / `verification_attempts` / `edge_plan_runs`，启动无错误）。
- 验证：manage-service、manage-agent、ai-service 全量 `go test -count=1 ./...` 通过（ai-service 四组件并行首轮出现一次未复现失败，单独复跑两轮全量通过）；前端 `npm run test`（112 文件 / 855 用例）与 `npm run typecheck` 通过。
- 发布：
  - manage-service `96a18e8`：干净 git archive 树 `make build-linux-arm64` 并 verify；arm64 镜像三节点导入后滚动重启现有 Deployment（保持 Deployment 拓扑）；image config `sha256:03fe030c…`、Pod imageID `sha256:763f5634…`、`:30897/version=96a18e8`；滚动迁移后 PG 表数 106，`service-release.json` 保留 `database=postgres` / `db_service=manage-postgres`。
  - manage-frontend `732add8`：`release-frontend.sh` 发布；image config `sha256:d925f91b…`，Pod imageID `sha256:1aa6ba54…`，线上入口 `assets/index-47ff7f34.js`、标记 chunk `ChatToastHost-8b40c27a.js` 校验通过。
  - ai-service `594f317`：交叉编译三件套 `0.3.0+594f317`，仅导入镜像并滚动 Deployment（未 apply 仓库清单）；image config `sha256:9bc292a9…`，Pod imageID `sha256:f4eb12c1…`，`/api/v2/ai/health` status=ok、build.commit=594f317。
  - manage-agent `5f96642`（0.6.0）：`tuxbuddy/agent-builder:1.27-bash` 容器内从干净树编译静态主程序（Version=0.6.0 / Commit=5f96642）与 manage-plugins v0.2.0 全部 10 插件，复用 Lynis 3.1.7；image config `sha256:5cfaf773…`，三节点 Pod 同 imageID `sha256:f2720a0b…`，`manage-agent -version`=0.6.0 (commit: 5f96642)。
- 验收：核心 Pod Running（manage-service 2/2、manage-agent 3/3、manage-frontend 1/1、ai-service 1/1）；admin 登录成功、`/api/v1/projects` 200、`/api/v1/agents` total=35、三节点 `agent_version=0.6.0` online；OIDC enabled=true（issuer `https://zeus.10.60.226.44.nip.io`）；`manage-service-config` / `ai-service-config` / `manage-nginx` 与升级前快照一致；近 3 分钟四组件日志 ERROR/FATAL/panic 均为 0；三项守护均 ok、failures=0。

## 2026-12-31 43 分布式部署 + 全组件最新 main 升级（service fc70e05 / frontend 96ed207 / ai e2cb6de / agent d5beb4f）

- 同步：各仓快进到远端最新 main（manage-service `96a18e8` → `fc70e05`：102 个提交，含值班周报/评审、telemetry 回执与跨副本指标对账、DB 连接池预算、迁移审计等；manage-frontend `732add8` → `96ed207`：61 个提交；ai-service `594f317` → `e2cb6de`：7 个提交，含 LLM_EXTRA_YAML 严格键校验与诊断证据校验；manage-agent `5f96642` → `d5beb4f`：159 个提交；deploy/根仓 `642774e` → `0d402e0`；manage-plugins 保持 v0.2.0）。
- 升级前准备：快照 `.deploy-state/43-distributed-20261231/`（Deployment/StatefulSet/DaemonSet/Service/PVC/PV/ConfigMap/Secret/Pod 列表）；PostgreSQL `pg_dump` 备份（106 表）；旧共享卷有效数据 artifacts/publish/ai-attachments 打包（sha256 `06bc9aea…`）；ai-data 备份；现网 YAML 过 `TestLiveYAMLStrict`；隔离 PostgreSQL 16 恢复备份并运行新镜像迁移预演（106→111 表，启动无错误）；旧基线与镜像备份 `*-before-{fc70e05,96ed207,e2cb6de,d5beb4f}.*`。
- 分布式拓扑迁移：
  - 停旧 manage-service Deployment，旧共享 PVC `manage-data` 保留作回滚；创建 `data-manage-service-0/1`（local-path 20Gi）并用临时 Pod 分别绑定 master01 / worker01，预灌 artifacts/publish/ai-attachments。
  - 删除旧 Deployment 后应用 `k8s/base/manage-service.yaml`：StatefulSet 2 副本 + headless Service + PDB（minAvailable=1）+ required hostname 反亲和；Pod 落到 master01 / worker01，各挂独立 PVC；`/version=fc70e05`，启动迁移后 PG 表数 111。
  - manage-redis：删除旧 Deployment（7.2.3），导入 `redis:8.12.2-alpine` 后应用 StatefulSet（preferred 反亲和）；Pod 落 worker02，服务恢复 Redis 连接与缓存键（44 个）。
  - manage-postgres：`--cascade=orphan` 重建 StatefulSet 以更新 podAntiAffinity（3 条 preferred）；重建过程中 Pod 被 StatefulSet 控制器重启一次（约 8 秒恢复，数据完整 111 表）。
  - 前端、ai-service、manage-agent 最新版本已先于拓扑迁移滚动完成；`manage-nginx` 更新为仓库最新配置（upstream zone、连接重试、error_page），`manage-service-config` / `ai-service-config` 逐字节未变。
- 验证：manage-service、manage-agent 全量 `go test -count=1 ./...` 通过；前端 `npm run test`（135 文件 / 1248 用例）与 `npm run typecheck` 通过；ai-service 在 macOS（darwin）有 2 个 wrapper 信号用例失败、Linux arm64 容器通过（见下 issue），其余测试通过。线上验收：admin 登录成功、`/api/v1/projects` 200、`/api/v1/agents` total=35（三节点 agent `0.6.0` online）、OIDC enabled=true（issuer `https://zeus.10.60.226.44.nip.io`）、ai health ok commit=`e2cb6de`、前端入口 `assets/index-e9219aaf.js`、PG 111 表、Redis PONG；新增 API（alert-duty、duty-weekly、incidents、telemetry-status、plugins、event-delivery-receipts、agent plugins/plugin-groups）双副本均 200 且响应一致；近 2 分钟四组件日志 ERROR/FATAL/panic 均为 0；三项守护均 ok、failures=0。
- 测试发现并提 issue：
  - 制品跨副本不一致：经副本 0 上传 artifact（id=16）在副本 0 下载 200、副本 1 下载 404 `Cannot open requested path`（元数据 200）；反向（id=17）同样；经非属主副本 DELETE 返回成功但文件仍留在属主 `/data/artifacts/objects/47/…` 成孤儿；同路径还影响 publish / AI 附件。已提 tuxbuddy/manage-service#180（关联 deploy#28）。
  - ai-service `TestWrapperScriptCleansTempFileOnSignal` 在 darwin 的 internal/diag/manage 与 internal/diag/tms 失败（wrapper did not stop after SIGTERM），Linux 容器通过；已提 tuxbuddy/ai-service#60。
- 边界：集群仅 3 个可调度节点，manage-postgres（PVC 钉在 worker02）、manage-redis、ClickHouse 仍在 worker02；manage-service 两副本已跨 master01 / worker01，PG 与 Redis 已具备反亲和配置；local-path RWO 限制下的跨节点高可用仍由 deploy#28 跟踪。旧 Deployment 已删除，回滚依据快照与旧 PVC `manage-data`。

## 2026-12-31 修复 manage-service#180 与 ai-service#60 并部署（service 783a24f / ai 0.3.0+b1d6ad7）

- 修复 manage-service#180（多副本 per-replica /data 跨副本文件）：
  - 新增 `internal/pkg/peerfs` 与 `/internal/peerfs/file` 内部端点：HMAC-SHA256 签名（AUTH_JWT_SECRET，±5 分钟时间戳），仅允许配置的 /data 根目录（artifacts / publish / ai-attachments / releases）；`STORAGE_PEER_DISCOVERY` 指向 headless Service 发现副本。
  - 文件下载/读取路径（artifacts、AI 附件、仓库发布树 `/repo`、release、分片合并）本地缺失时自动向 peer 拉取并原子缓存；删除 artifact / AI 附件 / 节点物料时广播所有副本；artifact 删除文件清理失败返回错误不再静默成功。
  - 更新 OpenAPI 与路由清单（新增 2 条内部路由）；新增单元测试覆盖 peer 拉取、越权路径拒绝、删除广播、签名/时钟校验；manage-service 全量 `go test -count=1 ./...` 通过；提交 `783a24f` 已推送 main。
  - 部署：image config `sha256:b0d5a0d4…`、Pod imageID `sha256:4436374c…`、`:30897/version=783a24f`；k8s/base/manage-service.yaml 增加 `STORAGE_PEER_DISCOVERY=manage-service-headless.manage.svc.cluster.local`，StatefulSet 两副本滚动完成，日志 `peerfs enabled`。
  - 线上验证：pod0 上传 artifact id=18，pod1 下载 200（28 字节，内容正确）；反向 id=19 从 pod0 下载 200；经非属主 pod1 删除 id=20 后属主 pod0 文件已消失；测试数据清理后 DB 行 0；未签名访问内部端点 403。
- 修复 ai-service#60（darwin wrapper 信号测试）：wrapper 改为后台执行 bash 载荷并 `wait`，TERM/INT/HUP trap 显式 kill 子进程后退出，EXIT 清理临时文件；macOS 重复 `go test -count=10 ./internal/diag/{manage,tms} -run TestWrapperScript` 通过，全量 `go test ./...` 通过；提交 `b1d6ad7` 已推送 main。
  - 部署：`0.3.0+b1d6ad7`（image config `sha256:b7b216a6…`、Pod imageID `sha256:f2917b89…`），`/api/v2/ai/health` status=ok、build.commit=b1d6ad7。
- 基线更新：`service-release.json` 保留 database/db_service/topology；旧镜像与基线备份 `*-before-{783a24f,b1d6ad7}.*`。
- 验收：核心 Pod 全部 Running（manage-service 2/2 跨 master01/worker01、PG/Redis/frontend 在 worker02、ai-service 在 worker01、manage-agent 3/3）；三项守护均 ok、failures=0；近 2 分钟四组件日志 ERROR/FATAL/panic 均为 0；issue #180 与 #60 均已关闭。

## 2026-12-31 发布 manage-service v0.10.0 与 ai-service v0.4.0 并部署 43

- manage-service v0.10.0：`VERSION` 0.9.0 → 0.10.0，`gen-changelog.sh --new v0.10.0` 生成 CHANGELOG，提交 `d5c25dc release: v0.10.0` 并打 tag `v0.10.0`；GitHub Actions release 流水线成功，Release 附件 build-manifest.json / checksums.txt / linux-amd64 / linux-arm64 齐全（https://github.com/tuxbuddy/manage-service/releases/tag/v0.10.0）。43 下载官方 `manage-service-linux-arm64` 并校验 SHA-256 后重建镜像滚动 StatefulSet：`/version=v0.10.0`（git_commit `d5c25dc…`），image config `sha256:deaac38b…`、Pod imageID `sha256:623ee2e8…`；基线更新（含 topology/database/version），旧版备份 `service-*-before-v0.10.0.*`。
- ai-service v0.4.0：tag `v0.4.0`（`b1d6ad7`），构建 Linux amd64/arm64 的 ai-service / diaglite / diagagent 与 checksums.txt，创建 GitHub Release（https://github.com/tuxbuddy/ai-service/releases/tag/v0.4.0）；43 使用同批 arm64 产物重建镜像滚动 Deployment：health status=ok、build.version=v0.4.0、commit=`b1d6ad7`，image config `sha256:0875d8fd…`、Pod imageID `sha256:24d3ca70…`；基线更新，旧版备份 `ai-*-before-v0.4.0.*`。
- 验收：manage-service-0/1 运行在 master01/worker01（StatefulSet 2/2），ai-service 1/1、frontend 1/1、PG/Redis/ClickHouse 1/1、manage-agent 3/3；三项守护均 ok、failures=0；登录与 `/api/v1/projects` 200。

## 2026-12-31 落地 deploy#28 PG/Redis/ClickHouse 跨节点高可用（v0.10.1）

- 方案与清单：新增 `docs/ha-storage.md`、`k8s/ha/postgres/cnpg-cluster.yaml`（CNPG `Cluster/manage-postgres`，3 实例，镜像 `ghcr.io/cloudnative-pg/postgresql:16.4`，local-path 10Gi/副本，required 反亲和，`manage-postgres-rw` 入口）、`k8s/ha/redis/manage-redis-ha.yaml`（3 副本 master/replica + Sentinel sidecar，headless `publishNotReadyAddresses: true`，emptyDir，PDB minAvailable 2）、`k8s/ha/clickhouse/clickhouse-ha.yaml`（3 副本 ReplicatedMergeTree + 内置 Keeper，local-path 20Gi/副本，PDB minAvailable 2，Service `clickhouse` 指向 `app: clickhouse-ha`）。`k8s/base/manage-service.yaml` 切换为 `DB_HOST=manage-postgres-rw` 与 `REDIS_SENTINEL_ADDRS`/`REDIS_MASTER_NAME`；CI `scripts/ci/check-k3s43.py` 同步更新并新增三组件 HA 清单断言，本地校验通过。
- 代码/镜像：manage-service Redis Sentinel 支持提交 `ad461f1`，发布 v0.10.1（`5bcc531` tag `v0.10.1`）；CNPG operator `1.31.0` 已安装到 `cnpg-system`；PostgreSQL 镜像经 `ghcr.nju.edu.cn` 拉取后导入三节点（直连 ghcr.io 超时）。
- 迁移：短维护窗口停 `manage-service`（约 15:04–15:10 CST）→ 旧 PG 最终 `pg_dump` 恢复到 CNPG 主库（过滤 pg_dump 17 的 `\restrict`/`\unrestrict` 元命令；111 表 owner=manage，应用用户经 `manage-postgres-rw` 连接验证）→ ClickHouse 旧库 `msg_etl.manage_*` 按最新时间戳增量补齐并修补复制窗口迟到数据（metrics 06:47 分钟 4067 行、plugin_data 06:48–06:50 共 1130 行；`latest` OPTIMIZE FINAL 后新旧 FINAL 计数一致 12,410；其余计数差异为 TTL 168h 边界旧表未及时清理的过期行）→ 切换 `clickhouse` Service → 改回 `manage-service` 2 副本并验证 `/version=v0.10.1`、`/health` 200、登录与 `/api/v1/projects` 200、Redis Sentinel 日志 `redis connected`、PG 12 条 manage 连接、新 CH 时间戳持续前进。旧 `manage-postgres`/`manage-redis`/`clickhouse` StatefulSet 缩容为 0，保留旧 PVC（`data-manage-postgres-0`、`data-clickhouse-0`）回滚；快照在 `.deploy-state/43-ha-20261231/`。
- 基线：`service-release.json` 更新为 v0.10.1 / `5bcc531` / `db_service=manage-postgres-rw` / `topology=statefulset-2-replica`，`service-image.tgz` 更新，移除 `service.lock`，`watch-service.sh --once` rc=0；旧版备份 `service-*-before-v0.10.1.*`。
- 故障演练：PG 删除主 Pod `manage-postgres-1` 约 14s 切换到 `manage-postgres-2`（worker01），3/3 healthy、`/api/v1/projects` 200；CH 删除 `clickhouse-ha-0` 后其余副本与 Keeper 维持，Pod 自动重建 2/2，三副本 `system.replicas` 3/3 active、queue_size=0，经 Service 查询正常；Redis 主 Pod 删除演练此前完成（修正 `start-redis.sh` 防脑裂后 ha-1 master、ha-0/ha-2 slave，Sentinel 指向正确）。

### 继续测试部署（2026-12-31 下午，HA 回归与缺陷修复）

- 生产路径 Redis 演练：删除 master Pod `manage-redis-ha-1`，Sentinel 将 `manage-redis-ha-0` 提升为 master，三节点 Sentinel 视图一致；ha-1 自动重建为 slave（约 17s）；演练期间 health/login 连续 12/12 返回 200，Projects/Agents 200，应用日志仅出现瞬时 redis 连接重试后恢复。
- PG 演练：删除副本 `manage-postgres-1` 后约 12s 自动重建并追平（3/3，login 6/6=200）；删除主库 `manage-postgres-2` 并每秒探测，t+3 恢复登录 200（t+1 500、t+2 000 两次瞬时失败），health 15/15=200，新主库 `manage-postgres-1`，集群 3/3 healthy。
- ClickHouse 缺陷修复：删除 `clickhouse-ha-1` 重建时发现 keeper 容器崩溃（root 进程与 clickhouse 属主数据目录不一致，`MISMATCHING_USERS_FOR_PROCESS_AND_DATA`），故障期间探针 30/30 成功（其余 2 副本可用）。修复 `k8s/ha/clickhouse/clickhouse-ha.yaml`：initContainer 挂载 data 卷 `chown -R 101:101 /var/lib/clickhouse/keeper`，keeper 容器设置 `securityContext.runAsUser/runAsGroup=101`、`runAsNonRoot: true`；CI 增加对应断言。滚动更新后三 Pod 运行 keeper uid=101、0 重启；再次删除 `clickhouse-ha-0`，探针 20/20 成功，重建 2/2、0 重启；经 Service HTTP 写入测试行后三副本可见，清理后均 0；`system.replicas` 15/15 active、queue_size=0。
- manage-service 滚动更新回归：`kubectl rollout restart sts/manage-service` 期间 health 38/38、login 38/38 均为 200，`/version=v0.10.1`，`watch-service.sh --once` rc=0。
- 最终状态：PG 3/3 healthy；Redis 3/3（ha-0 master、ha-1/ha-2 slave）；ClickHouse 3/3（15/15 active、queue 0）；manage-service 2/2；旧单机 sts 仍为 0；应用 health/frontend/projects/agents 均 200；CI 通过。

## 2026-12-31 修复 manage-service#165 并发布 v0.10.2

- 修复 #165：`internal/app/repository/storage_nodes.go` 的 `pushRepositoryToNode` 与 `copyTree` 两个 `filepath.Walk` 回调内去掉延迟到遍历结束才执行的 `defer Close`，改为每轮显式关闭文件（含错误路径）；新增 `TestPushRepositoryToNodeClosesEachFile` 以 80 文件目录验证遍历上传过程中 fd 峰值增长受控（<20）。提交 `691e963`。
- 发布：`VERSION` 0.10.1→0.10.2，`gen-changelog.sh --new v0.10.2`，release 提交 `4e6243e`，tag `v0.10.2` 已推送；GitHub Actions release 流水线成功，Release 附件 build-manifest.json / checksums.txt / linux-amd64 / linux-arm64 齐全。
- 校验：`go test -count=1 ./...` 全量通过；部署 CI `check-k3s43.py` 通过。
- 43 部署：本地 `make build-linux-arm64 VERSION=v0.10.2` 生成 arm64 产物（62M）并构建镜像（config `sha256:02959d48…`）；三节点导入后 `rollout restart sts/manage-service` 完成，2 副本就绪（master01/worker01）；`/version` 返回 `v0.10.2` / git_commit `4e6243e`，`/health` 200，登录与 `/api/v1/projects`、`/api/v1/agents` 200，近 2 分钟日志 ERROR/FATAL 0。
- 基线：`service-release.json` 更新为 v0.10.2 / 4e6243e / Pod imageID `sha256:a88a3402…` / db_service `manage-postgres-rw`，`service-image.tgz` 更新；旧版备份 `service-*-before-v0.10.2.*`；`service.lock` 无残留，`watch-service.sh --once` rc=0。
- 收尾：关闭 issue #165。

## 2026-12-31 分布式 manage-service 弹性扩缩容与数据上报深度测试（v0.10.3/v0.10.4）

- 测试用例与结果：`.deeptest/elastic-20261231/`（`测试用例.md`、`测试报告-20261231.md`、`ec-results.json`、`rd-results.json`、`cr-results.json`）。
- 首轮在 v0.10.2 上发现缺陷：制品上传落到 pod-2（本地 PVC）后缩容 3→2 移除 pod-2，从 pod-0/pod-1 下载返回 404；根因是 peerfs 仅按需拉取（EnsureLocal）/删除广播，写入未复制到其他副本，弹性缩容会丢失唯一持有点的文件。
- 修复（manage-service 提交 `50b1db9`）：peerfs 新增写穿复制 `Replicate` 与 `PUT /internal/peerfs/file`（HMAC 签名、临时文件原子替换、`POD_IP` 跳过自身）；制品 CAS 保存（含 agent 制品）与分片上传完成后主动复制到所有可达副本；`k8s/base/manage-service.yaml` 增加 `POD_IP` downward API 环境；新增 peerfs/artifact 复制测试。全量 `go test ./...` 通过。
- 发布：v0.10.3（release `b358eb4`，修复）；因新增 PUT 路由未同步契约导致 CI 契约测试失败，补生成 `docs/routes.json`/`docs/openapi.json`/`docs/PARITY.md`（提交 `8adcdc2`）并发布 v0.10.4（release `0f6603d`）。v0.10.4 CI 与 Release 流水线均 success，Release 附件齐全。
- 重跑结果（v0.10.3 代码；v0.10.4 同代码+契约文档）：
  - EC 8/8：2→3→2→1→2 弹性循环正常；第 3 副本落 worker02、PVC Bound；1→2 复用 data-manage-service-1（UID 不变）；2→3→2→1→2 全程探测 47/47 health=200、47/47 login=200；PG 3/3、Redis 1主2从、CH 15/15 active，Pod 0 重启。
  - RD 12/12：指标批次 10 条三副本一致（sum=55）；host 批次跨副本重放 deduplicated=5 不重复；插件 zlib protobuf 3 行+2 投影+latest 3 行正确；同 upload ID 同 payload rows=0、不同 payload 409；非法入参 400/404/401；跨副本 Token/Cookie 200；查询 API 三副本一致。
  - CR 6/6：3 副本并发各 100 样本=300 行无丢失；并发重放合计 inserted=4/dedup=4；持续上报缩容 3→2→1 共 166 批全部 200 且每批 5 行精确入库；扩容 2→3 共 85 批全部成功且新 pod-2 可写；修复后 pod-2 上传制品缩容后 pod-0/1 下载 SHA256 一致、删除后 404；3→2→3 重建 PVC UID 不变、历史指标/插件/制品可读。
- 43 部署：v0.10.3 临时验证后部署 v0.10.4；当前 `/version=v0.10.4`（git_commit `0f6603d`，image config `sha256:8894603f…`、pod imageID `sha256:61c10261…`），manifest 已含 `POD_IP`；v0.10.4 复验：pod-2 上传制品 28 → 缩容 3→2 → pod-0/1 下载 SHA256 一致（9332a34e5244）→ 删除后 404。基线更新，旧版备份 `service-*-before-v0.10.4.*`；2 副本 2 端点、health/frontend 200、watch-service rc=0。
- 清理：测试 agent/制品/CH 指标/插件数据/回执全部清理（三 CH 副本测试数据 0，PG 测试 agent/artifacts 0）；最终 2 副本（master01/worker01）。

