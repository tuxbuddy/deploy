#!/usr/bin/env bash
# 全链路 E2E：安装 → 健康检查 → agent 注册 → 升级 → 备份 → 破坏 → 恢复 → 数据存活校验。
# 由 CI 的 fullchain-e2e job（ubuntu-latest + docker compose）执行，本地有 docker 也可跑：
#   bash scripts/ci/fullchain-e2e.sh
#
# 覆盖 issue #6 的验收链路：
#   1. 全新安装（compose 基线 = SQLite；FULLCHAIN_MYSQL=1 时带 mysql profile）
#   2. 控制面 /health + admin 登录（release 模式密钥真实校验）
#   3. agent 真实注册（POST /api/v1/agents/register，非 shim）+ 心跳
#   4. 升级：替换镜像后 docker compose up -d 重建（真实升级机制：同卷重建 + 健康恢复）
#      —— E2E_OLD_SERVICE_IMAGE 指向已发布的历史 tag 时即为真实 N-1 → 当前；
#         缺省用当前镜像派生子镜像（注入标记文件）模拟「新版本」，验证的是升级
#         机制而非代码差异（CI 不构建兄弟仓，见脚本尾部说明）。
#   5. scripts/backup.sh 备份
#   6. 破坏性变更：清空 manage-data 卷（mysql 变体另 DROP DATABASE）
#   7. scripts/restore.sh 恢复
#   8. 存活校验：升级前注册的 per-agent token 心跳成功 + admin 登录成功
#      （token 是破坏后必然失效、只有恢复才能找回的数据，断言最强）
#
# 镜像来源：默认拉取 ghcr.io/tuxbuddy/manage-service:latest（CI 不构建兄弟仓）。
# ok/fail 只做 echo，`A && ok || fail` 在本脚本中恒等价于 if-else（全文件禁用 SC2015）
# shellcheck disable=SC2015
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
DOCKER_DIR="$ROOT/docker"
SERVICE_PORT=18080
CONSOLE_PORT=18081
WORK="$(mktemp -d /tmp/manage-fullchain.XXXXXX)"
trap 'cleanup_env; rm -rf "$WORK"' EXIT

FULLCHAIN_MYSQL="${FULLCHAIN_MYSQL:-0}"
OLD_IMAGE="${E2E_OLD_SERVICE_IMAGE:-ghcr.io/tuxbuddy/manage-service:latest}"
JWT_SECRET="$(head -c32 /dev/urandom | od -An -tx1 | tr -d ' \n')"
ADMIN_PASS="E2e-Admin-$(head -c8 /dev/urandom | od -An -tx1 | tr -d ' \n')"
REGISTER_TOKEN="e2e-register-$(head -c8 /dev/urandom | od -An -tx1 | tr -d ' \n')"
MYSQL_PASS="e2e-mysql-$(head -c8 /dev/urandom | od -An -tx1 | tr -d ' \n')"

ok()   { echo "ok: $1"; }
fail() { echo "FAIL: $1"; echo "FAIL: $1" >&2; FAILURES=$((FAILURES + 1)); }
die()  { echo "E2E 中止：$1" >&2; exit 1; }
FAILURES=0

command -v docker >/dev/null || die "需要 docker"
docker compose version >/dev/null 2>&1 || die "需要 docker compose v2"

# ---- 准备 .env（compose 强校验三项密钥）----
# MYSQL_ROOT_PASSWORD 即便 sqlite 基线也要给：compose 对整份文件插值（含未启用
# profile 的服务），缺了会在 mysql 服务的 ${VAR:?} 上直接报错
cat > "$DOCKER_DIR/.env.e2e" <<EOF
AUTH_JWT_SECRET=$JWT_SECRET
ADMIN_INITIAL_PASSWORD=$ADMIN_PASS
AGENT_REGISTER_TOKEN=$REGISTER_TOKEN
MYSQL_ROOT_PASSWORD=$MYSQL_PASS
CONSOLE_PORT=$CONSOLE_PORT
SERVICE_PORT=$SERVICE_PORT
EOF
if [ "$FULLCHAIN_MYSQL" = 1 ]; then
    cat >> "$DOCKER_DIR/.env.e2e" <<EOF
