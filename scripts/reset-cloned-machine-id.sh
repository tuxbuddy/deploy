#!/usr/bin/env bash
# 克隆机 machine-id 重复治理：拆分 22 台节点身份 + 清理旧记录 + 重建集群归属。
#
# 背景：22 台 KVM 克隆机共用 4 个 machine-id（同一快照克隆），导致：
#   1. agent 用 machine-id 作 UUID 的第一顺位（manage-agent/internal/httpreport/collect.go
#      的 machineIDPaths），同组节点注册到控制面同一条 agents 记录；
#   2. 服务端每次注册轮换 auth_token_hash（manage-service/internal/app/agent/service.go
#      的 UpdateRegistration），同组 Pod 互相作废对方令牌 → 循环 401 → 重注册 → 继续轮换。
#
# 本脚本分 5 个阶段，每个阶段独立执行、互不自动串联：
#   stage1-backup    备份 22 台的 machine-id / product_uuid / 归属快照（只读）
#   stage2-delete    删除控制面上 4 条旧的共享记录（会连带清掉它们的清单数据）
#   stage3-reset     逐台重建 machine-id 并按 k8s 集群重启 DaemonSet（节点身份在这里改变）
#   stage4-rebind    导入新的集群归属 + 写 business_level1
#   stage5-verify    只读复核：节点数、归属、清单、401 是否消失
#
# 阶段之间有严格先后依赖，不要跳阶段、不要并行执行：
#   stage2 必须先于 stage3 —— 否则持有旧 MAC 的那台会被服务端 409 拒绝
#   （mac is already registered to another agent），注册不上；
#   stage3 必须先于 stage4 —— 归属要按新的 agent_uuid / IP 导入。
#
# 用法：
#   bash reset-cloned-machine-id.sh stage1-backup
#   bash reset-cloned-machine-id.sh stage2-delete --yes
#   bash reset-cloned-machine-id.sh stage3-reset   --yes
#   bash reset-cloned-machine-id.sh stage4-rebind
#   bash reset-cloned-machine-id.sh stage5-verify
#   任何阶段加 --dry-run 可只看将要做什么，不真正执行。
#
# 安全边界：
#   - 本脚本不改控制面数据库，全部走 HTTP API；
#   - 除 --yes 外，所有会改状态的动作都要显式确认；
#   - stage3 逐台执行，一台失败不中断后续，失败台会打印出来；
#   - stage2 不可逆：会清掉旧记录的清单数据，且历史指标会留在旧 id 上。
#
# 环境注意（本机 macOS 自带 bash 3.2，踩过的坑）：
#   - 不用 bash 数组存带空格的值：set -u 下数组会被拆成字符，改用纯文本表；
#   - 分组串里不要用 | 作分隔符：bash 3.2 的参数展开不把 | 当模式字符，改用冒号；
#   - 变量后紧跟中文/全角字符时 $var 会被并入变量名，统一写 ${var}；
#   - ssh 必须加 -n：否则它会读走管道里 while-read 的输入，循环只跑第一轮；
#   - printf 的格式串要加引号：printf %s\\n "$x" 里的 \\n 不会被当作换行。
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
STATE_DIR="$ROOT/.deploy-state"
# -n 很重要：ssh 会读 stdin，把管道里的 while-read 输入吃掉。
SSH_OPTS=(-n -o BatchMode=yes -o StrictHostKeyChecking=no -o ConnectTimeout=8)

DRY_RUN="${DRY_RUN:-0}"
YES="${YES:-0}"
CTRL_URL="${CTRL_URL:-http://10.60.226.43:30896}"
PROJECT_ID="${PROJECT_ID:-1}"
K3S_CONTEXT="${K3S_CONTEXT:-k3s43}"

