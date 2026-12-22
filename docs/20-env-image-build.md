# 20 环境镜像构建与滚动升级（Docker Hub 不可达时）

20 环境（prod-home）在 2026-12-21 出现 `registry-1.docker.io` 与 `proxy.golang.org` 超时、仅 `goproxy.cn` 与 `docker.m.daocloud.io` 可达的网络状况。本文记录当时实际用于构建、发布 ark / manage-service / ai-service 镜像的步骤，以及快照、滚动升级、回滚与复核流程。部署记录见 [20-deploy-log.md](20-deploy-log.md)。

20 环境从 2026-12-22 起使用 [Manage 与 Ark 的 Zeus 单点登录](20-zeus-sso.md)。升级前端前核对 `VITE_AUTH_MODE=cookie` 和 `VITE_ARK_CONSOLE_ORIGIN`，保留两个应用的证书信任、客户端 Secret 引用和原始 Host 端口。升级后按手册复测。

## 1. 交付前确认网络与基础镜像

- `curl -m 8 https://registry-1.docker.io/v2/` 超时 ⇒ Docker Hub 不可达；`curl -m 8 https://docker.m.daocloud.io/v2/` 返回 401 属正常（可拉取）。
- 从 daocloud 镜像源拉基础镜像并本地打上 Dockerfile 期望的名字：

```sh
docker pull docker.m.daocloud.io/library/golang:1.27-alpine && docker tag docker.m.daocloud.io/library/golang:1.27-alpine golang:1.27-alpine
for b in alpine:3.21 alpine:latest alpine:3.25; do
  docker pull "docker.m.daocloud.io/library/$b" && docker tag "docker.m.daocloud.io/library/$b" "$b"
done
```

- 节点均为 arm64（`kubectl --context prod-home get nodes -o custom-columns=NAME:.metadata.name,ARCH:.status.nodeInfo.architecture`），镜像必须 `linux/arm64`。
- Harbor 凭据已在本机 Docker Desktop 的 credential store（`docker pull 10.10.10.253:50080/tuxbuddy/ark:ark-<旧tag>` 可验证）；`~/.docker/daemon.json` 的 `insecure-registries` 已含 `10.10.10.253:50080`。

## 2. 构建路径

### 路径 A：Dockerfile 全量构建（镜像源 + Go 代理）

- 基础镜像按 §1 备好后，直接 `docker buildx build --platform linux/arm64 -t <registry>/<name>:<tag> --push <context>`。
- manage-service 的 Dockerfile 声明了 `ARG GOPROXY / GOSUMDB`：传 `--build-arg GOPROXY=https://goproxy.cn,direct --build-arg GOSUMDB=off`。
- ark 与 ai-service 的 Dockerfile 没声明 GOPROXY：在构建上下文放一份临时 Dockerfile 副本，在 builder 阶段加 `ENV GOPROXY=https://goproxy.cn,direct`（不改仓内 Dockerfile）。`RUN go mod download` 首次可能需要数分钟；若过慢改用路径 B。

### 路径 B：本机交叉编译 + 精简运行时 Dockerfile（2026-12-21 实际采用）

在工作区根目录准备临时构建上下文（例如 `/tmp/img-build/<name>/`），只放二进制与 Dockerfile，不污染仓库：

```sh
# ark
(cd ark && CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build -trimpath -ldflags="-s -w" -o /tmp/img-build/ark/ark ./cmd/ark)
# manage-service
(cd manage-service && CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build -trimpath \
  -ldflags "-s -w -X github.com/oekit/core/version.Version=<describe> -X github.com/oekit/core/version.BuildCommit=<sha>" \
  -o /tmp/img-build/manage-service/server ./cmd/server)
# ai-service（三个二进制）
(cd ai-service && CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build -trimpath \
  -ldflags "-s -w -X main.version=<describe> -X main.commit=<sha>" -o /tmp/img-build/ai-service/ai-service ./cmd/server && \
  CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build -trimpath -o /tmp/img-build/ai-service/diaglite ./cmd/diaglite && \
  CGO_ENABLED=0 GOOS=linux GOARCH=arm64 go build -trimpath -o /tmp/img-build/ai-service/diagagent ./cmd/diagagent)
file /tmp/img-build/*/* | head   # 期望：ELF 64-bit LSB executable, ARM aarch64, statically linked
```

运行时 Dockerfile（与各仓 Dockerfile 的最终阶段等价）：

- ark（`FROM alpine:3.21`；`WORKDIR /app`；`RUN mkdir data && chown 10001:10001 data`；`COPY ark /app/ark`；`USER 10001:10001`；`ENV ARK_ADDR=0.0.0.0:18086`；`EXPOSE 18086`；`ENTRYPOINT ["/app/ark"]`）
- manage-service（`FROM alpine:latest`；`RUN apk --no-cache add ca-certificates tzdata`；`WORKDIR /app`；`COPY server ./server`；`COPY configs ./configs`（从仓内 `configs/` 复制）；`ENV SERVER_HOST=0.0.0.0 SERVER_PORT=18080 LOG_LEVEL=info APP_NAME=manage-service`；`EXPOSE 18080`；`CMD ["./server"]`）
- ai-service（`FROM alpine:3.25`；`RUN apk --no-cache add ca-certificates tzdata && addgroup -S ai && adduser -S ai -G ai && mkdir -p /var/lib/ai-service && chown ai:ai /var/lib/ai-service`；`COPY ai-service diaglite diagagent /usr/local/bin/`；`USER ai`；`WORKDIR /var/lib/ai-service`；`EXPOSE 18000`；`ENTRYPOINT ["ai-service"]`）

