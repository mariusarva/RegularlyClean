#!/system/bin/sh
# ============================================================
# RegularlyClean · 按 APP 拉取规则
#
# 用法：
#   app_rules.sh list                              列出所有 APP 与规则条数
#   app_rules.sh show <pkg> [black|white]          预览某 APP 的规则
#   app_rules.sh pull <merge|replace> <black|white|all> <pkg> [pkg...]
#                                                  拉取指定 APP 的规则并导入
#
# 说明：
#   规则文件按 APP 拆开存放在仓库 rules/apps/ 下，
#   清单是 rules/apps/index.json。
#   勾选多个 APP 时逐个下载后拼在一起再写入，仍然走
#   「下载 → 校验 → 备份 → 写入」流程，失败不动本地。
# ============================================================

MODDIR=${0%/*}
[ -d "$MODDIR/data" ] || MODDIR=/data/adb/modules/RegularlyClean
. "$MODDIR/utils.sh"

BB=/data/adb/ksu/bin/busybox
[ -x "$BB" ] || BB=busybox

Black_List="$path/blacklist.txt"
White_List="$path/whitelist.txt"

eval "$($BB sed -n '/^is_dangerous_path() {/,/^}/p' "$MODDIR/clear.sh")"

apps_index=$(sed -n 's/^apps_index=//p' "$config" 2>/dev/null | head -1)
[ -z "$apps_index" ] && apps_index=https://raw.githubusercontent.com/mariusarva/RegularlyClean/main/rules/apps/index.json
apps_base=$(sed -n 's/^apps_base=//p' "$config" 2>/dev/null | head -1)
[ -z "$apps_base" ] && apps_base=https://raw.githubusercontent.com/mariusarva/RegularlyClean/main/rules/apps/
rules_min_lines=$(sed -n 's/^rules_min_lines=//p' "$config" 2>/dev/null | head -1)
case "$rules_min_lines" in ''|*[!0-9]*) rules_min_lines=1 ;; esac

what="${1:-}"
case "$what" in
  list|show|pull) ;;
  *) echo "用法: app_rules.sh list|show|pull ..." >&2; exit 2 ;;
esac

TMPD="$MODDIR/data/.apps.tmp"
rm -rf "$TMPD" 2>/dev/null
mkdir -p "$TMPD" 2>/dev/null || { echo "无法创建临时目录"; exit 4; }

fetch() {
  local url="$1" out="$2"
  rm -f "$out"
  if [ -x /system/bin/curl ]; then
    /system/bin/curl -fsSL --connect-timeout 15 --max-time 60 -o "$out" "$url" 2>/dev/null && [ -s "$out" ] && return 0
  fi
  $BB wget -q -T 20 -O "$out" "$url" 2>/dev/null && [ -s "$out" ] && return 0
  return 1
}

# 取 index.json 里某 pkg 的字段（压掉换行后按 "pkg": " 切块）
pkg_field() {
  local pkg="$1" key="$2" flat blk
  flat=$($BB tr -d '\n\r' <"$TMPD/index.json" 2>/dev/null)
  blk=$(printf '%s' "$flat" | $BB awk -v p="\"pkg\": \"$pkg\"" 'BEGIN{RS="{"} index($0,p){print; exit}')
  [ -z "$blk" ] && return 1
  printf '%s' "$blk" | sed -n "s/.*\"$key\": \"\([^\"]*\)\".*/\1/p" | head -1
}

load_index() {
  echo "=== 拉取 APP 清单 ===" >&2
  echo "地址: $apps_index" >&2
  if ! fetch "$apps_index" "$TMPD/index.json"; then
    echo "清单拉取失败（网络不可用或地址无法访问）" >&2
    return 1
  fi
  return 0
}

# 输出每个 APP 一行：pkg|名称|黑|白
parse_index() {
  $BB tr -d '\n\r' <"$TMPD/index.json" \
    | $BB awk '{
        n = split($0, a, /"pkg": "/)
        for (i = 2; i <= n; i++) print "\"pkg\": \"" a[i]
      }' \
    | while IFS= read -r blk; do
        pkg=$(printf '%s' "$blk" | sed -n 's/.*"pkg": "\([^"]*\)".*/\1/p' | head -1)
        nm=$(printf '%s' "$blk"  | sed -n 's/.*"name": "\([^"]*\)".*/\1/p' | head -1)
        bc=$(printf '%s' "$blk"  | sed -n 's/.*"black": \([0-9][0-9]*\).*/\1/p' | head -1)
        wc=$(printf '%s' "$blk"  | sed -n 's/.*"white": \([0-9][0-9]*\).*/\1/p' | head -1)
        [ -z "$pkg" ] && continue
        echo "$pkg|${nm:-$pkg}|${bc:-0}|${wc:-0}"
      done
}

