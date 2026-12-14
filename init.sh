MODDIR=$(cd "$(dirname "$0")" && pwd)

. "$MODDIR"/utils.sh

# 修复：模块安装/升级后 data/ 可能整体不存在
mkdir -p "$MODDIR/data/regularly.d" "$MODDIR/data/whitelist" "$MODDIR/data/date" 2>/dev/null
fix_perms

logd "初始化完成！"

# crond 可执行文件路径
CROND_BIN=""
for c in /data/adb/ksu/bin/busybox /data/adb/ap/bin/busybox; do
  [ -x "$c" ] && { CROND_BIN="$c crond"; break; }
done
if [ -z "$CROND_BIN" ]; then
  MP=$(magisk --path 2>/dev/null)
  [ -n "$MP" ] && [ -x "$MP/.magisk/busybox/crond" ] && CROND_BIN="$MP/.magisk/busybox/crond"
fi
[ -z "$CROND_BIN" ] && CROND_BIN="crond"

# 规则不存在时写默认值
if [ ! -f "$crondFile" ]; then
  # 按 config.ini 推导规则，不要写死默认值。
  . "$config" 2>/dev/null
  case "${minute:-10}" in
  0 | 60) _m="0" ;;
  '' | *[!0-9]*) _m="*/10" ;;
  *) _m="*/${minute}" ;;
  esac
  _t="${what_time:-7-23}"
  _d="*"
  [ -n "$what_day" ] && _d="*/$what_day"
  echo "$_m $_t $_d * * $MODDIR/clear.sh" >"$crondFile"
  # rules_online=y 在原实现里没有任何调用入口，这里把每周在线规则刷新一并写进 crontab
  case "${rules_online:-n}" in
  y | Y) echo "30 3 * * 1 $MODDIR/rules_fetch.sh pull author:mariusarva --mode=merge >/dev/null 2>&1" >>"$crondFile" ;;
  esac
  echo -n "$_m $_t $_d * *" >"$MODDIR/data/crond_data"
  unset _m _t _d
fi

# 先清掉已有实例，避免多份 crond 同时跑
killCrond

# 启动 crond
$CROND_BIN -c "$crondPath" >/dev/null 2>&1

sleep 1

# 校验：crond 进程存在即视为成功
if [ -n "$(list_crond_pids)" ]; then
  device
  logd "开始运行了！"
  logd "crond 规则: $(tr '\n' ';' 2>/dev/null <"$crondFile")"
  logd "------------------------------------------------------------"
else
  device
  logd "运行失败！（crond 未启动，检查 $CROND_BIN）"
  exit 1
fi
