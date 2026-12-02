#!/system/bin/sh
# ============================================================
# RegularlyClean · WebUI 后端
# 作用域：只读写本模块目录与模块自身数据目录
#  模块 : /data/adb/modules/RegularlyClean
#  数据 : /data/media/0/Android/RegularlyClean
# 不触碰系统分区、不改动其它模块、不写 /data/adb 以外的路径
# ============================================================

MODDIR=/data/adb/modules/RegularlyClean
DATA=/data/media/0/Android/RegularlyClean
BB=/data/adb/ksu/bin/busybox
[ -x "$BB" ] || BB=busybox
STAGE="$MODDIR/webroot/.stage"
BK="$DATA/backup"
export PATH=/data/adb/ksu/bin:/system/bin:$PATH

# 引入公共函数（prune_backups 等）。
# utils.sh 会设置 path/logd 等变量，这里保留本脚本自己的 DATA 定义。
. "$MODDIR/utils.sh" 2>/dev/null

kv() { printf '%s=%s\n' "$1" "$2"; }

fpath() {
  case "$1" in
    black)  printf '%s' "$DATA/blacklist.txt" ;;
    white)  printf '%s' "$DATA/whitelist.txt" ;;
    config) printf '%s' "$DATA/config.ini" ;;
    log)    printf '%s' "$DATA/log.txt" ;;
    *) return 1 ;;
  esac
}

# 只允许这些键被写入，值必须过校验
ckey() {
  case "$1" in
    minute|what_time|what_day|bigfile_mb|c_while|c_clear_sleep) return 0 ;;
    log_keep_lines|log_max_kb) return 0 ;;
    bigfile_auto_skip|clear_mod|clear_only_once|c_debug|manager_control|log_auto) return 0 ;;
    *) return 1 ;;
  esac
}

isnum() { case "$1" in ''|*[!0-9]*) return 1 ;; esac; return 0; }
range() { isnum "$1" || return 1; [ "$1" -ge "$2" ] && [ "$1" -le "$3" ]; }

# 备份文件名白名单：只允许字母数字点横线下划线，且必须以 .tar/.tar.gz 结尾
safe_name() {
  isnum "$1" && return 1
  echo "$1" | $BB grep -qE '^[A-Za-z0-9][A-Za-z0-9._-]*\.tar(\.gz)?$'
}

cval() {
  case "$1" in
    minute)                range "$2" 1 60 ;;
    bigfile_mb)            range "$2" 1 9999 ;;
    log_keep_lines)        range "$2" 20 100000 ;;
    log_max_kb)            range "$2" 8 1048576 ;;
    c_while|c_clear_sleep) range "$2" 1 3600 ;;
    what_day)              [ -z "$2" ] || range "$2" 1 31 ;;
    what_time)
      [ "$2" = "*" ] && return 0
      case "$2" in
        *-*) h1=${2%%-*}; h2=${2#*-}
             range "$h1" 0 23 && range "$h2" 0 23 && [ "$h1" -lt "$h2" ] ;;
        *)   range "$2" 0 23 ;;
      esac ;;
    *) case "$2" in y|n) return 0 ;; *) return 1 ;; esac ;;
  esac
}

case "$1" in

# 在线拉取黑名单 / 白名单（2026-11-30 新增）
# 用法：webui.sh rules-update <black|white|all>
# 实际逻辑在 rules_fetch.sh：先下载校验，通过才备份并写入，失败不动本地
# 规则集相关动作（2026-11-30 统一到 rules_fetch / rules_upload）
#   rules-list [--by=set|app|author]          列出规则集（按规则集/APP/上传人）
#   rules-show <目标> [--type=...]            预览
#   rules-import <目标...> --mode=... --type=...  导入
#   rules-upload <scan|push> [参数...]        上传
rules-list)
  shift 2>/dev/null
  sh "$MODDIR/rules_fetch.sh" list "$@" 2>&1
  ;;
rules-show)
  shift 2>/dev/null
  # 加一份调用日志：KSU 的 webui exec 出问题时前端只显示一句失败，
  # 看不到实际参数和退出码。日志落到 /data/local/tmp/rc_webui.log，
  # stdout 仍然原样回给前端。
  {
    echo "=== $(date '+%F %T') rules-show 参数: [$*]"
    sh "$MODDIR/rules_fetch.sh" show "$@"
    _rc=$?
    echo "=== exit=$_rc"
  } 2>&1 | tee -a /data/local/tmp/rc_webui.log
  ;;
