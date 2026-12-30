#!/usr/bin/env bash
# 把仓库根 docs/*.md 同步为 VuePress 站点源（website/docs/guide/）。
# 同目录互链保持不变；指向仓库文件的 ../ 链接改写为 GitHub 绝对链接。
# website 构建前自动执行（website/package.json 的 sync 脚本），CI 亦调用。
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC="$ROOT/docs"
DEST="$ROOT/website/docs/guide"
REPO="https://github.com/tuxbuddy/deploy/blob/main"

mkdir -p "$DEST"
count=0
for f in "$SRC"/*.md; do
    cp "$f" "$DEST/"
    count=$((count + 1))
done
# 仓库文件链接 → GitHub 绝对链接（站点内不存在 ../ 相对路径）
perl -pi -e "s{\]\(\.\./(scripts|k8s|configs|docker|systemd|ai-agent|ai)/}{]($REPO/\$1/}g" "$DEST"/*.md
perl -pi -e "s{\]\(\.\./release\.yaml\)}{]($REPO/release.yaml)}g" "$DEST"/*.md
perl -pi -e 's{\]\(\.\./website/docs/user-guide/}{](../user-guide/}g' "$DEST"/*.md
# 截图：docs/images/ 同步为 guide/images/（文档内相对引用 images/xxx.png 双端可用）
mkdir -p "$DEST/images"
imgcount=0
for img in "$SRC"/images/*.png; do
    cp "$img" "$DEST/images/"
    imgcount=$((imgcount + 1))
done
echo "website/docs/guide 已同步 $count 篇文档 + $imgcount 张截图"
