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

# 用法：
#   remote_rules.sh list                     列出仓库里可选的规则集
#   remote_rules.sh black|white|all [setid]  从默认地址或指定规则集下载
# setid 对应 rules/index.json 里的 id（如 mariusarva / default）
# merge / replace 可以出现在任意位置：
#   remote_rules.sh black default merge
#   remote_rules.sh black merge default
# 逐个扫一遍参数，非 black|white|all|list|show 且不是已知 id 的 merge|replace 单独拎出来。
mode_override=""
_pos=""
for _a in "$@"; do
  case "$_a" in
    merge|replace) mode_override="$_a" ;;
    *) _pos="$_pos $_a" ;;
  esac
done
set -- $_pos
what="${1:-}"
setid="${2:-}"
case "$what" in
  list|show|black|white|all) ;;
  *) echo "用法: remote_rules.sh list|show|black|white|all [规则集id] [black|white] [merge|replace]" >&2; exit 2 ;;
esac

# ---------- 读取配置 ----------
rules_online=$(sed -n 's/^rules_online=//p' "$config" 2>/dev/null | head -1)
rules_url_black=$(sed -n 's/^rules_url_black=//p' "$config" 2>/dev/null | head -1)
rules_url_white=$(sed -n 's/^rules_url_white=//p' "$config" 2>/dev/null | head -1)
rules_mode=$(sed -n 's/^rules_mode=//p' "$config" 2>/dev/null | head -1)
rules_min_lines=$(sed -n 's/^rules_min_lines=//p' "$config" 2>/dev/null | head -1)
case "$rules_mode" in replace|merge) ;; *) rules_mode="" ;; esac
# 命令行显式指定优先于 config.ini
[ -n "$mode_override" ] && rules_mode="$mode_override"
case "$rules_min_lines" in ''|*[!0-9]*) rules_min_lines=5 ;; esac
[ -z "$rules_online" ] && rules_online=y

if [ "$rules_online" != "y" ]; then
  echo "在线规则已关闭（config.ini 里 rules_online=n）"
  exit 3
fi

rules_index=$(sed -n 's/^rules_index=//p' "$config" 2>/dev/null | head -1)
[ -z "$rules_index" ] && rules_index=https://raw.githubusercontent.com/mariusarva/RegularlyClean/main/rules/index.json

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

# ---------- 规则集索引 ----------
# index.json 结构：
#   { "rules": [ { "id":"mariusarva", "name":"...", "device":"pudding",
#                  "blacklist":"https://...", "whitelist":"https://..." }, ... ] }
# 这里不依赖 jq：按对象切分后用 sed 取字段，够用且零依赖。
# 取某个 id 的某个字段
index_field() {
  local id="$1" key="$2" f="$3" flat blk
  # 压掉换行后按 '{' 切块，用字面量 "id": "<id>" 定位对象。
  # 不按 '}' 切：对象内多行会让同一对象被切成几段，字段取不到。
  flat=$($BB tr -d '\n\r' <"$f" 2>/dev/null)
  blk=$(printf '%s' "$flat" | tr '{' '\n' | grep -F "\"id\": \"$id\"" | head -1)
  [ -z "$blk" ] && return 1
  printf '%s' "$blk" | sed -n "s/.*\"$key\": \"\([^\"]*\)\".*/\1/p" | head -1
}

# 取数值字段（不带引号），如 black_count
index_num() {
  local id="$1" key="$2" f="$3" flat blk
  flat=$($BB tr -d '\n\r' <"$f" 2>/dev/null)
  blk=$(printf '%s' "$flat" | tr '{' '\n' | grep -F "\"id\": \"$id\"" | head -1)
  [ -z "$blk" ] && return 1
  printf '%s' "$blk" | sed -n "s/.*\"$key\": \([0-9][0-9]*\).*/\1/p" | head -1
}

# 统计一个名单文件里的有效规则条数（去掉注释与空行）
count_rules() {
  local f="$1" n
  [ -f "$f" ] || { echo 0; return; }
  n=$(grep -v '^#' "$f" 2>/dev/null | grep -c .)
  echo "${n:-0}"
}

