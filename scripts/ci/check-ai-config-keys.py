#!/usr/bin/env python3
"""AI 配置键面对拍（issue deploy#50）。

对拍三方键面，防 deploy/ai/configs 与 ai-service 模板再次漂移：
1. ai/configs/ai-service.yaml 的段/叶键 ⊆ ai-service internal/conf/config.go
   fileConfig 的 yaml 标签（权威键面）；
2. 死键回归拦截：auth.token_ttl_hours / integration.im_gateway_base_url /
   integration.permission_token（兼容样例键，无运行时字段）不得再出现；
3. ai/configs/diagagent.yaml 顶层键 ⊆ ai-service etc/diagagent.yaml.example；
4. ai/k8s/ai/files/ 副本与 configs/ 同步（ai/scripts/sync-k8s-configs.sh 产物）。

用法：python3 scripts/ci/check-ai-config-keys.py [--ai-service <path>]
默认在 CI 里以 --ai-service ../ai-service（检出兄弟仓）运行；本地无兄弟仓时
传路径，否则仅做 3/4 项与死键检查并提示。
"""
from __future__ import annotations

import argparse
import re
import sys
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[2]

# 兼容样例键：fileConfig 里有 yaml 标签但注释明确「无对应运行时字段」，
# deploy 模板不得再携带（issue #50 删除项）。
DEAD_KEYS = [
    ("auth", "token_ttl_hours"),
    ("integration", "im_gateway_base_url"),
    ("integration", "permission_token"),
]

# issue #50 要求补齐的段（fileConfig 已有、旧 deploy 模板缺失）
REQUIRED_SECTIONS = ["tracing", "shutdown_timeout_sec", "embedding", "diag", "agent", "permgate"]

YAML_TAG = re.compile(r'yaml:"([a-z0-9_]+)')


def fileconfig_yaml_tags(go_src: str) -> set[str]:
    """取 fileConfig 结构体块内全部 yaml 标签（含嵌套子结构与顶层标量）。"""
    match = re.search(r"\ntype fileConfig struct \{", go_src)
    if not match:  # 兼容结构体重命名/拆分
        return set(re.findall(YAML_TAG, go_src))
    start = match.end()
    depth = 1
    i = start
    while depth and i < len(go_src):
        depth += go_src[i] == "{"
        depth -= go_src[i] == "}"
        i += 1
    return set(re.findall(YAML_TAG, go_src[start:i]))


def leaf_keys(node, prefix=()):
    """产出 (路径…, 叶键) 序列；dict 递归，list 只取首元素样例。"""
    if isinstance(node, dict):
        for key, value in node.items():
            yield (*prefix, key)
            yield from leaf_keys(value, (*prefix, key))
    elif isinstance(node, list) and node and isinstance(node[0], dict):
        yield from leaf_keys(node[0], prefix)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--ai-service", default="",
                        help="ai-service 仓路径（缺省取 ../ai-service 或 CI 检出位置）")
    args = parser.parse_args()

    failures: list[str] = []

    ai_config = yaml.safe_load((ROOT / "ai/configs/ai-service.yaml").read_text())
    assert isinstance(ai_config, dict)

    for dead in DEAD_KEYS:
        node = ai_config
        for part in dead:
            node = node.get(part) if isinstance(node, dict) else None
        if node is not None:
            failures.append(f"死键回归：{'.'.join(dead)} 是兼容样例键，无运行时效果，应删除（issue #50）")

    ai_service = Path(args.ai_service) if args.ai_service else None
    if ai_service is None:
        candidate = ROOT.parent / "ai-service"
        ai_service = candidate if (candidate / "internal/conf/config.go").exists() else None

    if ai_service:
        tags = fileconfig_yaml_tags((ai_service / "internal/conf/config.go").read_text())
        if not tags:
            failures.append("未能从 ai-service config.go 解析 fileConfig yaml 标签（上游结构变了？）")
        else:
            for path in leaf_keys(ai_config):
                key = path[-1]
                if key not in tags:
                    failures.append(f"ai-service.yaml 键不在 fileConfig 键面：{'.'.join(path)}")
            missing = [s for s in REQUIRED_SECTIONS if s not in ai_config]
            if missing:
                failures.append(f"ai-service.yaml 缺段：{', '.join(missing)}（issue #50 要求对齐 fileConfig）")

        example = ai_service / "etc/diagagent.yaml.example"
        if example.exists():
            example_keys = set(yaml.safe_load(example.read_text()))
            agent_keys = set(yaml.safe_load((ROOT / "ai/configs/diagagent.yaml").read_text()))
            extra = agent_keys - example_keys
            if extra:
                failures.append(f"diagagent.yaml 顶层键不在 example 模板：{sorted(extra)}")
            for section in ("agent", "server"):
                if section not in agent_keys:
                    failures.append(f"diagagent.yaml 缺 {section} 段（issue #50：此前依赖隐式默认值）")
    else:
        print("warn: 未找到 ai-service 仓，跳过键面对拍（仅做死键/副本检查）")

    # chart 副本同步（ai/scripts/sync-k8s-configs.sh 产物）
    for name in ("ai-service.yaml", "diaglite.yaml"):
        src = ROOT / f"ai/configs/{name}"
        dst = ROOT / f"ai/k8s/ai/files/{name}"
        if src.exists() and dst.exists() and src.read_text() != dst.read_text():
            failures.append(f"ai/k8s/ai/files/{name} 与 ai/configs/{name} 不同步：跑 bash ai/scripts/sync-k8s-configs.sh")

    if failures:
        for failure in failures:
            print(f"::error::{failure}", file=sys.stderr)
        return 1
    print("OK: ai 配置键面对拍通过（ai-service.yaml / diagagent.yaml / chart 副本）")
    return 0


if __name__ == "__main__":
    sys.exit(main())
