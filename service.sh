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

. "$MODDIR"/utils.sh
# 权限收紧：原 chmod -R 0777 让任意应用可改写黑名单，改为 fix_perms（目录755/文件644/可执行755）
# 修复：确保 data/ 及其子目录存在
mkdir -p "$MODDIR/data/regularly.d" "$MODDIR/data/whitelist" "$MODDIR/data/date" 2>/dev/null
fix_perms
echo -n "$MODDIR" >"$path"/module_path
logClear "开机启动成功！"
killAll
sh "$MODDIR"/init.sh
( cd / && setsid "$MODDIR/RegularlyClean" </dev/null >/dev/null 2>&1 & )

# 迁出可冻结 cgroup：HyperOS 会整组冻结 /apps/uid_<n>
sleep 1
unfreeze_module_procs