rules-import)
  shift 2>/dev/null
  sh "$MODDIR/rules_fetch.sh" pull "$@" 2>&1
  ;;
rules-upload)
  shift 2>/dev/null
  # 上传开关。2026-11-30：上传链路两个真因已修（看门狗管道占用、
  # wsh 双重包装），但按主人要求默认关闭，WebUI 只保留拉取。
  # config.ini 里 upload_enabled=y 才放行。
  _ue=$(sed -n 's/^upload_enabled=//p' "$DATA/config.ini" 2>/dev/null | head -1)
  case "$_ue" in
    y|Y) unset _ue; sh "$MODDIR/rules_upload.sh" "$@" 2>&1 ;;
    *)
      unset _ue
      echo "上传功能已关闭（config.ini 的 upload_enabled=n）。"
      echo "当前只保留在线拉取。需要开启上传：把 upload_enabled 改成 y。"
      exit 3
      ;;
  esac
  ;;
rules-sources)
  sh "$MODDIR/rules_fetch.sh" sources 2>&1
  ;;

status)
  # 性能优化（2026-11-30）：原来每个键都要起一次 sed 读 config.ini，
  # 加上 module.prop、pause、log 等，单次 status 要起 30 个左右进程，
  # 实测 49ms 且每次翻回首页都触发。
  # 改为：config.ini / module.prop / pause 各读一次进内存，后续纯 shell 处理。
  d=$(date +%Y%m%d)

  # 一次性读 config.ini
  CFG_MIN=""; CFG_TIME=""; CFG_DAY=""; CFG_BIGAUTO=""; CFG_BIGMB=""
  CFG_CLRMOD=""; CFG_ONCE=""; CFG_LOGAUTO=""; CFG_LOGKEEP=""; CFG_LOGKB=""
  if [ -f "$DATA/config.ini" ]; then
    while IFS= read -r line; do
      case "$line" in
      minute=*)          CFG_MIN="${line#minute=}" ;;
      what_time=*)       CFG_TIME="${line#what_time=}" ;;
      what_day=*)        CFG_DAY="${line#what_day=}" ;;
      bigfile_auto_skip=*) CFG_BIGAUTO="${line#bigfile_auto_skip=}" ;;
      bigfile_mb=*)      CFG_BIGMB="${line#bigfile_mb=}" ;;
      clear_mod=*)       CFG_CLRMOD="${line#clear_mod=}" ;;
      clear_only_once=*) CFG_ONCE="${line#clear_only_once=}" ;;
      log_auto=*)        CFG_LOGAUTO="${line#log_auto=}" ;;
      log_keep_lines=*)  CFG_LOGKEEP="${line#log_keep_lines=}" ;;
      log_max_kb=*)      CFG_LOGKB="${line#log_max_kb=}" ;;
      esac
    done <"$DATA/config.ini"
  fi

  # 一次性读 module.prop
  MP_DESC=""; MP_VER=""
  if [ -f "$MODDIR/module.prop" ]; then
    while IFS= read -r line; do
      case "$line" in
      description=*) MP_DESC="${line#description=}" ;;
      version=*)     MP_VER="${line#version=}" ;;
      esac
    done <"$MODDIR/module.prop"
  fi

  # pause 时间
  PAUSE_AT=""
  [ -f "$MODDIR/data/pause" ] && {
    while IFS= read -r line; do
      case "$line" in at=*) PAUSE_AT="${line#at=}" ;; esac
    done <"$MODDIR/data/pause"
  }

  # 今日计数
  TF=""; TD=""
  [ -f "$MODDIR/data/date/$d/file" ] && TF=$(tr -dc 0-9 <"$MODDIR/data/date/$d/file" 2>/dev/null)
  [ -f "$MODDIR/data/date/$d/dir" ]  && TD=$(tr -dc 0-9 <"$MODDIR/data/date/$d/dir" 2>/dev/null)

  # 日志大小：一次 stat 拿两个数，替代 wc -c + wc -l 两次起进程
  LOGSZ=""; LOGLN=""
  if [ -f "$DATA/log.txt" ]; then
    LOGSZ=$($BB wc -c <"$DATA/log.txt" 2>/dev/null | tr -dc 0-9)
    LOGLN=$($BB wc -l <"$DATA/log.txt" 2>/dev/null | tr -dc 0-9)
  fi

  # 两个 pgrep 合并成一次
  PIDS=$($BB pgrep -f 'regularly.d|RegularlyClean' 2>/dev/null | tr '\n' ' ')
  CROND_PID=""; DAEMON_PID=""
  for p in $PIDS; do
    cl=$($BB cat /proc/$p/cmdline 2>/dev/null | tr '\0' ' ')
    case "$cl" in
    *regularly.d*) CROND_PID="$CROND_PID$p " ;;
    *RegularlyClean*) DAEMON_PID="$DAEMON_PID$p " ;;
    esac
  done

  kv today_file "$TF"
  kv today_dir  "$TD"
  kv desc       "$MP_DESC"
  kv version    "$MP_VER"
  kv cron       "$(cat "$MODDIR/data/crond_data" 2>/dev/null)"
  kv crond_pid  "$CROND_PID"
  kv daemon_pid "$DAEMON_PID"
  kv disabled   "$([ -f "$MODDIR/disable" ] && echo 1 || echo 0)"
  kv paused     "$([ -f "$MODDIR/data/pause" ] && echo 1 || echo 0)"
  kv pause_at   "$PAUSE_AT"
  kv log_auto   "$CFG_LOGAUTO"
  kv log_keep_lines "$CFG_LOGKEEP"
  kv log_max_kb "$CFG_LOGKB"
  kv log_size   "$LOGSZ"
  kv log_lines  "$LOGLN"
  kv now        "$(date '+%Y-%m-%d %H:%M')"
  kv minute     "$CFG_MIN"
  kv what_time  "$CFG_TIME"
  kv what_day   "$CFG_DAY"
  kv bigfile_auto_skip "$CFG_BIGAUTO"
  kv bigfile_mb "$CFG_BIGMB"
  kv clear_mod  "$CFG_CLRMOD"
  kv clear_only_once "$CFG_ONCE"
  # 上传入口开关。2026-11-30：上传链路已修（管道占用 + wsh 双重包装），
  # 但为稳妥默认关闭，WebUI 只保留拉取。要恢复上传把 config.ini 的
  # upload_enabled 改成 y。
  _ue=$(sed -n 's/^upload_enabled=//p' "$DATA/config.ini" 2>/dev/null | head -1)
  case "$_ue" in y|Y) kv upload_enabled 1 ;; *) kv upload_enabled 0 ;; esac
  unset _ue
  ;;

