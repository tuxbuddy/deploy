# 开发与发布（本仓库）

本仓库只含部署物与文档；代码在 manage-service / manage-agent / manage-frontend 三个兄弟仓库。

## 目录速览

```
docker/          compose + .env.example
k8s/manage/      Helm chart（values 驱动）
configs/ nginx/  三种部署共用的单一配置来源
scripts/         构建镜像 / 装机 / 备份 / 同步与生成脚本 / CI 自测
website/         VuePress 文档站（发布到 GitHub Pages）
docs/            文档源（网站 guide/ 由它同步）
```

## 日常校验（改完必跑）

```bash
shellcheck scripts/*.sh scripts/ci/*.sh
bash scripts/ci/selftest.sh      # bash -n、错误路径、stdout 纪律；本机 macOS 即 bash 3.2 基线
cd docker && docker compose config >/dev/null   # 需 .env（必填项可用占位值）
cd ../website && npm run build   # 含文档同步与空链接检查
```

CI（GitHub Actions）跑同一套断言 + 多发行版容器 E2E + chart lint/template。

### 中继全链路演练（dispatch-only）

四节点真实进程链演练不进 PR 门禁，需要手动触发 GitHub Actions → `relay-fullchain`
（`mode=smoke|failover|perf|all`，perf 可配 `streams`/`duration`）；本地直接运行：

```bash
bash scripts/e2e/relay-fullchain.sh --mode smoke        # 也支持 failover / perf / all
```

要求 docker + compose v2 + curl + python3 + openssl（perf 另需 go）；产物落在
`scripts/e2e/relay-out/<时间>-<mode>/`（已忽略入库）。细节见 [docs/relay.md](relay.md) 第 7.1 节。

### 脚本约定

`set -euo pipefail`；stdout 只出数据，日志/报错一律 stderr；固定退出码；幂等可重跑。Bash 3.2 兼容：变量后紧跟非 ASCII 字符时必须写 `${var}`（bash 3.2 会把后续 UTF-8 字节吞进变量名）。

## 文档与网站

- 文档源在仓库根 `docs/*.md`；**改文档不需要碰 website/**——网站构建时自动同步；
- 手写页面在 `website/docs/{user-guide,reference}`；
- 数据模型 / API 总览是生成页：manage-service 变更后 `./scripts/gen-reference.sh`（需要兄弟仓库）并提交产物；
- 配置/代理变更：`configs/`、`nginx/` 是唯一来源，`./scripts/sync-k8s-configs.sh` 同步进 chart；
- 预览：`cd website && npm run dev`（http://localhost:8080/manage/）；
- 发布：push 到 main，`pages` workflow 自动构建部署到 <https://tuxbuddy.github.io/manage/>。

## Helm chart 发版

```bash
# 1. 改 k8s/manage/Chart.yaml 的 version
# 2. 本地验证
helm lint k8s/manage
# 3. 提交并打 tag（发布 job 自动打包推送 OCI）
git tag chart-v0.2.0 && git push origin chart-v0.2.0
# 4. 用户侧安装/升级
helm install manage oci://ghcr.io/tuxbuddy/charts/manage --version 0.2.0
```

## 镜像构建

```bash
./scripts/build-images.sh --push                # 本机架构
REGISTRY=ghcr.io/tuxbuddy TAG=v1.2.0 ./scripts/build-images.sh --push --multi-arch
# VERSION/COMMIT 自动取兄弟仓库 git describe；对应改 k8s/manage/values.yaml 的 image.*Tag
```

## 兄弟仓库联动

| 变更 | 需要做的 |
| --- | --- |
| manage-service 新增路由/表 | `./scripts/gen-reference.sh` → 提交 reference/ 产物 |
| 配置项/代理 | 改 `configs/` `nginx/` → `sync-k8s-configs.sh` |
| 新增部署形态 | compose profile ↔ chart Component/values 保持一一对应 |