# ---- 22 台受影响节点，按 4 个 machine-id 分组 ----
# 每行格式： 组名:集群名:集群ID:IP列表:本组涉及的控制面IP
#
# 同一 machine-id 组可能横跨多个 k8s 集群：
#   grpClone 跨 3 个（.100 / .110 / .114）
#   grp6092 跨 2 个（.92 / .105）
# 每个集群都要各自重启 DaemonSet，否则漏掉的集群里的 Pod 仍持旧 uuid。
GROUPS_TXT=$(cat <<'GROUPS_EOF'
grp22621:master22621 - 10.60.226.21:125:10.60.226.21 10.60.226.22 10.60.226.23 10.60.226.24:10.60.226.21
grp6088:master6088 - 10.44.60.88:126:10.44.60.88 10.44.60.89 10.44.60.90 10.44.60.91:10.44.60.88
grpClone:冒烟克隆组 - 226.100/110/114:129:10.60.226.100 10.60.226.101 10.60.226.102 10.60.226.103 10.60.226.110 10.60.226.111 10.60.226.112 10.60.226.113 10.60.226.114:10.60.226.100 10.60.226.110 10.60.226.114
grp6092:master6092 - 10.44.60.92:131:10.44.60.92 10.44.60.93 10.44.60.94 10.44.60.105 10.44.60.106:10.44.60.92 10.44.60.105
GROUPS_EOF
)

# 阶段 2 要删除的 4 条旧共享记录（agent_id 与 machine-id 分组一一对应）
# 注意：执行前应先用 stage1 的 agents-before.json 复核这几个 id 仍然对应这 4 个 uuid。
OLD_AGENT_IDS="12 17 18 26"

# 远端执行的 machine-id 重建脚本（base64 传输后由 sh 执行，避免多层引号）
RESET_MACHINE_ID_SCRIPT=$(cat <<'RESET_EOF'
        set -e
        old=$(cat /etc/machine-id)
        rm -f /etc/machine-id
        if [ -x /usr/bin/systemd-machine-id-setup ]; then
          /usr/bin/systemd-machine-id-setup >/dev/null 2>&1 || true
        fi
        if [ ! -s /etc/machine-id ]; then
          printf "%s\n" "$(cat /proc/sys/kernel/random/uuid | tr -d '-')" > /etc/machine-id
        fi
        chmod 0444 /etc/machine-id
        new=$(cat /etc/machine-id)
        [ -n "$new" ] || exit 3
        [ "$new" != "$old" ] || exit 4
        printf "%s\n" "$new"
RESET_EOF
)

# ============ 公共函数 ============

log()  { printf '[%s] %s\n' "$(date '+%H:%M:%S')" "$*"; }
warn() { printf '[%s] WARN: %s\n' "$(date '+%H:%M:%S')" "$*" >&2; }
die()  { printf '[%s] ERROR: %s\n' "$(date '+%H:%M:%S')" "$*" >&2; exit 1; }

# login 取控制台 admin 令牌（口令从 k3s43 的 secret 读，不落盘到日志）
login() {
  local pass
  pass=$(kubectl --context "$K3S_CONTEXT" -n manage get secret manage-secrets \
    -o jsonpath='{.data.ADMIN_INITIAL_PASSWORD}' 2>/dev/null | base64 -d) || return 1
  [ -n "$pass" ] || return 1
  curl -sS -X POST "$CTRL_URL/api/v1/auth/login" -H 'Content-Type: application/json' \
    -d "{\"username\":\"admin\",\"password\":\"$pass\"}" \
    | python3 -c 'import sys,json; d=json.load(sys.stdin); print((d.get("data") or {}).get("token") or d.get("token",""))'
}

api_get() { # 只读请求，dry-run 下也照常发出去（读操作没有副作用）
  curl -sS -X GET "$CTRL_URL$1" -H "Authorization: Bearer $TOKEN"
}

api() { # api <method> <path> [json-body]
  local method="$1" path="$2" body="${3:-}"
  if [ "$DRY_RUN" = "1" ]; then
    # 提示走 stderr，避免污染 stdout 的 JSON 响应
    printf '[dry-run] %s %s %s\n' "$method" "$path" "${body:0:160}" >&2
    echo '{"code":0,"message":"dry-run","data":{"list":[],"assigned":0,"failures":[],"total":0}}'
    return 0
  fi
  if [ -n "$body" ]; then
    curl -sS -X "$method" "$CTRL_URL$path" -H "Authorization: Bearer $TOKEN" \
      -H 'Content-Type: application/json' -d "$body"
  else
    curl -sS -X "$method" "$CTRL_URL$path" -H "Authorization: Bearer $TOKEN"
  fi
}

# agent_id_by_ip <ip>：在控制面节点列表里按 IP 找 agent id。
# 注意：/api/v1/agents 的 keyword 只匹配 hostname，不匹配 IP，所以要拉全量再在本地筛。
agent_id_by_ip() {
  api_get "/api/v1/agents?page_size=200" 2>/dev/null | python3 -c '
import sys,json
try:
    d=json.load(sys.stdin); x=d.get("data") or d
    lst=x.get("list") or x.get("items") or []
    hit=[a for a in lst if a.get("ip")==sys.argv[1]]
    print(hit[0]["id"] if hit else "")
except Exception:
    print("")
' "$1"
}