get)
  case "$2" in
    black|white|config) cat "$(fpath "$2")" 2>/dev/null ;;
    auto) cat "$DATA/auto_blacklist.txt" 2>/dev/null ;;
    log) $BB tail -n "${3:-300}" "$DATA/log.txt" 2>/dev/null ;;
    # 上传进度：后端写 $MODDIR/data/.upload.progress，前端轮询读
    uploadprogress) cat "$MODDIR/data/.upload.progress" 2>/dev/null ;;
    # 上传结果：后台任务把输出重定向到这里
    uploadresult) cat /data/local/tmp/.rc_upload.out 2>/dev/null ;;
    clearlist) sed -n '/^clear="/,/^"/p' "$DATA/config.ini" 2>/dev/null | sed '1d;$d' ;;
    *) echo "bad target" >&2; exit 2 ;;
  esac
  ;;

setconf)
  key=$2; val=$3
  ckey "$key" || { echo "bad key" >&2; exit 2; }
  cval "$key" "$val" || { echo "bad value" >&2; exit 3; }
  f="$DATA/config.ini"
  [ -f "$f" ] || { echo "no config" >&2; exit 4; }
  # 2026-11-30 修：原来用 sed "s|^$key=.*|$key=$val|"，
  # 值里含 | 时（如 what_time 填 "1|5"）会报 bad option in substitution。
  # 改为重写整个文件：逐行读，命中键就替换，其余原样输出。
  if $BB grep -q "^$key=" "$f" 2>/dev/null; then
    tmpf="$DATA/.config.set.$$"
    while IFS= read -r line; do
      case "$line" in
      "$key"=*) printf '%s=%s\n' "$key" "$val" ;;
      *)        printf '%s\n' "$line" ;;
      esac
    done <"$f" >"$tmpf" 2>/dev/null && chmod 0666 "$tmpf" && mv -f "$tmpf" "$f" \
      || { rm -f "$tmpf"; echo "write fail" >&2; exit 8; }
  else
    printf '%s=%s\n' "$key" "$val" >> "$f"
  fi
  echo ok
  ;;

