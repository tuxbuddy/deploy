#!/usr/bin/env bash
# 离线安装包组装（issue #3）：镜像 + Helm chart + agent 二进制 + 一键部署脚本 + 校验和。
#
# 用法：
#   ./scripts/build-offline-bundle.sh                       # 默认输出 dist/offline-bundle-<tag>/
#   ./scripts/build-offline-bundle.sh --tag v1.2.3          # 见下方参数
#
# 参数：
#   --out DIR            输出目录（默认 dist/offline-bundle-<TAG>）
#   --tag TAG            两份面板锁定标签启用导出校验，其他仅作本地测试（默认 latest）
#   --registry PREFIX    镜像仓库前缀（默认 ghcr.io/tuxbuddy）
#   --agent-dist DIR     agent 二进制目录（默认 ./agent-dist，不存在则跳过并提示）
#   --ebpf-sensor PATH   ebpf-sensor 插件（目录或二进制路径；issue #4，可选）
#   --no-ebpf-sensor     不纳入 ebpf-sensor 插件（默认：兄弟仓 build.sh 产物存在时自动纳入）
#   --no-relay           不纳入 relay 中继插件（默认：兄弟仓 build.sh 产物存在时自动纳入）
#   --no-chart           不打包 Helm chart（无 helm 时自动降级为跳过并提示）
#   --no-images          跳过镜像导出（用于独立测试插件）
#
# 产物结构：
#   offline-bundle-<tag>/
#     images/*.tar.gz                 docker save 两件套（manage-service 与 manage-frontend）
#     manage-chart-<ver>.tgz          helm package 产物（--no-chart 时缺省）
#     agent/                          agent 二进制 + 各自 sha256
#       plugins/ebpf_sensor/ebpf_sensor   可选：eBPF 观测插件二进制（预编译探针，目标节点零编译依赖）
#       plugin-conf/ebpf_sensor.yml       可选：插件默认配置（enable: false，安全默认值）
#       plugins/relay/relay               可选：通用多跳中继插件二进制（r31，mTLS+yamux，默认关）
#       plugin-conf/relay.yaml            可选：中继插件清单种子（enable: false，控制台下发后生效）
#     compose.yaml                    离线专用，镜像与本次导出一致（.env 现场填写）
#     .env.example                    密钥/端口模板
#     install-offline.sh              离线一键部署：docker load → 写 .env → compose up → /health
#     verify.sh                       sha256sum -c 全量校验
#     sha256sums.txt                  全部产物校验和清单
#
# 前置：docker（镜像导出）、helm（chart 打包，缺失自动跳过）、目标镜像已在本地
#       （先跑 scripts/build-images.sh，或 docker pull 后再组装）。
set -euo pipefail

REGISTRY="${REGISTRY:-ghcr.io/tuxbuddy}"
TAG="${TAG:-latest}"
OUT=""
AGENT_DIST="agent-dist"
EXPLICIT_AGENT=0
EBPF_SENSOR=""
NO_EBPF_SENSOR=0
NO_RELAY=0
DO_IMAGES=1
DO_CHART=1
ROOT="$(cd "$(dirname "$0")/.." && pwd)"

while [ $# -gt 0 ]; do
    case "$1" in
        --out)            OUT="$2"; shift 2 ;;
        --tag)            TAG="$2"; shift 2 ;;
        --registry)       REGISTRY="$2"; shift 2 ;;
        --agent-dist)     AGENT_DIST="$2"; EXPLICIT_AGENT=1; shift 2 ;;
        --ebpf-sensor)    EBPF_SENSOR="$2"; shift 2 ;;
        --no-ebpf-sensor) NO_EBPF_SENSOR=1; shift ;;
        --no-relay)       NO_RELAY=1; shift ;;
        --no-images)      DO_IMAGES=0; shift ;;
        --no-chart)       DO_CHART=0; shift ;;
        *) echo "未知参数：${1}（支持 --out --tag --registry --agent-dist --ebpf-sensor --no-ebpf-sensor --no-images --no-chart）" >&2; exit 1 ;;
    esac
