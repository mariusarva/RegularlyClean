#!/system/bin/sh
# ============================================================
# RegularlyClean · 规则上传（导出到 GitHub Gist）
#
# 用法：
#   upload_rules.sh black | white | all
#
# 命名规则（默认）：
#   <GitHub用户名>-<机型代号>-<blacklist|whitelist>.txt
#   例：mariusarva-pudding-blacklist.txt
#
#   为什么这样命名：
#     GitHub 用户名  → 天然唯一，上传者自愿公开的身份，不涉及隐私
#     机型代号       → 说明适用性。不同机型预装应用差异大，规则集不能混用
#     blacklist/whitelist → 直接对应模块内的两个文件，下载后无需改名
#   不采用主机名 / 序列号 / IMEI —— 那些是设备指纹，不该出现在公开文件里。
#   不加时间戳 —— 同一用户多次上传会变成一堆文件，gist 本身有修订历史。
#
# 需要 config.ini 里的 upload_token（GitHub Personal Access Token，勾 gist 权限）。
# 没有 token 时降级为匿名 gist，文件名退化为 <机型代号>-<类型>.txt。
# ============================================================

MODDIR=${0%/*}
[ -d "$MODDIR/data" ] || MODDIR=/data/adb/modules/RegularlyClean
. "$MODDIR/utils.sh"

BB=/data/adb/ksu/bin/busybox
[ -x "$BB" ] || BB=busybox

Black_List="$path/blacklist.txt"
White_List="$path/whitelist.txt"

what="${1:-}"
case "$what" in
  black|white|all) ;;
  *) echo "用法: upload_rules.sh black|white|all" >&2; exit 2 ;;
esac

# ---------- 读取配置 ----------
upload_token=$(sed -n 's/^upload_token=//p' "$config" 2>/dev/null | head -1)
upload_public=$(sed -n 's/^upload_public=//p' "$config" 2>/dev/null | head -1)
upload_name=$(sed -n 's/^upload_name=//p' "$config" 2>/dev/null | head -1)
[ -z "$upload_public" ] && upload_public=y

# ---------- 命名 ----------
# 机型代号：优先 ro.product.device，退化到 model
device_code=$(getprop ro.product.device 2>/dev/null)
[ -z "$device_code" ] && device_code=$(getprop ro.product.model 2>/dev/null)
[ -z "$device_code" ] && device_code="unknown"
# 去掉可能存在的空格与斜杠，只保留安全字符
device_code=$(printf '%s' "$device_code" | tr -c 'A-Za-z0-9._-' '_')

# 用户标识：显式配置 > GitHub 用户名（需 token）> 匿名
owner="$upload_name"
if [ -z "$owner" ] && [ -n "$upload_token" ]; then
  owner=$(curl -fsSL --connect-timeout 15 --max-time 30 \
    -H "Authorization: Bearer $upload_token" \
    -H "Accept: application/vnd.github+json" \
    https://api.github.com/user 2>/dev/null \
    | sed -n 's/.*"login"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -1)
fi
[ -z "$owner" ] && owner="anonymous"
owner=$(printf '%s' "$owner" | tr -c 'A-Za-z0-9._-' '_')

echo "上传者标识: $owner"
echo "机型代号  : $device_code"
echo "可见性    : $( [ "$upload_public" = "y" ] && echo 公开 || echo 私有 )"
[ -z "$upload_token" ] && echo "（未配置 token，走匿名 gist）"

# ---------- JSON 转义 ----------
# 只用 sed：反斜杠 → \\，双引号 → \"，制表 → \t，回车 → \r
# 换行由调用方在拼接时转成 \n
json_escape() {
  $BB sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' -e 's/\t/\\t/g' -e 's/\r/\\r/g' "$1" \
    | $BB awk 'BEGIN{ORS="\\n"} {print}' | $BB sed 's/\\n$//'
}

# ---------- 主流程 ----------
TMPD="$MODDIR/data/.upload.tmp"
rm -rf "$TMPD" 2>/dev/null
mkdir -p "$TMPD" 2>/dev/null || { echo "无法创建临时目录"; exit 4; }

files_json=""
urls_out=""
cnt=0

for kind in $what; do
  case "$kind" in
    black) src="$Black_List"; suffix="blacklist" ;;
    white) src="$White_List"; suffix="whitelist" ;;
    *) continue ;;
  esac
  [ -f "$src" ] || { echo "$kind: 本地文件不存在，跳过"; continue; }

  fname="$owner-$device_code-$suffix.txt"
  echo "---- $kind ----"
  echo "文件名: $fname"

  content=$(json_escape "$src")
  if [ -z "$content" ]; then
    echo "$kind: 文件为空，跳过"
    continue
  fi

  if [ -n "$files_json" ]; then files_json="$files_json,"; fi
  files_json="$files_json\"$fname\":{\"content\":\"$content\"}"
  cnt=$((cnt + 1))
done

if [ "$cnt" -eq 0 ]; then
  rm -rf "$TMPD"
  echo "没有可上传的名单。"
  exit 5
fi

desc="RegularlyClean rules · $owner · $device_code · $(date '+%Y-%m-%d %H:%M')"
pub="true"
[ "$upload_public" != "y" ] && pub="false"

body="{\"description\":\"$desc\",\"public\":$pub,\"files\":{$files_json}}"

# 内容可能较长，用文件传给 curl，避免命令行长度限制
printf '%s' "$body" >"$TMPD/body.json"
echo "请求体: $(wc -c <"$TMPD/body.json" | tr -dc 0-9) 字节"

echo "---- 上传 ----"
if [ -n "$upload_token" ]; then
  resp=$(curl -sS --connect-timeout 20 --max-time 120 -X POST \
    -H "Authorization: Bearer $upload_token" \
    -H "Accept: application/vnd.github+json" \
    -H "Content-Type: application/json" \
    --data-binary "@$TMPD/body.json" \
    https://api.github.com/gists 2>&1)
else
  resp=$(curl -sS --connect-timeout 20 --max-time 120 -X POST \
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
echo "可直接填入 config.ini 的 raw 地址："
for kind in $what; do
  case "$kind" in
    black) suffix="blacklist" ;;
    white) suffix="whitelist" ;;
    *) continue ;;
  esac
  fname="$owner-$device_code-$suffix.txt"
  raw=$(printf '%s' "$resp" \
    | tr ',' '\n' \
    | grep -F "\"$fname\"" -A2 2>/dev/null \
    | sed -n 's/.*"raw_url"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -1)
  if [ -n "$raw" ]; then
    echo "  rules_url_$kind=$raw"
  else
    echo "  （$fname 的 raw 地址解析失败，请到 gist 页面复制）"
  fi
done

logd "[upload] 规则已上传 gist: $gist_url"
echo
echo "完成。"
exit 0