stage-reset)
  rm -rf "$STAGE"
  mkdir -p "$STAGE" || { echo "stage fail" >&2; exit 5; }
  : > "$STAGE/cur"
  echo ok
  ;;

stage-add)
  [ -f "$STAGE/cur" ] || { echo "no stage" >&2; exit 5; }
  printf '%s' "$2" | $BB base64 -d >> "$STAGE/cur" 2>/dev/null || { echo "b64 error" >&2; exit 6; }
  $BB wc -c < "$STAGE/cur" | tr -dc 0-9
  ;;

stage-commit)
  name=$2
  [ -f "$STAGE/cur" ] || { echo "no stage" >&2; exit 5; }
  [ -s "$STAGE/cur" ] || { echo "内容为空，已拒绝写入" >&2; exit 7; }
  case "$name" in
    black)
      cp -f "$STAGE/cur" "$DATA/.blacklist.new" && chmod 0666 "$DATA/.blacklist.new" \
        && mv -f "$DATA/.blacklist.new" "$DATA/blacklist.txt" || { echo "write fail" >&2; exit 8; }
      ;;
    white)
      cp -f "$STAGE/cur" "$DATA/.whitelist.new" && chmod 0666 "$DATA/.whitelist.new" \
        && mv -f "$DATA/.whitelist.new" "$DATA/whitelist.txt" || { echo "write fail" >&2; exit 8; }
      ;;
    clearlist)
      $BB awk -v nf="$STAGE/cur" '
        function block(   l){ print "clear=\""; while ((getline l < nf) > 0) print l; print "\"" }
        /^clear="/ { block(); inb=1; next }
        inb==1 { if ($0 ~ /^"/) inb=0; next }
        { print }
      ' "$DATA/config.ini" > "$DATA/.config.new" || { echo "awk fail" >&2; exit 8; }
      chmod 0666 "$DATA/.config.new" && mv -f "$DATA/.config.new" "$DATA/config.ini" || { echo "write fail" >&2; exit 8; }
      ;;
    *) echo "bad target" >&2; exit 2 ;;
  esac
  rm -rf "$STAGE"
  echo ok
  ;;

run)
  ( sh "$MODDIR/clear.sh" >/dev/null 2>&1 & )
  echo ok
  ;;

# 清理预览（2026-11-30 新增）：不删任何东西，只列出会动哪些路径
# 性能（2026-11-30 修）：改为后台执行并立即返回，前端轮询进度。
preview)
  LIMIT="${2:-200}"
  isnum "$LIMIT" || LIMIT=200
  [ "$LIMIT" -gt 2000 ] && LIMIT=2000
  rm -f /data/local/tmp/.rc_progress /data/local/tmp/.rc_preview.out 2>/dev/null
  : >/data/local/tmp/.rc_preview.out
  setsid sh -c "nsenter -t 1 -m -- $BB sh '$MODDIR/preview.sh' '$LIMIT' >/data/local/tmp/.rc_preview.out 2>&1; echo \"EXIT:\$?\" >>/data/local/tmp/.rc_preview.out" \
    </dev/null >/dev/null 2>&1 &
  echo ok
  ;;

# 查询预览任务状态（2026-11-30 新增）
preview-status)
  if [ -f /data/local/tmp/.rc_preview.out ]; then
    done_n=$($BB grep -c '^EXIT:' /data/local/tmp/.rc_preview.out 2>/dev/null | tr -dc 0-9)
    [ -z "$done_n" ] && done_n=0
    if [ "$done_n" -gt 0 ]; then
      printf 'DONE:%s\n' "$($BB sed -n 's/^EXIT://p' /data/local/tmp/.rc_preview.out | head -1)"
      $BB grep -vE '^PROGRESS:|^EXIT:' /data/local/tmp/.rc_preview.out 2>/dev/null
    else
      echo "RUNNING"
    fi
  else
    echo "NONE"
  fi
  ;;

# 规则自检（2026-11-30 新增）：黑名单语法、白名单失效条目、危险路径
# 性能（2026-11-30 修）：改为后台执行并立即返回，前端轮询进度。
check)
  rm -f /data/local/tmp/.rc_progress /data/local/tmp/.rc_check.out 2>/dev/null
  : >/data/local/tmp/.rc_check.out
  setsid sh -c "nsenter -t 1 -m -- $BB sh '$MODDIR/preview.sh' --check >/data/local/tmp/.rc_check.out 2>&1; echo \"EXIT:\$?\" >>/data/local/tmp/.rc_check.out" \
    </dev/null >/dev/null 2>&1 &
  echo ok
  ;;

