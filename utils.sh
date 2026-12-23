path="/data/media/0/Android/RegularlyClean"
logFile="$path"/log.txt
config="$path"/config.ini
crondPath="$MODDIR"/data/regularly.d
crondFile="$MODDIR"/data/regularly.d/root

# crond 可执行文件
CROND_BIN=""
for _c in /data/adb/ksu/bin/busybox /data/adb/ap/bin/busybox; do
  [ -x "$_c" ] && { CROND_BIN="$_c crond"; break; }
done
if [ -z "$CROND_BIN" ]; then
  _mp=$(magisk --path 2>/dev/null)
  [ -n "$_mp" ] && [ -x "$_mp/.magisk/busybox/crond" ] && CROND_BIN="$_mp/.magisk/busybox/crond"
fi
[ -z "$CROND_BIN" ] && CROND_BIN="crond"
unset _c _mp

# 兼容旧调用：保留 crond 函数形式
crond() { $CROND_BIN "$@"; }

logd() {
  echo "[$(date '+%Y/%m/%d %H:%M')] | $1" >>$logFile
}

logClear() {
  echo "[$(date '+%Y/%m/%d %H:%M')] | $1" >$logFile
}

logNewDay() {
  logClear "是新的一天！: [$(date +'%m/%d') 重置记录]"
}

# 进程枚举
list_crond_pids() {
  local d c cl
  for d in /proc/[0-9]*; do
    # 注意：`busybox crond` 的 comm 是 "busybox" 而不是 "crond"
    { read -r c <"$d/comm"; } 2>/dev/null || continue
    case "$c" in
    busybox|sh|ash) ;;
    *) continue ;;
    esac
    # 根因：遍历 /proc 时目标进程可能已退出（TOCTOU），toybox tr 在 cmdline 的 EOF 上空转死循环吃满单核
    [ -r "$d/cmdline" ] || continue
    cl=$(timeout 1 tr '\0' ' ' <"$d/cmdline" 2>/dev/null)
    case "$cl" in
    *crond*regularly.d*)
      # 排除自身与直接父进程：调用方是 `sh -c '<整段脚本文本>'` 时
      case "${d#/proc/}" in
      "$$" | "$PPID") continue ;;
      esac
      echo "${d#/proc/}"
      ;;
    esac
  done
}

list_daemon_pids() {
  local d c cl
  for d in /proc/[0-9]*; do
    { read -r c <"$d/comm"; } 2>/dev/null || continue
    case "$c" in
    sh | ash | dash) ;;
    # 兼容仍以 C 二进制运行的旧版本
    RegularlyClean)
      echo "${d#/proc/}"
      continue
      ;;
    *) continue ;;
    esac
    [ -r "$d/cmdline" ] || continue
    cl=$(timeout 1 tr '\0' ' ' <"$d/cmdline" 2>/dev/null)
    case "$cl" in
    *daemon.sh*)
      case "${d#/proc/}" in
      "$$" | "$PPID") continue ;;
      esac
      echo "${d#/proc/}"
      ;;
    esac
  done
}

killCrond() {
  local p
  for p in $(list_crond_pids); do
    kill -9 "$p" 2>/dev/null
  done
}

killAll() {
  local p
  for p in $(list_daemon_pids); do
    kill -9 "$p" 2>/dev/null
  done
}

# 权限收紧：模块自身与数据目录不再 0777。
# 原实现 chmod -R 0777 会让任意应用改写黑名单/白名单，等于把清理范围交给别人决定。
# 目录 0755、普通文件 0644、可执行体 0755 即可满足 root 下的全部读写需求。
fix_perms() {
  [ -d "$MODDIR" ] && {
    find "$MODDIR" -type d -exec chmod 0755 {} + 2>/dev/null
    find "$MODDIR" -type f -exec chmod 0644 {} + 2>/dev/null
    chmod 0755 "$MODDIR"/*.sh 2>/dev/null
    chmod 0755 "$MODDIR/webroot"/*.sh 2>/dev/null
    chmod 0755 "$MODDIR/scheduled_tasks"/*.sh 2>/dev/null
    [ -f "$MODDIR/RegularlyClean" ] && chmod 0755 "$MODDIR/RegularlyClean" 2>/dev/null
  }
  [ -d "$path" ] && {
    find "$path" -type d -exec chmod 0755 {} + 2>/dev/null
    find "$path" -type f -exec chmod 0644 {} + 2>/dev/null
  }
  return 0
}

# 把进程迁出可被冻结的 cgroup
unfreeze_pid() {
  local p="$1" d rel
  [ -d "/proc/$p" ] || return 1
  echo "$p" >/sys/fs/cgroup/system/cgroup.procs 2>/dev/null && return 0
  [ -r "/proc/$p/cgroup" ] || return 1
  rel=$(timeout 1 tr '\0' ' ' <"/proc/$p/cgroup" 2>/dev/null)
  for d in /sys/fs/cgroup/apps/uid_*; do
    case "$rel" in
    *"${d#/sys/fs/cgroup/}"*)
      echo 0 >"$d/cgroup.freeze" 2>/dev/null && return 0
      ;;
    esac
  done
  return 1
}

# 一次性把 crond 与监测进程全部迁出
unfreeze_module_procs() {
  local p
  for p in $(list_crond_pids) $(list_daemon_pids); do
    unfreeze_pid "$p"
  done
}

device() {
  logd "品牌: $(getprop ro.product.brand)"
  logd "型号: $(getprop ro.product.model)"
  logd "代号: $(getprop ro.product.device)"
  logd "安卓: $(getprop ro.build.version.release)"
}

# 备份保留策略
prune_backups() {
  local keep="${1:-5}" dir="${2:-$path/backup}" prefix f list n i
  [ -d "$dir" ] || return 0
  [ "$keep" -ge 1 ] 2>/dev/null || keep=5

  for prefix in pre-rules pre-fetch pre-apps pre-restore pre-clear; do
    # 该前缀下所有文件，按名字升序 = 从旧到新
    list=$(ls -1 "$dir" 2>/dev/null | grep -F "$prefix-" | sort)
    [ -z "$list" ] && continue
    n=$(printf '%s\n' "$list" | grep -c .)
    [ "$n" -le "$keep" ] && continue
    i=0
    printf '%s\n' "$list" | while IFS= read -r f; do
      [ -z "$f" ] && continue
      i=$((i + 1))
      # 保留最后 keep 份，其余删除
      if [ "$i" -le $((n - keep)) ]; then
        rm -f "$dir/$f" 2>/dev/null && logd "[backup] 清理旧备份: $f"
      fi
    done
  done
}
