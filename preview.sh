#!/system/bin/sh
# ============================================================
# RegularlyClean · 清理预览
#   只读列出黑名单会命中哪些路径，不删除任何东西
# 用法：
#   preview.sh [条数]      预览（默认 200）
# ============================================================

MODDIR=$(cd "$(dirname "$0")" && pwd)
[ -d "$MODDIR/data" ] || MODDIR=/data/adb/modules/RegularlyClean
. "$MODDIR/utils.sh"

BB=/data/adb/ksu/bin/busybox
[ -x "$BB" ] || BB=busybox

Black_List="$path/blacklist.txt"
WHITE_CACHE="$path/.white.cache"
White_List="$path/whitelist.txt"
AMP='&'

# 与 clear.sh 保持一致的判定函数
eval "$($BB sed -n '/^is_container_dir() {/,/^}/p' "$MODDIR/clear.sh")"
eval "$($BB sed -n '/^is_whitelisted() {/,/^}/p' "$MODDIR/clear.sh")"
eval "$($BB sed -n '/^is_dangerous_path() {/,/^}/p' "$MODDIR/clear.sh")"
# 敏感文件类型判定也要引入，否则预览会把 .lck/.db 之类标成「将删」，
# 与实际清理行为不一致。
eval "$($BB sed -n '/^is_risky_file() {/,/^}/p' "$MODDIR/clear.sh")"
# 黑名单精确条目优先判定（2026-11-30）
# 白名单只写了父目录时，黑名单点名的路径要被放行；预览必须与实清同语义。
eval "$($BB sed -n '/^norm_path() {/,/^}/p' "$MODDIR/clear.sh")"
eval "$($BB sed -n '/^load_white_cache() {/,/^}/p' "$MODDIR/clear.sh")"
eval "$($BB sed -n '/^black_more_specific() {/,/^}/p' "$MODDIR/clear.sh")"

isnum() { case "$1" in ''|*[!0-9]*) return 1 ;; esac; return 0; }

# 进度输出（2026-11-30 增加）
# WebUI 解析 PROGRESS:<百分比>:<阶段名> 行画进度条；
# 同时写进度文件，供 WebUI 轮询（执行期间拿不到 stdout）。
PROGF=/data/local/tmp/.rc_progress
prog() {
  printf 'PROGRESS:%s:%s\n' "$1" "$2"
  printf '%s|%s\n' "$1" "$2" >"$PROGF" 2>/dev/null
}

# 白名单内存缓存（2026-11-30 性能修复）
# is_whitelisted 每次调用都重读整个白名单文件，
# 实测 21 条候选 × 62 行白名单 = 1302 次文件打开，耗时 1343 ms。
# 改为启动时一次性载入内存数组，后续纯内存比较。

# 内存版白名单判定，语义与 is_whitelisted 一致

# 极简展开：只做一层，不递归 du，比 clear.sh 快很多
expand_black() {
  local bl d x
  $BB grep -v '#' <"$Black_List" 2>/dev/null | while IFS= read -r bl; do
    [ -z "$bl" ] && continue
    case "$bl" in
    *"/${AMP}*")
      d="${bl%/${AMP}*}"
      for x in "$d"/* "$d"/.[!.]*; do
        [ -e "$x" ] && printf '%s\n' "$x"
      done
      ;;
    *)
      for x in $bl; do printf '%s\n' "$x"; done
      ;;
    esac
  done
}

MODE="${1:-200}"

isnum "$MODE" || MODE=200
[ "$MODE" -gt 2000 ] && MODE=2000

# 载入白名单内存缓存，后续判定不再读盘
load_white_cache
# 黑名单精确条目同样载入内存

prog 5 "读取黑名单规则"
echo "=== 清理预览（不删除任何文件）==="

# 先展开全部候选，便于按总数算百分比
ALL=$(expand_black 2>/dev/null | $BB sort -u)
n_total=$(printf '%s\n' "$ALL" | $BB grep -c . )
[ -z "$n_total" ] && n_total=0
prog 25 "候选 $n_total 条，开始判定"

n_i=0
n_del=0
n_skip=0
n_blk=0
printf '%s\n' "$ALL" | while IFS= read -r p; do
  [ -z "$p" ] && continue
  [ -e "$p" ] || continue
  n_i=$((n_i + 1))
  # 每 10 条报一次，25→95 区间细分
  if [ $((n_i % 10)) -eq 0 ] && [ "$n_total" -gt 0 ]; then
    prog $(( 25 + n_i * 70 / n_total )) "判定 $n_i / $n_total"
  fi
  if is_dangerous_path "$p"; then
    echo "[拦截] $p"
    continue
  fi
  if is_risky_file "$p"; then
    echo "[保护] $p"
    continue
  fi
  if is_whitelisted "$p"; then
    # 黑名单规则更具体时放行；同层级或更宽松时白名单优先
    if black_more_specific "$p"; then
      :
    else
      echo "[保护] $p"
      continue
    fi
  fi
  echo "[将删] $p"
done | $BB head -n "$MODE"
prog 100 "完成"
echo
echo "（预览上限 $MODE 条；实际清理以 clear.sh 为准）"
