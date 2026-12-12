#!/usr/bin/env python3
"""校验 release.yaml（跨仓库统一发行清单）的结构与版本一致性。

三种校验层级（逐层可选，前两层默认执行）：
  1. 结构校验：schema/角色枚举/semver 可解析/repo 唯一/兼容矩阵引用存在。
  2. 工作区校验（默认，兄弟仓存在才逐仓生效）：读取各仓 VERSION /
     package.json / Cargo.toml / Chart.yaml / Makefile，与清单声明对拍。
  3. 远端校验（--remote，需 gh）：对 git_tag 型仓核对远端最新 tag，防漂移。

用法：
  python3 scripts/check-release-consistency.py
  python3 scripts/check-release-consistency.py --workspace /path/to/tuxbuddy
  python3 scripts/check-release-consistency.py --remote
  python3 scripts/check-release-consistency.py --manifest release.yaml

依赖：python3（标准库即可；装了 PyYAML 则用真 YAML 解析，否则回退内置
MiniYaml —— 只支持 release.yaml 用到的那几个结构：映射 / 列表 / 行内
[a, b] 列表 / 引号标量 / 注释）。
退出码：0 一致；1 校验失败（错误只走 stderr）；2 前置条件缺失。
"""

from __future__ import annotations

import json
import os
import re
import subprocess
import sys

ALLOWED_ROLES = {"control-plane", "agent", "frontend", "ai", "observability", "docs"}
ALLOWED_SOURCES = {
    "version_file",
    "package_json",
    "cargo_workspace",
    "helm_chart",
    "makefile",
    "git_tag",
    "build_injected",
    "none",
}
ALLOWED_KINDS = {"semver", "rolling", "none"}
SEMVER_RE = re.compile(r"^\d+\.\d+\.\d+(-[0-9A-Za-z.-]+)?(\+[0-9A-Za-z.-]+)?$")
DEFAULT_ORG = "tuxbuddy"


# ---------- YAML 解析（PyYAML 优先，缺失时回退 MiniYaml） ----------


def load_manifest(path: str) -> dict:
    text = open(path, encoding="utf-8").read()
    try:
        import yaml  # type: ignore

        data = yaml.safe_load(text)
        if not isinstance(data, dict):
            raise ValueError("顶层必须是映射")
        return data
    except ImportError:
        pass
    data = MiniYaml(text).parse()
    if not isinstance(data, dict):
        raise ValueError("顶层必须是映射")
    return data


