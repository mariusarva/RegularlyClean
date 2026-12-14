#!/system/bin/sh
# ============================================================
# RegularlyClean · 自动规则生成
# 按本机实际安装的应用，生成可清理的缓存目录清单。
#
# 输出：/data/media/0/Android/RegularlyClean/auto_blacklist.txt
#      与手写的 blacklist.txt 在 clear.sh 里合并生效
#
# 设计原则：
#   1) 只收「缓存目录」，不收单文件（.lck/.db/.xml 之类本就不该进规则）
#   2) 生成结果独立成文件，不改动手写黑名单
#   3) auto_skip.txt 可排除不想清的包名，一行一个
#   4) 全部路径先过 is_dangerous_path / fast_whitelisted / is_risky_file
#   5) 单次 find + 纯 shell 过滤，不逐目录起进程
#
# 2026-11-30 重写：
#   旧版收 cache/ 下所有一级子项（含单文件），137 条候选里 96 条是文件，
#   又被 is_risky_file 拦掉 93 条，最终只剩十几条，
#   表现为「自动匹配只匹配到几条」。
#   改为 find -type d 只收目录，候选量与产出量才对得上。
#
# 用法：
#   autogen.sh          生成
#   autogen.sh --dry    只打印不写文件
# ============================================================

MODDIR=$(cd "$(dirname "$0")" && pwd)
[ -d "$MODDIR/data" ] || MODDIR=/data/adb/modules/RegularlyClean
. "$MODDIR/utils.sh"

BB=/data/adb/ksu/bin/busybox
[ -x "$BB" ] || BB=busybox

OUT="$path/auto_blacklist.txt"
SKIP="$path/auto_skip.txt"
White_List="$path/whitelist.txt"
DRY=0
[ "$1" = "--dry" ] && DRY=1

# 从 clear.sh 复用判定函数，保证口径一致
eval "$($BB sed -n '/^is_container_dir() {/,/^}/p' "$MODDIR/clear.sh")"
eval "$($BB sed -n '/^is_whitelisted() {/,/^}/p' "$MODDIR/clear.sh")"
eval "$($BB sed -n '/^is_dangerous_path() {/,/^}/p' "$MODDIR/clear.sh")"

TMP=/data/local/tmp/.rc_autogen.$$
: >"$TMP"

# 进度：同时输出 PROGRESS 行（前端解析）与进度文件（前端轮询）
PROGF=/data/local/tmp/.rc_progress
prog() {
  printf 'PROGRESS:%s:%s\n' "$1" "$2"
  printf '%s|%s\n' "$1" "$2" >"$PROGF" 2>/dev/null
}

cleanup_tmp() { rm -f "$TMP" "$TMP".* "$TMP.pkg" 2>/dev/null; }

# ---------- 0. 白名单载入内存（性能）----------
# is_whitelisted 每次调用都重读整个白名单文件，候选多时是主要耗时点。
WHITE_ARR=""
while IFS= read -r w; do
  case "$w" in ''|'#'*) continue ;; esac
  while :; do
    case "$w" in
    */) w="${w%/}" ;;
    *) break ;;
    esac
  done
  [ -z "$w" ] && continue
  case "$w" in
  /storage/emulated/0*) w="/data/media/0${w#/storage/emulated/0}" ;;
  /sdcard*) w="/data/media/0${w#/sdcard}" ;;
  esac
  WHITE_ARR="$WHITE_ARR|$w"
done <"$White_List" 2>/dev/null
WHITE_ARR="$WHITE_ARR|"

