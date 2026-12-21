#!/usr/bin/env bash
# drift-check.sh — GitOps 漂移对拍兜底（issue deploy#5 阶段二）。
#
# 把本仓的声明渲染出来，与可达集群的实际状态做 server-side dry-run 对拍
# （kubectl diff，不改动集群）。无可达集群上下文时 no-op 退出 0 —— CI 无凭据
# 环境保持绿，本机/带凭据环境做真实对拍。Argo CD 侧的持续漂移检测见
# docs/gitops.md 与 gitops/argocd-application.yaml；本脚本是不依赖 Argo 的兜底。
#
# 用法：
#   scripts/ci/drift-check.sh                                   # chart 渲染（默认）
#   scripts/ci/drift-check.sh --values my-values.yaml           # 与现网安装参数保持一致
#   scripts/ci/drift-check.sh --set mysql.enabled=true --set secrets.mysqlRootPassword=x
#   scripts/ci/drift-check.sh --kustomize k8s/base              # kustomize 树渲染
#   scripts/ci/drift-check.sh --namespace manage --out /tmp/drift
#
# 退出码：0 = 无漂移或 no-op（无可达集群/缺工具）；1 = 用法错误；
#         2 = 检测到漂移；3 = 对拍执行失败（渲染异常、kubectl 报错）。
# 本文件的 `A && B || C` 恒为参数校验 + C 必然 exit（同 selftest.sh 约定）；
# CI 旧版 shellcheck 仍按 info 报 SC2015，故按仓约定全文件禁用。
# shellcheck disable=SC2015
set -euo pipefail

MODE=chart
NS=manage
VALUES_FILE=""
KS_PATH=""
OUT_DIR=""
EXTRA_SETS=()

usage() {
	cat >&2 <<'EOF'
用法: scripts/ci/drift-check.sh [--namespace NS] [--values FILE] [--set K=V ...]
                                 [--kustomize PATH] [--out DIR]
  --namespace NS   目标命名空间（默认 manage）
  --values FILE    helm values 文件（与现网安装参数保持一致；chart 模式）
  --set K=V        追加 helm --set（可重复；chart 模式）
  --kustomize PATH 改用 kustomize 树渲染（如 k8s/base、k8s/overlays/full）
  --out DIR        渲染产物/差异文件输出目录（默认临时目录）
EOF
}

while [ $# -gt 0 ]; do
	case "$1" in
		--namespace) [ $# -ge 2 ] || { echo "缺参数值：--namespace" >&2; exit 1; }; NS="$2"; shift 2 ;;
		--values)    [ $# -ge 2 ] || { echo "缺参数值：--values" >&2; exit 1; }; VALUES_FILE="$2"; shift 2 ;;
		--set)       [ $# -ge 2 ] || { echo "缺参数值：--set" >&2; exit 1; }; EXTRA_SETS+=("$2"); shift 2 ;;
		--kustomize) [ $# -ge 2 ] || { echo "缺参数值：--kustomize" >&2; exit 1; }; MODE=kustomize; KS_PATH="$2"; shift 2 ;;
		--out)       [ $# -ge 2 ] || { echo "缺参数值：--out" >&2; exit 1; }; OUT_DIR="$2"; shift 2 ;;
		-h|--help)   usage; exit 1 ;;   # help 也走 stderr 与非零退出（脚本用于 CI，无交互场景）
		*) echo "未知参数：$1（见 --help）" >&2; exit 1 ;;
	esac
done

noop() {
	echo "note: $1（跳过漂移对拍，退出 0）" >&2
	exit 0
}

# ---- 参数校验（错误只走 stderr）----
if [ "$MODE" = kustomize ]; then
	[ -n "$KS_PATH" ] && [ -d "$KS_PATH" ] || { echo "--kustomize 需要存在的目录：$KS_PATH" >&2; exit 1; }
	[ -f "$KS_PATH/kustomization.yaml" ] || { echo "$KS_PATH/kustomization.yaml 不存在（不是 kustomize 树）" >&2; exit 1; }
