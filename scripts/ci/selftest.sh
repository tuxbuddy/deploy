#!/usr/bin/env bash
# manage 仓库脚本自测（CI 多系统矩阵 + 本地可跑）。
# 用法：bash scripts/ci/selftest.sh
# 覆盖：bash -n 语法（macOS CI 即 bash 3.2 基线）、shellcheck、错误路径、
#       stdout/stderr 纪律、无 docker 依赖的真实执行路径。
# 需要 docker/兄弟仓库的路径不在本脚本范围（compose 验证在 CI 的独立 job）。
# ok/fail 只做 echo，`A && ok || fail` 在本脚本中恒等价于 if-else（全文件禁用 SC2015）
# shellcheck disable=SC2015
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT"
FAILURES=0

ok()   { echo "ok: $1"; }
fail() { echo "FAIL: $1"; FAILURES=$((FAILURES + 1)); }

# 期望命令失败且 stderr 输出包含指定子串（错误纪律：stdout 不出错误信息）。
# 命令由调用方自带解释器，如：expect_fail 描述 子串 env VAR=x bash scripts/foo.sh
expect_fail() {
    local desc="$1" want="$2"; shift 2
    local out rc=0
    out="$("$@" 2>&1 1>/dev/null)" || rc=$?
    if [ "$rc" -eq 0 ]; then fail "${desc}（应失败但退出 0）"; return; fi
    case "$out" in
        *"$want"*) ok "$desc";;
        *) fail "${desc}（stderr 不含「${want}」）：$out";;
    esac
    # stdout 必须为空（shellkit 约定：错误只走 stderr）
    local stdout
    stdout="$("$@" 2>/dev/null)" && rc=0 || rc=$?
    [ -z "$stdout" ] && ok "${desc}，stdout 干净" || fail "${desc}，错误泄漏到 stdout"
}

# 期望命令成功
expect_ok() {
    local desc="$1"; shift
    if "$@" >/dev/null 2>&1; then ok "$desc"; else fail "$desc"; fi
}

