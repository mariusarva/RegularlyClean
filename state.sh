#全局变量
MODDIR=${0%/*}

. "$MODDIR/utils.sh"

# 2026-11-30 重写：
#   1) utils.sh 里 crond 是 alias，脚本中不展开，直接写 `crond` 会 command not found。
#      改为显式解析 busybox 路径。
#   2) killCrond 用 pgrep -f regularly.d，会把调用它的 shell 自身也匹配进去，
#      导致把自己杀掉。改用 /proc 枚举 + argv[1] 精确匹配。
#   3) data 目录兜底，避免全新安装时规则无处写。

mkdir -p "$crondPath" "$MODDIR/data/whitelist" "$MODDIR/data/date" 2>/dev/null
chmod -R 0777 "$MODDIR/data" 2>/dev/null

CROND_BIN=""
for c in /data/adb/ksu/bin/busybox /data/adb/ap/bin/busybox; do
  [ -x "$c" ] && { CROND_BIN="$c crond"; break; }
done
if [ -z "$CROND_BIN" ]; then
  MP=$(magisk --path 2>/dev/null)
  [ -n "$MP" ] && [ -x "$MP/.magisk/busybox/crond" ] && CROND_BIN="$MP/.magisk/busybox/crond"
fi
[ -z "$CROND_BIN" ] && CROND_BIN="crond"

# 停旧实例
for p in $(list_crond_pids); do
  kill -9 "$p" 2>/dev/null
done
sleep 1

# 有已保存的规则就复用，否则走 create_crond.sh 重新生成
if [ -f "$MODDIR/data/crond_data" ] && [ -s "$MODDIR/data/crond_data" ]; then
  time=$(cat "$MODDIR/data/crond_data")
  if [ -n "$time" ]; then
    echo "$time $MODDIR/clear.sh" >"$crondFile"
    $CROND_BIN -c "$crondPath" >/dev/null 2>&1
    sleep 1
    if [ -n "$(list_crond_pids)" ]; then
      sed -i "/^description=/c description=CROND: [定时进程已恢复运行，请等待开始清理···]" "$MODDIR/module.prop" 2>/dev/null
      logd "定时已恢复 | 规则: $time"
    else
      logd "定时恢复失败（crond 未启动）"
      exit 1
    fi
  else
    sh "$path/scheduled_tasks/create_crond.sh" >/dev/null 2>&1
  fi
else
  sh "$path/scheduled_tasks/create_crond.sh" >/dev/null 2>&1
fi

exit 0
