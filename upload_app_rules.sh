#!/system/bin/sh
# ============================================================
# RegularlyClean · 自定义规则上传（按 APP 分组导出到 Gist）
#
# 用法：
#   upload_app_rules.sh scan                        扫描本机已装 APP，列出可导出的
#   upload_app_rules.sh export <包名> [包名...]      把指定 APP 的相关规则导出并上传
#   upload_app_rules.sh export-all                  按 APP 逐个分组，全部导出上传
#   upload_app_rules.sh custom <名称> <文件>         把任意规则文件作为自定义分组上传
#
# 命名规则：
#   <GitHub用户名>-<机型代号>-<包名>.txt        例：mariusarva-pudding-com.tencent.mm.txt
#   <GitHub用户名>-<机型代号>-custom-<名称>.txt  例：mariusarva-pudding-custom-游戏缓存.txt
#
#   为什么要带包名：不同人装的 APP 不同，按包名分组才能互相挑选。
#   为什么保留机型代号：同名 APP 在不同 ROM 上的缓存目录可能不同。
#   不加时间戳：同一分组重复上传由 Gist 保留修订历史。
#
# 需要 config.ini 的 upload_token（勾 gist 权限）。无 token 时走匿名。
# ============================================================

MODDIR=${0%/*}
[ -d "$MODDIR/data" ] || MODDIR=/data/adb/modules/RegularlyClean
. "$MODDIR/utils.sh"

BB=/data/adb/ksu/bin/busybox
[ -x "$BB" ] || BB=busybox

Black_List="$path/blacklist.txt"
White_List="$path/whitelist.txt"

upload_token=$(sed -n 's/^upload_token=//p' "$config" 2>/dev/null | head -1)
upload_public=$(sed -n 's/^upload_public=//p' "$config" 2>/dev/null | head -1)
upload_name=$(sed -n 's/^upload_name=//p' "$config" 2>/dev/null | head -1)
[ -z "$upload_public" ] && upload_public=y

device_code=$(getprop ro.product.device 2>/dev/null)
[ -z "$device_code" ] && device_code=$(getprop ro.product.model 2>/dev/null)
[ -z "$device_code" ] && device_code="unknown"
device_code=$(printf '%s' "$device_code" | tr -c 'A-Za-z0-9._-' '_')

owner="$upload_name"
if [ -z "$owner" ] && [ -n "$upload_token" ]; then
  owner=$(/system/bin/curl -fsSL --connect-timeout 15 --max-time 30 \
    -H "Authorization: Bearer $upload_token" \
    -H "Accept: application/vnd.github+json" \
    https://api.github.com/user 2>/dev/null \
    | sed -n 's/.*"login"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -1)
fi
[ -z "$owner" ] && owner="anonymous"
owner=$(printf '%s' "$owner" | tr -c 'A-Za-z0-9._-' '_')

action="${1:-}"
case "$action" in
  scan|export|export-all|all|custom) ;;
  *) echo "用法: upload_app_rules.sh scan|export|export-all|all|custom ..." >&2; exit 2 ;;
esac

TMPD="$MODDIR/data/.upapps.tmp"
rm -rf "$TMPD" 2>/dev/null
mkdir -p "$TMPD" 2>/dev/null || { echo "无法创建临时目录"; exit 4; }

# ---------- 从名单里抽出属于某包名的规则 ----------
extract_pkg() {
  local pkg="$1" src="$2" out="$3"
  : >"$out"
  [ -f "$src" ] || return 0
  while IFS= read -r line; do
    case "$line" in ''|'#'*) continue ;; esac
    case "$line" in
      /data/data/"$pkg"/*|/data/user/0/"$pkg"/*|/data/user_de/0/"$pkg"/*|\
      /data/media/0/Android/data/"$pkg"/*|/storage/emulated/0/Android/data/"$pkg"/*)
        printf '%s\n' "$line" >>"$out"
        ;;
    esac
  done <"$src"
}

# ---------- scan ----------
if [ "$action" = "scan" ]; then
  echo "=== 本机已装应用（含可导出规则）==="
  printf '%-42s %-22s %5s %5s\n' "包名" "应用名" "黑" "白"
  printf '%s\n' "----------------------------------------------------------------------------"
  pm list packages -3 2>/dev/null | sed 's/^package://' | sort | while IFS= read -r pkg; do
    b="$TMPD/b.txt"; w="$TMPD/w.txt"
    extract_pkg "$pkg" "$Black_List" "$b"
    extract_pkg "$pkg" "$White_List" "$w"
    nb=$(grep -c . "$b" 2>/dev/null || echo 0)
    nw=$(grep -c . "$w" 2>/dev/null || echo 0)
    [ "$nb" = "0" ] && [ "$nw" = "0" ] && continue
    label=$(dumpsys package "$pkg" 2>/dev/null | sed -n 's/.*applicationInfo.*label=\([^ ]*\).*/\1/p' | head -1)
    [ -z "$label" ] && label=$(pm dump "$pkg" 2>/dev/null | sed -n 's/.*labelRes=.*//p' | head -1)
    [ -z "$label" ] && label="-"
    printf '%-42s %-22s %5s %5s\n' "$pkg" "$label" "$nb" "$nw"
  done
  printf '%s\n' "----------------------------------------------------------------------------"
  echo
  echo "导出指定 APP：upload_app_rules.sh export <包名> [包名...]"
  echo "按 APP 全导出：upload_app_rules.sh export-all"
  echo "整份上传：    upload_app_rules.sh all"
  echo "自定义分组：  upload_app_rules.sh custom <名称> <规则文件路径>"
  rm -rf "$TMPD" 2>/dev/null
  exit 0
fi

# ---------- 组装 Gist 请求 ----------
files_json=""
cnt=0
add_file() {
  local fname="$1" src="$2"
  [ -s "$src" ] || return 1
  local content
  content=$($BB sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' -e 's/\t/\\t/g' "$src" \
    | $BB awk 'BEGIN{ORS="\\n"} {print}' | $BB sed 's/\\n$//')
  [ -z "$content" ] && return 1
  [ -n "$files_json" ] && files_json="$files_json,"
  files_json="$files_json\"$fname\":{\"content\":\"$content\"}"
  cnt=$((cnt + 1))
  echo "  + $fname ($(wc -c <"$src" | tr -dc 0-9) B)"
  return 0
}

desc=""
case "$action" in
  export)
    shift
    [ $# -eq 0 ] && { echo "至少指定一个包名" >&2; rm -rf "$TMPD"; exit 2; }
    desc="RegularlyClean app rules · $owner · $device_code · $*"
    echo "导出包名: $*"
    for pkg in "$@"; do
      b="$TMPD/b.txt"; w="$TMPD/w.txt"
      extract_pkg "$pkg" "$Black_List" "$b"
      extract_pkg "$pkg" "$White_List" "$w"
      # 黑白合成一个文件，按 APP 命名
      {
        echo "# ============================================================"
        echo "# RegularlyClean · $pkg"
        echo "# 来源: $owner · 机型 $device_code"
        echo "# 导出: $(date '+%Y-%m-%d %H:%M')"
        echo "# ============================================================"
        grep -v '^#' "$b" 2>/dev/null | grep . 
      } >"$TMPD/$pkg.txt"
      add_file "$owner-$device_code-$pkg.txt" "$TMPD/$pkg.txt" || echo "  - $pkg 无黑名单规则"
      if [ -s "$w" ]; then
        {
          echo "# ============================================================"
          echo "# RegularlyClean · $pkg · 白名单"
          echo "# 来源: $owner · 机型 $device_code"
          echo "# ============================================================"
          grep -v '^#' "$w" 2>/dev/null | grep .
        } >"$TMPD/$pkg.white.txt"
        add_file "$owner-$device_code-$pkg.white.txt" "$TMPD/$pkg.white.txt"
      fi
    done
    ;;
  export-all)
    desc="RegularlyClean app rules (all) · $owner · $device_code"
    echo "扫描本机已装应用并按 APP 分组导出…"
    pm list packages -3 2>/dev/null | sed 's/^package://' | sort | while IFS= read -r pkg; do
      b="$TMPD/b.txt"; w="$TMPD/w.txt"
      extract_pkg "$pkg" "$Black_List" "$b"
      extract_pkg "$pkg" "$White_List" "$w"
      [ -s "$b" ] || continue
      {
        echo "# ============================================================"
        echo "# RegularlyClean · $pkg"
        echo "# 来源: $owner · 机型 $device_code"
        echo "# ============================================================"
        grep -v '^#' "$b" 2>/dev/null | grep .
      } >"$TMPD/$pkg.txt"
      echo "$pkg"
    done >"$TMPD/selected.txt"
    while IFS= read -r pkg; do
      add_file "$owner-$device_code-$pkg.txt" "$TMPD/$pkg.txt" || true
    done <"$TMPD/selected.txt"
    ;;
  all)
    # 一键上传自己的整份黑白名单，不按 APP 拆。
    # 适合「我就是想把自己这套分享出去」的场景；
    # 想按 APP 分开给别人挑，用 export-all。
    desc="RegularlyClean full rules · $owner · $device_code"
    echo "导出整份黑白名单…"
    add_file "$owner-$device_code-blacklist.txt" "$Black_List" || echo "  黑名单为空，跳过"
    add_file "$owner-$device_code-whitelist.txt" "$White_List" || echo "  白名单为空，跳过"
    ;;
  custom)
    name="${2:-}"
    src="${3:-}"
    [ -z "$name" ] && { echo "用法: upload_app_rules.sh custom <名称> <规则文件路径>" >&2; rm -rf "$TMPD"; exit 2; }
    [ -f "$src" ] || { echo "规则文件不存在: $src" >&2; rm -rf "$TMPD"; exit 3; }
    name=$(printf '%s' "$name" | tr -c 'A-Za-z0-9._-' '_')
    desc="RegularlyClean custom rules · $owner · $device_code · $name"
    echo "自定义分组: $name"
    cp -f "$src" "$TMPD/custom.txt"
    add_file "$owner-$device_code-custom-$name.txt" "$TMPD/custom.txt" || { echo "文件为空" >&2; rm -rf "$TMPD"; exit 3; }
    ;;