need_token() {
  TOKEN="${TOKEN:-}"
  if [ -z "$TOKEN" ]; then
    TOKEN=$(login) || die "无法登录控制台（kubectl 能否访问 context ${K3S_CONTEXT}？）"
    [ -n "$TOKEN" ] || die "控制台登录返回空令牌"
  fi
}

confirm() { # confirm <动作描述>
  if [ "$DRY_RUN" = "1" ]; then
    printf '[dry-run] 跳过确认: %s\n' "$1"
    return 0
  fi
  if [ "${YES:-0}" != "1" ]; then
    printf '\n即将执行: %s\n确认继续？输入 yes 继续: ' "$1"
    read -r ans
    [ "$ans" = "yes" ] || { log "已取消"; exit 1; }
  fi
}

ssh_run() { # ssh_run <ip> <命令>
  # 不要在函数里用 shift —— 它会改掉调用方的位置参数，
  # 在管道子 shell 里会让 set -e 提前退出整个 while 循环。
  local ip="$1"
  shift 2>/dev/null || true
  # SSH_READONLY=1 的调用是纯读操作，dry-run 下也照常执行（读没有副作用）
  if [ "$DRY_RUN" = "1" ] && [ "${SSH_READONLY:-0}" != "1" ]; then
    printf '[dry-run] ssh root@%s %s\n' "$ip" "$1"
    echo "dry-run-placeholder"
    return 0
  fi
  # $ip 在客户端展开是本意（目标主机名），仅 SC2029 误报
  # shellcheck disable=SC2029
  ssh "${SSH_OPTS[@]}" "root@$ip" "$@"
}

# 分组串格式： 组名:集群名:集群ID:IP列表:控制面IP列表
# 用 cut -d: 拆分，不用 ${g##*|} —— bash 3.2 的参数展开不把 | 当模式字符。
g_field() { printf '%s' "$1" | cut -d: -f"$2"; }

all_ips() {
  local g ip
  printf '%s\n' "$GROUPS_TXT" | while IFS= read -r g; do
    [ -n "$g" ] || continue
    for ip in $(g_field "$g" 4); do
      printf '%s\n' "$ip"
    done
  done | sort -u
}

# ============ stage1-backup：备份身份与归属快照（只读，不改任何状态） ============
stage1_backup() {
  local ts out
  ts=$(date '+%Y%m%d-%H%M%S')
  out="$STATE_DIR/machine-id-backup-$ts"
  mkdir -p "$out" || die "创建备份目录失败"

  log "备份 22 台的 machine-id / product_uuid 到 $out"
  local ip
  for ip in $(all_ips); do
    local mid pu dbus
    mid=$(SSH_READONLY=1 ssh_run "$ip" 'cat /etc/machine-id 2>/dev/null' 2>/dev/null | tr -d '\r\n')
    pu=$(SSH_READONLY=1 ssh_run "$ip" 'cat /sys/class/dmi/id/product_uuid 2>/dev/null' 2>/dev/null | tr -d '\r\n')
    dbus=$(SSH_READONLY=1 ssh_run "$ip" 'readlink -f /var/lib/dbus/machine-id 2>/dev/null' 2>/dev/null | tr -d '\r\n')
    {
      printf 'ip=%s\n' "$ip"
      printf 'machine_id=%s\n' "$mid"
      printf 'product_uuid=%s\n' "$pu"
      printf 'dbus_machine_id_target=%s\n' "$dbus"
      printf 'recorded_at=%s\n' "$(date '+%FT%T')"
    } > "$out/$ip.env"
    printf '  %-15s machine_id=%s product_uuid=%s\n' "$ip" "${mid:0:12}" "${pu:0:12}"
  done

  # 控制面归属快照：旧记录 + 集群映射，供 stage2 复核、stage4 对照重建
  need_token
  api_get "/api/v1/agents?page_size=200" > "$out/agents-before.json" 2>/dev/null || true
  api_get "/api/v1/projects/$PROJECT_ID/clusters" > "$out/clusters-before.json" 2>/dev/null || true
  api_get "/api/v1/projects/$PROJECT_ID/cluster-instance-mappings?cluster_id=125" \
    > "$out/mappings-before-125.json" 2>/dev/null || true

  log "控制面快照已存到 ${out}（agents-before.json / clusters-before.json / mappings-before-125.json）"
  log "stage1 完成。这一步没有改动任何状态。"
  log "下一步：bash $0 stage2-delete --yes"
}