done

# 入参校验前置（错误路径在 stdout 产生任何输出之前失败，见 selftest 纪律）
resolve_ebpf_sensor_bin() {
    local src="$1" bin
    if [ -d "$src" ]; then
        bin="$src/ebpf_sensor"
    else
        bin="$src"
    fi
    if [ ! -f "$bin" ]; then
        echo "--ebpf-sensor 找不到 ebpf_sensor 二进制：$bin" >&2
        exit 1
    fi
    echo "$bin"
}
if [ -n "$EBPF_SENSOR" ]; then
    EBPF_SENSOR="$(resolve_ebpf_sensor_bin "$EBPF_SENSOR")"
fi

OUT="${OUT:-$ROOT/dist/offline-bundle-$TAG}"
# Only an empty destination can prove that an earlier image or secret was not bundled.
if [ -L "$OUT" ] || { [ -d "$OUT" ] && [ -n "$(ls -A "$OUT")" ]; }; then
    echo "离线包输出目录必须为空，拒绝混入上次制品：$OUT" >&2
    exit 1
fi
if ! [[ "$TAG" =~ ^[a-zA-Z0-9_][a-zA-Z0-9_.-]{0,127}$ && "$REGISTRY" =~ ^[a-z0-9][a-z0-9./:_-]*$ ]]; then
    echo "镜像仓库或标签格式错误" >&2
    exit 1
fi
# Stable aliases cannot describe an arbitrary local build. Reserved panel tags
# only export the two locked images. Local and matrix-only tags stay unversioned.
channel="$(python3 -B "$ROOT/scripts/panel_release.py" --tag "$TAG")"
if [ -n "$channel" ]; then
    if [ "$DO_IMAGES" != 1 ] || [ -n "$EBPF_SENSOR" ] || [ "$EXPLICIT_AGENT" = 1 ]; then
        echo "面板演练只允许锁定的两份镜像，Agent 和插件须单独验收" >&2
        exit 1
    fi
    NO_EBPF_SENSOR=1
    NO_RELAY=1
    DO_CHART=0
    AGENT_DIST=""
fi
mkdir -p "$OUT/images" "$OUT/agent"

echo "==> 组装目录：${OUT}（registry=${REGISTRY} tag=${TAG}）"

# ---- 0.5 ebpf-sensor 插件（issue #4，可选；放最前，错误路径不依赖 docker）----
# --ebpf-sensor <目录或二进制路径> 显式指定；未传时自动探测兄弟仓
# manage-plugins/ebpf-sensor build.sh 的产物（存在才纳入，--no-ebpf-sensor 关闭自动）。
# 默认配置 ebpf_sensor.yml（enable: false 安全默认值）与二进制同源复制：
# build.sh 把它产出到 bin/plugin-conf/，这里按「二进制同级的 ../plugin-conf/」找。
include_ebpf_sensor() {
    # $1 已过 resolve_ebpf_sensor_bin 校验（真实二进制路径）
    local bin="$1" cfg
    # 默认配置与二进制的相对位置兼容两种布局：build.sh 产物是
    #   bin/plugins/ebpf_sensor/ + bin/plugin-conf/（隔一级），
    # 手工指定的目录形态常见 <dir>/ebpf_sensor + <dir>/../plugin-conf/
    local bindir
    bindir="$(dirname "$bin")"
    cfg=""
    for cand in "$bindir/../../plugin-conf/ebpf_sensor.yml" \
        "$bindir/../plugin-conf/ebpf_sensor.yml"; do
        if [ -f "$cand" ]; then
            cfg="$cand"
            break
        fi
    done
    echo "==> 收集 ebpf-sensor 插件（预编译探针，目标节点零编译依赖；探针默认关闭）"
    mkdir -p "$OUT/agent/plugins/ebpf_sensor"
    cp "$bin" "$OUT/agent/plugins/ebpf_sensor/ebpf_sensor"
    chmod 0755 "$OUT/agent/plugins/ebpf_sensor/ebpf_sensor"
    if [ -f "$cfg" ]; then
        mkdir -p "$OUT/agent/plugin-conf"
        cp "$cfg" "$OUT/agent/plugin-conf/ebpf_sensor.yml"
    else
        echo "note: 未找到插件默认配置（${cfg}），离线包只有二进制" >&2
    fi
}

