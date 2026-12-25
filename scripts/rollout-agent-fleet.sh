#!/bin/bash
# 把指定 agent 镜像 + OCM_HOST_ROOT 推广到一批 k8s 集群的 manage-agent DaemonSet。
#
# 背景：agent 以 privileged DaemonSet 跑在 alpine 容器里，容器没有 rpm/dpkg-query，
# 软件包与补丁清单必须借宿主的包数据库采集——前提是容器知道宿主根在哪。
# k3s43 的 DS 一直带 OCM_HOST_ROOT=/host，其余集群的 DS 模板是从别处导出的旧模板，
# 漏了这个 env，于是「软件包」页恒为 0 个包。
#
# 本脚本做三件事（均幂等）：
#   1. 逐节点离线灌入镜像（containerd: gunzip|ctr import；docker: docker load）
#   2. 给 DaemonSet 补 OCM_HOST_ROOT=/host（先读后写，不重复 append）
#   3. rollout restart 并等待就绪，并校验 Pod imageID（是否变化 / 是否一致）
#
# 用法:
#   ./rollout-agent-fleet.sh <image-archive.tgz> [containerd|docker|auto] <master-ip[:runtime]> [master-ip ...]
#
# 运行时：第二个参数缺省或为 auto 时逐节点自动探测——
#   /run/containerd/containerd.sock 或 /run/k3s/containerd/containerd.sock → containerd
#   /var/run/docker.sock → docker
# 也可按集群覆盖：<master-ip>:docker / <master-ip>:containerd
#
# 例:
#   ./rollout-agent-fleet.sh /tmp/ma-026.tgz auto 10.44.60.88
#   ./rollout-agent-fleet.sh /tmp/ma-026.tgz containerd 10.60.226.21 10.44.60.16
#   ./rollout-agent-fleet.sh /tmp/ma-026.tgz auto 10.44.60.88:docker 10.60.226.21
#
# 前提: 目标节点对本机 SSH 免密可登录（root），且控制面节点能执行 kubectl。
set -u

IMG="${1:-}"
shift || true
RUNTIME="auto"
if [ $# -gt 0 ]; then
  case "$1" in
    containerd|docker|auto) RUNTIME="$1"; shift ;;
    *.*|*:*) ;; # 形如 master-ip / master-ip:runtime → 第一个 master，不带全局 runtime
    *) echo "未知参数：$1（runtime 只能是 containerd|docker|auto）" >&2; exit 2 ;;
  esac
fi
MASTERS=("$@")

usage() {
  cat >&2 <<EOF
用法: $0 <image-archive.tgz> [containerd|docker|auto] <master-ip[:runtime]> [master-ip ...]
  runtime 缺省/auto = 逐节点自动探测（containerd/docker socket）；
  <master-ip>:runtime 可按集群覆盖运行时。
例: $0 /tmp/ma-026.tgz auto 10.44.60.88
EOF
}