esac

if [ "$cnt" -eq 0 ]; then
  rm -rf "$TMPD" 2>/dev/null
  echo "没有可上传的规则。"
  exit 5
fi

pub="true"
[ "$upload_public" != "y" ] && pub="false"
body="{\"description\":\"$desc\",\"public\":$pub,\"files\":{$files_json}}"
printf '%s' "$body" >"$TMPD/body.json"
echo "请求体: $(wc -c <"$TMPD/body.json" | tr -dc 0-9) 字节"

echo "---- 上传 ----"
if [ -n "$upload_token" ]; then
  resp=$(/system/bin/curl -sS --connect-timeout 20 --max-time 120 -X POST \
    -H "Authorization: Bearer $upload_token" \
    -H "Accept: application/vnd.github+json" \
    -H "Content-Type: application/json" \
    --data-binary "@$TMPD/body.json" \
    https://api.github.com/gists 2>&1)
else
  resp=$(/system/bin/curl -sS --connect-timeout 20 --max-time 120 -X POST \
    -H "Accept: application/vnd.github+json" \
    -H "Content-Type: application/json" \
    --data-binary "@$TMPD/body.json" \
    https://api.github.com/gists 2>&1)
fi

rm -rf "$TMPD" 2>/dev/null

case "$resp" in
  *'"html_url"'*) ;;
  *)
    echo "上传失败。服务端返回："
    printf '%s\n' "$resp" | head -20
    exit 6
    ;;
esac

gist_url=$(printf '%s' "$resp" | sed -n 's/.*"html_url"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -1)
echo "Gist 地址: $gist_url"
echo
echo "把上面的地址发给别人，或填进 config.ini 的 apps_base 供自己的规则集使用。"
logd "[upload] 按 APP 规则已上传: $gist_url"
echo
echo "完成。"
exit 0