#!/usr/bin/env python3
"""MiniYaml —— 本仓脚本共用的 YAML 子集解析器（PyYAML 缺失时的回退）。

只支持仓内这几个机器可读源文件用到的结构：映射 / 列表 / `- key: v` 列表条目 /
行内 [a, b] 列表 / 引号标量 / 注释；解析不了就报错，不静默猜。

使用方（均 PyYAML 优先、ImportError 时回退本模块）：
  - scripts/check-release-consistency.py  release.yaml 发行清单
  - scripts/ci/kernel-matrix-tiers.py     scripts/ci/kernel-matrix-tiers.yaml
    内核矩阵档位源（issue deploy#12）
"""
from __future__ import annotations


class MiniYaml:
    """只支持本仓源文件用到的 YAML 子集；解析不了就报错，不静默猜。"""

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
