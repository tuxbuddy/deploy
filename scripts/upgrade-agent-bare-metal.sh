#!/bin/bash
# 把一台裸机 / systemd 部署的 manage-agent 升级到含「补丁采集裸机分支」的构建
# （manage-agent 提交 6cb1752，版本 0.2.2-srctags），并顺带核查 OCM_HOST_ROOT。
#
# 适用场景：agent 355（kylin-v11-host181 / 172.30.16.181，Kylin V11 x86_64 物理机）
# 这类**非容器**部署。它没有 OCM_HOST_ROOT，旧版 collectPatches 直接返回 nil，
# 于是 instance_patches 恒为 0；本脚本升级后应能看到 6 条 kernel 补丁。
#
# 用法（在 355 上以 root 执行）：
#   scp manage-agent root@172.30.16.181:/tmp/manage-agent-6cb1752
#   ssh root@172.30.16.181 'bash -s -- /tmp/manage-agent-6cb1752' < upgrade-agent-bare-metal.sh
#
# 或本机已有脚本：
#   sudo bash upgrade-agent-bare-metal.sh /tmp/manage-agent-6cb1752
#
# 幂等：目标版本已就位时只做校验，不重复替换。任何一步失败都不改动线上二进制。
set -euo pipefail

NEW_BIN="${1:-}"
EXPECT_COMMIT="6cb1752"

die() { echo "✗ $*" >&2; exit 1; }

[ -n "$NEW_BIN" ] || die "用法: $0 <新的 manage-agent 二进制路径>"
[ -f "$NEW_BIN" ] || die "找不到文件: $NEW_BIN"

echo "== 1/7 校验新二进制"
file "$NEW_BIN" | grep -q 'ELF 64-bit' || die "不是 ELF 可执行文件"
chmod +x "$NEW_BIN"
NEW_VER="$("$NEW_BIN" --version 2>&1 | head -1 || true)"
echo "   新二进制: $NEW_VER"
case "$NEW_VER" in
  *"$EXPECT_COMMIT"*) echo "   ✓ 版本含 $EXPECT_COMMIT" ;;
  *) die "新二进制版本不符（期望含 $EXPECT_COMMIT），拒绝继续" ;;
esac

echo "== 2/7 定位现有安装"
UNIT=""
for u in manage-agent.service ocm-agent.service; do
  if [ -f "/etc/systemd/system/$u" ] || systemctl list-unit-files 2>/dev/null | grep -q "^${u}"; then
    UNIT="$u"; break
  fi
done
[ -n "$UNIT" ] || die "未找到 manage-agent.service / ocm-agent.service"
UNIT_FILE="/etc/systemd/system/$UNIT"
[ -f "$UNIT_FILE" ] || UNIT_FILE="$(systemctl show -p FragmentPath --value "$UNIT" 2>/dev/null)"
if [ -n "$UNIT_FILE" ] && [ -f "$UNIT_FILE" ]; then
  :
else
  die "无法定位 $UNIT 的 unit 文件"
fi

EXEC_LINE="$(awk -F'=' '/^ExecStart[[:space:]]*=/{sub(/^[^=]*=/, ""); print; exit}' "$UNIT_FILE")"
[ -n "$EXEC_LINE" ] || die "无法解析 $UNIT_FILE 的 ExecStart"
# ExecStart 形如 "/opt/ocm-agent/ocm-agent -config /opt/ocm-agent/config.yaml"
CUR_BIN="$(printf '%s' "$EXEC_LINE" | awk '{print $1}')"
CFG_ARG="$(printf '%s' "$EXEC_LINE" | sed 's/^[^ ]*//')"
echo "   unit     : $UNIT"
echo "   二进制   : $CUR_BIN"
echo "   启动参数 : $CFG_ARG"

[ -f "$CUR_BIN" ] || die "当前二进制不存在: $CUR_BIN"
CUR_VER="$("$CUR_BIN" --version 2>&1 | head -1 || true)"
echo "   当前版本 : $CUR_VER"

echo "== 3/7 检查 OCM_HOST_ROOT（决定走哪条采集路径）"
PID="$(systemctl show -p MainPID --value "$UNIT" 2>/dev/null || echo 0)"
if [ "${PID:-0}" != "0" ] && [ -r "/proc/$PID/environ" ]; then
  if tr '\0' '\n' < "/proc/$PID/environ" | grep -q '^OCM_HOST_ROOT='; then
    echo "   ! 该进程设置了 OCM_HOST_ROOT："
    tr '\0' '\n' < "/proc/$PID/environ" | grep '^OCM_HOST_ROOT='
    echo "     → 走 chroot 分支；若它指向的路径不对，裸机修复不会生效，请先确认。"
  else
    echo "   ✓ 未设置 OCM_HOST_ROOT → 升级后走本机 rpm 分支（本修复的目标路径）"
  fi
else
  echo "   ? 无法读取 /proc/$PID/environ（进程可能未运行），跳过"
fi
command -v rpm >/dev/null 2>&1 && echo "   ✓ 本机已有 rpm: $(command -v rpm)" || echo "   ! 本机没有 rpm，升级后仍采不到补丁"

if printf '%s' "$CUR_VER" | grep -q "$EXPECT_COMMIT"; then
  echo "== 已是指定版本，跳过替换，仅做校验 =="
else
  echo "== 4/7 备份并替换"
  TS="$(date '+%Y%m%d-%H%M%S')"
  BAK="${CUR_BIN}.bak-${TS}"
  cp -a "$CUR_BIN" "$BAK"
  echo "   已备份: $BAK"
  install -m 0755 "$NEW_BIN" "$CUR_BIN"
  echo "   已替换: $CUR_BIN"
fi

echo "== 5/7 重启服务"
systemctl daemon-reload
systemctl restart "$UNIT"
sleep 3
if systemctl is-active --quiet "$UNIT"; then
  echo "   ✓ 服务运行中"
else
  die "服务启动失败，请检查 journalctl -u $UNIT"
fi

echo "== 6/7 校验运行版本"
RUN_VER="$("$CUR_BIN" --version 2>&1 | head -1 || true)"
echo "   磁盘版本: $RUN_VER"
if command -v journalctl >/dev/null 2>&1; then
  echo "   最近启动日志:"
  journalctl -u "$UNIT" --since '2 min ago' --no-pager 2>/dev/null | grep -iE 'version|starting' | tail -3 || true
fi

echo "== 7/7 完成，等待一次 inventory 上报"
cat <<'EON'
   下一步（在控制面或本地执行，用于确认补丁真的上报）：
     sleep 180   # 等一个采集周期
     # 查 instance_patches：期望出现 6 条（kernel / kernel-core / kernel-modules /
     # kernel-tools / kernel-tools-libs / kernel-debuginfo）
   回滚：把上面打印的 .bak-<时间戳> 换回原路径并 systemctl restart 即可。
EON
