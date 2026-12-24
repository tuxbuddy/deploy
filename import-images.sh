#!/usr/bin/env bash
# 把本机 docker 镜像离线导入 43 集群（k3s43）每个节点的 containerd。
#
# 背景：43 集群节点拉不到任何镜像（docker.io / ghcr.io 均不可达，无镜像仓库），
#      所以 manage 套件镜像必须本机构建后逐节点灌入 containerd。
#
# 通道：docker save | gzip  →  kubectl cp 进导入 Pod  →  节点内 k3s ctr images import
#      （不依赖 ssh；ssh 到节点时断时续）
#
# 导入 Pod 挂宿主 /run/k3s/containerd（写 content store）+ /usr/local/bin/k3s（内置 ctr）。
#
# ⚠ 基础镜像的选择（踩过的坑）：k3s 的 containerd 会 GC 掉「没被任何容器引用」的镜像
#   （alpine:3.20 就是这么消失的），届时 Pod 会退回去找 registry 拉取 → 必然 ImagePullBackOff。
#   所以这里只从候选列表里挑「节点上确实存在」的镜像，并且强制 imagePullPolicy: Never，
#   缺失时立即 ErrImageNeverPull，从而快速回退到下一个候选，而不是干等 registry 超时。
#   首选 docker.io/tuxbuddy/manage-service:k3s43：它被运行中的 service Pod 引用，不会被 GC。
#
# 用法：
#   bash import-images.sh                       # 默认导出业务 4 镜像 + 中间件 3 镜像（Redis/PG/ClickHouse），导到三个节点
#   IMAGES='docker.io/tuxbuddy/manage-frontend:k3s43' bash import-images.sh   # 只导指定镜像（覆盖默认清单）
#   MIDDLEWARE=0 bash import-images.sh          # 只导业务 4 镜像，不带中间件
#   IMG_REDIS=... IMG_POSTGRES=... IMG_CLICKHOUSE=... bash import-images.sh   # 覆盖单个中间件镜像
#   ONLY=worker02 bash import-images.sh         # 只导到指定节点
#   KEEP=1 bash import-images.sh                # 保留节点上的临时包
set -euo pipefail

CTX="${CTX:-k3s43}"
NS="${NS:-manage}"
IMG_SERVICE="${IMG_SERVICE:-docker.io/tuxbuddy/manage-service:k3s43}"
IMG_FRONTEND="${IMG_FRONTEND:-docker.io/tuxbuddy/manage-frontend:k3s43}"
IMG_AGENT="${IMG_AGENT:-docker.io/tuxbuddy/manage-agent:k3s43}"
IMG_AI="${IMG_AI:-docker.io/tuxbuddy/ai-service:k3s43}"
# 中间件镜像：名称/版本与清单同源（issue #47），CI 由 scripts/ci/check-k3s43.py
# 校验本文件候选与默认导出和 k8s/base 清单一致；单个镜像可用同名 env 覆盖。
IMG_REDIS="${IMG_REDIS:-docker.m.daocloud.io/library/redis:8.12.2-alpine}"
IMG_POSTGRES="${IMG_POSTGRES:-docker.io/library/postgres:16-alpine}"
IMG_CLICKHOUSE="${IMG_CLICKHOUSE:-tuxbuddy/clickhouse-server:k3s43}"
# 默认带中间件（这些中间件都是 imagePullPolicy: Never，节点没预置就必然 ErrImageNeverPull）
MIDDLEWARE="${MIDDLEWARE:-1}"
ONLY="${ONLY:-}"

# 导入 Pod 基础镜像候选（按优先级，需带 sh + tar）。
# postgres 与 k8s/base/manage-postgres.yaml 的清单镜像同为 16-alpine（43 线上实际
# 运行版本）：候选与清单不一致时，节点上只有清单版本，高版本候选必然回退。
NODE_CANDIDATES=(
  "docker.io/tuxbuddy/manage-service:k3s43"
  "nginx:1.31.11-alpine"
  "docker.io/library/postgres:16-alpine"
  "busybox:1.36"
  "alpine:3.20"
)

NODES=(
  "ubuntu-2404-k3s-master01"
  "ubuntu-2404-k3s-worker01"
  "ubuntu-2404-k3s-worker02"
)

k() { kubectl --context "$CTX" -n "$NS" "$@"; }

