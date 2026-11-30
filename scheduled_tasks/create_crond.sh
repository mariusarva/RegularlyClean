#!/system/bin/sh
# ============================================================
# RegularlyClean · 定时规则生成器
# 校验 config.ini → 重写 crond 规则 → 重启 crond → 重启守护
#
# 2026-11-30 重写：
#   1) 原版用 `crond`（utils.sh 里的 alias），脚本中 alias 不展开，
#      导致启动失败。改为显式解析 busybox 路径。
#   2) 原版只重写规则文件，不重启 crond。crond 只在启动时读规则，
#      改完不重启等于没改。现在改完立即重启。
#   3) 重启前先杀旧实例，避免多份 crond 并存导致重复触发。
#
# 用法：create_crond.sh
# ============================================================

path=${0%/*}
path=$(dirname "$path")

if [ -f "$path/module_path" ]; then
  module_path=$(cat "$path/module_path")
else
  echo "-[!]: 未安装主模块！"
  exit 1
fi
MODDIR=$module_path
. "$MODDIR/utils.sh"
config=$path/config.ini

chmod -R 0777 "$path" 2>/dev/null
chmod -R 0777 "$MODDIR" 2>/dev/null

# data 目录兜底
mkdir -p "$crondPath" "$MODDIR/data/whitelist" "$MODDIR/data/date" 2>/dev/null
chmod -R 0777 "$MODDIR/data" 2>/dev/null

# crond 可执行文件（alias 在脚本里不展开，必须解析真实路径）
CROND_BIN=""
for c in /data/adb/ksu/bin/busybox /data/adb/ap/bin/busybox; do
  [ -x "$c" ] && { CROND_BIN="$c crond"; break; }
done
if [ -z "$CROND_BIN" ]; then
  MP=$(magisk --path 2>/dev/null)
  [ -n "$MP" ] && [ -x "$MP/.magisk/busybox/crond" ] && CROND_BIN="$MP/.magisk/busybox/crond"
fi
[ -z "$CROND_BIN" ] && CROND_BIN="crond"

# ---------- 读 config ----------
if [ -f "$config" ]; then
  . "$config" || { echo "- [!]: 文件读取异常，请审查(config.ini)文件内容！"; exit 1; }
else
  echo "- [!]: 缺少$config文件"
  exit 1
fi

# ---------- 校验 ----------
case "$bigfile_auto_skip" in
y|n) echo "- [i]: 填写正确 | bigfile_auto_skip=$bigfile_auto_skip" ;;
*) echo "- [!]: 填写错误 | bigfile_auto_skip=$bigfile_auto_skip | 请填写y或n"; exit 1 ;;
esac

if [ "$bigfile_auto_skip" = "y" ]; then
  if [ "$bigfile_mb" -gt 0 ] 2>/dev/null; then
    echo "- [i]: 填写正确 | bigfile_mb=$bigfile_mb"
  else
    echo "- [!]: 填写错误 | bigfile_mb=$bigfile_mb | 请大于0"
    exit 1
  fi
fi

case "$clear_mod" in
y|n) echo "- [i]: 填写正确 | clear_mod=$clear_mod" ;;
*) echo "- [!]: 填写错误 | clear_mod=$clear_mod | 请填写y或n"; exit 1 ;;
esac

# ---------- 生成 cron 规则 ----------
# minute: 1-60 → */N；空 → *
minute_mod() {
  if [ -n "$minute" ]; then
    case "$minute" in
    [0-9]*)
      if [ "$minute" -ge 1 ] 2>/dev/null && [ "$minute" -le 60 ] 2>/dev/null; then
        echo "- [i]: 填写正确 | minute=$minute"
        minute="*/$minute"
      else
        echo "- [!]: 填写错误 | minute=$minute | 请重新填写"
        exit 1
      fi
      ;;
    *)
      echo "- [!]: 填写错误 | minute=$minute | 请填写数字"
      exit 1
      ;;
    esac
  else
    minute="*"
  fi
}

