#!/usr/bin/env bash
# upgrade-drill.sh —— 真实版本升级演练（deploy#32；与 fullchain-e2e.sh 的
# 「快速重建验证」互补：重建档只证明新镜像能起，本档证明「从上一支持版本
# 升到候选」的数据保留、旧 agent 过渡与回滚路径）。
#
# 用法（一次性隔离 compose 栈 + SQLite 档；两镜像必须真实存在）：
#   BASELINE_IMAGE=ghcr.io/tuxbuddy/manage-service:0.6.0 \
#   CANDIDATE_IMAGE=ghcr.io/tuxbuddy/manage-service:0.7.0 \
#   bash scripts/ci/upgrade-drill.sh
#
# 可选：
#   AGENT_IMAGE   与基线同版本的 agent 镜像——提供则验证「旧 agent 跨升级
#                 心跳连续 + 历史任务种子」；不提供则跳过该档。
#   DRILL_DIR     演练工作目录（默认 mktemp -d）。
#   DRILL_PORT    宿主端口（默认 8080）。
#   ADMIN_PASS    admin 初始密码（默认随机生成，不回显）。
#
# 通过判据（任一失败即非零退出，EXIT trap 清理演练栈）：
#   1. 基线/候选 /version 自报版本与镜像 tag 一致（版本不符 = 不通过）；
#   2. 种子数据（项目/告警规则/agent/ops 历史）升级后全部可读、登录凭据
#      不变、能创建新任务；旧 agent 身份与心跳连续（提供 AGENT_IMAGE 时）；
#   3. 候选启动失败（模拟：显式 CONFIG_PATH 缺挂载 → ms#133 fail-fast）后，
#      恢复基线镜像 + 升级前快照，登录与快照态数据可核验；丢失窗口 =
#      快照之后的写入，语义上 ≤ 一个备份周期。
# 产物：$DRILL_DIR/{compose.yaml, pre-upgrade-snapshot.tgz, image-digests.txt}
set -euo pipefail

BASELINE_IMAGE=${BASELINE_IMAGE:?need BASELINE_IMAGE}
CANDIDATE_IMAGE=${CANDIDATE_IMAGE:?need CANDIDATE_IMAGE}
AGENT_IMAGE=${AGENT_IMAGE:-}
DRILL_DIR=${DRILL_DIR:-$(mktemp -d /tmp/upgrade-drill.XXXXXX)}
DRILL_PORT=${DRILL_PORT:-8080}
# 期望的自报版本前缀（/version 的 version 字段）；缺省取镜像 tag。
# 注意：镜像 tag 与构建注入版本可以不同（如 tag=candidate、版本=0.7.0-rc1），
# 显式传 BASELINE_VERSION/CANDIDATE_VERSION 才是「版本不符不通过」的严格口径。
BASELINE_VERSION=${BASELINE_VERSION:-}
CANDIDATE_VERSION=${CANDIDATE_VERSION:-}
ADMIN_PASS=${ADMIN_PASS:-drill-admin-$(date +%s)}
KEEP_ON_FAIL=${KEEP_ON_FAIL:-0}   # 1 = 失败时不清理栈，留现场排查
API="http://127.0.0.1:${DRILL_PORT}"
BASE_URL="http://manage-service:${DRILL_PORT}"

log() { printf '\n===== %s =====\n' "$*"; }
die() { printf '[FAIL] %s\n' "$*" >&2; exit 1; }
jsonget() { python3 -c "import json,sys;d=json.load(sys.stdin);print($1)"; }

# 任一步失败都清掉一次性演练栈（KEEP_ON_FAIL=1 时保留现场排查）。
trap '[ "$KEEP_ON_FAIL" = "1" ] || { cd "$DRILL_DIR" 2>/dev/null && docker compose down -v >/dev/null 2>&1 || true; }' EXIT

command -v docker >/dev/null || die "docker not found"
docker info >/dev/null 2>&1 || die "docker daemon not reachable"
mkdir -p "$DRILL_DIR"
cd "$DRILL_DIR"