echo "== bash -n 语法（本机 bash：$(bash --version | head -1 | awk '{print $4}')）=="
# scripts/e2e/*.sh 一并纳入（outage-drill 等 compose e2e；e2e 目录用 .gitignore
# 排除产物 out/，脚本本体入库）。e2e 脚本首参探针在下方错误路径区覆盖。
for f in scripts/*.sh scripts/ci/*.sh scripts/e2e/*.sh; do
    bash -n "$f" && ok "语法 $f" || fail "语法 $f"
done

echo "== shellcheck（存在才跑）=="
if command -v shellcheck >/dev/null 2>&1; then
    shellcheck scripts/*.sh scripts/ci/*.sh scripts/e2e/*.sh && ok "shellcheck" || fail "shellcheck"
else
    echo "skip: 无 shellcheck"
fi

if python3 -B -m unittest discover -s scripts/e2e -p 'test_duty*.py'; then
    ok "值班演练目标与计时"
else
    fail "值班演练目标与计时"
fi

echo "== bash 3.2 多字节变量名（静态门禁：\$name 紧跟多字节字符时变量名被吃掉首字节）=="
# CI 的 bash ≥ 4 跑不出这个错，只能静态拦；本机 macOS bash 3.2 + UTF-8 才会现场炸
#（first-diagnosis 归属守卫的 die 文案实跑实证）。
expect_ok "bash 3.2 多字节变量名：scripts 无命中" python3 scripts/ci/check-bash32-multibyte.py
MB_TMP="$(mktemp -d)"
# shellcheck disable=SC2016
printf '#!/usr/bin/env bash\nv=x\necho "值是 $v，尾"\n' > "$MB_TMP/bad.sh"
expect_fail "bash 3.2 多字节变量名门禁拦截裸 \$name" "紧跟多字节字符" \
    python3 scripts/ci/check-bash32-multibyte.py "$MB_TMP"
# shellcheck disable=SC2016
printf '#!/usr/bin/env bash\nv=x\necho "值是 ${v}，尾"\n' > "$MB_TMP/bad.sh"
expect_ok "bash 3.2 多字节变量名门禁放行 \${name}" \
    python3 scripts/ci/check-bash32-multibyte.py "$MB_TMP"
rm -rf "$MB_TMP"

echo "== nginx 六份配置 /api/ 漂移闸（check-nginx-consistency.sh，deploy#26）=="
# 必须在 sync 之前跑：sync 会 cp 覆盖 chart 副本，先跑才能拦下已提交的「源改了、
# 副本忘了同步」漂移；正路径断言六份配置（含渲染出的面板容器 conf）关键指令一致。
expect_ok "漂移闸：六份 /api/ 关键指令一致" bash scripts/ci/check-nginx-consistency.sh
# 负路径（沙箱副本）：丢指令 / 副本不同步必须红
NGX_TMP="$(mktemp -d)"
mkdir -p "$NGX_TMP/frontend-context/nginx" "$NGX_TMP/nginx" "$NGX_TMP/k8s/base" "$NGX_TMP/k8s/manage/files"
build_nginx_sandbox() {
    cp frontend-context/nginx/manage-console.conf "$NGX_TMP/frontend-context/nginx/"
    cp nginx/manage-console.conf nginx/manage-panel.conf.tmpl "$NGX_TMP/nginx/"
    cp k8s/base/manage-console.nginx.conf "$NGX_TMP/k8s/base/"
    cp k8s/manage/files/manage-console.conf "$NGX_TMP/k8s/manage/files/"
}
build_nginx_sandbox
printf '# drift\n' >> "$NGX_TMP/frontend-context/nginx/manage-console.conf"
expect_fail "漂移闸拦截镜像内配置漂移" "逐字节一致" \
    bash scripts/ci/check-nginx-consistency.sh "$NGX_TMP"
build_nginx_sandbox
sed '/no-store.*;/d' nginx/manage-panel.conf.tmpl > "$NGX_TMP/nginx/manage-panel.conf.tmpl"
expect_fail "漂移闸拦截缓存临时 404" "no-store" \
    bash scripts/ci/check-nginx-consistency.sh "$NGX_TMP"
build_nginx_sandbox
sed -e '/proxy_request_buffering off;/d' "$NGX_TMP/nginx/manage-console.conf" \
    > "$NGX_TMP/nginx/manage-console.conf.new" \
    && mv "$NGX_TMP/nginx/manage-console.conf.new" "$NGX_TMP/nginx/manage-console.conf"
expect_fail "漂移闸拦截丢失 proxy_request_buffering" "proxy_request_buffering off" \
    bash scripts/ci/check-nginx-consistency.sh "$NGX_TMP"
build_nginx_sandbox
# 用 Nginx 变量字面量模拟代理转发时丢失端口。
# shellcheck disable=SC2016
sed -e 's/Host \$http_host;/Host $host;/' "$NGX_TMP/k8s/base/manage-console.nginx.conf" \
    > "$NGX_TMP/k8s/base/manage-console.nginx.conf.new" \
    && mv "$NGX_TMP/k8s/base/manage-console.nginx.conf.new" "$NGX_TMP/k8s/base/manage-console.nginx.conf"
expect_fail "漂移闸拦截丢失 OIDC 回调端口" "proxy_set_header Host \$http_host;" \
    bash scripts/ci/check-nginx-consistency.sh "$NGX_TMP"
build_nginx_sandbox
# shellcheck disable=SC2016
sed -e 's/\$request_method \$uri \$server_protocol/$request/' "$NGX_TMP/k8s/base/manage-console.nginx.conf" \
    > "$NGX_TMP/k8s/base/manage-console.nginx.conf.new" \
    && mv "$NGX_TMP/k8s/base/manage-console.nginx.conf.new" "$NGX_TMP/k8s/base/manage-console.nginx.conf"
expect_fail "漂移闸拦截记录回调查询串" "排除 OIDC 查询参数" \
    bash scripts/ci/check-nginx-consistency.sh "$NGX_TMP"
build_nginx_sandbox
sed -e '/access_log .* manage_panel;/d' "$NGX_TMP/nginx/manage-panel.conf.tmpl" \
    > "$NGX_TMP/nginx/manage-panel.conf.tmpl.new" \
    && mv "$NGX_TMP/nginx/manage-panel.conf.tmpl.new" "$NGX_TMP/nginx/manage-panel.conf.tmpl"
expect_fail "漂移闸拦截面板继承宿主机默认日志" "排除 OIDC 查询参数" \
    bash scripts/ci/check-nginx-consistency.sh "$NGX_TMP"
build_nginx_sandbox
printf '# drift\n' >> "$NGX_TMP/k8s/manage/files/manage-console.conf"
expect_fail "漂移闸拦截 chart 副本漂移" "逐字节一致" \
    bash scripts/ci/check-nginx-consistency.sh "$NGX_TMP"
build_nginx_sandbox
sed -e 's/proxy_set_header Connection "";//' "$NGX_TMP/nginx/manage-panel.conf.tmpl" \
    > "$NGX_TMP/nginx/manage-panel.conf.tmpl.new" \
    && mv "$NGX_TMP/nginx/manage-panel.conf.tmpl.new" "$NGX_TMP/nginx/manage-panel.conf.tmpl"
expect_fail "漂移闸拦截面板模板偏离" "proxy_set_header Connection" \
    bash scripts/ci/check-nginx-consistency.sh "$NGX_TMP"
build_nginx_sandbox
printf '    # __NEW_PH__\n' >> "$NGX_TMP/nginx/manage-panel.conf.tmpl"
expect_fail "漂移闸拦截模板残留未替换占位符" "残留未替换占位符" \
    bash scripts/ci/check-nginx-consistency.sh "$NGX_TMP"

echo "== sync-k8s-configs.sh 真实执行（仅 cp，跨平台安全）=="
expect_ok "sync 运行" bash ./scripts/sync-k8s-configs.sh
[ -f k8s/manage/files/manage-service.yaml ] && ok "service 配置副本生成" \
    || fail "service 配置副本缺失"
[ -f k8s/manage/files/manage-console.conf ] && ok "nginx 配置副本生成" \
    || fail "nginx 配置副本缺失"

echo "== build-images.sh 错误路径 =="
expect_fail "未知参数被拒"    "未知参数"   bash scripts/build-images.sh --bogus
expect_fail "multi-arch 需 push" "--multi-arch 需要同时 --push" \
    bash scripts/build-images.sh --multi-arch
# 兄弟仓库缺失仅在 CI 检出目录触发（本地开发目录通常存在）
if [ ! -d "$ROOT/../manage-service" ]; then
    expect_fail "缺兄弟仓库报错" "缺少 ../manage-service" bash scripts/build-images.sh
else
    echo "skip: 本地存在兄弟仓库，跳过缺目录测试"
fi

echo "== install-agent.sh 错误路径（root 下的完整安装见容器 E2E job）=="
# 先给足环境变量，确保命中 root 检查而不是 CONTROL_PLANE_URL 检查
if [ "$(id -u)" != 0 ]; then
    expect_fail "非 root 拒绝" "root/sudo" \
        env CONTROL_PLANE_URL="https://x.example" REGISTER_TOKEN=t \
        bash scripts/install-agent.sh
else
    echo "skip: 当前为 root"
fi
if [ -z "${CONTROL_PLANE_URL:-}" ]; then
    expect_fail "缺 CONTROL_PLANE_URL 报错" "CONTROL_PLANE_URL" bash scripts/install-agent.sh
else
    echo "skip: 环境已设 CONTROL_PLANE_URL"
fi

echo "== compose/chart YAML 可解析（有 pyyaml 才跑）=="
if python3 -c 'import yaml' >/dev/null 2>&1; then
    python3 - <<'EOF' && ok "YAML 解析" || fail "YAML 解析"
import yaml, sys
for f in ["docker/compose.yaml", "docker/compose.relay.yaml", "docker/compose.panel.yaml"]:
    yaml.safe_load(open(f))
EOF
else
    echo "skip: 无 pyyaml（compose 校验在 CI ubuntu job 覆盖）"
fi

echo "== release.yaml 发行清单校验（python3 存在才跑）=="
# 脚本自带 MiniYaml 回退，无 pyyaml 也能跑；兄弟仓缺失时自动降级为结构校验。
if command -v python3 >/dev/null 2>&1; then
    expect_ok "发行清单校验" python3 scripts/check-release-consistency.py
else
    echo "skip: 无 python3"
fi

echo "== rollout-agent-fleet.sh / upgrade-agent-fleet.sh 错误路径（只测参数校验，不触网）=="
expect_fail "rollout 缺参数报用法"      "用法"            bash scripts/rollout-agent-fleet.sh
expect_fail "rollout 镜像归档不存在"    "镜像归档不存在"   bash scripts/rollout-agent-fleet.sh /nonexistent.tgz auto 127.0.0.1
expect_fail "rollout runtime 非法"      "runtime 只能是"   bash scripts/rollout-agent-fleet.sh "$ROOT/README.md" bogus 127.0.0.1
expect_fail "upgrade 缺子命令"          "缺少子命令"      bash scripts/upgrade-agent-fleet.sh
expect_fail "upgrade 未知子命令"        "未知子命令"      bash scripts/upgrade-agent-fleet.sh bogus --host 127.0.0.1
expect_fail "upgrade 升级缺二进制"      "缺少二进制"      bash scripts/upgrade-agent-fleet.sh upgrade --host 127.0.0.1 --yes --binary /nonexistent

echo "== 供应链脚本错误路径（syft/cosign 不强求在场，只测参数与缺工具行为）=="
expect_fail "gen-sbom 缺来源"        "必须指定 --image"  bash scripts/gen-sbom.sh
expect_fail "gen-sbom 坏格式"        "--format 只支持"   bash scripts/gen-sbom.sh --dir k8s --output /tmp/x.json --format yaml
expect_fail "gen-sbom 缺目录"        "目录不存在"        bash scripts/gen-sbom.sh --dir /nonexistent --output /tmp/x.json
expect_fail "sign-artifacts 缺子命令" "缺少子命令"        bash scripts/sign-artifacts.sh
expect_fail "sign-artifacts 未知命令" "缺少子命令"        bash scripts/sign-artifacts.sh bogus
expect_fail "push-helm 非 oci 前缀"  "必须是 oci:// 前缀" bash scripts/push-helm-oci.sh --registry https://bad.example
expect_fail "push-helm 缺 chart"     "chart 不存在"       bash scripts/push-helm-oci.sh --chart /nonexistent
# ebpf-sensor 插件收集在镜像导出之前（issue #4），错误路径不需要 docker
expect_fail "offline-bundle ebpf-sensor 路径不存在" "找不到 ebpf_sensor 二进制" \
    bash scripts/build-offline-bundle.sh --no-images --no-chart --ebpf-sensor /nonexistent
# 内核矩阵判定语义自测（夹具对账，无 QEMU；runner 自带 jq）
if command -v jq >/dev/null 2>&1; then
    expect_ok "ebpf-matrix 判定语义自测" bash scripts/ci/ebpf-kernel-matrix.sh --self-test
else
    echo "skip: 无 jq（ebpf-matrix 自测跳过）"
fi
# checksums 不依赖 cosign，真实执行路径可直接测
TMPDIR_SELFTEST="$(mktemp -d)"
# backup.sh 校验链自测（docker 桩）的工作区；与上面共用一条 EXIT trap，
# 后设 trap 会覆盖前者——合并写进同一条，避免重蹈 trap 互相覆盖的坑
# （$NGX_TMP 是漂移闸负路径沙箱，同样并入这里清理）
TMPDIR_BACKUP="$(mktemp -d)"
trap 'rm -rf "$TMPDIR_SELFTEST" "$TMPDIR_BACKUP" "$NGX_TMP"' EXIT
echo hi > "$TMPDIR_SELFTEST/a.txt"
(cd "$TMPDIR_SELFTEST" && bash "$ROOT/scripts/sign-artifacts.sh" checksums a.txt >/dev/null) \
    && ok "sign-artifacts checksums" || fail "sign-artifacts checksums"
[ -f "$TMPDIR_SELFTEST/sha256sums.txt" ] && ok "sha256sums.txt 生成" || fail "sha256sums.txt 生成"

echo "== restore.sh 错误路径（不依赖 docker；备份→恢复全链路在 CI fullchain-e2e）=="
expect_fail "restore 缺参数"       "用法"            bash scripts/restore.sh
expect_fail "restore 缺备份目录"   "备份目录不存在"   bash scripts/restore.sh /nonexistent
TMPDIR_RESTORE="$(mktemp -d)"
echo x > "$TMPDIR_RESTORE/manage-data-2099-01-01-000000.tgz"
# 带 --yes 才能越过非交互守卫，命中时间戳查找错误（守卫在最前，见 restore.sh）
expect_fail "restore 时间戳不存在"  "备份文件不存在"   \
    bash scripts/restore.sh "$TMPDIR_RESTORE" 2099-01-01-000099 --yes
# 非交互（stdin 非 tty）拒绝无 --yes 的覆盖恢复；</dev/null 保证本机 tty 下同样走拒绝分支；
# "$0"/"$1" 特意单引号延迟到 bash -c 展开（SC2016 有意为之），注解紧邻命令行以兼容旧版 shellcheck
# shellcheck disable=SC2016
expect_fail "restore 非交互拒绝"    "非交互环境拒绝"   bash -c 'exec bash "$0" "$1" </dev/null' "$ROOT/scripts/restore.sh" "$TMPDIR_RESTORE"
rm -rf "$TMPDIR_RESTORE"

echo "== backup.sh 写后校验 / stdout 纪律 / temp+rename（docker 桩，无 docker 依赖）=="
# docker 桩：解析 backup.sh 的 `docker run -v <目录>:/backup ... tar czf /backup/<名>`，
# 在宿主目录里产出归档。DOCKER_STUB_MODE：
#   ok      合法 gzip 归档（默认）
#   corrupt 复刻 issue #13 损坏形态——ls -l 文本在前、gzip 魔数在后，tar -tzf 必须拒绝
#   empty   复刻现网 0 字节件
# 区分 mysql 未配置、探测失败、已停止、导出失败和完整批次。
STUB_BIN="$TMPDIR_BACKUP/bin"
mkdir -p "$STUB_BIN"
cat > "$STUB_BIN/docker" <<'STUBEOF'
#!/usr/bin/env bash
set -euo pipefail
if [ "${1:-}" = volume ] && [ "${2:-}" = inspect ]; then
    [ "${DOCKER_STUB_MODE:-ok}" != missing ] || exit 1
    exit 0
fi
if [ "${1:-}" = compose ]; then
    case " $* " in
        *" ps "*)
            [ "${DOCKER_STUB_MODE:-ok}" != probe_error ] || exit 1
            case "${DOCKER_STUB_MODE:-ok}" in
                dump_error|dump_ok|dump_empty) echo test-mysql ;;
                stopped) case " $* " in *" -aq "*) echo stopped-mysql ;; esac ;;
            esac
            exit 0 ;;
        *" exec "*)
            case "${DOCKER_STUB_MODE:-ok}" in
                dump_ok) echo "SELECT 1"; exit 0 ;;
                dump_empty) exit 0 ;;
            esac
            echo "partial SQL"; exit 1 ;;
    esac
fi
[ "${1:-}" = run ] || exit 1
shift
host_out="" arch=""
for arg in "$@"; do
    case "$arg" in
        *:/backup) host_out="${arg%:/backup}" ;;
        /backup/*) arch="$arg" ;;
    esac
done
[ -n "$host_out" ] && [ -n "$arch" ] || { echo "docker 桩：参数解析失败" >&2; exit 1; }
target="$host_out/$(basename "$arch")"
case "${DOCKER_STUB_MODE:-ok}" in
    ok|dump_error|dump_ok|dump_empty)
        d="$(mktemp -d)"
        echo "sqlite-payload" > "$d/app.db"
        tar czf "$target" -C "$d" .
        rm -rf "$d" ;;
    corrupt)
        { printf '%s\n' '-rw-r--r--    1 root     root     619974656 Dec 14 10:21 /data/app.db'
          printf '\037\213'; } > "$target" ;;
    empty) : > "$target" ;;
    *) echo "docker 桩：未知 DOCKER_STUB_MODE=${DOCKER_STUB_MODE}" >&2; exit 1 ;;
esac
STUBEOF
chmod +x "$STUB_BIN/docker"
expect_fail "backup 不自动创建空卷" "源卷不存在" \
    env PATH="$STUB_BIN:$PATH" DOCKER_STUB_MODE=missing bash scripts/backup.sh "$TMPDIR_BACKUP/missing"

expect_fail "backup 不能把解析失败当作没有 MySQL" "无法确认 MySQL" \
    env PATH="$STUB_BIN:$PATH" DOCKER_STUB_MODE=probe_error bash scripts/backup.sh "$TMPDIR_BACKUP/probe"
expect_fail "backup MySQL 半途失败不发布卷" "MySQL 导出失败" \
    env PATH="$STUB_BIN:$PATH" DOCKER_STUB_MODE=dump_error bash scripts/backup.sh "$TMPDIR_BACKUP/pair"
if [ -z "$(ls -A "$TMPDIR_BACKUP/pair")" ]; then
    ok "MySQL 失败没有孤立的卷归档或旁车"
else
    fail "MySQL 失败残留无法恢复的一组文件"
fi

expect_fail "backup 停止的内建 SQL 不能漏掉" "MySQL 已停止" \
    env PATH="$STUB_BIN:$PATH" DOCKER_STUB_MODE=stopped bash scripts/backup.sh "$TMPDIR_BACKUP/stopped"
expect_fail "backup 有效 gzip 不能装空 SQL" "dump 为空" \
    env PATH="$STUB_BIN:$PATH" DOCKER_STUB_MODE=dump_empty bash scripts/backup.sh "$TMPDIR_BACKUP/empty-sql"

BK_PAIR="$TMPDIR_BACKUP/paired snapshot"
expect_ok "backup 打包 SQL 关联摘要" \
    env PATH="$STUB_BIN:$PATH" DOCKER_STUB_MODE=dump_ok bash scripts/backup.sh "$BK_PAIR"
expect_ok "restore 离线校验不调用 Docker" \
    env PATH="$STUB_BIN:$PATH" DOCKER_STUB_MODE=probe_error bash scripts/restore.sh "$BK_PAIR" --check-only
expect_fail "restore 有 SQL 时禁止跳过数据库" "目标 MySQL 未运行" \
    env PATH="$STUB_BIN:$PATH" bash scripts/restore.sh "$BK_PAIR" --yes
expect_fail "restore 解析失败不动数据卷" "无法确认 MySQL" \
    env PATH="$STUB_BIN:$PATH" DOCKER_STUB_MODE=probe_error bash scripts/restore.sh "$BK_PAIR" --yes
expect_fail "restore 离线模式与覆盖互斥" "用法" \
    env PATH="$STUB_BIN:$PATH" bash scripts/restore.sh "$BK_PAIR" --check-only --yes
rm -f "$BK_PAIR"/mysql-*.sql.gz "$BK_PAIR"/mysql-*.sql.gz.sha256
expect_fail "restore 缺 SQL 和旁车同时丢失" "批次与文件不匹配" \
    env PATH="$STUB_BIN:$PATH" bash scripts/restore.sh "$BK_PAIR" --check-only

# 1) 成功路径：stdout 恰好一行 = 归档路径；进度在 stderr；无 .partial 残留
BK_OK="$TMPDIR_BACKUP/ok"
mkdir -p "$BK_OK"
if BK_STDOUT="$(env PATH="$STUB_BIN:$PATH" bash scripts/backup.sh "$BK_OK" 2>"$TMPDIR_BACKUP/ok.err")"; then
    ok "backup 成功（docker 桩）"
else
    fail "backup 成功（docker 桩）"
fi
first="${BK_STDOUT%%$'\n'*}"
if [ "$first" = "$BK_STDOUT" ]; then
    case "$first" in
        "$BK_OK"/manage-data-*.tgz) ok "backup stdout 只有归档路径一行" ;;
        *) fail "backup stdout 不是归档路径：[$BK_STDOUT]" ;;
    esac
else
    fail "backup stdout 混入多行输出：[$BK_STDOUT]"
fi
if [ -n "$first" ] && [ -f "$first" ]; then ok "归档产物在场"; else fail "归档产物缺失：[$first]"; fi
if [ -n "$first" ] && [ -f "$first.sha256" ]; then
    ok ".sha256 旁车生成"
else
    fail ".sha256 旁车缺失"
fi
expect_fail "restore 内建 MySQL 缺对应备份" "缺少 MySQL dump" \
    env PATH="$STUB_BIN:$PATH" DOCKER_STUB_MODE=dump_ok bash scripts/restore.sh "$BK_OK" --yes
grep -q "==> 备份" "$TMPDIR_BACKUP/ok.err" && ok "进度输出走 stderr" || fail "进度未走 stderr"
if [ -z "$(find "$BK_OK" -maxdepth 1 \( -name '*.partial*' -o -name '*.tmp' \) -print)" ]; then
    ok "成功后无 .partial/.tmp 半成品（temp+rename）"
else
    fail "残留半成品：$(find "$BK_OK" -maxdepth 1 \( -name '*.partial*' -o -name '*.tmp' \) -print)"
fi

# 2) 损坏归档（issue #13 形态）：写后校验 fail loudly，且不留下任何产物/半成品
BK_BAD="$TMPDIR_BACKUP/corrupt"
mkdir -p "$BK_BAD"
expect_fail "backup 损坏归档被写后校验拦下" "校验失败" \
    env PATH="$STUB_BIN:$PATH" DOCKER_STUB_MODE=corrupt bash scripts/backup.sh "$BK_BAD"
if [ -z "$(ls -A "$BK_BAD")" ]; then
    ok "校验失败不留下最终产物/半成品（temp+rename）"
else
    fail "校验失败仍残留：$(ls -A "$BK_BAD")"
fi

# 3) 空归档（现网 0 字节件形态）：同样拦下且不落产物
BK_EMPTY="$TMPDIR_BACKUP/empty"
mkdir -p "$BK_EMPTY"
expect_fail "backup 空归档被拦下" "校验失败" \
    env PATH="$STUB_BIN:$PATH" DOCKER_STUB_MODE=empty bash scripts/backup.sh "$BK_EMPTY"
if [ -z "$(ls -A "$BK_EMPTY")" ]; then
    ok "空归档不留下产物"
else
    fail "空归档仍残留：$(ls -A "$BK_EMPTY")"
fi

echo "== restore.sh 解包前校验（先校验后破坏；校验在任何 docker 调用之前）=="
BK_R1="$TMPDIR_BACKUP/restore-corrupt"
mkdir -p "$BK_R1"
echo "junk-not-a-tar" > "$BK_R1/manage-data-2099-01-01-000000.tgz"
expect_fail "restore 损坏备份解包前拦截" "校验失败" \
    bash scripts/restore.sh "$BK_R1" 2099-01-01-000000 --yes
BK_R2="$TMPDIR_BACKUP/restore-sha256"
mkdir -p "$BK_R2/src"
echo y > "$BK_R2/src/f"
tar czf "$BK_R2/manage-data-2099-01-01-000001.tgz" -C "$BK_R2/src" .
echo "0000000000000000000000000000000000000000000000000000000000000000  manage-data-2099-01-01-000001.tgz" \
    > "$BK_R2/manage-data-2099-01-01-000001.tgz.sha256"
expect_fail "restore sha256 不匹配拦截" "sha256" \
    bash scripts/restore.sh "$BK_R2" 2099-01-01-000001 --yes

BK_R3="$TMPDIR_BACKUP/restore-sql"
mkdir -p "$BK_R3"
cp "$BK_R2/manage-data-2099-01-01-000001.tgz" "$BK_R3/"
echo "bad hash" > "$BK_R3/mysql-2099-01-01-000001.sql.gz.sha256"
expect_fail "restore 有摘要时必须提供对应 SQL 文件" "MySQL dump" \
    env PATH="$STUB_BIN:$PATH" bash scripts/restore.sh "$BK_R3" 2099-01-01-000001 --yes
echo "SELECT 1" | gzip > "$BK_R3/mysql-2099-01-01-000001.sql.gz"
expect_fail "restore 结构有效但 SQL 摘要错误" "MySQL dump" \
    env PATH="$STUB_BIN:$PATH" bash scripts/restore.sh "$BK_R3" 2099-01-01-000001 --yes

echo "== outage-drill.sh 错误路径（无 docker 依赖的参数面）=="
expect_fail "drill 未知参数被拒"     "未知参数"   bash scripts/e2e/outage-drill.sh --bogus
expect_fail "drill 非法 window 被拒" "只支持"     bash scripts/e2e/outage-drill.sh --window 5min

echo "== relay-fullchain.sh 错误路径（参数面，无 docker 依赖）=="
expect_fail "relay-fc 未知参数被拒"     "未知参数"   bash scripts/e2e/relay-fullchain.sh --bogus
expect_fail "relay-fc 非法 mode 被拒"   "只支持"     bash scripts/e2e/relay-fullchain.sh --mode bogus
expect_fail "relay-fc streams 非正整数"  "需要正整数" bash scripts/e2e/relay-fullchain.sh --mode perf --streams 0

echo "== first-diagnosis.sh 并行隔离（deploy#33：状态目录按 --server 派生）=="
# up 对不可达服务端会在 /health 探活处失败退出，但状态目录在此之前已创建——
# 以此断言：不同 --server 的状态目录互不相同（tag 在参数解析之后计算），
# 显式 FIRST_DIAG_STATE_DIR 原样生效。无 docker 依赖、无网络副作用。
# 探针不用 expect_fail（脚本头横幅先于可达性检查打印到 stdout，错误纪律
# 由 die 走 stderr 保证；这里只断言 rc!=0、stderr 子串与目录派生）。
FD_TMP="$(mktemp -d)"
fd_tag() { printf '%s' "$1" | python3 -c 'import hashlib,sys;print(hashlib.sha256(sys.stdin.buffer.read()).hexdigest()[:8])'; }
fd_run_fails() { # <描述> <server> [额外env 形如 K=V]：rc!=0 且 stderr 含「控制面不可达」
    local _desc="$1" _srv="$2" _extra="${3:-}" _out _rc=0
    if [ -n "$_extra" ]; then
        _out="$(env TMPDIR="$FD_TMP" FIRST_DIAG_ADMIN_PASSWORD=x "$_extra" \
            bash scripts/e2e/first-diagnosis.sh --server "$_srv" up 2>&1 1>/dev/null)" || _rc=$?
    else
        _out="$(env TMPDIR="$FD_TMP" bash scripts/e2e/first-diagnosis.sh --server "$_srv" up 2>&1 1>/dev/null)" || _rc=$?
    fi
    case "$_out" in *"控制面不可达"*) ;; *) fail "${_desc}（stderr 缺「控制面不可达」）：$_out"; return;; esac
    if [ "$_rc" -ne 0 ]; then ok "${_desc}"; else fail "${_desc}（应失败但退出 0）"; fi
}
fd_run_fails "fd up 对不可达服务端失败退出" "http://127.0.0.1:19991"
fd_run_fails "fd up 对第二个不可达服务端失败退出" "http://127.0.0.1:19992"
FD_TAG1="$(fd_tag 'http://127.0.0.1:19991')"
FD_TAG2="$(fd_tag 'http://127.0.0.1:19992')"
if [ "$FD_TAG1" != "$FD_TAG2" ] \
    && [ -d "$FD_TMP/manage-first-diagnosis-$FD_TAG1/flags" ] \
    && [ -d "$FD_TMP/manage-first-diagnosis-$FD_TAG2/flags" ]; then
    ok "fd 状态目录按 --server 隔离（$FD_TAG1 / ${FD_TAG2}）"
else
    fail "fd 状态目录未按 --server 隔离（$FD_TAG1 / ${FD_TAG2}）"
fi
FD_EXPLICIT="$FD_TMP/fd-explicit"
fd_run_fails "fd up 显式状态目录原样使用" "http://127.0.0.1:19993" "FIRST_DIAG_STATE_DIR=$FD_EXPLICIT"
if [ -d "$FD_EXPLICIT/flags" ]; then
    ok "fd 显式 FIRST_DIAG_STATE_DIR 生效"
else
    fail "fd 显式 FIRST_DIAG_STATE_DIR 未生效"
fi
rm -rf "$FD_TMP"

echo "== panel 自测（scripts/ci/panel-selftest.sh）=="
if bash scripts/ci/panel-selftest.sh; then ok "panel 自测"; else fail "panel 自测"; fi

if [ "$FAILURES" -gt 0 ]; then
    echo "== 自测失败：$FAILURES 项 =="
    exit 1
fi
echo "== 自测全部通过 =="