if [ -z "$IMG" ] || [ ${#MASTERS[@]} -eq 0 ]; then
  usage
  exit 2
fi
if [ ! -f "$IMG" ]; then
  echo "镜像归档不存在: $IMG" >&2
  exit 2
fi

DS_PATCH='[{"op":"add","path":"/spec/template/spec/containers/0/env/-","value":{"name":"OCM_HOST_ROOT","value":"/host"}}]'
FAILED_NODES=""

# detect_runtime 在节点上探测容器运行时（只看 socket 是否存在，只读）。
detect_runtime() {
  local host="$1"
  ssh -o BatchMode=yes -o ConnectTimeout=8 "root@$host" \
    'if [ -S /run/containerd/containerd.sock ] || [ -S /run/k3s/containerd/containerd.sock ]; then echo containerd; elif [ -S /var/run/docker.sock ]; then echo docker; fi' 2>/dev/null
}

# pod_image_ids 取 manage-agent Pod 的容器 imageID（去重排序）。
pod_image_ids() {
  local master="$1"
  ssh -o BatchMode=yes "root@$master" \
    "kubectl -n manage get pods -o jsonpath='{.items[*].status.containerStatuses[0].imageID}'" 2>/dev/null \
    | tr ' ' '\n' | sed '/^$/d' | sort -u
}

rollout_cluster() {
  local master_arg="$1"
  local master="$master_arg"
  local rt="$RUNTIME"
  case "$master_arg" in
    *:*)
      master="${master_arg%%:*}"
      rt="${master_arg##*:}"
      case "$rt" in
        auto|containerd|docker) ;;
        *) echo "  ✗ 非法 runtime 后缀：$master_arg" >&2; FAILED_NODES="$FAILED_NODES $master"; return 1 ;;
      esac
      ;;
  esac
  echo "=== $master (runtime=$rt) ==="

  local nodes
  nodes=$(ssh -o BatchMode=yes -o ConnectTimeout=8 "root@$master" \
    "kubectl get nodes -o jsonpath='{range .items[*]}{.status.addresses[0].address} {end}'" 2>/dev/null)
  if [ -z "$nodes" ]; then
    echo "  取节点列表失败：$master" >&2
    return 1
  fi
  echo "  nodes: $nodes"

  local n ok_list="" fail_list=""
  for n in $nodes; do
    local rt_one="$rt"
    if [ "$rt_one" = "auto" ]; then
      rt_one="$(detect_runtime "$n")"
    fi
    if [ "$rt_one" != "containerd" ] && [ "$rt_one" != "docker" ]; then
      echo "  ✗ 未识别运行时 ${n}（无 containerd/docker socket）" >&2
      fail_list="$fail_list $n"
      FAILED_NODES="$FAILED_NODES $n"
      continue
    fi
    if ! scp -q -o BatchMode=yes -o ConnectTimeout=10 "$IMG" "root@$n:$IMG"; then
      echo "  SCP 失败 $n" >&2
      fail_list="$fail_list $n"
      FAILED_NODES="$FAILED_NODES $n"
      continue
    fi
    if [ "$rt_one" = "docker" ]; then
      if ssh -o BatchMode=yes "root@$n" "docker load -i $IMG >/dev/null"; then
        echo "  镜像就绪 $n (runtime=docker)"
        ok_list="$ok_list $n"
      else
        echo "  导入失败 $n (runtime=docker)" >&2
        fail_list="$fail_list $n"
        FAILED_NODES="$FAILED_NODES $n"
      fi
    else
      # ctr import 不认 gzip，必须先 gunzip
      if ssh -o BatchMode=yes "root@$n" "gunzip -c $IMG | ctr -n k8s.io images import - >/dev/null"; then
        echo "  镜像就绪 $n (runtime=containerd)"
        ok_list="$ok_list $n"
      else
        echo "  导入失败 $n (runtime=containerd)" >&2
        fail_list="$fail_list $n"
        FAILED_NODES="$FAILED_NODES $n"
      fi
    fi
  done

  if [ -n "$fail_list" ]; then
    local ok_count fail_count
    ok_count=$(printf '%s' "$ok_list" | wc -w | tr -d ' ')
    fail_count=$(printf '%s' "$fail_list" | wc -w | tr -d ' ')
    echo "  ✗ 本集群导入失败 ${fail_count} 节点：${fail_list# }（成功 ${ok_count}）——跳过 rollout" >&2
    return 1
  fi

  # 先读 env 再决定是否补，避免重复 append
  local cur
  cur=$(ssh -o BatchMode=yes "root@$master" \
    "kubectl -n manage get ds manage-agent -o jsonpath='{.spec.template.spec.containers[0].env}'" 2>/dev/null)
  case "$cur" in
    *OCM_HOST_ROOT*)
      echo "  OCM_HOST_ROOT 已存在，跳过"
      ;;
    *)
      if ssh -o BatchMode=yes "root@$master" \
        "kubectl -n manage patch ds manage-agent --type=json -p '$DS_PATCH'" >/dev/null 2>&1; then
        echo "  已注入 OCM_HOST_ROOT=/host"
      else
        echo "  注入 OCM_HOST_ROOT 失败" >&2
        return 1
      fi
      ;;
  esac

  local pre_ids post_ids
  pre_ids=$(pod_image_ids "$master")

  ssh -o BatchMode=yes "root@$master" \
    "kubectl -n manage rollout restart ds/manage-agent && kubectl -n manage rollout status ds/manage-agent --timeout=240s" 2>&1 \
    | tail -2

  post_ids=$(pod_image_ids "$master")
  if [ -z "$post_ids" ]; then
    echo "  ✗ 未能读取 Pod imageID，无法确认镜像已切换" >&2
    return 1
  fi
  if [ "$(printf '%s\n' "$post_ids" | wc -l | tr -d ' ')" -gt 1 ]; then
    echo "  ✗ Pod imageID 不一致（存在未切新镜像的 Pod）：$(printf '%s' "$post_ids" | tr '\n' ' ')" >&2
    return 1
  fi
  if [ "$pre_ids" = "$post_ids" ]; then
    # 同镜像重跑（内容 digest 相同）也会走到这里——保留幂等；但若是刚换的新镜像，
    # 说明 imageID 没切换（旧 runtime 导入假成功一类），必须把原因打出来。
    echo "  ⚠ Pod imageID 未变化（与 rollout 前相同：${post_ids}）——若本次是新镜像请检查导入是否生效"
  else
    echo "  imageID 已切换：${pre_ids:-?} -> $post_ids"
  fi
  echo
}

ok=0
fail=0
failed_clusters=""
for m in "${MASTERS[@]}"; do
  if rollout_cluster "$m"; then
    ok=$((ok + 1))
  else
    fail=$((fail + 1))
    failed_clusters="$failed_clusters $m"
  fi
done
echo
echo "汇总：成功 ${ok} 集群 / 失败 ${fail} 集群"
if [ -n "$FAILED_NODES" ]; then
  echo "失败节点：${FAILED_NODES# }"
fi
if [ -n "$failed_clusters" ]; then
  echo "失败集群：${failed_clusters# }"
  exit 1
fi
exit 0
