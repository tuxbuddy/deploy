#!/usr/bin/env python3
"""内核矩阵档位源文件 kernel-matrix-tiers.yaml 的机器可读消费入口（issue #12）。

bash 侧（scripts/ci/ebpf-kernel-matrix.sh）经本入口读取档位定义，不再在
case 里硬编码档位：

  python3 scripts/ci/kernel-matrix-tiers.py check            # schema/结构校验
  python3 scripts/ci/kernel-matrix-tiers.py list             # 全部档位 id（文件顺序）
  python3 scripts/ci/kernel-matrix-tiers.py default-list     # --tier both 的展开（default_run: true）
  python3 scripts/ci/kernel-matrix-tiers.py get <id> <字段>   # 单字段（列表字段空格拼接）
  python3 scripts/ci/kernel-matrix-tiers.py dump             # 规范 JSON（--dump-tiers、对账）

字段（get 的第二参）：label arch distro kernel semantics default_run
  image_url image_format qemu_binary qemu_machine accel_kvm accel_tcg
  seed_attach firmware qemu_extra baseline_attach min_attached
  expect_supported expect_attach expect_degrade expect_load_fail
  scenarios perf_gate perf_soak

解析：PyYAML 优先；缺失回退 scripts/mini_yaml.py 的 MiniYaml（与发行清单
check-release-consistency.py 同一实现）。两种解析器的类型差异（如
default_run 的 true、soak_s 的 240）在 normalize 阶段统一强转。
退出码：0 成功；1 解析/校验/字段错误（错误只走 stderr）；2 用法错误。
"""
from __future__ import annotations

import json
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
TIER_FILE = os.path.join(HERE, "kernel-matrix-tiers.yaml")
TIER_REL = "scripts/ci/kernel-matrix-tiers.yaml"
SCRIPTS_DIR = os.path.dirname(HERE)

SCHEMA = "ebpf-kernel-matrix-tiers/v1"
SEMANTICS = {"degrade", "full"}
SEED_ATTACH = {"cdrom", "virtio-disk"}
PERF_GATES = {"hard", "info"}
# correctness-scenarios.sh 支持的 PROBE 集（manage-agent 仓同名脚本；
# issue #17 扩面：offcpu/profile/tcp/oom/reclaim 五场景与 agent 侧
# correctness-scenarios.sh 的 scenario_* 实现同名对齐）
SCENARIOS = {"blockio", "vfs", "irq", "offcpu", "tcp", "reclaim", "profile", "oom"}
ID_RE = re.compile(r"^[a-z][a-z0-9-]*$")
PROBE_RE = re.compile(r"^[a-z][a-z0-9_]*$")


def _err(msg: str) -> "ValueError":
    return ValueError(msg)


def _as_str(v: object, where: str) -> str:
    if isinstance(v, str):
        return v
    raise _err(f"{where}: 需要字符串，得到 {v!r}")


def _as_bool(v: object, where: str) -> bool:
    if isinstance(v, bool):
        return v
    if isinstance(v, str) and v.lower() in ("true", "false"):
        return v.lower() == "true"
    raise _err(f"{where}: 需要布尔值 true/false，得到 {v!r}")


def _as_int(v: object, where: str) -> int:
    if isinstance(v, bool):
        raise _err(f"{where}: 需要整数，得到 {v!r}")
    if isinstance(v, int):
        return v
    if isinstance(v, str) and re.fullmatch(r"-?\d+", v.strip()):
        return int(v.strip())
    raise _err(f"{where}: 需要整数，得到 {v!r}")


def _as_list(v: object, where: str) -> list:
    if v is None:
        return []
    if isinstance(v, list):
        return [_as_str(x, f"{where}[{i}]") for i, x in enumerate(v)]
    raise _err(f"{where}: 需要列表，得到 {v!r}")


def _need(mapping: object, key: str, where: str) -> object:
    if not isinstance(mapping, dict) or key not in mapping or mapping[key] is None:
        raise _err(f"{where}: 缺少必填字段 {key}")
    return mapping[key]