# 列出所有规则集：id / 名称 / 机型 / 黑名单条数 / 白名单条数
# 条数优先用索引里的 black_count / white_count（避免为列表去下载全部规则）；
# 索引没写就显示 "?"，用 show 子命令可实测。
list_sets() {
  local f="$TMPD/index.json" flat blk id nm dv bc wc
  echo "=== 拉取规则集索引 ==="
  echo "地址: $rules_index"
  if ! fetch "$rules_index" "$f"; then
    echo "索引拉取失败（网络不可用或地址无法访问）"
    return 1
  fi
  echo
  printf '%-14s %-28s %-9s %8s %8s\n' "ID" "名称" "机型" "黑名单" "白名单"
  printf '%s\n' "--------------------------------------------------------------------------"
  flat=$($BB tr -d '\n\r' <"$f" 2>/dev/null)
  # 按 "id": " 切分对象。
  # 不用 sed 生成换行：busybox sed 的替换里 \n 不产生真正的换行，只有一块能出来。
  # 也不用 tr '{' '\n'：第一个对象会和 "rules": [ 粘在一起，后续对象和 }, 粘连，会漏条目。
  $BB awk '{ n = split($0, a, /"id": "/); for (i = 2; i <= n; i++) print "\"id\": \"" a[i] }' <<EOF_JSON | while IFS= read -r blk; do
$flat
EOF_JSON
    case "$blk" in *'"id": "'*) ;; *) continue ;; esac
    id=$(printf '%s' "$blk" | sed -n 's/.*"id": "\([^"]*\)".*/\1/p' | head -1)
    nm=$(printf '%s' "$blk" | sed -n 's/.*"name": "\([^"]*\)".*/\1/p' | head -1)
    dv=$(printf '%s' "$blk" | sed -n 's/.*"device": "\([^"]*\)".*/\1/p' | head -1)
    bc=$(printf '%s' "$blk" | sed -n 's/.*"black_count": \([0-9][0-9]*\).*/\1/p' | head -1)
    wc=$(printf '%s' "$blk" | sed -n 's/.*"white_count": \([0-9][0-9]*\).*/\1/p' | head -1)
    [ -z "$id" ] && continue
    printf '%-14s %-28s %-9s %8s %8s\n' "$id" "$nm" "${dv:-?}" "${bc:-?}" "${wc:-?}"
  done
  printf '%s\n' "--------------------------------------------------------------------------"
  echo
  echo "查看某个规则集的规则明细：remote_rules.sh show <id> [black|white]"
  echo "下载某个规则集：            remote_rules.sh black|white|all <id>"
  echo "不指定 id 时用 config.ini 里的 rules_url_black / rules_url_white。"
  return 0
}