# ============ stage2-delete：删除控制面上 4 条旧的共享记录 ============
# 这一步只删控制面记录，不动任何节点。会连带清掉这些记录下的清单数据
# （instance_packages / instance_patches / instance_users / instance_nics /
# instance_disks / instance_pci / instance_system_args，daos/agent.go 的 Delete）。
# 注意：metric_samples 不在清理列表里 —— 20 万条历史指标会留在旧 id 上，
# 新记录从零开始，监控历史曲线会在重置时刻断成两段。**这一步不可逆。**
stage2_delete() {
  need_token
  local ids
  ids=$(printf '%s' "$OLD_AGENT_IDS" | tr ' ' ',' | sed 's/^\[//; s/\]$//')

  echo "将要删除的旧共享记录（每条代表一组共用 machine-id 的节点）:"
  for id in $OLD_AGENT_IDS; do
    api_get "/api/v1/agents/$id" 2>/dev/null | python3 -c '
import sys,json
try:
    d=json.load(sys.stdin); x=d.get("data") or d
    a=x.get("agent") if isinstance(x, dict) and x.get("agent") else x
    print("  id=%-4s hostname=%-18s ip=%-15s uuid=%s" % (
        a.get("id"), a.get("hostname"), a.get("ip"), (a.get("agent_uuid") or "")[:12]))
except Exception as e:
    print("  (读取 agent 详情失败: %s)" % e)
'
  done

  confirm "删除上述 4 条旧记录及其清单数据（不可逆）"
  local resp
  resp=$(api POST "/api/v1/projects/$PROJECT_ID/agents/batch-delete" \
    "{\"agent_ids\":[$ids]}")
  echo "$resp" | python3 -m json.tool 2>/dev/null || echo "$resp"
  echo
  log "stage2 完成。旧记录已删除，MAC 已释放 —— 这是 stage3 能成功注册的前提。"
  log "下一步：bash $0 stage3-reset --yes"
}

# ============ stage3-reset：逐台重建 machine-id 并重启 DaemonSet ============
# 关键点：
#   1. /var/lib/dbus/machine-id 是指向 /etc/machine-id 的软链接（已核实），
#      所以只需重建 /etc/machine-id 一处，dbus 那份自动跟随；
#   2. 原文件是 r--r--r-- 且 DS 里是 hostPath type:File 的单文件 bind mount，
#      rm 之后必须立刻重建文件，再重启 Pod —— 否则挂载会断，Pod 起不来；
#   3. agent 的 uuid 第一顺位是 /etc/machine-id，重建后即为新 uuid；
#      本机 product_uuid 唯一（已核实），不会回退合并；
#   4. 同一 machine-id 组可能横跨多个 k8s 集群，每个集群都要各自重启。
stage3_reset() {
  confirm "重建 22 台的 machine-id 并按 k8s 集群重启 agent DaemonSet"
  local g ip master failed=0 b64 newmid

  # 用进程替换喂循环（不能用管道）：管道会把 while 放进子 shell，
  # failed 计数在子 shell 里自增、函数外层永远读到 0，“N 台失败”告警从不触发。
  while IFS= read -r g; do
    [ -n "$g" ] || continue
    local name cname cid ips
    name=$(g_field "$g" 1)
    cname=$(g_field "$g" 2)
    cid=$(g_field "$g" 3)
    ips=$(g_field "$g" 4)
    echo
    log "分组 $name → 集群 $cid ($cname)"

    for ip in $ips; do
      log "  $ip 重建 machine-id"
      # 远端脚本用 base64 传输：避免多层引号与 $ 展开在 SSH 里被提前解析
      b64=$(printf '%s' "$RESET_MACHINE_ID_SCRIPT" | base64 | tr -d '\n')
      newmid=$(ssh_run "$ip" "echo $b64 | base64 -d | sh" 2>&1 | tr -d '\r\n')

      if [ -z "$newmid" ] || [ "${newmid:0:6}" = "dry-ru" ]; then
        warn "  $ip machine-id 重建失败，跳过该台（不影响其它台）"
        failed=$((failed+1))
        continue
      fi
      log "  $ip 新 machine-id = ${newmid:0:12}…"
    done

    # 该分组全部 machine-id 重建完成后，按控制面逐个重启 DaemonSet。
    for master in $(g_field "$g" 5); do
      log "  重启 $master 的 manage-agent DaemonSet"
      if [ "$DRY_RUN" = "1" ]; then
        printf '[dry-run] kubectl -n manage rollout restart ds/manage-agent  （master=%s）\n' "$master"
        continue
      fi
      ssh_run "$master" 'kubectl -n manage rollout restart ds/manage-agent && kubectl -n manage rollout status ds/manage-agent --timeout=240s' 2>&1 | tail -2 | sed 's/^/    /'
    done
  done < <(printf '%s\n' "$GROUPS_TXT")

  echo
  if [ "$failed" -gt 0 ]; then
    warn "有 $failed 台 machine-id 重建失败，需人工处理后重跑本阶段"
  fi
  log "stage3 完成。下一步：bash $0 stage4-rebind（重建归属）"
}