DB_DRIVER=mysql
DB_HOST=mysql
DB_PORT=3306
DB_USER=root
DB_PASSWORD=$MYSQL_PASS
DB_NAME=manage
EOF
fi
cleanup_env() { rm -f "$DOCKER_DIR/.env.e2e"; }
# 项目隔离：默认用 compose.yaml 固定项目名 manage（卷 manage_manage-data）。
# 本地开发机想完全不动默认栈时用 E2E_PROJECT=manage-e2e 跑（卷/容器名全部隔离）。
E2E_PROJECT="${E2E_PROJECT:-manage}"
VOLUME_NAME="${E2E_PROJECT}_manage-data"
PROJ_ARGS=""
[ "$E2E_PROJECT" != "manage" ] && PROJ_ARGS="-p $E2E_PROJECT"
# --profile 是 compose 全局 flag（须在 up/config 子命令之前）
PROFILE_ARGS=""
[ "$FULLCHAIN_MYSQL" = 1 ] && PROFILE_ARGS="--profile mysql"
C="docker compose $PROJ_ARGS $PROFILE_ARGS --env-file $DOCKER_DIR/.env.e2e -f $DOCKER_DIR/compose.yaml"

# 数据安全守卫：演练会清空数据卷（破坏→恢复）。发现已存在的卷先拒绝——
# CI runner 天然干净；本地开发机的卷可能是真实数据，确认后显式
# E2E_WIPE_VOLUME=1 允许删除，或改用 E2E_PROJECT=<其他名> 完全隔离。
# mysql 卷一并纳入：残留旧卷的 root 密码与本轮随机密码不符会导致
# Access denied 假失败（MYSQL_DATABASE/密码只在数据目录首次初始化时生效）。
GUARD_VOLUMES="$VOLUME_NAME"
[ "$FULLCHAIN_MYSQL" = 1 ] && GUARD_VOLUMES="$GUARD_VOLUMES ${E2E_PROJECT}_mysql-data"
for _v in $GUARD_VOLUMES; do
    if docker volume inspect "$_v" >/dev/null 2>&1; then
        if [ "${E2E_WIPE_VOLUME:-0}" = 1 ]; then
            docker volume rm "$_v" >/dev/null
        else
            die "检测到已存在数据卷 ${_v}（可能是真实数据），E2E 会清空它；确认后 E2E_WIPE_VOLUME=1 重跑，或 E2E_PROJECT=<其他名> 隔离"
        fi
    fi
done
# 拉起前确保端口干净（上次运行残留等）
$C down --remove-orphans >/dev/null 2>&1 || true

wait_health() {
    local _i
    for _i in $(seq 1 90); do
        if curl -fsS "http://127.0.0.1:$SERVICE_PORT/health" >/dev/null 2>&1; then
            return 0
        fi
        sleep 2
    done
    return 1
}

# 登录拿 admin JWT；用法：admin_login <token变量名>
admin_login() {
    local out code
    out="$(curl -fsS -X POST http://127.0.0.1:$SERVICE_PORT/api/v1/auth/login \
        -H 'Content-Type: application/json' \
        -d "{\"username\":\"admin\",\"password\":\"$ADMIN_PASS\"}" 2>/dev/null)" || return 1
    code="$(printf '%s' "$out" | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d.get("code", -1))')" || return 1
    [ "$code" = "0" ] || return 1
    printf '%s' "$out" | python3 -c 'import json,sys; print(json.load(sys.stdin)["data"]["token"])'
}

# 心跳；用法：agent_heartbeat <agent_id> <agent_token>；成功（code=0）退出 0
agent_heartbeat() {
    local out code
    out="$(curl -fsS -X POST "http://127.0.0.1:$SERVICE_PORT/api/v1/agents/$1/heartbeat" \
        -H "X-Agent-Token: $2" -H 'Content-Type: application/json' -d '{}' 2>/dev/null)" || return 1
    code="$(printf '%s' "$out" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("code", -1))')" || return 1
    [ "$code" = "0" ]
}

