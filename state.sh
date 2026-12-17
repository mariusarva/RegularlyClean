#!/system/bin/sh
# ============================================================
# RegularlyClean · 状态入口（原"恢复定时"）
# 2026-12-18 改：定时清理已移除，不再启动 crond。
# 此脚本现在只负责重建 APP 触发守护并迁出可冻结 cgroup。
# ============================================================
MODDIR=$(cd "$(dirname "$0")" && pwd)

. "$MODDIR"/utils.sh

mkdir -p "$MODDIR/data/regularly.d" "$MODDIR/data/whitelist" "$MODDIR/data/date" 2>/dev/null
fix_perms 2>/dev/null

# 停旧守护
for p in $(list_daemon_pids); do
  kill -9 "$p" 2>/dev/null
done
sleep 1

# 启动 APP 触发守护
if [ -f "$MODDIR/daemon.sh" ]; then
  ( cd / && setsid sh "$MODDIR/daemon.sh" </dev/null >/dev/null 2>&1 & )
elif [ -x "$MODDIR/RegularlyClean" ]; then
  ( cd / && setsid "$MODDIR/RegularlyClean" </dev/null >/dev/null 2>&1 & )
fi
sleep 1
if [ -n "$(list_daemon_pids)" ]; then
  sed -i "/^description=/c description=APP触发: [ 守护已恢复运行 ]" "$MODDIR/module.prop" 2>/dev/null
  logd "APP 触发守护已恢复（shell）"
else
  sed -i "/^description=/c description=APP触发: [ 守护恢复失败，请检查日志 ]" "$MODDIR/module.prop" 2>/dev/null
  logd "守护恢复失败（daemon.sh / RegularlyClean 均未启动）"
  exit 1
fi

# 迁出可冻结 cgroup
unfreeze_module_procs
for p in $(list_daemon_pids); do unfreeze_pid "$p"; done

exit 0
