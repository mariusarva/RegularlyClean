#!/system/bin/sh
# ============================================================
# RegularlyClean · 开机服务
# 2026-12-18 改：
#   1) 定时已移除，init.sh 不再启动 crond；
#   2) 守护改用 shell 实现 daemon.sh（墙钟补偿，不空转），
#      弃用原 C 二进制 RegularlyClean（sleep 被信号中断会退化空转）；
#   3) 自身启动即迁出可被冻结的 cgroup，避免 HyperOS 整组冻结连坐。
# ============================================================

# 迁出可冻结 cgroup：HyperOS 会把 /apps/uid_<n> 整组 freeze=1
echo $$ >/sys/fs/cgroup/system/cgroup.procs 2>/dev/null

MODDIR=$(cd "$(dirname "$0")" && pwd)

wait_login() {
  while [ "$(getprop sys.boot_completed)" != "1" ]; do
    sleep 1
  done
  while [ ! -d "/sdcard/Android" ]; do
    sleep 1
  done
}
wait_login

. "$MODDIR/utils.sh"
mkdir -p "$MODDIR/data/regularly.d" "$MODDIR/data/whitelist" "$MODDIR/data/date" 2>/dev/null
fix_perms
echo -n "$MODDIR" >"$path"/module_path
logClear "开机启动成功（仅 APP 触发模式）！"
killAll

# 目录/权限初始化（已不含 crond 启动）
sh "$MODDIR/init.sh"

# 启动 shell 守护（setsid 脱离 + 迁出冻结 cgroup + 墙钟补偿不空转）
if [ -f "$MODDIR/daemon.sh" ]; then
  ( cd / && setsid sh "$MODDIR/daemon.sh" </dev/null >/dev/null 2>&1 & )
else
  # 兼容旧包：daemon.sh 缺失时退回 C 二进制
  ( cd / && setsid "$MODDIR/RegularlyClean" </dev/null >/dev/null 2>&1 & )
fi

sleep 1
unfreeze_module_procs
for p in $(list_daemon_pids); do unfreeze_pid "$p"; done
