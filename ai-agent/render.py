#!/usr/bin/env python3
"""Render the immutable terminal ConfigMap from its pinned public certificate."""
import json
from pathlib import Path
import sys

import terminal


def render(public_pem):
    terminal.check(public_pem.startswith("-----BEGIN CERTIFICATE-----") and
                   "PRIVATE KEY" not in public_pem, "只接受公开证书")
    cfg = {
        "apiVersion": "v1", "kind": "ConfigMap", "immutable": True,
        "metadata": {
            "namespace": terminal.NAMESPACE, "name": terminal.RUNTIME,
            "labels": {"app.kubernetes.io/name": "ai-agent",
                       "app.kubernetes.io/managed-by": "sdk020",
                       "app.kubernetes.io/version": "sdk-0.2.0"},
        },
        "data": {
            "config.yaml": Path(__file__).with_name("config.yaml").read_text(encoding="utf-8"),
            "ca.crt": public_pem,
            "job.json": json.dumps(terminal.job("ai-agent-session"), sort_keys=True, ensure_ascii=False),
            "image": terminal.IMAGE, "sdk": "v0.2.0", "binary.sha256": terminal.BINARY_HASH,
            "revision": terminal.REVISION,
        },
    }
    terminal.verify_runtime(cfg)
    return cfg


if __name__ == "__main__":
    try:
        print(json.dumps(render(sys.stdin.buffer.read(65537).decode("ascii")), ensure_ascii=False))
    except (UnicodeError, OSError, RuntimeError) as exc:
        sys.exit(f"无法生成终端配置 {exc}")