echo "== 1. 全新安装（镜像 ${OLD_IMAGE}）=="
# ghcr 包私有且 CI 的 GITHUB_TOKEN 未必有访问权：拉取失败时回退本地已加载镜像
# （CI 从源码自建/本地此前已构建），此时升级段退化为同版本重建，机制仍被验证。
if ! docker pull "$OLD_IMAGE" >/dev/null 2>&1; then
    if ! docker image inspect "$OLD_IMAGE" >/dev/null 2>&1; then
        die "基线镜像 $OLD_IMAGE 拉取失败且本地不存在（可设 E2E_OLD_SERVICE_IMAGE 指向可用镜像）"
    fi
    echo "   ! 无法拉取 $OLD_IMAGE（私有包/网络），改用本地镜像作为升级基线（非真实 N-1）"
fi
docker tag "$OLD_IMAGE" ghcr.io/tuxbuddy/manage-service:latest
# shellcheck disable=SC2086
$C up -d >/dev/null
if wait_health; then ok "控制面 /health 就绪"; else fail "安装后 /health 180s 未就绪"; die "无法继续"; fi

echo "== 2. admin 登录 =="
# 登录结果只断言成功即可（恢复后第 8 步会再登录一次）
ADMIN_TOKEN="$(admin_login)" && ok "admin 登录成功" || { fail "admin 登录失败"; die "无法继续"; }

echo "== 3. agent 注册 + 心跳（release 模式仅一次性令牌：先建 mrt_ 令牌再注册）=="
# manage-service#2 起 release 缺省 AGENT_ONETIME_TOKEN_ONLY=true，共享令牌注册路径
# 关闭（共享令牌仅回退模式可用）。E2E 走真实发版形态：admin 铸一枚一次性令牌注册。
ONE_TIME_TOKEN="$(curl -fsS -X POST http://127.0.0.1:$SERVICE_PORT/api/v1/agent-register-tokens \
    -H "Authorization: Bearer $ADMIN_TOKEN" -H 'Content-Type: application/json' \
    -d '{"description":"fullchain-e2e","ttl_hours":1}' \
    | python3 -c 'import json,sys; print(json.load(sys.stdin)["data"]["token_value"])')"
[ -n "$ONE_TIME_TOKEN" ] && ok "一次性注册令牌铸造成功" || { fail "一次性令牌铸造失败"; die "无法继续"; }
AGENT_UUID="e2e-$(head -c8 /dev/urandom | od -An -tx1 | tr -d ' \n')"
REG_BODY="{\"agent_uuid\":\"$AGENT_UUID\",\"hostname\":\"e2e-restore-probe\",\"ip\":\"10.0.0.42\",\"mac\":\"aa:bb:cc:dd:ee:01\",\"os_name\":\"e2e\",\"os_family\":\"linux\",\"os_version_id\":\"1\",\"arch\":\"amd64\",\"agent_version\":\"e2e-v1\"}"
REG_OUT="$(curl -fsS -X POST http://127.0.0.1:$SERVICE_PORT/api/v1/agents/register \
    -H "X-Register-Token: $ONE_TIME_TOKEN" -H 'Content-Type: application/json' -d "$REG_BODY")" \
    && ok "注册请求成功（一次性令牌）" || { fail "agent 注册失败"; die "无法继续"; }
read -r AGENT_ID AGENT_TOKEN <<EOF
$(printf '%s' "$REG_OUT" | python3 -c 'import json,sys; d=json.load(sys.stdin); a=d["data"]["agent"]; print(a["id"], d["data"]["agent_token"])')
EOF
[ -n "$AGENT_ID" ] && [ -n "$AGENT_TOKEN" ] && ok "agent id=$AGENT_ID 拿到 per-agent token" \
    || { fail "注册响应缺 id/agent_token"; die "无法继续"; }
if agent_heartbeat "$AGENT_ID" "$AGENT_TOKEN"; then ok "升级前心跳成功"; else fail "升级前心跳失败"; fi