class MiniYaml:
    """只支持本仓 release.yaml 用到的 YAML 子集；解析不了就报错，不静默猜。"""

    def __init__(self, text: str) -> None:
        self.lines: list[tuple[int, str]] = []
        for raw in text.splitlines():
            stripped = self._strip_comment(raw)
            if not stripped.strip():
                continue
            indent = len(stripped) - len(stripped.lstrip(" "))
            self.lines.append((indent, stripped.strip()))
        self.i = 0

    @staticmethod
    def _strip_comment(line: str) -> str:
        # 引号内的 # 不算注释；简单扫描即可覆盖本文件的所有写法。
        in_s: str | None = None
        for idx, ch in enumerate(line):
            if in_s:
                if ch == in_s:
                    in_s = None
            elif ch in "\"'":
                in_s = ch
            elif ch == "#" and (idx == 0 or line[idx - 1] in " \t"):
                return line[:idx]
        return line

    def parse(self) -> object:
        if not self.lines:
            raise ValueError("空文件")
        value = self._block(self.lines[0][0])
        if self.i != len(self.lines):
            raise ValueError(f"第 {self.i + 1} 行附近解析中断（缩进结构异常）")
        return value

    def _block(self, indent: int) -> object:
        if self.i >= len(self.lines):
            raise ValueError("意外结束")
        cur_indent, cur = self.lines[self.i]
        if cur_indent != indent:
            raise ValueError(f"缩进 {cur_indent} != 期望 {indent}：{cur[:40]}")
        if cur.startswith("- "):
            return self._list(indent)
        return self._mapping(indent)

    def _list(self, indent: int) -> list:
        out: list = []
        while self.i < len(self.lines):
            cur_indent, cur = self.lines[self.i]
            if cur_indent != indent or not cur.startswith("- "):
                break
            body = cur[2:]
            if self._split_key(body) is None:
                # 纯标量列表项（如 source: 下的多行路径）
                out.append(self._scalar(body))
                self.i += 1
                continue
            # 把「- key: v」归一化成 item_indent 的普通映射行交给 _mapping，
            # 这样条目内的嵌套块（如 source: 下的 - 路径列表）也能递归解析。
            self.lines[self.i] = (indent + 2, body)
            out.append(self._mapping(indent + 2))
        return out

    def _mapping(self, indent: int) -> dict:
        out: dict = {}
        while self.i < len(self.lines):
            cur_indent, cur = self.lines[self.i]
            if cur_indent != indent:
                break
            if cur.startswith("- "):
                break
            sep = self._split_key(cur)
            if sep is None:
                raise ValueError(f"无法解析键值对：{cur[:40]}")
            key, rest = sep
            self.i += 1
            if rest is None or rest == "":
                # 嵌套块：下一行缩进更大的列表或映射
                if self.i < len(self.lines) and self.lines[self.i][0] > indent:
                    out[key] = self._block(self.lines[self.i][0])
                else:
                    out[key] = None
            else:
                self._assign(out, key, rest)
        return out

    def _assign(self, target: dict, key: str, rest: str | None) -> None:
        if rest is None or rest == "":
            target[key] = None
        elif rest.startswith("[") and rest.endswith("]"):
            inner = rest[1:-1].strip()
            target[key] = [] if not inner else [
                self._scalar(p.strip()) for p in inner.split(",")
            ]
        else:
            target[key] = self._scalar(rest)

    @staticmethod
    def _split_key(line: str) -> tuple[str, str | None] | None:
        in_s: str | None = None
        for idx, ch in enumerate(line):
            if in_s:
                if ch == in_s:
                    in_s = None
            elif ch in "\"'":
                in_s = ch
            elif ch == ":" and (idx + 1 == len(line) or line[idx + 1] in " \t"):
                return line[:idx].strip(), line[idx + 1 :].strip()
        return None

    @staticmethod
    def _scalar(text: str) -> object:
        if len(text) >= 2 and text[0] == text[-1] and text[0] in "\"'":
            return text[1:-1]
        return text


# ---------- 各 version_source 的实际版本读取 ----------


def read_version_file(base: str, rel: str) -> str:
    path = os.path.join(base, rel)
    value = open(path, encoding="utf-8").read().strip()
    if not value:
        raise ValueError(f"{path} 为空")
    return value.lstrip("v")


def read_package_json(base: str, rel: str) -> str:
    data = json.load(open(os.path.join(base, rel), encoding="utf-8"))
    value = str(data.get("version", "")).strip()
    if not value:
        raise ValueError(f"{os.path.join(base, rel)} 缺 version 字段")
    return value


def read_cargo_workspace(base: str, rel: str) -> str:
    path = os.path.join(base, rel)
    for line in open(path, encoding="utf-8"):
        m = re.match(r'^version\s*=\s*"([^"]+)"', line)
        if m:
            return m.group(1)
    raise ValueError(f"{path} 找不到 workspace version")


def read_helm_chart(base: str, rel: str) -> tuple[str, str]:
    path = os.path.join(base, rel)
    chart_version = ""
    app_version = ""
    for line in open(path, encoding="utf-8"):
        m = re.match(r"^version:\s*(.+?)\s*$", line)
        if m and not chart_version:
            chart_version = m.group(1).strip().strip('"')
        m = re.match(r"^appVersion:\s*(.+?)\s*$", line)
        if m and not app_version:
            app_version = m.group(1).strip().strip('"')
    if not chart_version:
        raise ValueError(f"{path} 找不到 chart version")
    return chart_version, app_version