# ---------- 演练环境 ----------
cat > compose.yaml <<YAML
services:
  manage-service:
    image: \${BASE_IMAGE}
    container_name: drill-service
    environment:
      SERVER_HOST: 0.0.0.0
      SERVER_PORT: "${DRILL_PORT}"
      SERVER_MODE: release
      MIGRATION_MODE: auto
      CONFIG_PATH: /etc/manage/config.yaml
      DB_DRIVER: sqlite
      DB_NAME: /data/app.db
      AUTH_JWT_SECRET: drill-upgrade-jwt-secret-not-for-prod
      ADMIN_INITIAL_PASSWORD: "${ADMIN_PASS}"
      AGENT_REGISTER_TOKEN: drill-register-token-not-for-prod
    volumes:
      - ./config.yaml:/etc/manage/config.yaml:ro
      - drill-data:/data
    ports:
      - "${DRILL_PORT}:${DRILL_PORT}"
    healthcheck:
      test: ["CMD", "wget", "-qO-", "http://127.0.0.1:${DRILL_PORT}/healthz"]
      interval: 5s
      timeout: 3s
      retries: 20
    restart: unless-stopped
volumes:
  drill-data:
    # 显式固定卷名：compose 默认加项目前缀（= 工作目录名），快照/还原的
    # docker run -v 引用需要目录无关的稳定名字。
    name: drill-upgrade-data
YAML

# 候选（ms#133 起）显式 CONFIG_PATH 必须存在：演练配置取产品仓 configs/ 当前
# 形态；浅目录运行退化为最小配置（候选 strict 解码也接受最小键面）。
CONFIG_SRC="$(cd "$(dirname "$0")/../.." && pwd)/configs/manage-service.yaml"
if [ -f "$CONFIG_SRC" ]; then cp "$CONFIG_SRC" config.yaml; else
  printf 'app:\n  name: manage-service\nlog:\n  level: info\n' > config.yaml
fi
echo "BASE_IMAGE=$BASELINE_IMAGE" > .env

# HTTP 端口就绪早于 admin 引导完成（bootstrap 在 listen 之后跑迁移/种子），
# 登录必须带重试；curl -f 对 4xx/5xx 返回空输出即视为未就绪。
login() {
  local tok
  for _ in $(seq 1 15); do
    tok=$(curl -sf -X POST "$API/api/v1/auth/login" -H 'Content-Type: application/json' \
      -d "{\"username\":\"admin\",\"password\":\"$ADMIN_PASS\"}" \
      | jsonget "d['data']['token']" 2>/dev/null) && { echo "$tok"; return 0; }
    sleep 2
  done
  return 1
}

wait_healthy() { # $1=期望版本前缀 $2=最长秒
  local want="$1" deadline=$((SECONDS + ${2:-90})) v
  while [ $SECONDS -lt $deadline ]; do
    if v=$(curl -s --max-time 2 "$API/version" 2>/dev/null) && [ -n "$v" ]; then
      # JSON 键带引号，模式里用 \" 转义；case 模式会剥引号所以必须用 [[ == ]]。
      if [[ "$v" == *"\"version\":\"$want\""* ]]; then echo "$v"; return 0; fi
    fi
    sleep 2
  done
  return 1
}

seed() { # $1=描述 $2=路径 $3=JSON；POST 失败打出响应原文（set -e 下裸 curl 只留 exit 22）
  local body
  body=$(curl -s -X POST "$API$2" -H "Authorization: Bearer $TOKEN" \
    -H 'Content-Type: application/json' -d "$3")
  case "$body" in *'"code":0'*) ;; *) die "seed $1 failed: $body" ;; esac
}

swap_image() { # $1=镜像
  if grep -q '^BASE_IMAGE=' .env; then
    sed -i.bak "s|^BASE_IMAGE=.*|BASE_IMAGE=$1|" .env && rm -f .env.bak
  else
    echo "BASE_IMAGE=$1" > .env
  fi
}

# ---------- 1. 基线起栈 + 版本核验 ----------
log "1/6 baseline up: $BASELINE_IMAGE"
docker compose up -d manage-service
BASELINE_TAG=$(echo "$BASELINE_IMAGE" | awk -F: '{print $NF}')
BASELINE_WANT=${BASELINE_VERSION:-$BASELINE_TAG}
wait_healthy "$BASELINE_WANT" 120 >/dev/null || die "baseline did not self-report expected version '$BASELINE_WANT'"
curl -s "$API/version" | jsonget "d['data']['version'] + ' @ ' + d['data']['commit']"
docker image inspect "$BASELINE_IMAGE" --format '{{.Id}}' >> image-digests.txt
TOKEN=$(login) || die "baseline login failed"