# ============ stage4-rebind：重建集群归属 ============
# 新记录的 project_id / cluster_id / business_level1 都是 0，需要重新导入。
# 用 IP 定位（而不是 agent_uuid）：导入接口两者都支持，但 IP 直观、也不受
# uuid 格式影响。
stage4_rebind() {
  need_token
  local g
  printf '%s\n' "$GROUPS_TXT" | while IFS= read -r g; do
    [ -n "$g" ] || continue
    local name cname cid ips
    name=$(g_field "$g" 1)
    cname=$(g_field "$g" 2)
    cid=$(g_field "$g" 3)
    ips=$(g_field "$g" 4)

    echo
    log "分组 $name → 集群 $cid ($cname)"

    # 4a. 导入集群归属映射
    local items="[" ip first=1
    for ip in $ips; do
      if [ $first -eq 0 ]; then items="$items,"; fi
      items="$items{\"ip\":\"$ip\"}"
      first=0
    done
    items="$items]"

    local resp
    resp=$(api POST "/api/v1/projects/$PROJECT_ID/cluster-instance-mappings/import" \
      "{\"cluster_id\":$cid,\"instances\":$items}")
    echo "$resp" | python3 -c '
import sys,json
try:
    d=json.load(sys.stdin); x=d.get("data") or d
    print("    assigned=%s failures=%s" % (x.get("assigned"), x.get("failures")))
except Exception as e:
    print("    解析失败:", e)
'

    # 4b. 写 business_level1（显示在控制台的「所属环境」）
    for ip in $ips; do
      local aid
      aid=$(agent_id_by_ip "$ip")
      if [ -z "$aid" ]; then
        warn "    $ip 未找到对应 agent 记录，跳过 business_level1"
        continue
      fi
      if api PATCH "/api/v1/agents/$aid/asset" \
        "{\"business_level1\":\"$cname\"}" >/dev/null 2>&1; then
        log "    $ip → agent $aid business_level1=$cname"
      else
        warn "    $ip 写 business_level1 失败"
      fi
    done
  done

  echo
  log "stage4 完成。下一步：bash $0 stage5-verify（复核）"
}