def read_makefile_version(base: str, rel: str) -> str:
    path = os.path.join(base, rel)
    for line in open(path, encoding="utf-8"):
        m = re.match(r"^VERSION\s*\??[:+\-]?=\s*(.+?)\s*$", line)
        if m:
            return m.group(1).strip()
    raise ValueError(f"{path} 找不到 VERSION 赋值行")


# ---------- 校验主体 ----------


class Checker:
    def __init__(self, manifest_path: str, workspace: str | None, remote: bool) -> None:
        self.manifest_path = manifest_path
        self.repo_root = os.path.dirname(os.path.abspath(manifest_path))
        self.workspace = workspace or os.path.dirname(self.repo_root)
        self.remote = remote
        self.errors: list[str] = []
        self.notes: list[str] = []
        self.oks: list[str] = []

    def err(self, msg: str) -> None:
        self.errors.append(msg)

    def note(self, msg: str) -> None:
        self.notes.append(msg)

    def ok(self, msg: str) -> None:
        self.oks.append(msg)

    def run(self) -> int:
        if not os.path.isfile(self.manifest_path):
            print(f"发行清单不存在：{self.manifest_path}", file=sys.stderr)
            return 2
        try:
            data = load_manifest(self.manifest_path)
        except Exception as exc:  # 解析失败也算结构错误
            self.err(f"release.yaml 解析失败：{exc}")
            self.report()
            return 1

        self.check_top_level(data)
        repos = self.check_repos(data)
        self.check_compatibility(data, repos)
        self.check_workspace(repos)
        if self.remote:
            self.check_remote(repos)
        self.report()
        return 1 if self.errors else 0

    # -- 结构 --

    def check_top_level(self, data: dict) -> None:
        schema = data.get("schema")
        if schema != "release-manifest/v1":
            self.err(f"schema 应为 release-manifest/v1，实际 {schema!r}")
        release = str(data.get("release", ""))
        if not SEMVER_RE.match(release):
            self.err(f"release 不是合法 semver：{release!r}")
        updated = str(data.get("updated", ""))
        if not re.match(r"^\d{4}-\d{2}-\d{2}$", updated):
            self.err(f"updated 应为 YYYY-MM-DD：{updated!r}")
        if not isinstance(data.get("repos"), list) or not data.get("repos"):
            self.err("repos 必须是非空列表")

    def check_repos(self, data: dict) -> list[dict]:
        repos = data.get("repos") or []
        seen: set[str] = set()
        for entry in repos:
            name = str(entry.get("repo", ""))
            if not name:
                self.err(f"repo 条目缺 repo 字段：{entry!r}")
                continue
            if name in seen:
                self.err(f"repo 重复：{name}")
            seen.add(name)
            role = entry.get("role")
            if role not in ALLOWED_ROLES:
                self.err(f"{name}: role 非法（{role!r}），允许值 {sorted(ALLOWED_ROLES)}")
            source = entry.get("version_source")
            if source not in ALLOWED_SOURCES:
                self.err(f"{name}: version_source 非法（{source!r}）")
            kind = entry.get("version_kind")
            if kind not in ALLOWED_KINDS:
                self.err(f"{name}: version_kind 非法（{kind!r}），允许值 {sorted(ALLOWED_KINDS)}")
                continue
            version = str(entry.get("version") or "")
            if kind == "semver":
                if not version:
                    self.err(f"{name}: version_kind=semver 但缺 version")
                elif not SEMVER_RE.match(version):
                    self.err(f"{name}: version 不是合法 semver：{version!r}")
            elif kind == "rolling":
                # 声明了 image 的滚动组件必须给出可追踪的镜像 tag；
                # 纯二进制分发（无 image 字段）不作此要求（如 bianque）。
                if source == "build_injected" and entry.get("image") and not entry.get("image_tag"):
                    self.err(f"{name}: 声明了 image 的 rolling + build_injected 需声明 image_tag")
            if source in {"version_file", "package_json", "cargo_workspace", "helm_chart", "makefile"}:
                if not entry.get("version_file"):
                    self.err(f"{name}: version_source={source} 需声明 version_file")
            if source == "git_tag" and not entry.get("git_tag_prefix"):
                self.err(f"{name}: version_source=git_tag 需声明 git_tag_prefix")
        return [e for e in repos if str(e.get("repo", ""))]

    def check_compatibility(self, data: dict, repos: list[dict]) -> None:
        names = {str(e.get("repo")) for e in repos}
        compat = data.get("compatibility") or []
        if not isinstance(compat, list):
            self.err("compatibility 必须是列表")
            return
        seen: set[str] = set()
        for entry in compat:
            name = str(entry.get("name", ""))
            if not name:
                self.err(f"compatibility 条目缺 name：{entry!r}")
                continue
            if name in seen:
                self.err(f"compatibility 重复：{name}")
            seen.add(name)
            between = entry.get("between") or []
            if not isinstance(between, list) or not between:
                self.err(f"{name}: between 必须是非空列表")
                continue
            for ref in between:
                if ref not in names:
                    self.err(f"{name}: between 引用了未声明的 repo：{ref}")
            if not entry.get("current"):
                self.err(f"{name}: 缺 current（当前契约版本）")
            verified = entry.get("verified_pairs")
            if not isinstance(verified, list):
                self.err(f"{name}: verified_pairs 必须是列表（允许为空）")

    # -- 工作区对拍 --

    def sibling_dir(self, repo: str) -> str | None:
        path = os.path.normpath(os.path.join(self.workspace, repo))
        return path if os.path.isdir(path) else None

    def check_workspace(self, repos: list[dict]) -> None:
        for entry in repos:
            name = str(entry.get("repo"))
            source = entry.get("version_source")
            if source in {"none", "git_tag", "build_injected"}:
                continue
            base = self.repo_root if name == os.path.basename(self.repo_root) else self.sibling_dir(name)
            if base is None:
                self.note(f"{name}: 本地无兄弟仓检出，跳过工作区对拍")
                continue
            rel = str(entry.get("version_file", ""))
            try:
                declared = str(entry.get("version") or "")
                if source == "helm_chart":
                    actual, app_version = read_helm_chart(base, rel)
                    if declared and actual != declared:
                        self.err(f"{name}: 清单声明 {declared}，实际 Chart.yaml version={actual}")
                    elif declared:
                        self.ok(f"{name}: Chart.yaml {actual} 与清单一致")
                elif source == "makefile":
                    actual = read_makefile_version(base, rel)
                    kind = entry.get("version_kind")
                    if kind == "semver":
                        if actual != declared:
                            self.err(f"{name}: 清单声明 {declared}，实际 Makefile VERSION={actual}")
                        else:
                            self.ok(f"{name}: Makefile VERSION={actual} 与清单一致")
                    else:
                        self.note(f"{name}: Makefile VERSION={actual}（rolling，不作 semver 对拍）")
                elif source == "package_json":
                    actual = read_package_json(base, rel)
                    if declared and actual != declared:
                        self.err(f"{name}: 清单声明 {declared}，实际 package.json={actual}")
                    elif declared:
                        self.ok(f"{name}: package.json {actual} 与清单一致")
                elif source == "cargo_workspace":
                    actual = read_cargo_workspace(base, rel)
                    if declared and actual != declared:
                        self.err(f"{name}: 清单声明 {declared}，实际 Cargo.toml={actual}")
                    elif declared:
                        self.ok(f"{name}: Cargo.toml {actual} 与清单一致")
                else:  # version_file
                    actual = read_version_file(base, rel)
                    if declared and actual != declared:
                        self.err(f"{name}: 清单声明 {declared}，实际 VERSION={actual}")
                    elif declared:
                        self.ok(f"{name}: VERSION={actual} 与清单一致")
            except (OSError, ValueError, json.JSONDecodeError) as exc:
                # version_file 指到的字段必须存在且可解析 —— 这本身就是校验目标
                if entry.get("version_kind") == "semver":
                    self.err(f"{name}: 读取实际版本失败：{exc}")
                else:
                    self.note(f"{name}: 读取实际版本失败（rolling 不作硬校验）：{exc}")

    # -- 远端 tag 对拍 --

    def check_remote(self, repos: list[dict]) -> None:
        if not _gh_available():
            self.err("--remote 需要 gh CLI")
            return
        for entry in repos:
            name = str(entry.get("repo"))
            source = entry.get("version_source")
            prefix = str(entry.get("git_tag_prefix", "v"))
            if source == "git_tag":
                latest = gh_latest_tag(name)
                if latest is None:
                    self.note(f"{name}: 远端无 tag 或查询失败，跳过")
                    continue
                actual = latest.removeprefix(prefix)
                declared = str(entry.get("version") or "")
                if declared and actual != declared:
                    self.err(f"{name}: 清单声明 {declared}，远端最新 tag {latest}")
                else:
                    self.ok(f"{name}: 远端最新 tag {latest} 与清单一致")
            elif source == "helm_chart":
                declared = str(entry.get("version") or "")
                latest = gh_latest_tag(name, prefix="chart-v")
                if latest is None:
                    self.note(f"{name}: 远端无 chart-v* tag，跳过")
                elif declared and latest != f"chart-v{declared}":
                    self.err(f"{name}: 清单声明 chart {declared}，远端最新 chart tag {latest}")
                else:
                    self.ok(f"{name}: 远端 chart tag {latest} 与清单一致")

    # -- 汇总 --

    def report(self) -> None:
        for msg in self.oks:
            print(f"ok: {msg}")
        for msg in self.notes:
            print(f"note: {msg}")
        for msg in self.errors:
            print(f"FAIL: {msg}", file=sys.stderr)
        total = len(self.oks) + len(self.errors)
        if self.errors:
            print(f"== 发行清单校验失败：{len(self.errors)} 项错误 / {total} 项检查 ==", file=sys.stderr)
        else:
            print(f"== 发行清单校验通过（{total} 项检查，{len(self.notes)} 项跳过）==")