if [ "$NO_EBPF_SENSOR" = 0 ]; then
    if [ -n "$EBPF_SENSOR" ]; then
        include_ebpf_sensor "$EBPF_SENSOR"
    elif [ -f "$ROOT/../manage-plugins/bin/plugins/ebpf_sensor/ebpf_sensor" ]; then
        echo "note: 检测到兄弟仓 ebpf-sensor 构建产物，自动纳入离线包（--no-ebpf-sensor 可关闭）" >&2
        include_ebpf_sensor "$ROOT/../manage-plugins/bin/plugins/ebpf_sensor/ebpf_sensor"
    else
        echo "note: 无 ebpf-sensor 插件产物（不阻塞；需要时在 manage-plugins 仓跑 ebpf-sensor/build.sh 后重跑，或 --ebpf-sensor 指定路径）" >&2
    fi
fi

# ---- 0.6 relay 中继插件（r31，可选；存在才纳入，--no-relay 关闭自动）----
# 控制台「系统管理→中继管理」页面下发依赖目标节点有 relay 插件清单与二进制
# （plugin_action configure 写回 relay.yaml）：离线节点随包带上，默认关
# （relay.yaml enable:false / relay.enabled:false，页面启用并下发后才生效）。
include_relay() {
    local bin="$1" cfg
    local bindir
    bindir="$(dirname "$bin")"
    cfg=""
    for cand in "$bindir/../../plugin-conf/relay.yaml" \
        "$bindir/../plugin-conf/relay.yaml"; do
        if [ -f "$cand" ]; then
            cfg="$cand"
            break
        fi
    done
    echo "==> 收集 relay 中继插件（通用多跳中继，默认关；页面启用并下发后生效）"
    mkdir -p "$OUT/agent/plugins/relay"
    cp "$bin" "$OUT/agent/plugins/relay/relay"
    chmod 0755 "$OUT/agent/plugins/relay/relay"
    if [ -f "$cfg" ]; then
        mkdir -p "$OUT/agent/plugin-conf"
        cp "$cfg" "$OUT/agent/plugin-conf/relay.yaml"
    else
        echo "note: 未找到 relay 插件默认清单（${cfg}），离线包只有二进制" >&2
    fi
}

if [ "$NO_RELAY" = 0 ]; then
    if [ -f "$ROOT/../manage-plugins/bin/plugins/relay/relay" ]; then
        echo "note: 检测到兄弟仓 relay 构建产物，自动纳入离线包（--no-relay 可关闭）" >&2
        include_relay "$ROOT/../manage-plugins/bin/plugins/relay/relay"
    else
        echo "note: 无 relay 插件产物（不阻塞；需要时在 manage-plugins 仓跑 relay/build.sh 后重跑）" >&2
    fi
fi

# ---- 1. 镜像导出（docker save | gzip；镜像需已在本地）----
if [ "$DO_IMAGES" = 1 ]; then
    command -v docker >/dev/null || { echo "需要 docker（或用 --no-images 跳过镜像导出）" >&2; exit 1; }
    for name in manage-service manage-frontend; do
        img="$REGISTRY/$name:$TAG"
        if ! docker image inspect "$img" >/dev/null 2>&1; then
            echo "本地无镜像 ${img}：先 docker pull 或 scripts/build-images.sh，再重跑" >&2
            exit 1
        fi
        echo "==> 导出 $img"
        docker save "$img" | gzip > "$OUT/images/$name-$TAG.tar.gz"
    done
    if [ -n "$channel" ]; then
        python3 -B "$ROOT/scripts/panel_release.py" --tag "$TAG" --registry "$REGISTRY" --bundle "$OUT"
        cp "$ROOT/releases/$channel.json" "$OUT/panel-inputs.json"
    fi