# ============ stage5-verify：只读复核 ============
stage5_verify() {
  need_token
  echo
  log "=== 控制面节点清单 ==="
  api_get "/api/v1/agents?page_size=200" 2>/dev/null | python3 -c '
import sys,json
d=json.load(sys.stdin); x=d.get("data") or d
lst=x.get("list") or x.get("items") or []
print("  总节点数: %d" % len(lst))
rows=[]
for a in lst:
    rows.append((a.get("id"), a.get("hostname"), a.get("ip"), a.get("agent_version"),
                 a.get("cluster_id"), a.get("business_level1") or "",
                 (a.get("agent_uuid") or "")[:12]))
for r in sorted(rows, key=lambda z: (z[0] is None, z[0])):
    print("  id=%-4s %-20s %-15s %-7s cluster=%-4s %-26s uuid=%s" % r)
'

  echo
  log "=== 集群节点数（期望：125→4, 126→4, 129→9, 131→5） ==="
  api_get "/api/v1/projects/$PROJECT_ID/clusters" 2>/dev/null | python3 -c '
import sys,json
d=json.load(sys.stdin); x=d.get("data") or d
for c in (x.get("list") or []):
    print("  %-4s %-32s nodes=%s" % (c.get("id"), c.get("name"), c.get("agent_count")))
'

  echo
  log "=== 清单抽样（每个受影响集群取一台） ==="
  local g cid ip aid cand
  printf '%s\n' "$GROUPS_TXT" | while IFS= read -r g; do
    [ -n "$g" ] || continue
    cid=$(g_field "$g" 3)
    ip="" aid=""
    for cand in $(g_field "$g" 4); do
      aid=$(agent_id_by_ip "$cand")
      [ -n "$aid" ] && break
    done
    if [ -z "$aid" ]; then
      warn "  集群 $cid 内未找到任何 agent 记录"
      continue
    fi
    ip=$(api_get "/api/v1/agents/$aid" 2>/dev/null | python3 -c '
import sys,json
try:
    d=json.load(sys.stdin); x=d.get("data") or d
    a=x.get("agent") if isinstance(x, dict) and x.get("agent") else x
    print(a.get("ip") or "")
except Exception:
    print("")
')
    log "  集群 $cid 抽样 agent=$aid ip=$ip"
    api_get "/api/v1/agents/$aid/inventory" 2>/dev/null | python3 -c '
import sys,json
try:
    d=json.load(sys.stdin); x=d.get("data") or d
    print("                   packages=%-6s patches=%-4s users=%-4s nics=%-3s disks=%s" % (
        len(x.get("packages") or []), len(x.get("patches") or []),
        len(x.get("users") or []), len(x.get("nics") or []), len(x.get("disks") or [])))
except Exception as e:
    print("  解析失败", e)
'
  done

  echo
  log "=== 401 风暴是否消失（按 k8s 集群） ==="
  local name master n401
  printf '%s\n' "$GROUPS_TXT" | while IFS= read -r g; do
    [ -n "$g" ] || continue
    name=$(g_field "$g" 1)
    for master in $(g_field "$g" 5); do
      n401=$(ssh_run "$master" 'kubectl -n manage logs -l app.kubernetes.io/name=manage-agent --tail 500 --prefix=true 2>/dev/null | grep -c "invalid agent token"' 2>/dev/null | tr -d '\r\n')
      printf '  %-10s %-16s 最近500行中 invalid agent token = %s\n' "$name" "$master" "${n401:-?}"
    done
  done
  echo
  log "（旧节点重启前的历史日志也算在内，重启后应不再增长；要严格判断请对比 10 分钟后的两次取值）"
  log "stage5 完成。"
}

# ============ 入口 ============
usage() {
  cat <<'EOF'
用法: bash reset-cloned-machine-id.sh <stage> [--yes] [--dry-run]

  stage1-backup   备份 22 台的 machine-id / product_uuid 与控制面归属快照（只读）
  stage2-delete   删除控制面上 4 条旧的共享记录及其清单数据（需 --yes，不可逆）
  stage3-reset    逐台重建 machine-id 并按 k8s 集群重启 agent DaemonSet（需 --yes）
  stage4-rebind   导入新的集群归属并写 business_level1
  stage5-verify   只读复核：节点数、归属、清单、401 是否消失

选项:
  --yes           跳过交互确认（stage2 / stage3 需要）
  --dry-run       只打印将要执行的动作，不真正改动

示例:
  bash reset-cloned-machine-id.sh stage1-backup
  bash reset-cloned-machine-id.sh stage2-delete --yes
  bash reset-cloned-machine-id.sh stage3-reset   --yes
  bash reset-cloned-machine-id.sh stage4-rebind
  bash reset-cloned-machine-id.sh stage5-verify
EOF
}

main() {
  # 先扫参数：--help 优先；--yes / --dry-run 置位；其余是阶段名。
  # bash 3.2 在 set -u 下会把 $var 紧跟全角字符当成变量名的一部分，统一用 ${var}。
  local stage="" a
  for a in "$@"; do
    case "$a" in
      --yes) YES=1 ;;
      --dry-run) DRY_RUN=1 ;;
      -h|--help) usage; exit 0 ;;
      -*) warn "未知参数: ${a}"; usage; exit 2 ;;
      *) stage="$a" ;;
    esac
  done

  case "$stage" in
    stage1-backup) stage1_backup ;;
    stage2-delete) stage2_delete ;;
    stage3-reset)  stage3_reset ;;
    stage4-rebind) stage4_rebind ;;
    stage5-verify) stage5_verify ;;
    "") usage; exit 2 ;;
    *) die "未知阶段: ${stage}（可用阶段见 --help）" ;;
  esac
}

main "$@"