def _gh_available() -> bool:
    try:
        subprocess.run(["gh", "--version"], capture_output=True, check=True)
        return True
    except (OSError, subprocess.CalledProcessError):
        return False


def gh_latest_tag(repo: str, prefix: str = "") -> str | None:
    """远端最新 tag（best-effort）：无 tag / 网络失败返回 None。"""
    try:
        proc = subprocess.run(
            ["gh", "api", f"repos/{DEFAULT_ORG}/{repo}/tags", "--jq", ".[].name"],
            capture_output=True, text=True, check=True, timeout=30,
        )
        tags = [t.strip() for t in proc.stdout.splitlines() if t.strip()]
    except (OSError, subprocess.CalledProcessError, subprocess.TimeoutExpired):
        return None
    if prefix:
        tagged = [t for t in tags if t.startswith(prefix)]
        return tagged[0] if tagged else None
    return tags[0] if tags else None


def main(argv: list[str]) -> int:
    manifest = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "release.yaml")
    workspace = None
    remote = False
    i = 0
    while i < len(argv):
        arg = argv[i]
        if arg == "--manifest":
            i += 1
            if i >= len(argv):
                print("--manifest 需要路径参数", file=sys.stderr)
                return 2
            manifest = argv[i]
        elif arg == "--workspace":
            i += 1
            if i >= len(argv):
                print("--workspace 需要目录参数", file=sys.stderr)
                return 2
            workspace = argv[i]
        elif arg == "--remote":
            remote = True
        elif arg in {"-h", "--help"}:
            print(__doc__)
            return 0
        else:
            print(f"未知参数：{arg}", file=sys.stderr)
            return 2
        i += 1
    return Checker(manifest, workspace, remote).run()


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