# 查询自检任务状态（2026-11-30 新增）
check-status)
  if [ -f /data/local/tmp/.rc_check.out ]; then
    done_n=$($BB grep -c '^EXIT:' /data/local/tmp/.rc_check.out 2>/dev/null | tr -dc 0-9)
    [ -z "$done_n" ] && done_n=0
    if [ "$done_n" -gt 0 ]; then
      printf 'DONE:%s\n' "$($BB sed -n 's/^EXIT://p' /data/local/tmp/.rc_check.out | head -1)"
      $BB grep -vE '^PROGRESS:|^EXIT:' /data/local/tmp/.rc_check.out 2>/dev/null
    else
      echo "RUNNING"
    fi
  else
    echo "NONE"
  fi
  ;;

# 本次/上次运行结果（2026-11-30 新增）
lastrun)
  if [ -f "$MODDIR/data/last_run" ]; then
    cat "$MODDIR/data/last_run"
  else
    echo "none"
  fi
  ;;
# 自动匹配规则（2026-11-30 新增）：按本机已装 APP 生成 auto_blacklist.txt
# 性能（2026-11-30 修）：改为后台执行并立即返回。
# 原来同步跑，ksu.exec 期间 WebUI 拿不到控制权，
# 进度轮询被排在长任务后面，表现为「点一下卡住、进度条不动」。
#
# 关键：必须用 nsenter -t 1 -m 进入主挂载命名空间。
# WebUI 的 shell 处在 KSU 的独立 mount namespace 里，只能看到 3 个
# /data/data 子目录（应用私有目录被隔离），直接跑 find 只扫到 1099 条路径、
# 生成 0 条规则。nsenter 进主命名空间后才能看到全部 502 个应用。
autogen)
  rm -f /data/local/tmp/.rc_progress /data/local/tmp/.rc_autogen.out 2>/dev/null
  : >/data/local/tmp/.rc_autogen.out
  setsid sh -c "nsenter -t 1 -m -- $BB sh '$MODDIR/autogen.sh' >/data/local/tmp/.rc_autogen.out 2>&1; echo \"EXIT:\$?\" >>/data/local/tmp/.rc_autogen.out" \
    </dev/null >/dev/null 2>&1 &
  echo ok
  ;;

# 查询自动匹配任务状态（2026-11-30 新增，配合后台执行）
autogen-status)
  if [ -f /data/local/tmp/.rc_autogen.out ]; then
    done_n=$($BB grep -c '^EXIT:' /data/local/tmp/.rc_autogen.out 2>/dev/null | tr -dc 0-9)
    [ -z "$done_n" ] && done_n=0
    if [ "$done_n" -gt 0 ]; then
      printf 'DONE:%s\n' "$($BB sed -n 's/^EXIT://p' /data/local/tmp/.rc_autogen.out | head -1)"
      $BB grep -vE '^PROGRESS:|^EXIT:' /data/local/tmp/.rc_autogen.out 2>/dev/null
    else
      echo "RUNNING"
    fi
  else
    echo "NONE"
  fi
  ;;

pause)
  mkdir -p "$MODDIR/data"
  printf 'at=%s\n' "$(date '+%Y-%m-%d %H:%M')" > "$MODDIR/data/pause"
  echo ok
  ;;

resume)
  rm -f "$MODDIR/data/pause"
  echo ok
  ;;

rotate)
  sh "$MODDIR/logrotate.sh" --force 2>&1
  ;;


# ---------- 配置备份 / 恢复 ----------

backup)
  mkdir -p "$BK" || { echo "无法创建备份目录" >&2; exit 9; }
  f="$BK/backup-$(date +%Y%m%d-%H%M%S).tar.gz"
  $BB tar -czf "$f" -C "$DATA" blacklist.txt whitelist.txt config.ini 2>/dev/null || { echo "打包失败" >&2; exit 10; }
  printf '%s|%s\n' "$(basename "$f")" "$($BB wc -c < "$f" | tr -dc 0-9)"
  ;;