else
    echo "==> 跳过镜像导出（--no-images）"
fi

# ---- 2. Helm chart（helm 缺失自动降级跳过，不阻塞镜像/二进制组装）----
if [ "$DO_CHART" = 1 ]; then
    if command -v helm >/dev/null 2>&1; then
        echo "==> 打包 Helm chart"
        (cd "$ROOT" && helm package k8s/manage --destination "$OUT" >/dev/null)
    else
        echo "note: 无 helm，跳过 chart 打包（离线 k8s 场景需先 helm package k8s/manage）" >&2
    fi
fi

# ---- 3. agent 二进制（agent-dist 不存在则跳过）----
if [ -d "$AGENT_DIST" ] && ls "$AGENT_DIST"/* >/dev/null 2>&1; then
    echo "==> 收集 agent 二进制（${AGENT_DIST}）"
    # Collect only the host and known collector artifacts. Never copy a mixed dist tree.
    for bin in "$AGENT_DIST"/*; do
        case "${bin##*/}" in
            manage-agent|manage-agent-linux-amd64|manage-agent-linux-arm64|manage-collectors-linux-amd64.tar.gz|manage-collectors-linux-arm64.tar.gz|ebpf_sensor|ebpf_sensor.yml)
                if [ ! -f "$bin" ] || [ -L "$bin" ]; then
                    echo "agent 制品必须是普通文件：$bin" >&2
                    exit 1
                fi
                cp "$bin" "$OUT/agent/" ;;
            *) echo "note: 跳过未登记的 agent 制品：${bin##*/}" >&2 ;;
        esac
    done
else
    echo "note: $AGENT_DIST 不存在或为空，跳过 agent 二进制（可 --agent-dist 指定）" >&2
fi

# ---- 4. 一键部署脚本 + compose/.env 模板 ----
echo "==> 生成 install-offline.sh / verify.sh"
sed -e "s|@REGISTRY@|$REGISTRY|g" -e "s|@TAG@|$TAG|g" \
    "$ROOT/docker/compose.offline.yaml" > "$OUT/compose.yaml"
cp "$ROOT/configs/manage-service.yaml" "$OUT/manage-service.yaml"
# No upstream DNS for optional AI services on an offline installation.
sed 's|proxy_pass http://ai-service:18000/;|return 503;|' \
    "$ROOT/nginx/manage-console.conf" > "$OUT/manage-console.conf"
# Check both names of the KuBuddy upstream, including URLs without a port.
if grep -Eiq "^[^#]*([[:space:]\"'=]|://)(ai-service|ku(buddy)?-service|ark)([:;/.\"'[:space:]]|$)" "$OUT/manage-console.conf"; then
    echo "离线 Nginx 配置仍依赖未打包的上游" >&2
    exit 1
fi
# Docker DNS must follow a replaced manage-service on the offline Compose network.
sh "$ROOT/nginx/manage-compose.sh" without-ai --render < "$OUT/manage-console.conf" > "$OUT/manage-console.rendered"
mv "$OUT/manage-console.rendered" "$OUT/manage-console.conf"
cat > "$OUT/.env.example" <<'ENV_EOF'
# 生成独立随机密钥，JWT 至少 32 字节。仅用于新的单机 SQLite 实例。
AUTH_JWT_SECRET=
ADMIN_INITIAL_PASSWORD=
AGENT_REGISTER_TOKEN=
CONSOLE_PORT=80
SERVICE_PORT=18080
ENV_EOF

cat > "$OUT/install-offline.sh" <<'INSTALL_EOF'
#!/usr/bin/env bash
# manage 离线一键部署（compose 路径）：docker load → 写 .env → compose up → /health。
# 在离线主机上解包后执行：bash install-offline.sh
# Kubernetes 离线：先 ctr/crictl 导入 images/，再 helm install <chart tgz>（值里
#   image.registry 指向内网仓库或依赖已导入的节点镜像 + IfNotPresent）。
set -euo pipefail
DIR="$(cd "$(dirname "$0")" && pwd)"

