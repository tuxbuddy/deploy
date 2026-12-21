# M5 现网灰度：自助升级（self-update）

> 前置：`manage-agent` #41/#45、`manage-service` #14 已合并到各自 main。
> 本手册的每条命令都来自仓内既有脚本或其头部注释，执行前按实际地址替换 `<...>` 占位符。

## 1. 构建 agent 二进制（linux/arm64 静态，含版本注入）

agent 依赖 cgo（sqlite），本机没有 arm64 交叉工具链 —— 用仓内既有的 `Dockerfile.agent-builder`
（gcc/musl 已固化在镜像层，用法见其头部注释）：

```bash
cd deploy
docker build --platform linux/arm64 -f Dockerfile.agent-builder -t tuxbuddy/agent-builder:1.25 .
docker run --rm --platform linux/arm64 \
  -v "$PWD/../manage-agent":/build -w /build \
  -v "$PWD/../bin":/out -v manage-go-mod-cache:/go/pkg/mod \
  tuxbuddy/agent-builder:1.25 \
  go build -trimpath -tags osusergo,netgo \
  -ldflags "-s -w -extldflags -static -X github.com/tuxbuddy/manage-agent/internal/version.Version=0.3.0" \
  -o /out/manage-agent-linux-arm64 ./cmd/manage-agent
```

版本号按实际发布改；amd64 同理（`--platform linux/amd64` + 对应产物名）。
产物自检：`file ../bin/manage-agent-linux-arm64` 应为 `ELF 64-bit LSB ... ARM aarch64`，`STATIC` 构建不依赖 libc。

## 2. 部署控制面新版本（清单/直链/上报端点）

```bash
cd deploy
scripts/release-service.sh                       # 交叉编译 → arm64 镜像 → 三节点导入 → 重启 → 登录校验
kubectl -n manage rollout status deploy/manage-service

# 端点上线判据：返回「没有清单」的业务 404，而不是鉴权 401 或路由 404
curl -s http://<控制面地址>:18080/api/v1/agent-releases/manifest?channel=stable
```

## 3. 发布一个版本

```bash
cd deploy
SELFUPDATE_ADMIN_PASSWORD=<admin口令> scripts/release-selfupdate.sh \
  --binary ../bin/manage-agent-linux-arm64 --version 0.3.0 --arch arm64 \
  --base-url http://<控制面地址>:18080 \
  --key ~/.agent-release/release.pem \
  --pubkey-out ../bin/release-keys.pem \
  --min-agent-version 0.2.0 --notes "M5 灰度"
```

私钥离线保管（`openssl genpkey -algorithm ed25519 -out release.pem` 生成，**不要入库**）；
`--pubkey-out` 导出的公钥就是各节点 `self_update.keys_file` 要的文件。
脚本五步：登录 → 上传制品 → 签名（`manage-agent/cmd/agent-releasesign`，与验签同一份代码）→ 发布清单 → 公开回读校验。

## 4. 灰度一：k3s43 集群节点 —— 验证「容器形态拒绝」

先把含 self-update 的 agent 镜像构建并导入集群（构建自 manage-agent 合并后的 main）：

```bash
cd deploy
scripts/build-images.sh                          # 含 manage-agent 镜像，导入三节点

# pin 到单节点验证（DaemonSet 无法只跑一台，用 nodeSelector 临时钉住）
kubectl -n manage patch ds manage-agent -p \
  '{"spec":{"template":{"spec":{"nodeSelector":{"kubernetes.io/hostname":"<节点名>"}}}}}'
kubectl -n manage rollout status ds manage-agent
```

**断言（三条全中才算过）**：

```bash
# 1) journal 有 deferred 事件、原因为容器环境（节点上，hostPath）
cat /opt/manage-agent/data/selfupdate/journal.jsonl
#    期望：{"event":"deferred","detail":"container environment (...): upgrade must go through image rollout"}

# 2) 镜像版本不变（没被“自更新”换掉）
kubectl -n manage exec ds/manage-agent -- manage-agent -v

# 3) 二进制未被替换：与镜像内原始文件一致
kubectl -n manage exec ds/manage-agent -- sh -c "ls -l /usr/local/bin/manage-agent"
```