backups)
  mkdir -p "$BK"
  for f in "$BK"/*.tar "$BK"/*.tar.gz; do
    [ -f "$f" ] || continue
    b=$(basename "$f")
    sz=$($BB wc -c < "$f" | tr -dc 0-9)
    tm=$($BB stat -c '%y' "$f" 2>/dev/null | cut -c1-16)
    [ -z "$tm" ] && tm=$(echo "$b" | sed -n 's/^.*-\([0-9]\{8\}\)-\([0-9]\{6\}\).*/\1 \2/p')
    printf '%s|%s|%s\n' "$b" "$sz" "$tm"
  done | $BB sort -r
  ;;

restore)
  n=$2
  safe_name "$n" || { echo "非法文件名" >&2; exit 11; }
  f="$BK/$n"
  [ -f "$f" ] || { echo "备份不存在" >&2; exit 12; }
  rm -rf "$STAGE"; mkdir -p "$STAGE/restore" || { echo "暂存失败" >&2; exit 5; }
  $BB tar -xzf "$f" -C "$STAGE/restore" 2>/dev/null || { echo "解包失败（文件可能损坏）" >&2; exit 13; }
  for x in blacklist.txt whitelist.txt config.ini; do
    [ -s "$STAGE/restore/$x" ] || { echo "备份内缺少或为空的 $x" >&2; exit 14; }
  done
  # 恢复前先留一份当前配置（auto_blacklist.txt 存在时一并留存，保证回滚完整）
  _pr="blacklist.txt whitelist.txt config.ini"
  [ -f "$DATA/auto_blacklist.txt" ] && _pr="$_pr auto_blacklist.txt"
  $BB tar -czf "$BK/pre-restore-$(date +%Y%m%d-%H%M%S).tar.gz" -C "$DATA" $_pr 2>/dev/null
  unset _pr
  prune_backups 5 "$BK"
  for x in blacklist.txt whitelist.txt config.ini; do
    cp -f "$STAGE/restore/$x" "$DATA/.$x.new" && chmod 0666 "$DATA/.$x.new" \
      && mv -f "$DATA/.$x.new" "$DATA/$x" || { echo "写入 $x 失败" >&2; exit 15; }
  done
  # auto_blacklist.txt 是可选文件：auto / all 模式的备份里有，black / white 模式没有。
  # 有就一起还原，否则清空自动规则后用备份恢复，规则回不来（包里明明存着一份）。
  if [ -s "$STAGE/restore/auto_blacklist.txt" ]; then
    cp -f "$STAGE/restore/auto_blacklist.txt" "$DATA/.auto_blacklist.txt.new" \
      && chmod 0666 "$DATA/.auto_blacklist.txt.new" \
      && mv -f "$DATA/.auto_blacklist.txt.new" "$DATA/auto_blacklist.txt" \
      && echo "已同时还原 auto_blacklist.txt"
  fi
  rm -rf "$STAGE"
  echo "已恢复 $n，正在重建定时…"
  sh "$DATA/scheduled_tasks/create_crond.sh" 2>&1 | $BB tail -n 20
  ;;

delbackup)
  # 支持一次删多个：文件名用 | 分隔，避免空格/特殊字符被 shell 拆分
  list="$2"
  [ -z "$list" ] && { echo "缺少文件名" >&2; exit 11; }
  n_ok=0
  n_bad=0
  IFS='|'
  for n in $list; do
    IFS=' '
    [ -z "$n" ] && continue
    if ! safe_name "$n"; then
      echo "跳过（非法文件名）: $n" >&2
      n_bad=$((n_bad + 1))
      continue
    fi
    if [ ! -f "$BK/$n" ]; then
      echo "跳过（不存在）: $n" >&2
      n_bad=$((n_bad + 1))
      continue
    fi
    rm -f "$BK/$n" && n_ok=$((n_ok + 1))
  done
  unset IFS
  echo "已删除 $n_ok 个$( [ "$n_bad" -gt 0 ] && echo "，跳过 $n_bad 个" )"
  [ "$n_ok" -gt 0 ] && exit 0 || exit 12
  ;;

apply)
  # 走模块自带的校验+重建流程：校验 config.ini → 重写 crond → 重启守护
  sh "$DATA/scheduled_tasks/create_crond.sh" 2>&1 | $BB tail -n 40
  ;;

clearlog)
  : > "$DATA/log.txt"
  echo ok
  ;;