fast_whitelisted() {
  local pn="$1" w rest
  while :; do
    case "$pn" in
    */) pn="${pn%/}" ;;
    *) break ;;
    esac
  done
  case "$pn" in
  /storage/emulated/0*) pn="/data/media/0${pn#/storage/emulated/0}" ;;
  /sdcard*) pn="/data/media/0${pn#/sdcard}" ;;
  esac
  rest="$WHITE_ARR"
  while [ -n "$rest" ]; do
    rest="${rest#|}"
    [ -z "$rest" ] && break
    w="${rest%%|*}"
    rest="${rest#*|}"
    case "$pn" in
    $w) return 0 ;;
    $w/*) is_container_dir "$w/" && continue; return 0 ;;
    esac
  done
  return 1
}

# ---------- 0b. 敏感类型判定（口径同 clear.sh）----------
keep_lock=$(sed -n 's/^auto_keep_lock=//p' "$path/config.ini" 2>/dev/null | head -1)
[ -z "$keep_lock" ] && keep_lock=y

is_risky_file() {
  local f="$1"
  [ "$keep_lock" = "y" ] && {
    case "$f" in
    *.lock|*.lck|*.pid|*.lockfile) return 0 ;;
    esac
  }
  case "$f" in
  *.db|*.db-wal|*.db-shm|*.db-journal|*.sqlite|*.sqlite3|*-journal|*-wal|*-shm) return 0 ;;
  *shared_prefs*|*.xml|*.ini|*.conf|*.cfg|*.properties) return 0 ;;
  *.so|*.dex|*.jar|*.apk|*.odex|*.vdex|*.oat) return 0 ;;
  esac
  return 1
}

# ---------- 1. 枚举已安装应用（0-10%）----------
prog 3 "枚举已安装应用"
# /system/bin/pm 是 shell 脚本内部调 cmd；PATH 里 ksu 的 busybox 有 cmd applet
# 会遮蔽真正的 cmd，所以显式限定 PATH。
PKGS=$(PATH=/system/bin:/system/xbin /system/bin/pm list packages 2>/dev/null | $BB sed 's/^package://')
if [ -z "$PKGS" ]; then
  echo "ERROR:无法枚举已安装应用（pm 不可用）"
  cleanup_tmp
  exit 1
fi
n_pkg=$(printf '%s\n' "$PKGS" | $BB grep -c .)

# 应用排除列表
PKG_OK="$TMP.pkg"
printf '%s\n' "$PKGS" | while IFS= read -r p; do
  [ -z "$p" ] && continue
  if [ -f "$SKIP" ]; then
    $BB grep -v '^#' "$SKIP" 2>/dev/null | $BB grep -qx "$p" && continue
  fi
  printf '%s\n' "$p"
done >"$PKG_OK"
prog 10 "已枚举 $n_pkg 个应用"

# ---------- 2. 扫描候选目录（10-40%）----------
# /data/user/0 是 /data/data 的软链，/storage/emulated/0 是 /data/media/0 的别名，
# 各只扫一次。只收目录。
prog 15 "扫描应用数据目录"
$BB find /data/data -mindepth 3 -maxdepth 3 -type d 2>/dev/null >"$TMP.raw1"
n_raw1=$($BB wc -l <"$TMP.raw1" | tr -dc 0-9)
[ -z "$n_raw1" ] && n_raw1=0

prog 30 "扫描外部数据目录"
$BB find /data/media/0/Android/data -mindepth 3 -maxdepth 3 -type d 2>/dev/null >"$TMP.raw2"
n_raw2=$($BB wc -l <"$TMP.raw2" | tr -dc 0-9)
[ -z "$n_raw2" ] && n_raw2=0

prog 40 "共 $((n_raw1 + n_raw2)) 个目录"

# ---------- 3. 按容器名过滤（40-90%）----------
# /data/data/<pkg>/<容器>/<子目录>
# 深度已由 find -mindepth 3 -maxdepth 3 保证
prog 42 "过滤候选路径"

: >"$TMP.hit"
i=0
total=$((n_raw1 + n_raw2))
while IFS= read -r p; do
  [ -z "$p" ] && continue
  i=$((i + 1))
  if [ $((i % 2000)) -eq 0 ] && [ "$total" -gt 0 ]; then
    prog $(( 42 + i * 48 / total )) "过滤 $i / $total"
  fi

  case "$p" in
  /data/data/*/*/*)
    rest="${p#/data/data/}"
    rest2="${rest#*/}"
    container="${rest2%%/*}"
    case "$container" in
    cache|code_cache|app_bugly|app_crash|app_crashrecord|crashsdk|exception|app_log|logs|debug_log|app_textures|app_flutter)
      printf '%s\n' "$p" >>"$TMP.hit"
      ;;
    app_webview)
      child="${rest2#*/}"
      case "$child" in
      GPUCache|Cache|"Code Cache"|"Service Worker") printf '%s\n' "$p" >>"$TMP.hit" ;;
      esac
      ;;
    esac
    ;;
  esac