## 3. 构建、推送与取 digest

```sh
REG=10.10.10.253:50080/tuxbuddy
docker buildx build --platform linux/arm64 -t $REG/ark:ark-<sha> --push /tmp/img-build/ark
docker buildx build --platform linux/arm64 -t $REG/manage-service:ark-<sha> --push /tmp/img-build/manage-service
docker buildx build --platform linux/arm64 -t $REG/ai-service:ark-<sha> --push /tmp/img-build/ai-service
```

- push 末尾会打印 `<repo>:<tag>@sha256:<digest>`，把 digest 记下来用于下一步（也可 `docker image inspect <repo>:<tag> --format '{{index .RepoDigests 0}}'`）。
- 命令里用 `--platform linux/arm64`；不加平台参数时 Docker Desktop（arm64 主机）默认也会产出 arm64。
- 增量重建（2026-12-22 manage-service 修复采用，最省事）：从 Harbor 拉现网镜像 digest 作基础层（自带 alpine/ca-certificates/tzdata/configs 与 ENV/CMD），只在构建上下文里 `FROM 10.10.10.253:50080/tuxbuddy/<name>@sha256:<当前 digest>` + `COPY <binary> <原路径>`，`docker buildx build --platform linux/arm64 -t $REG/<name>:<tag> --push` 即可；不依赖 Docker Hub 基础镜像或 apk 网络，前提是本次只换二进制、配置未变。

## 4. 升级前快照

```sh
D=.deploy-20/context-<date>; mkdir -p "$D" && chmod 700 "$D"
kubectl --context prod-home get deploy ark -n ark -o json > "$D/ark.json"
kubectl --context prod-home get deploy manage-service -n manage -o json > "$D/manage-service.json"
kubectl --context prod-home get deploy ai-service -n manage -o json > "$D/ai-service.json"
kubectl --context prod-home get pod -n ark -o wide > "$D/pods-before.txt"
kubectl --context prod-home get pod -n manage -o wide >> "$D/pods-before.txt"
kubectl --context prod-home exec -n ark deploy/ark -- cat /app/data/ark.db > "$D/ark-before.db"
```

## 5. 滚动升级（按 digest）

```sh
kubectl --context prod-home set image deploy/ark ark=$REG/ark@sha256:<digest> -n ark
kubectl --context prod-home set image deploy/manage-service manage-service=$REG/manage-service@sha256:<digest> -n manage
kubectl --context prod-home set image deploy/ai-service ai-service=$REG/ai-service@sha256:<digest> -n manage
kubectl --context prod-home rollout status deploy/ark -n ark --timeout=180s
kubectl --context prod-home rollout status deploy/manage-service -n manage --timeout=180s
kubectl --context prod-home rollout status deploy/ai-service -n manage --timeout=180s
```

- 用 `@sha256:...` 固定摘要，不用可被覆盖的同名 tag。
- manage-service 是 `Recreate`，启动迁移可能耗时 1.5–3 分钟（2026-12-21 实测慢 SQL：`DELETE FROM instance_plugin_data ...` 约 87s、`SELECT count(*) FROM metric_samples WHERE ts_unix = 0` 约 13s）。`rollout status` 超时不要立刻回滚，先看 Pod 日志的 `running startup migration`。
- 滚动期间若恰逢 Ark 的 5 分钟同步周期，会打一条 `host sync failed error=manage request failed`，下个周期自动恢复。

### 升级后复核

```sh
kubectl --context prod-home get deploy -n ark -o wide
kubectl --context prod-home get deploy -n manage -o wide      # 三 Deployment 1/1 Running
curl -s -m 8 http://10.10.10.20:30998/health                  # {"code":0,...,"status":"ok"}
kubectl --context prod-home logs -n ark deploy/ark --tail=50  # host sync complete total=7 ... unchanged=7
```

再用管理员登录 manage-service，`GET /api/v1/projects/1/instances/7/asset-context` 应为 `linked`（环境 `k3s20`）。

### 常用开关

- Ark 上下文白名单：`kubectl set env deploy/ark -n ark ARK_CONTEXT_PROJECTS=1`（临时多放一个部门可 `1,2`，用完改回）。
- 关闭归属摘要：`kubectl set env deploy/manage-service -n manage ARK_CONTEXT_URL-`（返回 `disabled`）；恢复：`kubectl set env deploy/manage-service -n manage ARK_CONTEXT_URL=http://ark.ark.svc.cluster.local`。
- 临时停 Ark：`kubectl scale deploy/ark -n ark --replicas=0`（保留 PVC、Secret、Zeus 客户端）；恢复 `--replicas=1`。

## 6. 回滚

- 镜像：`kubectl --context prod-home set image deploy/<name> <container>=<repo>@sha256:<旧 digest> -n <ns>`（旧 digest 取自 §4 的 Deployment JSON）。
- 数据：用 `ark-before.db` 覆盖前先缩容停止同步，恢复后确认人工编辑未丢失；第二轮新增的 `sync_batch` / `sync_batch_relation` 表是加法迁移，旧镜像兼容。