# ---------- list ----------
if [ "$what" = "list" ]; then
  load_index || { rm -rf "$TMPD"; exit 5; }
  echo
  printf '%-34s %-16s %6s %6s\n' "包名" "名称" "黑" "白"
  printf '%s\n' "------------------------------------------------------------------"
  parse_index | sort -t'|' -k3,3 -rn | while IFS='|' read -r pkg nm bc wc; do
    printf '%-34s %-16s %6s %6s\n' "$pkg" "$nm" "$bc" "$wc"
  done
  printf '%s\n' "------------------------------------------------------------------"
  # 通用规则单独一行
  flat=$($BB tr -d '\n\r' <"$TMPD/index.json")
  cb=$(printf '%s' "$flat" | sed -n 's/.*"common": *{[^}]*"black": *\([0-9][0-9]*\).*/\1/p' | head -1)
  cw=$(printf '%s' "$flat" | sed -n 's/.*"common": *{[^}]*"white": *\([0-9][0-9]*\).*/\1/p' | head -1)
  printf '%-34s %-16s %6s %6s\n' "__common__" "通用（不限 APP）" "${cb:-?}" "${cw:-?}"
  echo
  echo "用法：app_rules.sh pull <merge|replace> <black|white|all> <包名> [包名...]"
  echo "例：  app_rules.sh pull merge black com.tencent.mm com.tencent.mobileqq"
  rm -rf "$TMPD" 2>/dev/null
  exit 0
fi

# ---------- show ----------
if [ "$what" = "show" ]; then
  pkg="${2:-}"
  only="${3:-}"
  [ -z "$pkg" ] && { echo "用法: app_rules.sh show <包名> [black|white]" >&2; rm -rf "$TMPD"; exit 2; }
  case "$only" in ''|black|white) ;; *) echo "第三个参数只能是 black 或 white" >&2; rm -rf "$TMPD"; exit 2 ;; esac
  load_index || { rm -rf "$TMPD"; exit 5; }
  echo
  for kind in black white; do
    case "$only" in black) [ "$kind" = "white" ] && continue ;; white) [ "$kind" = "black" ] && continue ;; esac
    f="$TMPD/$pkg.$kind.txt"
    case "$kind" in
      black) fn="$pkg.txt" ;;
      white) fn="$pkg.white.txt" ;;
    esac
    echo "---- $pkg · $kind ----"
    if ! fetch "$apps_base$fn" "$f"; then
      echo "（该 APP 没有 $kind 规则，或下载失败）"
      echo
      continue
    fi
    n=$(grep -v '^#' "$f" 2>/dev/null | grep -c .)
    echo "有效规则: $n 条"
    grep -v '^#' "$f" 2>/dev/null | grep . | sed 's/^/  /'
    echo
  done
  rm -rf "$TMPD" 2>/dev/null
  exit 0
fi

# ---------- pull ----------
mode="${2:-}"
kindsel="${3:-}"
shift 3 2>/dev/null
pkgs="$*"

case "$mode" in merge|replace) ;; *) echo "第二个参数必须是 merge 或 replace" >&2; rm -rf "$TMPD"; exit 2 ;; esac
case "$kindsel" in black|white|all) ;; *) echo "第三个参数必须是 black / white / all" >&2; rm -rf "$TMPD"; exit 2 ;; esac
[ -z "$pkgs" ] && { echo "至少指定一个包名" >&2; rm -rf "$TMPD"; exit 2; }

load_index || { rm -rf "$TMPD"; exit 5; }

# 拼接所有选中 APP 的规则
# all 模式：黑名单和白名单分别拼到两个文件，最后分两次写入
merged_b="$TMPD/merged.black.txt"
merged_w="$TMPD/merged.white.txt"
: >"$merged_b"
: >"$merged_w"

n_pkg=0
n_rule_b=0
n_rule_w=0

