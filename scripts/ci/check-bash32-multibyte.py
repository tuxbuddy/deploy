#!/usr/bin/env python3
"""bash 3.2 多字节变量名静态门禁。

macOS 自带的 bash 3.2 在 UTF-8 locale 下，`$name` 后面紧跟多字节字符（全角标点、
汉字等）时会把该字符的首字节并入变量名：`"$ver，"` 被当成变量 `ver\\xef`——开了
`set -u` 直接 `unbound variable` 中止，没开则变量值静默丢失并吐出坏字节。
`${ver}` 带花括号不受影响；bash ≥ 4 与 C/POSIX locale 均不复现，所以 Linux CI
跑运行期用例发现不了，只能静态拦。

只看会被展开的上下文：双引号段、裸露段、无引号 heredoc 正文；跳过注释、单引号段
与带引号的 heredoc。

用法：check-bash32-multibyte.py [目录或文件 ...]（缺省扫描仓库 scripts/）
退出：0 = 干净；1 = 有命中（逐条列到 stderr）；2 = 用法/路径错误
"""
from __future__ import annotations

import os
import re
import sys

PAT = re.compile(r"\$[A-Za-z_][A-Za-z0-9_]*(?=[^\x00-\x7f])")
HEREDOC = re.compile(r"<<-?\s*(['\"]?)([A-Za-z_][A-Za-z0-9_]*)\1")
DEFAULT_ROOTS = ("scripts",)


def _segments(code: str):
    """把一行 shell 拆成 (kind, text)：kind 为 's' 单引号 / 'd' 双引号 / 'u' 裸露。
    裸露段里空白后的 # 起视为行尾注释，其后的内容不再产出。"""
    out, buf, in_s, in_d = [], "", False, False
    i, n = 0, len(code)
    while i < n:
        c = code[i]
        if c == "\\" and not in_s:
            # 转义的 \$ 不是展开：用空格占位，其余转义原样保留
            buf += "  " if i + 1 < n and code[i + 1] == "$" else code[i:i + 2]
            i += 2
            continue
        if c == "'" and not in_d:
            if buf:
                out.append(("s" if in_s else "u", buf))
            buf, in_s = "", not in_s
            i += 1
            continue
        if c == '"' and not in_s:
            if buf:
                out.append(("d" if in_d else "u", buf))
            buf, in_d = "", not in_d
            i += 1
            continue
        if c == "#" and not in_s and not in_d and (i == 0 or code[i - 1].isspace()):
            break
        buf += c
        i += 1
    if buf:
        out.append(("s" if in_s else "d" if in_d else "u", buf))
    return out


def scan(path: str):
    """返回 [(行号, 列, 行文本)]；文件不是 UTF-8 时原样报一条，交由调用方处理。"""
    hits = []
    try:
        lines = open(path, encoding="utf-8").read().split("\n")
    except UnicodeDecodeError:
        return [(0, 0, "文件不是 UTF-8，无法检查")]
    except OSError as exc:
        return [(0, 0, f"读取失败：{exc}")]
    quoted_heredoc = None   # 带引号定界符的 heredoc：正文不展开
    heredoc = None          # 无引号定界符的 heredoc：正文会展开
    for no, line in enumerate(lines, 1):
        stripped = line.strip()
        if quoted_heredoc is not None:
            if stripped == quoted_heredoc:
                quoted_heredoc = None
            continue
        if heredoc is not None:
            if stripped == heredoc:
                heredoc = None
            else:
                hits += [(no, m.start(), line) for m in PAT.finditer(line)]
            continue
        if stripped.startswith("#"):
            continue
        for kind, seg in _segments(line):
            if kind != "s":
                hits += [(no, m.start(), line) for m in PAT.finditer(seg)]
        m = HEREDOC.search(line)
        if m:
            if m.group(1):
                quoted_heredoc = m.group(2)
            else:
                heredoc = m.group(2)
    return hits


def iter_scripts(root: str):
    if os.path.isfile(root):
        yield root
        return
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames[:] = sorted(d for d in dirnames if d != ".git")
        for name in sorted(filenames):
            if name.endswith((".sh", ".bash")):
                yield os.path.join(dirpath, name)


def main(argv):
    roots = argv[1:] or list(DEFAULT_ROOTS)
    files = [f for root in roots for f in iter_scripts(root)]
    if not files:
        print(f"check-bash32-multibyte: 没有可检查的脚本（{', '.join(roots)}）", file=sys.stderr)
        return 2
    bad = 0
    for path in files:
        for no, _col, text in scan(path):
            bad += 1
            pos = PAT.search(text)
            shown = text.strip() if pos is None else text.strip()[max(0, pos.start() - 20):pos.start() + 40]
            print(f"✗ {path}:{no}: `$变量` 紧跟多字节字符（bash 3.2 + UTF-8 下变量名被吃掉首字节），改写为 `${{变量}}`：{shown}",
                  file=sys.stderr)
    if bad:
        print(f"check-bash32-multibyte: 失败（{bad} 处）", file=sys.stderr)
        return 1
    print(f"✓ check-bash32-multibyte: {len(files)} 个脚本无 `$变量` 紧跟多字节字符")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