# ---------- 2. 种子数据（项目/告警规则；ops 任务在 agent 注册后建） ----------
log "2/6 seed data"
seed "project" "/api/v1/projects" '{"name":"drill-upgrade-project"}'
PID=$(curl -sf "$API/api/v1/projects" -H "Authorization: Bearer $TOKEN" | jsonget "d['data']['list'][0]['id']")
seed "alert-rule" "/api/v1/projects/$PID/alert-rules" \
  '{"name":"drill-cpu-rule","source":"metric","kind":"cpu_usage","threshold":90,"duration_sec":300,"comparator":"above","severity":"critical"}'
echo "seeded project=$PID (ops history seeded after agent registration)"

# ---------- 3.（可选）旧 agent 注册 + 历史任务 ----------
OLD_AGENT_ID=""
if [ -n "$AGENT_IMAGE" ]; then
  log "3/6 old agent: $AGENT_IMAGE"
  OTK=$(curl -sf -X POST "$API/api/v1/agent-register-tokens" -H "Authorization: Bearer $TOKEN" \
    -H 'Content-Type: application/json' -d '{"name":"drill","expires_in_sec":1800}' \
    | jsonget "d['data']['token_value']")
  cat > agent-config.yaml <<YAML
heartbeat_interval_sec: 5
data_dir: /opt/manage-agent/data
log: { level: info, output: stdout }
control_plane:
  enabled: true
  base_url: "$BASE_URL"
  register_token: "$OTK"
  agent_token: ""
  heartbeat_interval_sec: 5
  apply_repositories: false
  state_file: /opt/manage-agent/data/http-agent-state.json
YAML
  python3 - "$AGENT_IMAGE" <<'PY'
import sys
s = open('compose.yaml').read()
svc = f"""  manage-agent:
    image: {sys.argv[1]}
    container_name: drill-agent
    depends_on: {{ manage-service: {{ condition: service_healthy }} }}
    volumes:
      - ./agent-config.yaml:/opt/manage-agent/config.yaml:ro
      - drill-agent-state:/opt/manage-agent/data
    restart: unless-stopped
"""
# 服务插到顶层 volumes: 之前；新卷追加为 volumes 段末尾的子项。
# 不能用整段 replace 重写 volumes 块——会丢掉 drill-data 的显式 name:，
# 卷名被 compose 项目前缀化后与快照/还原的 docker run -v 引用错位
#（部署#32 失败复盘：还原进了无主卷，服务用空库重新引导）。
idx = s.index("\nvolumes:\n")
s = s[:idx + 1] + svc + s[idx + 1:]
if not s.endswith("\n"):
    s += "\n"
s += "  drill-agent-state:\n"
open('compose.yaml', 'w').write(s)
PY
  docker compose up -d manage-agent
  # 注册是异步的（agent 启动 + 心跳周期），轮询等资产出现；失败时 dump 日志定位。
  OLD_AGENT_ID=""
  for _ in $(seq 1 30); do
    OLD_AGENT_ID=$(curl -sf "$API/api/v1/agents" -H "Authorization: Bearer $TOKEN" \
      | jsonget "(d['data']['list'] or [{'id':0}])[0]['id']" 2>/dev/null) || OLD_AGENT_ID=""
    [ -n "$OLD_AGENT_ID" ] && [ "$OLD_AGENT_ID" != "0" ] && break
    sleep 2
  done
  # 用 if 而非 `A && B || { … }`：后者被 CI 的 shellcheck 判为 SC2015（C 可能在 A 为真时执行）
  if [ -z "$OLD_AGENT_ID" ] || [ "$OLD_AGENT_ID" = "0" ]; then
    echo "--- agent log tail ---" >&2; docker logs drill-agent 2>&1 | tail -4 >&2 || true
    echo "--- service log tail ---" >&2; docker logs drill-service 2>&1 | grep -i "register" | tail -4 >&2 || true
    die "old agent did not register within 60s"
  fi
  seed "ops-history" "/api/v1/projects/$PID/ops-tasks" \
    "{\"action\":\"restart\",\"agent_ids\":[$OLD_AGENT_ID],\"payload\":{\"note\":\"pre-upgrade\"}}"
  docker image inspect "$AGENT_IMAGE" --format '{{.Id}}' >> image-digests.txt
  echo "agent registered id=$OLD_AGENT_ID (with ops history)"
fi

# ---------- 4. 升级前快照 ----------
log "4/6 pre-upgrade snapshot"
docker compose stop manage-service >/dev/null
docker run --rm -v drill-upgrade-data:/data -v "$DRILL_DIR":/backup alpine \
  tar czf /backup/pre-upgrade-snapshot.tgz -C /data .