# 预览某个规则集的实际内容
#   show <id>          同时看黑名单与白名单
#   show <id> black    只看黑名单
#   show <id> white    只看白名单
show_set() {
  local id="$1" only="$2" f="$TMPD/index.json" b w n
  echo "=== 拉取规则集索引 ==="
  if ! fetch "$rules_index" "$f"; then
    echo "索引拉取失败"
    return 1
  fi
  b=$(index_field "$id" blacklist "$f")
  w=$(index_field "$id" whitelist "$f")
  if [ -z "$b" ] && [ -z "$w" ]; then
    echo "索引里没有 id 为 $id 的规则集"
    return 8
  fi
  echo "规则集: $id（$(index_field "$id" name "$f")）"
  echo

  for kind in black white; do
    case "$only" in
      black) [ "$kind" = "white" ] && continue ;;
      white) [ "$kind" = "black" ] && continue ;;
    esac
    case "$kind" in
      black) url="$b"; label="黑名单" ;;
      white) url="$w"; label="白名单" ;;
    esac
    [ -z "$url" ] && continue

    echo "---- $label ----"
    echo "地址: $url"
    if ! fetch "$url" "$TMPD/preview-$kind.txt"; then
      echo "下载失败"
      echo
      continue
    fi
    n=$(count_rules "$TMPD/preview-$kind.txt")
    echo "有效规则: $n 条（文件 $(wc -c <"$TMPD/preview-$kind.txt" | tr -dc 0-9) 字节）"
    echo
    # 按前缀归类，便于扫一眼就知道清了哪些范围。
    # 只用 case 做前缀判定（纯 shell），不靠 sed 正则改路径——
    # 之前那版把 app:/data/data/ 之类拼成了 app: 空壳，统计没法看。
    echo "分类统计："
    while IFS= read -r line; do
      case "$line" in ''|'#'*) continue ;; esac
      case "$line" in
        /data/data/*/cache/*|/data/data/*/code_cache/*) k="应用内部 cache/code_cache" ;;
        /data/user/0/*/cache/*|/data/user/0/*/code_cache/*) k="应用内部 cache/code_cache（user/0）" ;;
        /data/user_de/0/*/cache/*|/data/user_de/0/*/code_cache/*) k="应用 DE 存储 cache" ;;
        /data/data/*/app_webview/*) k="WebView 缓存" ;;
        /data/data/*/app_*|/data/data/*/crashsdk/*|/data/data/*/exception/*) k="崩溃/日志/纹理目录" ;;
        /data/data/*) k="应用内部其他目录" ;;
        /data/media/0/Android/data/*/cache/*|/storage/emulated/0/Android/data/*/cache/*) k="外部存储应用 cache" ;;
        /data/media/0/Android/*|/storage/emulated/0/Android/*) k="外部存储 Android 目录" ;;
        /data/media/0/*|/storage/emulated/0/*|/sdcard/*) k="内部存储根目录项" ;;
        /data/cache/*) k="系统 cache" ;;
        /data/log/*|/data/system/dropbox/*) k="系统日志/dropbox" ;;
        /data/*) k="系统其他目录" ;;
        *) k="其他" ;;
      esac
      printf '%s\n' "$k"
    done <"$TMPD/preview-$kind.txt" | sort | uniq -c | sort -rn
    echo
    echo "全部规则："
    grep -v '^#' "$TMPD/preview-$kind.txt" 2>/dev/null | grep . | sed 's/^/  /'
    echo
  done
  return 0
}

if [ "$what" = "list" ]; then
  TMPD="$MODDIR/data/.rules.tmp"
  rm -rf "$TMPD" 2>/dev/null
  mkdir -p "$TMPD" 2>/dev/null || { echo "无法创建临时目录"; exit 4; }
  list_sets
  _rc=$?
  rm -rf "$TMPD" 2>/dev/null
  exit $_rc
fi

if [ "$what" = "show" ]; then
  if [ -z "$setid" ]; then
    echo "用法: remote_rules.sh show <规则集id> [black|white]"
    echo "先用 remote_rules.sh list 查看可选 id"
    exit 2
  fi
  only="${3:-}"
  case "$only" in ''|black|white) ;; *) echo "第三个参数只能是 black 或 white" >&2; exit 2 ;; esac
  TMPD="$MODDIR/data/.rules.tmp"
  rm -rf "$TMPD" 2>/dev/null
  mkdir -p "$TMPD" 2>/dev/null || { echo "无法创建临时目录"; exit 4; }
  show_set "$setid" "$only"
  _rc=$?
  rm -rf "$TMPD" 2>/dev/null
  exit $_rc
fi

# 指定了规则集 id：从索引里取该 set 的两个地址
if [ -n "$setid" ]; then
  TMPD="$MODDIR/data/.rules.tmp"
  rm -rf "$TMPD" 2>/dev/null
  mkdir -p "$TMPD" 2>/dev/null || { echo "无法创建临时目录"; exit 4; }
  idxf="$TMPD/index.json"
  echo "=== 拉取规则集索引 ==="
  echo "地址: $rules_index"
  if ! fetch "$rules_index" "$idxf"; then
    rm -rf "$TMPD"
    echo "索引拉取失败，无法定位规则集 $setid"
    exit 7
  fi
  b=$(index_field "$setid" blacklist "$idxf")
  w=$(index_field "$setid" whitelist "$idxf")
  nm=$(index_field "$setid" name "$idxf")
  rm -rf "$TMPD" 2>/dev/null
  if [ -z "$b" ] && [ -z "$w" ]; then
    echo "索引里没有 id 为 $setid 的规则集"
    exit 8
  fi
  echo "已选定: $setid${nm:+（$nm）}"
  [ -n "$b" ] && rules_url_black="$b"
  [ -n "$w" ] && rules_url_white="$w"
fi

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

# 只有真正要写文件时才要求模式。
# 2026-11-30：这段校验原来放在参数解析后、list/show 分支之前，
# 导致连只读的「获取列表」「预览」都被拦下，报「未指定导入方式」。
# 空模式也不能静默回落 replace —— 那等于"没选也照样覆盖"。
if [ -z "$rules_mode" ]; then
  echo "未指定导入方式。" >&2
  echo "请显式给出 merge（合并）或 replace（覆盖）：" >&2
  echo "  remote_rules.sh $what${setid:+ $setid} merge" >&2
  echo "  remote_rules.sh $what${setid:+ $setid} replace" >&2
  echo "也可在 config.ini 设 rules_mode=merge|replace 作为默认值。" >&2
  exit 9
fi

# 明确告知本次导入方式，避免用户不知道会不会覆盖自己的规则
echo "===== 导入方式 ====="
if [ "$rules_mode" = "merge" ]; then
  echo "  合并：远程规则追加到本地，已存在的行跳过，本地原有规则保留"
else
  echo "  覆盖：用远程规则整份替换本地文件（原有规则会丢失，但已自动备份）"
fi
echo "  如需临时切换：remote_rules.sh $what${setid:+ $setid} merge|replace"
echo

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
    echo "$kind: 合并完成（新增 $added 条，本地原有规则全部保留）"
  else
    # replace：整份替换，把远程文件头的说明保留
    cp -f "$f" "$dst" || { echo "$kind: 写入失败"; continue; }
    echo "$kind: 已整份替换（本地原有规则已丢弃，可从上面那份备份恢复）"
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