echo "==> 校验产物完整性"
(cd "$DIR" && sh verify.sh)

command -v docker >/dev/null || { echo "需要 docker" >&2; exit 1; }
docker compose version >/dev/null 2>&1 || { echo "需要 docker compose v2" >&2; exit 1; }

echo "==> 导入镜像"
for f in "$DIR"/images/*.tar.gz; do
    [ -e "$f" ] || { echo "images/ 下没有镜像包" >&2; exit 1; }
    docker load < "$f"
done

echo "==> 准备 .env（三 项密钥必填，见 .env.example 注释）"
if [ ! -f "$DIR/.env" ]; then
    cp "$DIR/.env.example" "$DIR/.env"
    echo "已生成 $DIR/.env —— 请填写 AUTH_JWT_SECRET / ADMIN_INITIAL_PASSWORD / AGENT_REGISTER_TOKEN 后重跑" >&2
    exit 1
fi
grep -q '^AUTH_JWT_SECRET=..\+' "$DIR/.env" || { echo ".env 缺 AUTH_JWT_SECRET" >&2; exit 1; }
grep -q '^ADMIN_INITIAL_PASSWORD=..\+' "$DIR/.env" || { echo ".env 缺 ADMIN_INITIAL_PASSWORD" >&2; exit 1; }
grep -q '^AGENT_REGISTER_TOKEN=..\+' "$DIR/.env" || { echo ".env 缺 AGENT_REGISTER_TOKEN" >&2; exit 1; }

echo "==> 拉起（compose 项目名固定 manage，与在线部署一致）"
compose=(docker compose --project-directory "$DIR" -f "$DIR/compose.yaml")
"${compose[@]}" up -d --pull never --no-build
SERVICE_PORT=$("${compose[@]}" port manage-service 18080 | head -n1 | awk -F: '{print $NF}')
CONSOLE_PORT=$("${compose[@]}" port manage-frontend 80 | head -n1 | awk -F: '{print $NF}')

echo "==> 等待 /health"
for _i in $(seq 1 90); do
    if curl -fsS "http://127.0.0.1:${SERVICE_PORT:-18080}/health" >/dev/null 2>&1; then
        echo "离线部署完成：控制台 http://127.0.0.1:${CONSOLE_PORT:-80}/manage/"
        exit 0
    fi
    sleep 2
done
echo "180s 内 /health 未就绪，排查：docker compose logs manage-service" >&2
exit 1
INSTALL_EOF

cat > "$OUT/verify.sh" <<'VERIFY_EOF'
#!/bin/sh
# 全量校验和比对（在离线主机解包后先跑一遍）
cd "$(dirname "$0")" || exit 1
set -eu
sha256sum -c sha256sums.txt
# Checking listed files alone would still allow extra archives through docker load.
for image in ./images/*.tar.gz; do
    [ -e "$image" ] || continue
    case "$image" in
        ./images/manage-service-*.tar.gz|./images/manage-frontend-*.tar.gz) ;;
        *) echo "未登记的离线镜像：$image" >&2; exit 1 ;;
    esac
    awk -v path="$image" '$2 == path { found=1 } END { exit !found }' sha256sums.txt
done
VERIFY_EOF

# ---- 5. 校验和清单（最后一步生成，覆盖上面全部产物）----
echo "==> 生成 sha256sums.txt"
# verify.sh / install-offline.sh 先落盘再计入清单，保证清单自洽；
# 保留 find 的 ./ 路径前缀（sha256sum -c 在同目录下可直接校验）
# shellcheck disable=SC2094  # find 已排除 sha256sums.txt，不会读写同一文件
(cd "$OUT" && find . -type f ! -name sha256sums.txt -exec sh -c 'sha256sum "$1"' _ {} \; > sha256sums.txt)

echo "==> 完成：$OUT"
du -sh "$OUT"
echo "离线主机使用：整目录打包传输（tar czf）→ 解包 → bash install-offline.sh"
