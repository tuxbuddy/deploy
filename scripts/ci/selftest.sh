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
for f in scripts/*.sh scripts/ci/*.sh; do
    bash -n "$f" && ok "语法 $f" || fail "语法 $f"
done

echo "== shellcheck（存在才跑）=="
if command -v shellcheck >/dev/null 2>&1; then
    shellcheck scripts/*.sh scripts/ci/*.sh && ok "shellcheck" || fail "shellcheck"
else
    echo "skip: 无 shellcheck"
fi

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
for f in ["docker/compose.yaml"]:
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
trap 'rm -rf "$TMPDIR_SELFTEST"' EXIT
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

if [ "$FAILURES" -gt 0 ]; then
    echo "== 自测失败：$FAILURES 项 =="
    exit 1
fi
echo "== 自测全部通过 =="