验完摘掉 pin、全量滚动恢复：

```bash
kubectl -n manage patch ds manage-agent --type=json -p '[{"op":"remove","path":"/spec/template/spec/nodeSelector"}]'
kubectl -n manage rollout status ds manage-agent
```

## 5. 灰度二：1 台 Kylin 裸机 —— 验证完整链路

**a) bootstrap（只做一次）**：现网裸机跑的是没有 self-update 能力的旧版，先用既有 fleet 脚本
把 0.3.0 装上去（保持 agent_id 不变）：

```bash
cd deploy
bash scripts/upgrade-agent-fleet.sh inventory --hosts hosts/agent-fleet.txt   # 只读，确认 systemd 形态
bash scripts/upgrade-agent-fleet.sh upgrade --host <节点IP> --binary ../bin/manage-agent-linux-arm64 --yes
bash scripts/upgrade-agent-fleet.sh verify   --host <节点IP>
ssh <节点IP> "manage-agent -v"    # → 0.3.0
```

> `inventory` 必须先跑：确认目标是 systemd 直装形态，别对 DaemonSet 节点执行（手册 §4 的节点不适用本节）。

**b) 发布 0.3.1**（§1 构建改版本号 → §3 发布 `--version 0.3.1`）。

**c) 观察自升级（不 SSH、不下发任务 —— 这正是被验证的能力）**：

```bash
ssh <节点IP> 'tail -f /opt/manage-agent/data/selfupdate/journal.jsonl'
# 期望顺序：fetched → selected → downloading → replaced →（systemd 拉起后）succeeded
ssh <节点IP> "systemctl show manage-agent -p ActiveEnterTimestamp; manage-agent -v"
# 期望：重启时间点更新，版本 0.3.1
ssh <节点IP> "journalctl -u manage-agent --since '-5 min' | grep 'self-update events reported'"
# 期望：补报计数 > 0（事件已回到控制面）
```

**d) 控制面入库核验**：`agent_self_update_events` 表应出现该 agent 的 `replaced` / `succeeded` 等事件
（`sqlite3/data.db "select event,count(*) from agent_self_update_events group by event"` 或直接看控制台库）。

## 6. 故障注入（每步断言：版本不变 + journal 有拒绝事件 + 心跳不断）

| 注入 | 做法 | 期望事件 |
|---|---|---|
| sha256 被篡改 | 手工改控制面 `RELEASE_DIR/manifest-*.json` 里某条 `sha256` 一位 | `verify_failed` |
| 签名被篡改 | 同上改 `signature` 一位 | `signature_rejected` |
| 非 ELF 制品 | 把文本文件按同名上传到制品直链 | `verify_failed`（形状校验） |

注入后把清单重新用 §3 发布一遍即可恢复（发布是覆盖式的）。

## 7. 回滚与熔断

- **自动回滚**已在链路内：启动自检失败 / 崩溃循环（attempts ≥ 2）→ 自动换回 `manage-agent.prev`，
  并把该版本写进 `<data_dir>/selfupdate/blocked.json`（同版本不再自动重试）；
- **紧急手工回滚裸机**：`ssh <节点> "cp /opt/manage-agent/manage-agent.prev /opt/manage-agent/manage-agent && systemctl restart manage-agent"`；
- **解除熔断**：删掉 `blocked.json` 里对应条目（运维显式动作，防止自动重试循环）。

## 8. 验收 checklist（对齐规格 §13.4）

- [ ] 控制面新端点上线（回读返回业务 404「no manifest published」）
- [ ] 发布脚本五步全绿，回读校验通过
- [ ] 集群节点：`deferred` 事件 + 镜像版本不变 + 二进制未替换（§4 三条断言）
- [ ] 裸机：0.3.0 → 0.3.1 全自动完成（journal 四事件 + `succeeded` + `-v` 变化 + 心跳不断）
- [ ] 裸机事件在控制面 `agent_self_update_events` 可见
- [ ] 三类故障注入全部被拒且版本不变（§6）
- [ ] （可选）断开控制面若干轮 → 恢复后事件按偏移补报齐全且不重复（服务端幂等）
