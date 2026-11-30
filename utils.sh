path="/data/media/0/Android/RegularlyClean"
logFile="$path"/log.txt
config="$path"/config.ini
crondPath="$MODDIR"/data/regularly.d
crondFile="$MODDIR"/data/regularly.d/root

# crond 可执行文件（2026-11-30 修）
# 原来这里是 alias crond=...，但 alias 只在交互式 shell 展开，
# 所有脚本里调用 `crond` 都会 command not found。
# 改为导出真实路径变量，脚本里用 $CROND_BIN 或 crond_bin() 调用。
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

# 兼容旧调用：保留 crond 函数形式（函数在脚本里可正常调用，不像 alias）
crond() { $CROND_BIN "$@"; }

logd() {
  echo "[$(date '+%g/%m/%d %H:%M')] | $1" >>$logFile
}

logClear() {
  echo "[$(date '+%g/%m/%d %H:%M')] | $1" >$logFile
}

logNewDay() {
  logClear "是新的一天！: [$(date +'%m/%d') 重置记录]"
}

# 进程枚举（2026-11-30 二次重写 · 性能）
# 第一版用 pgrep -f，会把调用方脚本自身匹配进去，导致自杀。
# 第二版读 /proc/PID/cmdline，可靠但每个 PID 起一次 tr 子进程：
#   系统 982 个进程 × 1 次 tr = 3370ms/次，create_crond.sh 里调多次 → 11 秒。
# 第三版（本版）先读 /proc/PID/comm（read 内建，零子进程，38ms），
# 只有 comm 命中目标时才进一步读 cmdline 确认，把进程创建降到 0-3 次。
list_crond_pids() {
  local d c cl
  for d in /proc/[0-9]*; do
    # 注意：`busybox crond` 的 comm 是 "busybox" 而不是 "crond"，
    # 不能直接按 comm=crond 匹配（那样永远查不到，会误判 crond 启动失败，
    # 旧的杀不掉还会越积越多）。
    # 正确做法：comm 预筛出 busybox/sh/ash（本机共约 19 个），
    # 再对这些读完整 cmdline 确认含 crond + regularly.d。
    # 全量 982 进程只在内存里 read comm（内建、零子进程），约 30ms。
    { read -r c <"$d/comm"; } 2>/dev/null || continue
    case "$c" in
    busybox|sh|ash) ;;
    *) continue ;;
    esac
    cl=$(tr '\0' ' ' <"$d/cmdline" 2>/dev/null)
    case "$cl" in
    *crond*regularly.d*)
      # 排除自身与直接父进程：调用方是 `sh -c '<整段脚本文本>'` 时，
      # cmdline 里会原样带着 "crond" 和 "regularly.d" 这两个词，
      # 不排除就会把自己 kill 掉（实测 exit 137，脚本静默中断）。
      case "${d#/proc/}" in
      "$$" | "$PPID") continue ;;
      esac
      echo "${d#/proc/}"
      ;;
    esac
  done
}

list_daemon_pids() {
  local d c
  for d in /proc/[0-9]*; do
    { read -r c <"$d/comm"; } 2>/dev/null || continue
    [ "$c" = "RegularlyClean" ] && echo "${d#/proc/}"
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

# 把进程迁出可被冻结的 cgroup（2026-11-30 追加）
# 背景：HyperOS 会把 /apps/uid_<n> 整组 cgroup.freeze=1 冻住（KSU 的 uid 也在其中），
# 于是 crond 与监测进程一起进入 do_freezer_trap 永久等待：
#   定时清理不触发、进 MT 也不触发清理，且进程还在，从表面看"活着"。
# 实测迁到 /system 组的进程 wchan 从 do_freezer_trap 变成 hrtimer_nanosleep，恢复轮询。
# 迁不动时退化为直接解冻它所在的 uid cgroup。
unfreeze_pid() {
  local p="$1" d rel
  [ -d "/proc/$p" ] || return 1
  echo "$p" >/sys/fs/cgroup/system/cgroup.procs 2>/dev/null && return 0
  rel=$(tr '\0' ' ' <"/proc/$p/cgroup" 2>/dev/null)
  for d in /sys/fs/cgroup/apps/uid_*; do
    case "$rel" in
    *"${d#/sys/fs/cgroup/}"*)
      echo 0 >"$d/cgroup.freeze" 2>/dev/null && return 0
      ;;
    esac
  done
  return 1
}

# 一次性把 crond 与监测进程全部迁出（启动处、清理开头都调）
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

# 备份保留策略（2026-11-30 增加）
# 问题：每次导入规则、清空规则、恢复前都会自动备份，
# 反复操作后 backup/ 会无限增长（实测积累过 19 份）。
# 策略：按前缀分类，每类只保留最近 N 份，更早的删除。
#   pre-rules / pre-fetch / pre-apps / pre-restore / pre-clear
# 前缀下的时间戳文件名按字典序即时间序，直接排序取尾部即可。
prune_backups() {
  local keep="${1:-5}" dir="${2:-$path/backup}" prefix f list n i
  [ -d "$dir" ] || return 0
  [ "$keep" -ge 1 ] 2>/dev/null || keep=5

  for prefix in pre-rules pre-fetch pre-apps pre-restore pre-clear; do
    # 该前缀下所有文件，按名字（含时间戳）升序 = 从旧到新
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