# 规则清空（2026-11-30 新增）
# 清空手写黑名单 / 自动规则 / 白名单，先自动备份到 backup/ 目录，可恢复。
# 用法：webui.sh clear-rules <black|white|auto|all>
#
# 安全约束（2026-11-30 事故后补）：
#   清空白名单会让模块数据区 /data/media/0/Android/RegularlyClean 失去保护，
#   下一次清理会把整个数据区（含备份）删掉。
#   因此清空白名单时自动补一条数据区自保规则，并补上模块路径保护。
clear-rules)
  what="${2:-}"
  case "$what" in
    black|white|auto|all) ;;
    *) echo "bad target" >&2; exit 2 ;;
  esac

  mkdir -p "$BK" || { echo "无法创建备份目录" >&2; exit 9; }
  ts=$(date +%Y%m%d-%H%M%S)
  bkf="$BK/pre-clear-$ts.tar.gz"

  # 先备份现有文件，清空后可从这里恢复
  # 必须带上 config.ini，否则 restore 会因「备份内缺少 config.ini」拒绝恢复
  files=""
  case "$what" in
    black) files="blacklist.txt whitelist.txt config.ini" ;;
    white) files="blacklist.txt whitelist.txt config.ini" ;;
    auto)  files="auto_blacklist.txt blacklist.txt whitelist.txt config.ini" ;;
    all)   files="blacklist.txt whitelist.txt auto_blacklist.txt config.ini" ;;
  esac
  exist=""
  for f in $files; do
    [ -f "$DATA/$f" ] && exist="$exist $f"
  done
  if [ -n "$exist" ]; then
    $BB tar -czf "$bkf" -C "$DATA" $exist 2>/dev/null || { echo "备份失败，已中止" >&2; exit 10; }
  fi

  HEAD_BLACK="# ============================================================
# RegularlyClean 黑名单（已清空 $ts）
# 语法：行尾 /&* = 清空该目录内容；行中 * = 任意名称
# 手写规则写这里；自动规则见 auto_blacklist.txt
# 清空前备份: $(basename "$bkf")
# ============================================================"

  # 白名单清空后必须保留模块自保条目，否则数据区会被自己清掉
  HEAD_WHITE="# ============================================================
# RegularlyClean 白名单（已清空 $ts）
# 这里列出的路径永不被清理；末尾带 / 表示整棵子树保护
# 清空前备份: $(basename "$bkf")
# ============================================================
# 模块自保（勿删）：数据区被清会导致配置、备份、日志全丢
/data/media/0/Android/RegularlyClean/
/storage/emulated/0/Android/RegularlyClean/
/data/adb/modules/RegularlyClean/"

  n_cleared=0
  case "$what" in
    black)
      printf '%s\n' "$HEAD_BLACK" >"$DATA/blacklist.txt"
      n_cleared=1
      ;;
    white)
      printf '%s\n' "$HEAD_WHITE" >"$DATA/whitelist.txt"
      n_cleared=1
      ;;
    auto)
      if [ -f "$DATA/auto_blacklist.txt" ]; then
        rm -f "$DATA/auto_blacklist.txt"
        n_cleared=1
      fi
      ;;
    all)
      printf '%s\n' "$HEAD_BLACK" >"$DATA/blacklist.txt"
      printf '%s\n' "$HEAD_WHITE" >"$DATA/whitelist.txt"
      rm -f "$DATA/auto_blacklist.txt"
      n_cleared=1
      ;;
  esac

  chmod 0666 "$DATA/blacklist.txt" "$DATA/whitelist.txt" 2>/dev/null

  # 白名单计数文件同步清空，避免旧计数残留
  if [ "$what" = "white" ] || [ "$what" = "all" ]; then
    rm -rf "$MODDIR/data/whitelist" 2>/dev/null
    mkdir -p "$MODDIR/data/whitelist" 2>/dev/null
    chmod -R 0777 "$MODDIR/data/whitelist" 2>/dev/null
  fi

  if [ "$n_cleared" = "1" ]; then
    echo "已清空 $what"
    echo "备份: $(basename "$bkf")"
    echo "可在「备份」页恢复"
    if [ "$what" = "white" ] || [ "$what" = "all" ]; then
      echo "已自动加入模块自保条目（数据区与模块目录）"
    fi
  else
    echo "无需清空（$what 对应文件不存在）"
  fi
  ;;

*)
  echo "usage: webui.sh {status|get|setconf|stage-reset|stage-add|stage-commit|run|pause|resume|rotate|apply|clearlog|backup|backups|restore|delbackup|preview|check|autogen|clear-rules}" >&2
  exit 1
  ;;
esac
