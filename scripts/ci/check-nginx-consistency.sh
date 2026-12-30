#!/usr/bin/env bash
# 六份 nginx 配置 location /api/ 关键指令漂移闸（deploy#26 验收）。
# 覆盖落点：
#   1. nginx/manage-console.conf            （compose / 镜像内主配置，同步源）
#   2. k8s/base/manage-console.nginx.conf   （kustomize base，关键指令须与源一致）
#   3. k8s/manage/files/manage-console.conf （chart 副本，须与源 byte-equal）
#   4. nginx/manage-panel.conf.tmpl         （单机面板模板）
#   5. 上式按 docker 模式参数渲染出的 manage-panel-server.conf（容器路径实际生效形态）
#   6. frontend-context/nginx/manage-console.conf（ARM64 镜像内置配置）
# 任何一份丢掉关键指令（如 proxy_request_buffering off）或偏离源配置即失败。
# selftest.sh 必须在 sync-k8s-configs.sh 之前调用本脚本：sync 会 cp 覆盖 chart 副本，
# 先跑才能拦下「源改了、副本忘了同步」的已提交漂移。
# bash 3.2 兼容（无关联数组）；错误只走 stderr；可传沙箱根目录参数供负路径自测。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
BASE="${1:-$ROOT}"
FAILURES=0

fail() { echo "漂移闸 FAIL: $*" >&2; FAILURES=$((FAILURES + 1)); }

# location /api/ 必须逐条具备的关键指令（与 nginx/manage-console.conf 源一致）。
# 单引号字面量：$upstream_proto 是 nginx 变量，不是 shell 变量（SC2016 有意为之）
# shellcheck disable=SC2016
CRITICAL_LINES='proxy_pass http://manage_service;
proxy_http_version 1.1;
proxy_set_header Host $http_host;
proxy_set_header Connection "";
proxy_set_header X-Forwarded-Proto $upstream_proto;
proxy_request_buffering off;
proxy_connect_timeout 350ms;
proxy_next_upstream error timeout;
proxy_next_upstream_tries 3;
proxy_next_upstream_timeout 1200ms;'