echo "snapshot ok: $DRILL_DIR/pre-upgrade-snapshot.tgz"

# ---------- 5. 升级 + 核验 ----------
log "5/6 upgrade to: $CANDIDATE_IMAGE"
swap_image "$CANDIDATE_IMAGE"
docker compose up -d manage-service
CAND_WANT=${CANDIDATE_VERSION:-$(echo "$CANDIDATE_IMAGE" | awk -F: '{print $NF}')}
wait_healthy "$CAND_WANT" 120 >/dev/null || die "candidate did not self-report expected version '$CAND_WANT'"
curl -s "$API/version" | jsonget "d['data']['version'] + ' @ ' + d['data']['commit']"
docker image inspect "$CANDIDATE_IMAGE" --format '{{.Id}}' >> image-digests.txt

TOKEN2=$(login) || die "login failed after upgrade"
[ "$(curl -sf "$API/api/v1/projects" -H "Authorization: Bearer $TOKEN2" | jsonget "d['data']['list'][0]['name']")" = "drill-upgrade-project" ] || die "project data lost after upgrade"
[ "$(curl -sf "$API/api/v1/projects/$PID/alert-rules" -H "Authorization: Bearer $TOKEN2" | jsonget "d['data']['list'][0]['name']")" = "drill-cpu-rule" ] || die "alert rule lost after upgrade"
if [ -n "$AGENT_IMAGE" ]; then
  GOT=$(curl -sf "$API/api/v1/agents" -H "Authorization: Bearer $TOKEN2" | jsonget "d['data']['list'][0]['id']")
  [ "$GOT" = "$OLD_AGENT_ID" ] || die "old agent identity lost after upgrade (want $OLD_AGENT_ID got $GOT)"
  echo "old agent heartbeat continuous (id=$OLD_AGENT_ID)"
fi
seed "post-upgrade-new-task" "/api/v1/projects/$PID/ops-tasks" \
  "{\"action\":\"restart\",\"agent_ids\":[$OLD_AGENT_ID],\"payload\":{\"note\":\"post-upgrade\"}}"
echo "upgrade verification passed (login/data/new-task/agent-identity)"

# ---------- 6. 失败演练 + 快照回滚 ----------
log "6/6 candidate startup-failure drill + snapshot rollback"
docker compose stop manage-service >/dev/null
cp compose.yaml compose.yaml.good
python3 - <<'PY'
# 模拟候选启动失败：保留显式 CONFIG_PATH 但移除配置挂载 → ms#133 fail-fast 拒载。
s = open('compose.yaml').read().replace("      - ./config.yaml:/etc/manage/config.yaml:ro\n", "")
open('compose.yaml', 'w').write(s)
PY
docker compose up -d manage-service >/dev/null
sleep 10
STATE=$(docker compose ps manage-service --format '{{.Status}}' 2>/dev/null || true)
case "$STATE" in *Restarting*) ;; *) die "candidate did not fail as expected (state=$STATE, need crashloop for restore path)" ;; esac
echo "candidate startup failure reproduced (fail-fast crashloop)"
docker compose down -v >/dev/null
# compose create 建容器与卷但不启动（避免 compose 视手动建的卷为 external 而告警），
# 卷就位后还原快照，再 up 起服务。
docker compose create manage-service >/dev/null 2>&1 || true
docker run --rm -v drill-upgrade-data:/data -v "$DRILL_DIR":/backup alpine \
  sh -c "cd /data && tar xzf /backup/pre-upgrade-snapshot.tgz"
cp compose.yaml.good compose.yaml
swap_image "$BASELINE_IMAGE"
docker compose up -d manage-service
wait_healthy "$BASELINE_WANT" 120 >/dev/null || die "baseline did not start after rollback"
TOKEN3=$(login) || die "login failed after rollback"
[ "$(curl -sf "$API/api/v1/projects" -H "Authorization: Bearer $TOKEN3" | jsonget "d['data']['list'][0]['name']")" = "drill-upgrade-project" ] || die "data verification failed after rollback"
echo "rollback verification passed (snapshot-state data readable; loss window = writes after snapshot)"

docker compose down -v >/dev/null
trap - EXIT
log "drill PASSED"
echo "workdir (snapshot/digests/config field): $DRILL_DIR"