else
	if [ -n "$VALUES_FILE" ]; then
		[ -f "$VALUES_FILE" ] || { echo "values 文件不存在：$VALUES_FILE" >&2; exit 1; }
	fi
fi
if [ -n "$OUT_DIR" ]; then
	mkdir -p "$OUT_DIR" || { echo "无法创建输出目录：$OUT_DIR" >&2; exit 1; }
fi

# ---- 集群可达性预检（不可达一律 no-op，保持 CI 绿）----
command -v kubectl >/dev/null 2>&1 || noop "未安装 kubectl"
kubectl config current-context >/dev/null 2>&1 || noop "无可达集群上下文（kubeconfig 为空）"
kubectl cluster-info --request-timeout=10s >/dev/null 2>&1 || noop "集群不可达（cluster-info 10s 超时）"

# ---- 渲染声明 ----
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
OUT_DIR="${OUT_DIR:-$(mktemp -d "${TMPDIR:-/tmp}/manage-drift-check.XXXXXX")}"
mkdir -p "$OUT_DIR"
RENDERED="$OUT_DIR/rendered.yaml"

if [ "$MODE" = kustomize ]; then
	echo "==> kustomize 渲染：$KS_PATH"
	# kubectl 内建 kustomize，无需独立二进制
	kubectl kustomize "$KS_PATH" > "$RENDERED"
else
	command -v helm >/dev/null 2>&1 || noop "未安装 helm（chart 渲染需要；或改用 --kustomize）"
	# 先同步配置副本，保证 chart files/ 与 configs/ 同源（与 helm install 前的动作一致）
	bash "$ROOT/scripts/sync-k8s-configs.sh" >/dev/null
	# existingSecret 用占位名：不渲染 Secret（密钥对象由运维侧管理，不进对拍范围，
	# kubectl diff 只对拍输入里出现的对象，缺席即不比）。
	SET_ARGS=(--set "existingSecret=drift-check-placeholder")
	if [ -n "$VALUES_FILE" ]; then SET_ARGS+=(--values "$VALUES_FILE"); fi
	for kv in "${EXTRA_SETS[@]+"${EXTRA_SETS[@]}"}"; do SET_ARGS+=(--set "$kv"); done
	echo "==> helm template 渲染（namespace=${NS}）"
	helm template manage "$ROOT/k8s/manage" --namespace "$NS" "${SET_ARGS[@]}" > "$RENDERED"
fi

if [ ! -s "$RENDERED" ]; then
	echo "渲染产物为空，中止（退出码 3）" >&2
	exit 3
fi
OBJECTS="$(grep -c '^kind:' "$RENDERED" || true)"

# ---- 对拍（kubectl diff：0 一致 / 1 有差异 / >1 执行失败）----
echo "==> kubectl diff（server-side dry-run，不改动集群；对象数 ${OBJECTS}）"
DIFF_OUT="$(kubectl diff --namespace "$NS" --request-timeout=60s -f "$RENDERED" 2>"$OUT_DIR/diff.stderr")" \
	&& RC=0 || RC=$?
printf '%s\n' "$DIFF_OUT" > "$OUT_DIR/diff.txt"

case $RC in
	0)
		echo "无漂移：渲染与集群一致（$OBJECTS 个对象）"
		echo "产物目录：$OUT_DIR"
		exit 0
		;;
	1)
		{ echo "检测到漂移：集群实际状态与 Git 声明不一致（$OBJECTS 个对象已对拍）"
		  echo "差异已保存：$OUT_DIR/diff.txt；渲染产物：$OUT_DIR/rendered.yaml"
		  echo "收敛方式：变更走 Git 提交（PR 评审）后 argocd app sync / helm upgrade；见 docs/gitops.md"; } >&2
		# 差异正文是诊断信息，走 stderr（stdout 保持纪律：结果摘要已在上方）
		printf '%s\n' "$DIFF_OUT" >&2
		exit 2
		;;
	*)
		{ echo "对拍执行失败（kubectl diff 退出码 ${RC}）"; cat "$OUT_DIR/diff.stderr" >&2; } >&2
		exit 3
		;;
esac