# 抽取 location /api/ { ... } 整块（花括号计数，命中第一个即止；允许行首缩进）
extract_api_location() {
    awk '
        !inblock && /^[[:space:]]*location \/api\/ \{/ { inblock = 1; depth = 0 }
        inblock {
            line = $0
            depth += gsub(/\{/, "{", line) - gsub(/\}/, "}", line)
            print line
            if (depth <= 0) exit
        }
    ' "$1"
}

check_api_block() { # file
    local file="$1" block want
    if [ ! -f "$file" ]; then
        fail "$file 不存在"
        return
    fi
    block="$(extract_api_location "$file" | sed 's/^[[:space:]]*//')"
    if [ -z "$block" ]; then
        fail "$file 未找到 location /api/ 块"
        return
    fi
    if ! grep -Eq '^[[:space:]]*zone manage_service 128k;' "$file" ||
        grep -Eq '^[[:space:]]*proxy_next_upstream .*non_idempotent' "$file"; then
        fail "$file 必须共享上游失败状态，禁止重放已发送的非幂等请求"
    fi
    while IFS= read -r want; do
        [ -n "$want" ] || continue
        # here-string 喂 grep，不走管道（pipefail 下 grep 退出码有竞态，SC2337）
        if ! grep -Fqx -- "$want" <<< "$block"; then
            fail "$file 的 location /api/ 缺少/偏离关键指令: $want"
        fi
    done <<< "$CRITICAL_LINES"
}

# 1) chart 副本 byte-equal（sync-k8s-configs.sh 的产物；漂移 = 忘了跑 sync）
# 纪律：过程输出一律 stderr，stdout 只留最终通过判定一行（负路径自测断言 stdout 干净）
for replica in k8s/manage/files/manage-console.conf k8s/base/manage-console.nginx.conf frontend-context/nginx/manage-console.conf; do
    if ! cmp -s "$BASE/nginx/manage-console.conf" "$BASE/$replica"; then
        fail "$replica 与 nginx/manage-console.conf 不是逐字节一致（跑 scripts/sync-k8s-configs.sh）"
    fi
done

# 静态资源 404 不能带上一年缓存。面板的宿主机 nginx 不要求 gzip_static 模块。
# shellcheck disable=SC2016
for config in "$BASE/nginx/manage-console.conf" "$BASE/nginx/manage-panel.conf.tmpl"; do
    if ! grep -Fq 'map $status $manage_asset_cache {' "$config" ||
        ! grep -Fq 'default "no-store";' "$config" ||
        ! grep -Fq 'add_header Cache-Control $manage_asset_cache always;' "$config" ||
        ! grep -Fq 'location /trpc. {' "$config"; then
        fail "$config 必须保留 /trpc. 代理并对未命中资源返回 no-store"
    fi
done
if ! grep -Fq 'gzip_static on;' "$BASE/nginx/manage-console.conf"; then
    fail "镜像内 nginx 缺少 gzip_static on"
fi

# 2) 三份源配置的 /api/ 关键指令集合
check_api_block "$BASE/nginx/manage-console.conf"
check_api_block "$BASE/k8s/base/manage-console.nginx.conf"
check_api_block "$BASE/nginx/manage-panel.conf.tmpl"

# OIDC 回调的 code / state 和来源页不写入控制台访问日志。Chart 副本已由 cmp 校验。
# shellcheck disable=SC2016
for config in "$BASE/nginx/manage-console.conf" "$BASE/k8s/base/manage-console.nginx.conf" "$BASE/nginx/manage-panel.conf.tmpl"; do
    log_name=main
    if [ "$config" = "$BASE/nginx/manage-panel.conf.tmpl" ]; then log_name=manage_panel; fi
    log_format="$(sed -n "/^[[:space:]]*log_format $log_name /,/;$/p" "$config")"
    if ! grep -Eq "^[[:space:]]*access_log [^ ]+ $log_name;" "$config" ||
        ! grep -Fq '"$request_method $uri $server_protocol"' <<< "$log_format" ||
        grep -Eq '\$(request([^_a-zA-Z0-9]|$)|request_uri|args|query_string|http_referer)' <<< "$log_format"; then
        fail "$config 的访问日志须保留请求路径并排除 OIDC 查询参数和来源页"
    fi
done

# 3) 渲染出的面板容器路径（与 install-panel.sh render_panel_nginx 的 docker 模式参数一致：
#    listen 80 / 上游 manage-service:18080 / 静态根 /usr/share/nginx/html）
RENDER_TMP="$(mktemp)"
trap 'rm -f "$RENDER_TMP"' EXIT
if [ -f "$BASE/nginx/manage-panel.conf.tmpl" ]; then
    sed -e 's|__LISTEN_PORT__|80|g' \
        -e 's|__SERVICE_ADDR__|manage-service:18080|g' \
        -e 's|__CONSOLE_ROOT__|/usr/share/nginx/html|g' \
        "$BASE/nginx/manage-panel.conf.tmpl" > "$RENDER_TMP"
    check_api_block "$RENDER_TMP"
    # 模板占位符必须全部被 render_panel_nginx 的三个替换覆盖，不得残留
    if grep -n '__[A-Z][A-Z_]*__' "$RENDER_TMP" >/dev/null; then
        # awk 读全量输入（不用 head，避免 pipefail 下 grep SIGPIPE 竞态）
        fail "面板模板渲染后残留未替换占位符（新增占位符须同步 render_panel_nginx）: $(grep '__[A-Z][A-Z_]*__' "$RENDER_TMP" | awk 'NR<=3')"
    fi
fi

if [ "$FAILURES" -gt 0 ]; then
    echo "漂移闸：$FAILURES 项失败" >&2
    exit 1
fi
echo "漂移闸通过：六份 nginx 配置 /api/ 关键指令一致"