mkdir -p /tmp/manage-img
TARBALLS=()
export_one() {
  local img="$1"
  docker image inspect "$img" >/dev/null 2>&1 || { echo "!! 本机没有镜像 $img" >&2; exit 1; }
  # 包名带镜像 ID：镜像重建后 ID 变化 ⇒ 必然重新导出。
  # （踩坑：按镜像名固定包名会复用上一轮的旧包，导致节点上 tag 没更新、Pod 仍跑旧镜像）
  local img_id
  img_id="$(docker image inspect "$img" --format '{{.Id}}' | tr -d ':' | cut -c1-12)"
  local tgz
  tgz="/tmp/manage-img/$(echo "$img" | tr '/:' '__')_${img_id}.tar.gz"
  [ -f "$tgz" ] || { echo "==> 导出 $img (id=${img_id})"; docker save "$img" | gzip -1 > "$tgz"; }
  ls -lh "$tgz"
  TARBALLS+=("$tgz")
}

echo "==> [1/4] 导出镜像"
if [ -n "${IMAGES:-}" ]; then
  for img in $IMAGES; do export_one "$img"; done
else
  export_one "$IMG_SERVICE"
  export_one "$IMG_FRONTEND"
  export_one "$IMG_AGENT"
  export_one "$IMG_AI"
  if [ "${MIDDLEWARE:-1}" = "1" ]; then
    # 中间件镜像默认随业务镜像一起导出（issue #47）：Redis/PG 都是
    # imagePullPolicy: Never，中间件升级镜像靠脚本统一灌入，避免人工逐节点 ctr import。
    export_one "$IMG_REDIS"
    export_one "$IMG_POSTGRES"
    export_one "$IMG_CLICKHOUSE"
  fi
fi

start_import_pod() {
  local pod="$1" node="$2" base_img="$3"
  cat <<YAML | kubectl --context "$CTX" -n "$NS" apply -f - >/dev/null
apiVersion: v1
kind: Pod
metadata:
  name: $pod
  namespace: $NS
spec:
  restartPolicy: Never
  nodeName: $node
  containers:
    - name: importer
      image: $base_img
      imagePullPolicy: Never
      command: ["sh", "-c", "sleep 3600"]
      securityContext:
        privileged: true
      volumeMounts:
        - { name: containerd, mountPath: /run/k3s/containerd }
        - { name: k3sbin, mountPath: /usr/local/bin/k3s, readOnly: true }
        - { name: imagetmp, mountPath: /tmp/imgs }
  volumes:
    - name: containerd
      hostPath: { path: /run/k3s/containerd, type: Directory }
    - name: k3sbin
      hostPath: { path: /usr/local/bin/k3s, type: File }
    - name: imagetmp
      emptyDir: {}
YAML
}

for node in "${NODES[@]}"; do
  [ -n "$ONLY" ] && [[ "$node" != *"$ONLY"* ]] && continue
  pod="img-import-$node"

  echo "==> [2/4] 起导入 Pod @ ${node}"
  kubectl --context "$CTX" -n "$NS" delete pod "$pod" --ignore-not-found --wait=true >/dev/null 2>&1 || true

  base_img=""
  for cand in "${NODE_CANDIDATES[@]}"; do
    start_import_pod "$pod" "$node" "$cand"
    if k wait --for=condition=Ready "pod/$pod" --timeout=45s >/dev/null 2>&1; then
      base_img="$cand"
      echo "    基础镜像可用：${cand}"
      break
    fi
    echo "    基础镜像不可用（多为已被 containerd GC）：${cand}"
    kubectl --context "$CTX" -n "$NS" delete pod "$pod" --wait=true >/dev/null 2>&1 || true
  done
  [ -n "$base_img" ] || { echo "!! ${node} 上找不到可用的导入基础镜像" >&2; exit 1; }

  echo "==> [3/4] 传输并导入到 ${node}"
  for tgz in "${TARBALLS[@]}"; do
    base="$(basename "$tgz")"
    k cp "$tgz" "$pod:/tmp/imgs/$base" >/dev/null
    k exec "$pod" -- /usr/local/bin/k3s ctr images import "/tmp/imgs/$base"
  done

  echo "==> [4/4] 核对 ${node} 上的镜像"
  k exec "$pod" -- /usr/local/bin/k3s ctr images ls -q | grep -E 'tuxbuddy/(manage-(service|frontend|agent)|ai-service|clickhouse-server)|library/(redis|postgres)' || true
  [ "${KEEP:-0}" = "1" ] || k exec "$pod" -- sh -c 'rm -f /tmp/imgs/*.tar.gz' >/dev/null 2>&1 || true
  k delete pod "$pod" --wait=false >/dev/null
  echo "完成：${node}"
done

echo "全部节点导入完成"