time_mod() {
  if [ -n "$what_time" ]; then
    case "$what_time" in
    *-*)
      time_1=${what_time%%-*}
      time_2=${what_time#*-}
      if [ -z "$time_1" ] || [ -z "$time_2" ]; then
        echo "- [!]: 填写错误 | what_time=$what_time"
        exit 1
      fi
      if [ "$time_1" -ge 24 ] 2>/dev/null || [ "$time_2" -ge 24 ] 2>/dev/null; then
        echo "- [!]: 填写错误 | what_time=$what_time | 时间不能大于或等于24点"
        exit 1
      fi
      if [ "$time_1" -eq "$time_2" ] 2>/dev/null; then
        echo "- [!]: 填写错误 | what_time=$what_time | 时间不能相同"
        exit 1
      fi
      echo "- [i]: 填写正确 | what_time=$what_time"
      ;;
    *)
      case "$what_time" in
      [0-9]*)
        if [ "$what_time" -ge 24 ] 2>/dev/null; then
          echo "- [!]: 填写错误 | what_time=$what_time | 时间不能大于或等于24点"
          exit 1
        fi
        what_time="*/$what_time"
        echo "- [i]: 填写正确 | what_time=$what_time"
        ;;
      *)
        echo "- [!]: 填写错误 | what_time=$what_time | 请填写数字"
        exit 1
        ;;
      esac
      ;;
    esac
  else
    what_time="*"
  fi
}

day_mod() {
  if [ -n "$what_day" ]; then
    case "$what_day" in
    [0-9]*)
      if [ "$what_day" -gt 31 ] 2>/dev/null || [ "$what_day" -lt 1 ] 2>/dev/null; then
        echo "- [!]: 填写错误 | what_day=$what_day | 范围限制：1-31"
        exit 1
      fi
      echo "- [i]: 填写正确 | what_day=$what_day"
      what_day="*/$what_day"
      ;;
    *)
      echo "- [!]: 填写错误 | what_day=$what_day | 请填写数字！"
      exit 1
      ;;
    esac
  else
    what_day="*"
  fi
}

minute_mod
time_mod
day_mod

crond_rule="$minute $what_time $what_day * *"
echo -n "$crond_rule" >"$MODDIR/data/crond_data"

# ---------- 进程枚举（/proc 版，2026-11-30 修）----------
# ps -A -o PID,CMD 在本环境输出不稳定（同一时刻可能显示 8 个或 0 个），
# 改用 /proc/PID/cmdline 逐个读。只认 argv[1] 恰为 crond 的进程，
# 避免把 shell 自身那条长命令行也匹配进去。
# 轮询等待（2026-11-30）：固定 sleep 1 太慢，改成 0.1 秒粒度轮询，
# 通常 0.1-0.3 秒就满足条件，整体耗时从 4 秒降到 1 秒内。
wait_until_empty() {
  local fn="$1" max="$2" i=0
  while [ "$i" -lt "$max" ]; do
    [ -z "$($fn)" ] && return 0
    sleep 0.1
    i=$((i + 1))
  done
  return 1
}

wait_until_present() {
  local fn="$1" max="$2" i=0
  while [ "$i" -lt "$max" ]; do
    [ -n "$($fn)" ] && return 0
    sleep 0.1
    i=$((i + 1))
  done
  return 1
}

# ---------- 停旧实例 ----------
kill_crond() {
  local p
  for p in $(list_crond_pids); do
    echo "- [i]: 停止旧 crond | pid: $p"
    kill -9 "$p" 2>/dev/null
  done
  wait_until_empty list_crond_pids 10
}

# ---------- 写规则并启动 ----------
start_crond() {
  echo "$crond_rule $MODDIR/clear.sh" >"$crondFile"
  echo "- [i]: 规则已写入 | $crond_rule"
  $CROND_BIN -c "$crondPath" >/dev/null 2>&1
  wait_until_present list_crond_pids 15

  local pids
  pids=$(list_crond_pids)
  if [ -n "$pids" ]; then
    echo "- [i]: crond 已启动 | pid: $(echo $pids | tr '\n' ' ')"
    logd "成功修改配置，定时已重启 | 规则: $crond_rule"
  else
    echo "- [!]: crond 启动失败"
    logd "- [!]: crond 启动失败 | 规则: $crond_rule"
    exit 1
  fi
}

# ---------- 重启守护 ----------
restart_daemon() {
  local p
  for p in $(list_daemon_pids); do
    echo "- [i]: 停止旧守护 | pid: $p"
    kill -9 "$p" 2>/dev/null
  done
  wait_until_empty list_daemon_pids 10
  if [ -x "$MODDIR/RegularlyClean" ]; then
    ( cd / && setsid "$MODDIR/RegularlyClean" </dev/null >/dev/null 2>&1 & )
    wait_until_present list_daemon_pids 15
    echo "- [i]: 守护已重启"
  fi
}

kill_crond
start_crond
restart_daemon

# 迁出可冻结 cgroup（否则 crond 与监测进程会被整组冻住）
unfreeze_module_procs

# 顺手清一次
if [ -f "$MODDIR/clear.sh" ]; then
  sh "$MODDIR/clear.sh" >/dev/null 2>&1
  echo "- [i]: 已执行一次清理"
fi

echo "- [i]: 全部完成"
exit 0
