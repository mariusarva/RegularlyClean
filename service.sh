MODDIR=${0%/*}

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
chmod -R 0777 "$MODDIR"
chmod -R 0777 "$path"
# 修复：确保 data/ 及其子目录存在
mkdir -p "$MODDIR/data/regularly.d" "$MODDIR/data/whitelist" "$MODDIR/data/date" 2>/dev/null
chmod -R 0777 "$MODDIR/data" 2>/dev/null
echo -n "$MODDIR" >"$path"/module_path
logClear "开机启动成功！"
killAll
sh "$MODDIR"/init.sh
( cd / && setsid "$MODDIR/RegularlyClean" </dev/null >/dev/null 2>&1 & )

# 迁出可冻结 cgroup：HyperOS 会整组冻结 /apps/uid_<n>
sleep 1
unfreeze_module_procs