done <"$TMP.raw1"

while IFS= read -r p; do
  [ -z "$p" ] && continue
  case "$p" in
  /data/media/0/Android/data/*/cache/*)
    printf '%s\n' "$p" >>"$TMP.hit"
    ;;
  esac
done <"$TMP.raw2"

n_hit=$($BB wc -l <"$TMP.hit" | tr -dc 0-9)
[ -z "$n_hit" ] && n_hit=0
prog 90 "候选 $n_hit 个目录"

# ---------- 4. 安全过滤 + 去重（90-97%）----------
$BB sort -u "$TMP.hit" 2>/dev/null >"$TMP.u"
n_all=$($BB wc -l <"$TMP.u" | tr -dc 0-9)
[ -z "$n_all" ] && n_all=0

: >"$TMP.f"
i=0
n_white=0
n_risky=0
n_special=0
n_missing=0
while IFS= read -r r; do
  [ -z "$r" ] && continue
  i=$((i + 1))
  if [ $((i % 20)) -eq 0 ] && [ "$n_all" -gt 0 ]; then
    prog $(( 90 + i * 7 / n_all )) "安全过滤 $i / $n_all"
  fi
  # 只收仍存在的目录
  [ -d "$r" ] || { n_missing=$((n_missing + 1)); continue; }
  is_dangerous_path "$r" && continue
  if fast_whitelisted "$r"; then n_white=$((n_white + 1)); continue; fi
  if is_risky_file "$r"; then n_risky=$((n_risky + 1)); continue; fi
  # 专项保护：这些目录 clear.sh 里也会硬拦，写进规则只是徒增每轮开销
  case "$r" in
  */com.tencent.mobileqq/cache/*|\
  */com.tencent.mobileqq/files/ESEmoticon/*|\
  */com.tencent.mobileqq/files/QQEmoticon/*|\
  */com.tencent.mobileqq/files/emoji/*|\
  */com.tencent.mobileqq/databases/qqfav_*|\
  */com.tencent.mobileqq/databases/emoticon_service_kv*|\
  */app_turingdfp/*|\
  */io.github.mangi.eta/*|\
  */io.github.mangi.eta.beta/*)
    n_special=$((n_special + 1))
    continue ;;
  esac
  printf '%s\n' "$r" >>"$TMP.f"
done <"$TMP.u"

n_rule=$($BB wc -l <"$TMP.f" | tr -dc 0-9)
[ -z "$n_rule" ] && n_rule=0
prog 97 "写入规则"

# ---------- 5. 输出 ----------
if [ "$DRY" = "1" ]; then
  echo "=== 预览（$n_pkg 个应用，$n_rule 条规则）==="
  echo "候选 $n_all 个目录 → 白名单跳过 $n_white / 敏感类型 $n_risky / 专项保护 $n_special / 已不存在 $n_missing"
  cat "$TMP.f"
  prog 100 "完成"
  cleanup_tmp
  exit 0
fi

{
  echo "# ============================================================"
  echo "# RegularlyClean 自动规则（autogen.sh 生成，勿手改）"
  echo "# generated: $(date '+%Y-%m-%d %H:%M')"
  echo "# 依据本机 $n_pkg 个已安装应用实测探测"
  echo "# 候选 $n_all 个目录 → 白名单 $n_white / 敏感 $n_risky / 专项 $n_special / 已不存在 $n_missing"
  echo "# 排除列表: $SKIP（一行一个包名，支持 # 注释）"
  echo "# 手写规则请写 blacklist.txt，两者合并生效"
  echo "# ============================================================"
  cat "$TMP.f"
} >"$OUT" 2>/dev/null

chmod 0644 "$OUT" 2>/dev/null
cleanup_tmp
prog 100 "完成"
echo "已生成 $n_rule 条规则 → $OUT"
echo "应用数: $n_pkg"
echo "候选 $n_all → 白名单 $n_white / 敏感 $n_risky / 专项 $n_special / 已不存在 $n_missing"
