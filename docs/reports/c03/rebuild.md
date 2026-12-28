# C03 · 发行输入和镜像复核

**2026-12-28 UTC。两组服务镜像均未通过原锁校验。** 不能签发、分发或用新值替换锁。已合入的 [A10 单机记录](../../panel-recovery.md) 保留当时的结果。以下复核未产生可安装的新包。

## 同一套输入能重建到哪一步

[本次输入](inputs.json) 给出两个版本、11 组仓库与模块的引用和归档摘要、8 份发布附件的 URL、字节数与 SHA-256、8 份本仓输入文件的摘要。测量时间为 12:42:56 UTC。历史发布标签解析到 [e45eb76](https://github.com/tuxbuddy/deploy/commit/e45eb76b3685fcae51302e48db426e48d9cb42a9)。本地 Git 引用和归档比对 11/11，按公开地址重新下载校验 8/8。候选宿主与插件另按源码核对，没有将它们计作已发布的二进制。两个控制台的配置摘要与锁一致，打包脚本在校验服务镜像时已拒绝，不能推断控制台全部导出层通过。

| Linux arm64 检查 | 历史重建 0.4.2-replay.1 | 候选 0.4.3-rc.1 |
| --- | --- | --- |
| 服务端配置锁 | `8404af521ea4` | `fada6cac1ee4` |
| 直接拉取历史 Alpine 描述符 | [未找到](https://github.com/tuxbuddy/deploy/actions/runs/52295289393/job/161728506515) | [未找到](https://github.com/tuxbuddy/deploy/actions/runs/52295289393/job/161728507184) |
| 核对等价 OCI 输入，默认 BuildKit 0.20.2 | [b6df1d7e0f6a，拒绝](https://github.com/tuxbuddy/deploy/actions/runs/52296055583/job/161731030058) | [0b408596c6c5，拒绝](https://github.com/tuxbuddy/deploy/actions/runs/52296055583/job/161731030492) |
| 相同 OCI 输入，BuildKit 0.34.2 | [c131419f2bdc，拒绝](https://github.com/tuxbuddy/deploy/actions/runs/52296576467/job/161732764106) | [7b57677111f6，拒绝](https://github.com/tuxbuddy/deploy/actions/runs/52296576467/job/161732764553) |
| 仅诊断，导出时统一时间 | [f3b1f379c3ba，两次一致](https://github.com/tuxbuddy/deploy/actions/runs/52299700784/job/161743238697) | [09a4c0c6d50c，两次一致](https://github.com/tuxbuddy/deploy/actions/runs/52299700784/job/161743239091) |

完整配置摘要、作业提交和分层摘要见 [rebuilds.json](rebuilds.json)。临时作业在 [历史锁复跑](https://github.com/tuxbuddy/deploy/blob/6a17fccfdd0c49c2df22ee7f68c24eda4c1c2ba7/.github/workflows/c03-trial.yml) 与[诊断复跑](https://github.com/tuxbuddy/deploy/blob/f789ef6b6768aa541e67e8ad97cfe5f2ca66f138/.github/workflows/c03-trial.yml) 分开执行，归档后撤下。

1. 本地保留的 Alpine 3.25.1 arm64 使用 Docker v2 描述符 `e9828e4a…`。拉取同摘要失败。显式选用 `--public-base` 才会读取[原始 OCI 描述符](../../../releases/alpine-3.25.1-arm64.oci.json)，先核对其 SHA-256，再按 Docker v2 编码配置和有序压缩层的摘要、大小及媒体类型，要求逐字节计算出原锁摘要。实际拉取仍指定 OCI 摘要。默认路径与两份输入锁未改。
2. 在保留原基础镜像的 ARM64 Docker Desktop 上，原 Dockerfile 和 `SOURCE_DATE_EPOCH=0` 导出[候选对照](candidate-control.config.json) `b185860f…`。WORKDIR 层的目录时间为 0。COPY 层的 `/app/server` 为 0，父目录 `/app` 时间却为 1798461924。单独改为复制整个目录，历史组仍出现非零目录时间。只固定上下文时间不够。
3. 保留原 Dockerfile，用 BuildKit 0.34.2 的 Docker 导出选项 `rewrite-timestamp=true`。本地两次与独立 Ubuntu 24.04 ARM64 作业两次对每个版本得到相同配置和三个解压层摘要。逐层核对实际归档、启动参数、工作目录、COPY 层路径、文件模式、属主、时间与服务字节。与本地候选对照比较，除最后一层的摘要外配置相同。见[历史诊断输出](stable-export.config.json)和[候选诊断输出](candidate-export.config.json)。两者 `matches_lock=false`。这只说明新方法在已测条件下可重复，旧锁对应的完整镜像没有找回。

## 复核与复跑

在本次提交的仓库根执行。离线步骤只检查归档与当前提交的一致性，不会重新访问发行站。不要在后续版本上拿旧快照判断新组合。

```sh
python3 -B docs/reports/c03/check.py
python3 -B scripts/ci/test_panel_release.py
python3 -B scripts/ci/test_panel_review.py
```

如需重新测量，准备含对应提交和标签的同级仓库 deploy、manage-service、manage-frontend、manage-agent、manage-plugins。为新结果使用空目录。脚本只下载指定公开附件，不执行这些制品。

```sh
work="$(mktemp -d)"
python3 -B scripts/review_panel_inputs.py --sources .. > "$work/inputs.json"
python3 -B scripts/review_panel_inputs.py --verify "$work/inputs.json"
```

在一次性 Linux arm64 运行机准备 Docker 和 buildx。把 [inputs.json](inputs.json) 中的两份 `manage-service-linux-arm64` 分别放到 `artifacts/stable` 和 `artifacts/candidate`。以下命令在新建的专用构建器上导出到临时文件，自动核对并删除文件，不加载、标记或上传镜像。

```sh
set -eu
builder="$(docker buildx create --driver docker-container --driver-opt image=moby/buildkit@sha256:92f93f25966c544549b88144406ce8cd9dcdf5df128250711031a4acd9149a8e)"
trap 'docker buildx rm "$builder"' EXIT
docker buildx inspect "$builder" --bootstrap
for channel in stable candidate; do
  python3 -B scripts/review_panel_rebuild.py "$channel" --artifacts "artifacts/$channel" \
    --builder "$builder" --public-base
done
```

要复验旧锁的拒绝路径，在没有同名镜像的一次性运行机上另备两份控制台压缩包，按[发行手册](../../release.md)执行原构建和打包。重现表中固定构建器一行时把 `--public-base --builder "$builder"` 加到 `build-panel-images.py`，不能加到打包脚本。配置不符时立即停用输出目录。重新选版须保留原锁和失败记录，给新输入单独编号，重新跑安装、升级、回退、签名与分发核查。