echo "== 4. 升级（compose up -d 重建同卷容器）=="
# 从当前镜像派生子镜像（注入标记文件）保证镜像 ID 变化 → compose 检测到镜像更新
# 真正重建容器；E2E_OLD_SERVICE_IMAGE 指向历史 tag 时，这里就是真实 N-1 → 新版。
printf 'FROM ghcr.io/tuxbuddy/manage-service:latest\nRUN echo e2e-upgrade > /e2e-upgrade-marker\n' \
    > "$WORK/Dockerfile.upgrade"
docker build -q -f "$WORK/Dockerfile.upgrade" -t ghcr.io/tuxbuddy/manage-service:latest "$WORK" >/dev/null
$C up -d >/dev/null
if wait_health; then ok "升级后 /health 就绪"; else fail "升级后 /health 未就绪"; fi
$C exec manage-service cat /e2e-upgrade-marker >/dev/null 2>&1 \
    && ok "新镜像容器已接管（标记文件在场）" || fail "容器未用新镜像重建"
if agent_heartbeat "$AGENT_ID" "$AGENT_TOKEN"; then ok "升级后 agent 数据仍在"; else fail "升级后 agent 心跳失败"; fi

echo "== 5. 备份 =="
COMPOSE_PROJECT="$E2E_PROJECT" MANAGE_DATA_VOLUME="$VOLUME_NAME" \
    bash "$ROOT/scripts/backup.sh" "$WORK/backups" \
    || { fail "backup.sh 失败"; die "无法继续"; }
ls "$WORK/backups"/manage-data-*.tgz >/dev/null 2>&1 \
    && ok "卷备份产物在场" || fail "缺 manage-data tgz"

echo "== 6. 破坏性变更（清空数据卷）=="
$C stop manage-service >/dev/null
docker run --rm -v "$VOLUME_NAME":/data alpine sh -c 'rm -rf /data/*'
if [ "$FULLCHAIN_MYSQL" = 1 ]; then
    # DROP 后必须 CREATE：MYSQL_DATABASE 只在 mysql 数据目录首次初始化时生效，
    # 卷已存在时被 DROP 的库不会自动重建——缺库会让 service 起不来（1049）
    # 变量由容器内 sh 展开，主机侧不展开
    # shellcheck disable=SC2016
    $C exec -T mysql sh -c 'exec mysql -uroot -p"$MYSQL_ROOT_PASSWORD" -e "DROP DATABASE IF EXISTS manage; CREATE DATABASE manage;"'
fi
$C up -d >/dev/null
if wait_health; then
    if agent_heartbeat "$AGENT_ID" "$AGENT_TOKEN"; then
        fail "破坏后旧 token 仍有效——破坏不彻底，后续断言无效"
    else
        ok "破坏生效：旧 per-agent token 已失效"
    fi
else
    die "破坏后 /health 未就绪，无法继续"
fi

echo "== 7. 恢复 =="
# ENV_FILE：restore.sh 用同一份 .env 拉起（FULLCHAIN_MYSQL=1 时 DB_* 不能落回默认
# SQLite）；COMPOSE_PROJECT/MANAGE_DATA_VOLUME：隔离项目名时栈与卷名不同
ENV_FILE="$DOCKER_DIR/.env.e2e" COMPOSE_PROJECT="$E2E_PROJECT" \
    MANAGE_DATA_VOLUME="$VOLUME_NAME" \
    bash "$ROOT/scripts/restore.sh" "$WORK/backups" --yes \
    || { fail "restore.sh 失败"; die "无法继续"; }

echo "== 8. 存活校验 =="
if agent_heartbeat "$AGENT_ID" "$AGENT_TOKEN"; then
    ok "恢复后升级前注册的 agent + per-agent token 心跳成功"
else
    fail "恢复后 agent 心跳失败——数据未存活"
fi
admin_login >/dev/null && ok "恢复后 admin 登录成功" || fail "恢复后 admin 登录失败"

if [ "$FAILURES" -gt 0 ]; then
    echo "== 全链路 E2E 失败：$FAILURES 项（工作目录 $WORK 已清理）=="
    exit 1
fi
echo "== 全链路 E2E 通过：装得上、升得动、坏得起、救得回 =="
