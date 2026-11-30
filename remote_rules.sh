#!/system/bin/sh
# ============================================================
# RegularlyClean · 在线规则拉取
#   从 config.ini 配置的地址下载黑名单 / 白名单并应用
#
# 用法：
#   remote_rules.sh black | white | all
#
# 安全约束：
#   - 先下载到临时文件，校验通过才动本地文件（失败不破坏现状）
#   - 校验：非空、有效行数 >= rules_min_lines、不含 HTML 错误页、
#     黑名单每条过一遍危险路径检查（有危险整份拒绝）
#   - 覆盖前自动备份到 backup/pre-rules-时间戳.tar.gz
#   - 白名单无论 replace 还是 merge，最终都强制补上模块自保条目
# ============================================================

MODDIR=${0%/*}
[ -d "$MODDIR/data" ] || MODDIR=/data/adb/modules/RegularlyClean
. "$MODDIR/utils.sh"

BB=/data/adb/ksu/bin/busybox
[ -x "$BB" ] || BB=busybox

Black_List="$path/blacklist.txt"
White_List="$path/whitelist.txt"

# 危险路径判定与 clear.sh 保持一致
eval "$($BB sed -n '/^is_dangerous_path() {/,/^}/p' "$MODDIR/clear.sh")"

what="${1:-}"
case "$what" in
  black|white|all) ;;
  *) echo "用法: remote_rules.sh black|white|all" >&2; exit 2 ;;
esac

# ---------- 读取配置 ----------
rules_online=$(sed -n 's/^rules_online=//p' "$config" 2>/dev/null | head -1)
rules_url_black=$(sed -n 's/^rules_url_black=//p' "$config" 2>/dev/null | head -1)
rules_url_white=$(sed -n 's/^rules_url_white=//p' "$config" 2>/dev/null | head -1)
rules_mode=$(sed -n 's/^rules_mode=//p' "$config" 2>/dev/null | head -1)
rules_min_lines=$(sed -n 's/^rules_min_lines=//p' "$config" 2>/dev/null | head -1)
[ -z "$rules_mode" ] && rules_mode=replace
case "$rules_mode" in replace|merge) ;; *) rules_mode=replace ;; esac
case "$rules_min_lines" in ''|*[!0-9]*) rules_min_lines=5 ;; esac
[ -z "$rules_online" ] && rules_online=y

if [ "$rules_online" != "y" ]; then
  echo "在线规则已关闭（config.ini 里 rules_online=n）"
  exit 3
fi

# ---------- 下载 ----------
fetch() {
  local url="$1" out="$2"
  rm -f "$out"
  if [ -x /system/bin/curl ]; then
    /system/bin/curl -fsSL --connect-timeout 15 --max-time 90 -o "$out" "$url" 2>/dev/null && [ -s "$out" ] && return 0
  fi
  $BB wget -q -T 30 -O "$out" "$url" 2>/dev/null && [ -s "$out" ] && return 0
  return 1
}

# ---------- 校验 ----------
# 返回 0 通过；非 0 时把原因写进 $WHY
validate() {
  local f="$1" min="$2" is_black="$3" n
  WHY=""
  [ -f "$f" ] || { WHY="文件不存在"; return 1; }
  [ -s "$f" ] || { WHY="下载内容为空"; return 1; }
  if grep -qiE '<!doctype|<html|<head|<body' "$f" 2>/dev/null; then
    WHY="拿到的是网页而不是规则（地址可能失效）"
    return 1
  fi
  n=$(grep -v '^#' "$f" 2>/dev/null | grep -c .)
  if [ "$n" -lt "$min" ]; then
    WHY="有效规则只有 $n 条，低于下限 $min"
    return 1
  fi
  if [ "$is_black" = "black" ]; then
    while IFS= read -r line; do
      case "$line" in ''|'#'*) continue ;; esac
      if is_dangerous_path "$line"; then
        WHY="含危险路径被拒绝：$line"
        return 1
      fi
    done <"$f"
  fi
  return 0
}

# ---------- 合并 ----------
# merge：把新规则追加到现有文件，跳过已存在的整行与重复
merge_into() {
  local src="$1" dst="$2" added=0 line
  while IFS= read -r line; do
    case "$line" in ''|'#'*) continue ;; esac
    if grep -qxF "$line" "$dst" 2>/dev/null; then
      continue
    fi
    printf '%s\n' "$line" >>"$dst"
    added=$((added + 1))
  done <"$src"
  echo "$added"
}

# 白名单必须包含模块自保条目，否则数据区会被自己清掉
ensure_self_protect() {
  local lf="$White_List" p
  [ -f "$lf" ] || return 0
  for p in \
    /data/media/0/Android/RegularlyClean/ \
    /storage/emulated/0/Android/RegularlyClean/ \
    /data/adb/modules/RegularlyClean/; do
    grep -qxF "$p" "$lf" 2>/dev/null || printf '%s\n' "$p" >>"$lf"
  done
}

# ---------- 主流程 ----------
TMPD="$MODDIR/data/.rules.tmp"
rm -rf "$TMPD" 2>/dev/null
mkdir -p "$TMPD" 2>/dev/null || { echo "无法创建临时目录"; exit 4; }

ts=$(date +%Y%m%d-%H%M%S)
BK="$path/backup"
mkdir -p "$BK" 2>/dev/null

todo=""
case "$what" in
  black) todo="black" ;;
  white) todo="white" ;;
  all)   todo="black white" ;;
esac

ok_any=n
for kind in $todo; do
  case "$kind" in
    black) url="$rules_url_black"; f="$TMPD/blacklist.txt"; dst="$Black_List" ;;
    white) url="$rules_url_white"; f="$TMPD/whitelist.txt"; dst="$White_List" ;;
  esac

  echo "---- $kind ----"
  if [ -z "$url" ]; then
    echo "$kind: 未配置远程地址（config.ini 的 rules_url_$kind）"
    continue
  fi

  echo "地址: $url"
  if ! fetch "$url" "$f"; then
    echo "$kind: 下载失败（网络不可用或地址无法访问）"
    continue
  fi
  echo "已下载 $(wc -c <"$f" | tr -dc 0-9) 字节"

  if ! validate "$f" "$rules_min_lines" "$kind"; then
    echo "$kind: 校验未通过 —— $WHY"
    continue
  fi

  # 备份现有名单（首次运行可能没有文件，跳过）
  _bkfiles=""
  [ -f "$Black_List" ] && _bkfiles="$_bkfiles blacklist.txt"
  [ -f "$White_List" ] && _bkfiles="$_bkfiles whitelist.txt"
  if [ -n "$_bkfiles" ]; then
    $BB tar -czf "$BK/pre-rules-$ts.tar.gz" -C "$path" $_bkfiles 2>/dev/null \
      && echo "已备份: pre-rules-$ts.tar.gz"
  fi

  before=$(grep -v '^#' "$dst" 2>/dev/null | grep -c .)
  if [ "$rules_mode" = "merge" ]; then
    added=$(merge_into "$f" "$dst")
    echo "$kind: 合并完成（新增 $added 条）"
  else
    # replace：整份替换，把远程文件头的说明保留
    cp -f "$f" "$dst" || { echo "$kind: 写入失败"; continue; }
    echo "$kind: 已整份替换"
  fi

  [ "$kind" = "white" ] && ensure_self_protect

  # 记录来源，便于事后追溯
  {
    printf '\n# ---- 在线拉取记录 ----\n'
    printf '# 来源: %s\n' "$url"
    printf '# 时间: %s\n' "$(date '+%Y-%m-%d %H:%M')"
    printf '# 模式: %s\n' "$rules_mode"
  } >>"$dst"

  after=$(grep -v '^#' "$dst" 2>/dev/null | grep -c .)
  echo "$kind: 现有 $( [ "$before" = "" ] && echo 0 || echo "$before" ) -> $after 条有效规则"
  ok_any=y
done

rm -rf "$TMPD" 2>/dev/null

if [ "$ok_any" = "y" ]; then
  logd "[rules] 在线规则已更新（$what，模式 $rules_mode）"
  echo
  echo "完成。"
  exit 0
fi

echo
echo "没有更新任何名单（全部失败或被跳过）。"
exit 5