def load_raw() -> dict:
    if not os.path.isfile(TIER_FILE):
        raise _err(f"档位源文件不存在：{TIER_FILE}")
    text = open(TIER_FILE, encoding="utf-8").read()
    try:
        import yaml  # type: ignore

        data = yaml.safe_load(text)
    except ImportError:
        if SCRIPTS_DIR not in sys.path:
            sys.path.insert(0, SCRIPTS_DIR)
        from mini_yaml import MiniYaml

        data = MiniYaml(text).parse()
    if not isinstance(data, dict):
        raise _err("档位源文件顶层必须是映射")
    return data


def normalize(raw: object, idx: int) -> dict:
    """把一个档位条目强转成规范结构（两种解析器统一后的类型）。"""
    where = f"tiers[{idx}]"
    if not isinstance(raw, dict):
        raise _err(f"{where}: 需要映射，得到 {raw!r}")
    tier: dict = {}
    tier["id"] = _as_str(_need(raw, "id", where), f"{where}.id")
    where = f"tiers[{idx}]({tier['id']})"
    tier["label"] = _as_str(_need(raw, "label", where), f"{where}.label")
    tier["arch"] = _as_str(_need(raw, "arch", where), f"{where}.arch")
    tier["distro"] = _as_str(_need(raw, "distro", where), f"{where}.distro")
    tier["kernel"] = _as_str(_need(raw, "kernel", where), f"{where}.kernel")
    tier["semantics"] = _as_str(_need(raw, "semantics", where), f"{where}.semantics")
    tier["default_run"] = _as_bool(_need(raw, "default_run", where), f"{where}.default_run")

    image = _need(raw, "image", where)
    tier["image"] = {
        "url": _as_str(_need(image, "url", f"{where}.image"), f"{where}.image.url"),
        "format": _as_str(_need(image, "format", f"{where}.image"), f"{where}.image.format"),
    }

    qemu = _need(raw, "qemu", where)
    accel = _need(qemu, "accel", f"{where}.qemu")
    tier["qemu"] = {
        "binary": _as_str(_need(qemu, "binary", f"{where}.qemu"), f"{where}.qemu.binary"),
        "machine": _as_str(qemu.get("machine") or "", f"{where}.qemu.machine"),
        "accel": {
            "kvm": _as_str(accel.get("kvm") or "", f"{where}.qemu.accel.kvm"),
            "tcg": _as_str(_need(accel, "tcg", f"{where}.qemu.accel"), f"{where}.qemu.accel.tcg"),
        },
        "seed_attach": _as_str(
            _need(qemu, "seed_attach", f"{where}.qemu"), f"{where}.qemu.seed_attach"
        ),
        "firmware": _as_list(qemu.get("firmware"), f"{where}.qemu.firmware"),
        "extra_args": _as_list(qemu.get("extra_args"), f"{where}.qemu.extra_args"),
    }

    probes = _need(raw, "probes", where)
    tier["probes"] = {
        "baseline_attach": _as_list(
            probes.get("baseline_attach"), f"{where}.probes.baseline_attach"
        ),
        "min_attached": _as_int(probes.get("min_attached"), f"{where}.probes.min_attached"),
    }

    expect = raw.get("expect")
    if expect is None:
        expect = {}
    tier["expect"] = {
        "supported": _as_list(expect.get("supported"), f"{where}.expect.supported"),
        "attach": _as_list(expect.get("attach"), f"{where}.expect.attach"),
        "degrade": _as_list(expect.get("degrade"), f"{where}.expect.degrade"),
        # load_fail：doctor 判 enabled 但**编译产物在本档内核结构性不可载**
        # （4.19 verifier 拒载 / 无 BTF<5.2 / 无 ringbuf<5.8）的探针集——
        # 档位源显式声明的可预期 load 失败（degrade 语义：reason 可见不计败）。
        "load_fail": _as_list(expect.get("load_fail"), f"{where}.expect.load_fail"),
    }

    tier["scenarios"] = _as_list(_need(raw, "scenarios", where), f"{where}.scenarios")

    perf = _need(raw, "perf", where)
    tier["perf"] = {
        "gate": _as_str(_need(perf, "gate", f"{where}.perf"), f"{where}.perf.gate"),
        "soak_s": _as_int(_need(perf, "soak_s", f"{where}.perf"), f"{where}.perf.soak_s"),
    }
    return tier


