#!/system/bin/sh
# ============================================================
# RegularlyClean · 预览 / 自检
#   预览：只读列出黑名单会命中哪些路径，不删除任何东西
#   自检：黑名单语法、白名单失效条目、危险路径、配置一致性
# 用法：
#   preview.sh [条数]      预览（默认 200）
#   preview.sh --check     自检
# ============================================================

MODDIR=${0%/*}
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

# 统计字符串里 /&* 出现次数（纯 shell，不起进程）
# 旧实现 printf | grep -o | wc -l 每条要起 2 个进程，
# 128 条规则 × 2 = 256 次，实测占 check 总耗时的大头。
count_amp() {
  local s="$1" pat="/${AMP}*" n=0
  while :; do
    case "$s" in
    *"$pat"*) n=$((n + 1)); s="${s#*"$pat"}" ;;
    *) break ;;
    esac
  done
  printf '%s' "$n"
}

do_check() {
  echo "=== 规则自检 ==="
  echo

  # 载入白名单内存缓存（check 里白名单遍历也要用）
  load_white_cache

  prog 3 "检查黑名单语法"
  echo "--- 黑名单语法 ---"
  n_bad=0
  n_all=0
  while IFS= read -r bl; do
    case "$bl" in ''|'#'*) continue ;; esac
    n_all=$((n_all + 1))
    case "$bl" in
    */)
      echo "  [!] 以 / 结尾，规则不生效（应写 /${AMP}*）：$bl"
      n_bad=$((n_bad + 1))
      continue
      ;;
    esac
    c=$(count_amp "$bl")
    if [ "$c" -gt 1 ]; then
      echo "  [!] /${AMP}* 出现 $c 次，只能出现在末尾：$bl"
      n_bad=$((n_bad + 1))
      continue
    fi
    if [ "$c" = "1" ]; then
      case "$bl" in
      *"/${AMP}*") ;;
      *)
        echo "  [!] /${AMP}* 只能出现在末尾：$bl"
        n_bad=$((n_bad + 1))
        ;;
      esac
    fi
  done <"$Black_List"
  echo "  共 $n_all 条规则，$n_bad 条有语法问题"
  echo

  prog 18 "检查危险路径"
  echo "--- 黑名单危险路径 ---"
  n_danger=0
  while IFS= read -r bl; do
    case "$bl" in ''|'#'*) continue ;; esac
    if is_dangerous_path "$bl"; then
      echo "  [危险] clear.sh 会拦截：$bl"
      n_danger=$((n_danger + 1))
    fi
  done <"$Black_List"
  [ "$n_danger" = "0" ] && echo "  无"
  echo

  prog 35 "检查白名单失效条目"
  echo "--- 白名单失效条目 ---"
  n_wno=0
  n_w=0
  while IFS= read -r w; do
    case "$w" in ''|'#'*) continue ;; esac
    n_w=$((n_w + 1))
    # 每 20 条报一次
    if [ $((n_w % 20)) -eq 0 ]; then
      prog $(( 35 + n_w * 25 / 80 )) "检查白名单 $n_w 条"
    fi
    # 去尾斜杠（纯 shell，不起 sed 进程）
    ww="$w"
    while :; do
      case "$ww" in
      */) ww="${ww%/}" ;;
      *) break ;;
      esac
    done
    case "$ww" in
    *'*'*|*'?'*) continue ;;
    esac
    if [ ! -e "$ww" ]; then
      echo "  [!] 路径不存在（规则空转）：$w"
      n_wno=$((n_wno + 1))
    fi
  done <"$White_List"
  echo "  共 $n_w 条白名单，$n_wno 条指向不存在的路径"
  echo

  prog 62 "检查配置与定时"
  echo "--- 配置与定时一致性 ---"
  if [ -f "$path/config.ini" ]; then
    . "$path/config.ini" 2>/dev/null
    exp_min="*/${minute:-60}"
    exp_time="${what_time:-*}"
    exp_day="*"
    [ -n "$what_day" ] && exp_day="*/$what_day"
    exp_rule="$exp_min $exp_time $exp_day * *"
    cur_rule=$(cat "$MODDIR/data/crond_data" 2>/dev/null)
    echo "  config 推导: $exp_rule"
    echo "  实际生效:   $cur_rule"
    if [ "$exp_rule" = "$cur_rule" ]; then
      echo "  一致"
    else
      echo "  [!] 不一致，配置改动未 apply"
    fi
  else
    echo "  [!] 缺少 config.ini"
  fi
  echo

  prog 78 "检查 crond 进程"
  echo "--- crond 进程 ---"
  pid=$($BB pgrep -f regularly.d 2>/dev/null | tr '\n' ' ')
  if [ -n "$pid" ]; then echo "  运行中: $pid"; else echo "  [!] 未运行"; fi
  echo

  prog 88 "统计白名单记数文件"
  echo "--- 白名单记数文件 ---"
  if [ -d "$MODDIR/data/whitelist" ]; then
    echo "  数量: $($BB ls "$MODDIR/data/whitelist" 2>/dev/null | $BB wc -l)"
    echo "  占用: $($BB du -sh "$MODDIR/data/whitelist" 2>/dev/null | $BB cut -f1)"
    echo "  超7天: $($BB find "$MODDIR/data/whitelist" -name '*.ini' -mtime +7 2>/dev/null | $BB wc -l)（下次清理自动删除）"
  fi
  echo

  prog 95 "检查自动规则"
  echo "--- 自动规则 ---"
  if [ -f "$path/auto_blacklist.txt" ]; then
    echo "  已生成: $($BB grep -vc '^#' "$path/auto_blacklist.txt" 2>/dev/null) 条"
    echo "  生成时间: $($BB sed -n 's/^# generated: //p' "$path/auto_blacklist.txt" 2>/dev/null | head -1)"
    echo "  开关: $(sed -n 's/^auto_rules=//p' "$path/config.ini" 2>/dev/null | head -1)"
  else
    echo "  未生成（WebUI 点「自动匹配规则」或执行 autogen.sh）"
  fi
  prog 100 "完成"
  exit 0
}

MODE="${1:-200}"
[ "$MODE" = "--check" ] && do_check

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