for pkg in $pkgs; do
  got=0
  case "$kindsel" in
    black|all)
      if fetch "$apps_base$pkg.txt" "$TMPD/one.txt"; then
        n=$(grep -v '^#' "$TMPD/one.txt" 2>/dev/null | grep -c .)
        if [ "$n" -gt 0 ]; then
          grep -v '^#' "$TMPD/one.txt" 2>/dev/null | grep . >>"$merged_b"
          n_rule_b=$((n_rule_b + n))
          echo "  + $pkg  黑 $n 条"
          got=1
        fi
      fi
      ;;
  esac
  case "$kindsel" in
    white|all)
      if fetch "$apps_base$pkg.white.txt" "$TMPD/one.txt"; then
        n=$(grep -v '^#' "$TMPD/one.txt" 2>/dev/null | grep -c .)
        if [ "$n" -gt 0 ]; then
          grep -v '^#' "$TMPD/one.txt" 2>/dev/null | grep . >>"$merged_w"
          n_rule_w=$((n_rule_w + n))
          echo "  + $pkg  白 $n 条"
          got=1
        fi
      fi
      ;;
  esac
  [ "$got" = "1" ] && n_pkg=$((n_pkg + 1))
done

n_rule=$((n_rule_b + n_rule_w))
if [ "$n_rule" -eq 0 ]; then
  rm -rf "$TMPD" 2>/dev/null
  echo "没有拉到任何规则，本地文件未改动。"
  exit 6
fi

echo "合计 $n_pkg 个 APP / $n_rule 条规则"

# 校验：危险路径一律拒绝
check_danger() {
  local f="$1" line
  while IFS= read -r line; do
    [ -z "$line" ] && continue
    if is_dangerous_path "$line"; then
      echo "$line"
      return 0
    fi
  done <"$f"
  return 1
}

# 备份一次即可（黑白两个文件一起打）
ts=$(date +%Y%m%d-%H%M%S)
BK="$path/backup"
mkdir -p "$BK" 2>/dev/null
_bk=""
[ -f "$Black_List" ] && _bk="$_bk blacklist.txt"
[ -f "$White_List" ] && _bk="$_bk whitelist.txt"
[ -n "$_bk" ] && $BB tar -czf "$BK/pre-apps-$ts.tar.gz" -C "$path" $_bk 2>/dev/null \
  && echo "已备份: pre-apps-$ts.tar.gz"

# 把一个片段写进目标文件
apply_one() {
  local src="$1" target="$2" label="$3" bad before after added line head_keep
  [ -s "$src" ] || return 0

  bad=$(check_danger "$src")
  if [ -n "$bad" ]; then
    echo "$label: 含危险路径，已拒绝：$bad"
    return 1
  fi

  before=$(grep -v '^#' "$target" 2>/dev/null | grep -c .)
  if [ "$mode" = "merge" ]; then
    added=0
    while IFS= read -r line; do
      [ -z "$line" ] && continue
      grep -qxF "$line" "$target" 2>/dev/null && continue
      printf '%s\n' "$line" >>"$target"
      added=$((added + 1))
    done <"$src"
    echo "$label: 合并完成（新增 $added 条，原有规则保留）"
  else
    head_keep="$TMPD/head.txt"
    grep '^#' "$target" 2>/dev/null >"$head_keep"
    cat "$head_keep" "$src" >"$TMPD/new.txt"
    cp -f "$TMPD/new.txt" "$target"
    echo "$label: 已整份替换（原有规则已丢弃，可从备份恢复）"
  fi

  # 白名单必须保留模块自保
  if [ "$target" = "$White_List" ]; then
    for p in \
      /data/media/0/Android/RegularlyClean/ \
      /storage/emulated/0/Android/RegularlyClean/ \
      /data/adb/modules/RegularlyClean/; do
      grep -qxF "$p" "$target" 2>/dev/null || printf '%s\n' "$p" >>"$target"
    done
  fi

  {
    printf '\n# ---- 按 APP 拉取记录 ----\n'
    printf '# APP: %s\n' "$pkgs"
    printf '# 时间: %s\n' "$(date '+%Y-%m-%d %H:%M')"
    printf '# 模式: %s\n' "$mode"
  } >>"$target"

  after=$(grep -v '^#' "$target" 2>/dev/null | grep -c .)
  echo "$label: 现有 $( [ -z "$before" ] && echo 0 || echo "$before" ) -> $after 条有效规则"
  return 0
}

apply_one "$merged_b" "$Black_List" "黑名单"
apply_one "$merged_w" "$White_List" "白名单"

logd "[apps] 按 APP 拉取完成（$n_pkg 个 APP，黑 $n_rule_b / 白 $n_rule_w 条，模式 $mode）"

rm -rf "$TMPD" 2>/dev/null
echo
echo "完成。"
exit 0