def load_tiers() -> tuple[dict, list]:
    data = load_raw()
    schema = data.get("schema")
    if schema != SCHEMA:
        raise _err(f"schema 不匹配：期望 {SCHEMA}，得到 {schema!r}")
    raw_tiers = data.get("tiers")
    if not isinstance(raw_tiers, list) or not raw_tiers:
        raise _err("tiers 必须是非空列表")
    return data, [normalize(t, i) for i, t in enumerate(raw_tiers)]


def check() -> int:
    """结构校验（漂移闸的第一道：格式/枚举/唯一性/跨字段一致性）。"""
    errors: list[str] = []
    try:
        data, tiers = load_tiers()
    except ValueError as e:
        print(str(e), file=sys.stderr)
        return 1
    _ = data
    seen: set = set()
    defaults = 0
    for t in tiers:
        tid = t["id"]
        where = f"档位 {tid}"
        if not ID_RE.match(tid):
            errors.append(f"{where}: id 需匹配 {ID_RE.pattern}")
        if tid in seen:
            errors.append(f"{where}: id 重复")
        seen.add(tid)
        if t["semantics"] not in SEMANTICS:
            errors.append(f"{where}: semantics 只能是 {'/'.join(sorted(SEMANTICS))}")
        if t["default_run"]:
            defaults += 1
        if not t["image"]["url"].startswith("https://"):
            errors.append(f"{where}: image.url 必须是 https 官方发布目录")
        if t["arch"] not in t["image"]["url"]:
            # 架构与镜像对拍：amd64 档不能挂 arm64 镜像（反之亦然）
            errors.append(
                f"{where}: arch={t['arch']} 未出现在 image.url（{t['image']['url']}）——架构与镜像不匹配"
            )
        if not t["qemu"]["binary"].startswith("qemu-system-"):
            errors.append(f"{where}: qemu.binary 需为 qemu-system-*")
        if not t["qemu"]["accel"]["tcg"]:
            errors.append(f"{where}: qemu.accel.tcg 不能为空（无 KVM 时的兜底）")
        if t["qemu"]["seed_attach"] not in SEED_ATTACH:
            errors.append(f"{where}: qemu.seed_attach 只能是 {'/'.join(sorted(SEED_ATTACH))}")
        for a in t["qemu"]["extra_args"]:
            if not a.startswith("-"):
                errors.append(f"{where}: qemu.extra_args 需为 - 开头的 QEMU 参数串，得到 {a!r}")
        if t["probes"]["min_attached"] < 0:
            errors.append(f"{where}: probes.min_attached 不能为负")
        for p in t["probes"]["baseline_attach"]:
            if not PROBE_RE.match(p):
                errors.append(f"{where}: probes.baseline_attach 含非法探针名 {p!r}")
        for kind in ("supported", "attach", "degrade", "load_fail"):
            for p in t["expect"][kind]:
                if not PROBE_RE.match(p):
                    errors.append(f"{where}: expect.{kind} 含非法探针名 {p!r}")
        if not t["scenarios"]:
            errors.append(f"{where}: scenarios 不能为空")
        for s in t["scenarios"]:
            if s not in SCENARIOS:
                errors.append(
                    f"{where}: 场景 {s!r} 不在 correctness-scenarios.sh 支持集 {'/'.join(sorted(SCENARIOS))}"
                )
        if t["perf"]["gate"] not in PERF_GATES:
            errors.append(f"{where}: perf.gate 只能是 {'/'.join(sorted(PERF_GATES))}")
        if t["perf"]["soak_s"] <= 0:
            errors.append(f"{where}: perf.soak_s 需为正整数")
    if defaults == 0:
        errors.append("至少一个档位需要 default_run: true（--tier both 的展开）")
    if errors:
        for e in errors:
            print(e, file=sys.stderr)
        return 1
    return 0


GETTERS = {
    "label": lambda t: t["label"],
    "arch": lambda t: t["arch"],
    "distro": lambda t: t["distro"],
    "kernel": lambda t: t["kernel"],
    "semantics": lambda t: t["semantics"],
    "default_run": lambda t: "true" if t["default_run"] else "false",
    "image_url": lambda t: t["image"]["url"],
    "image_format": lambda t: t["image"]["format"],
    "qemu_binary": lambda t: t["qemu"]["binary"],
    "qemu_machine": lambda t: t["qemu"]["machine"],
    "accel_kvm": lambda t: t["qemu"]["accel"]["kvm"],
    "accel_tcg": lambda t: t["qemu"]["accel"]["tcg"],
    "seed_attach": lambda t: t["qemu"]["seed_attach"],
    "firmware": lambda t: " ".join(t["qemu"]["firmware"]),
    "qemu_extra": lambda t: " ".join(t["qemu"]["extra_args"]),
    "baseline_attach": lambda t: " ".join(t["probes"]["baseline_attach"]),
    "min_attached": lambda t: str(t["probes"]["min_attached"]),
    "expect_supported": lambda t: " ".join(t["expect"]["supported"]),
    "expect_attach": lambda t: " ".join(t["expect"]["attach"]),
    "expect_degrade": lambda t: " ".join(t["expect"]["degrade"]),
    "expect_load_fail": lambda t: " ".join(t["expect"]["load_fail"]),
    "scenarios": lambda t: " ".join(t["scenarios"]),
    "perf_gate": lambda t: t["perf"]["gate"],
    "perf_soak": lambda t: str(t["perf"]["soak_s"]),
}


def cmd_get(tier_id: str, field: str) -> int:
    getter = GETTERS.get(field)
    if getter is None:
        print(f"未知字段：{field}（可用：{' '.join(sorted(GETTERS))}）", file=sys.stderr)
        return 1
    try:
        _, tiers = load_tiers()
    except ValueError as e:
        print(str(e), file=sys.stderr)
        return 1
    for t in tiers:
        if t["id"] == tier_id:
            sys.stdout.write(getter(t) + "\n")
            return 0
    print(
        f"未知档位：{tier_id}（可用：{' '.join(t['id'] for t in tiers)}）",
        file=sys.stderr,
    )
    return 1


def cmd_list(default_only: bool) -> int:
    try:
        _, tiers = load_tiers()
    except ValueError as e:
        print(str(e), file=sys.stderr)
        return 1
    for t in tiers:
        if default_only and not t["default_run"]:
            continue
        sys.stdout.write(t["id"] + "\n")
    return 0


def cmd_dump() -> int:
    try:
        data, tiers = load_tiers()
    except ValueError as e:
        print(str(e), file=sys.stderr)
        return 1
    out = {
        "schema": data.get("schema"),
        "source": TIER_REL,
        "tiers": tiers,
    }
    json.dump(out, sys.stdout, ensure_ascii=False, indent=2)
    sys.stdout.write("\n")
    return 0


def main(argv: list) -> int:
    if not argv:
        print(__doc__, file=sys.stderr)
        return 2
    cmd = argv[0]
    try:
        if cmd == "check":
            return check()
        if cmd == "list":
            return cmd_list(False)
        if cmd == "default-list":
            return cmd_list(True)
        if cmd == "dump":
            return cmd_dump()
        if cmd == "get":
            if len(argv) != 3:
                print("get 需要 <档位 id> <字段> 两个参数", file=sys.stderr)
                return 2
            return cmd_get(argv[1], argv[2])
    except ValueError as e:
        print(str(e), file=sys.stderr)
        return 1
    print(f"未知子命令：{cmd}（check|list|default-list|get|dump）", file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
