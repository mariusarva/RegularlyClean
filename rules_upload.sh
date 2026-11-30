#!/system/bin/sh
# ============================================================
# RegularlyClean · 规则上传（统一入口）
#
# 设计原则：按「方向」分脚本。本脚本只管上传，下载见 rules_fetch.sh。
#
# 用法：
#   rules_upload.sh scan                              扫描本机可导出的分组
#   rules_upload.sh push --all                        整份上传（黑白两个文件）
#   rules_upload.sh push --by=app                     按 APP 拆开全部上传
#   rules_upload.sh push --by=app --only=PKG[,PKG]    只上传指定 APP
#   rules_upload.sh push --custom=名称 --file=路径     把任意规则文件作为自定义分组上传
#
# 命名规则：
#   <用户名>-<机型>-<包名>.txt               按 APP 分组
#   <用户名>-<机型>-custom-<名称>.txt         自定义分组
#   <用户名>-<机型>-blacklist.txt / -whitelist.txt   整份上传
#
#   为什么这样命名：
#     GitHub 用户名 → 天然唯一，上传者自愿公开的身份，不含设备指纹
#     机型代号     → 同名 APP 在不同 ROM 上缓存目录可能不同，需区分
#     包名         → 别人按 APP 挑选时直接对应，下载后无需改名
#   不使用主机名 / 序列号 / IMEI；不加时间戳（Gist 自带修订历史）。
#
# 需要 config.ini 的 upload_token（GitHub Token，勾 gist 权限）。
# 无 token 时走匿名 Gist（有速率限制，文件名用户名退化为 anonymous）。
# ============================================================

MODDIR=${0%/*}
[ -d "$MODDIR/data" ] || MODDIR=/data/adb/modules/RegularlyClean
. "$MODDIR/utils.sh"

BB=/data/adb/ksu/bin/busybox
[ -x "$BB" ] || BB=busybox

Black_List="$path/blacklist.txt"
White_List="$path/whitelist.txt"

# 文件名安全字符集（字母 数字 点 下划线 横线），用变量拼出来避免转义问题
SAFE_SET=$(printf '\101-\132\141-\172\060-\071._-')

upload_token=$(sed -n 's/^upload_token=//p' "$config" 2>/dev/null | head -1)
upload_public=$(sed -n 's/^upload_public=//p' "$config" 2>/dev/null | head -1)
upload_name=$(sed -n 's/^upload_name=//p' "$config" 2>/dev/null | head -1)
[ -z "$upload_public" ] && upload_public=y

device_code=$(getprop ro.product.device 2>/dev/null)
[ -z "$device_code" ] && device_code=$(getprop ro.product.model 2>/dev/null)
[ -z "$device_code" ] && device_code="unknown"
device_code=$(printf '%s' "$device_code" | tr -c "$SAFE_SET" '_')

owner="$upload_name"
if [ -z "$owner" ] && [ -n "$upload_token" ]; then
  owner=$(/system/bin/curl -fsSL --connect-timeout 12 --max-time 25 \
    -H "Authorization: Bearer $upload_token" \
    -H "Accept: application/vnd.github+json" \
    https://api.github.com/user 2>/dev/null \
    | sed -n 's/.*"login"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -1)
fi
[ -z "$owner" ] && owner="anonymous"
owner=$(printf '%s' "$owner" | tr -c "$SAFE_SET" '_')

# ---------- 参数 ----------
cmd="${1:-}"
[ $# -gt 0 ] && shift

by=""; only=""; custom=""; file=""; doall=n
while [ $# -gt 0 ]; do
  case "$1" in
    --all)        doall=y ;;
    --by=*)       by="${1#--by=}" ;;
    --only=*)     only="${1#--only=}" ;;
    --custom=*)   custom="${1#--custom=}" ;;
    --file=*)     file="${1#--file=}" ;;
    *)            echo "未知参数: $1" >&2; exit 2 ;;
  esac
  shift
done

case "$cmd" in
  scan|push) ;;
  *) echo "用法: rules_upload.sh scan|push ..." >&2; exit 2 ;;
esac

TMPD="$MODDIR/data/.upload.tmp"
rm -rf "$TMPD" 2>/dev/null
mkdir -p "$TMPD" 2>/dev/null || { echo "无法创建临时目录"; exit 4; }
trap 'rm -rf "$TMPD" 2>/dev/null' EXIT INT TERM HUP

# 抽出属于某包名的规则
extract_pkg() {
  local pkg="$1" src="$2" out="$3"
  : >"$out"
  [ -f "$src" ] || return 0
  while IFS= read -r line; do
    case "$line" in ''|'#'*) continue ;; esac
    case "$line" in
      /data/data/"$pkg"/*|/data/user/0/"$pkg"/*|/data/user_de/0/"$pkg"/*|\
      /data/media/0/Android/data/"$pkg"/*|/storage/emulated/0/Android/data/"$pkg"/*)
        printf '%s\n' "$line" >>"$out" ;;
    esac
  done <"$src"
}

# ---------- scan ----------
if [ "$cmd" = "scan" ]; then
  echo "上传者标识: $owner"
  echo "机型代号  : $device_code"
  echo "可见性    : $( [ "$upload_public" = y ] && echo 公开 || echo 私有 )"
  [ -z "$upload_token" ] && echo "（未配置 upload_token，走匿名 Gist）"
  echo
  echo "=== 本机已装应用（含可导出规则）==="
  printf '%-40s %5s %5s\n' "包名" "黑" "白"
  printf '%s\n' "--------------------------------------------------"
  # 原来对 502 个包各读两遍名单（1004 次文件打开）+ 每包 2 次 grep，
  # 实测 13 秒。改成：名单各扫一遍统计出「包名 -> 条数」，
  # 再和已装列表做一次 join，全程两次文件读取。
  # 路径形如 /data/data/<pkg>/...，按 / 切分后：
  #   $1="" $2="data" $3="data" $4=<pkg>
  # 通配规则（$4 为 *）无法归属具体 APP，排除。
  awk -F'/' '
    /^#/ || NF < 5 { next }
    $2 == "data" && $3 == "data" && $4 != "*" { print $4 }
    $2 == "data" && $3 == "user" && $4 == "0" && $5 != "*" { print $5 }
    $2 == "data" && $3 == "user_de" && $4 == "0" && $5 != "*" { print $5 }
    $2 == "data" && $3 == "media" && $4 == "0" && $5 == "Android" && $6 == "data" && $7 != "*" { print $7 }
  ' "$Black_List" 2>/dev/null | sort | uniq -c >"$TMPD/bc.txt"

  awk -F'/' '
    /^#/ || NF < 5 { next }
    $2 == "data" && $3 == "data" && $4 != "*" { print $4 }
    $2 == "data" && $3 == "user" && $4 == "0" && $5 != "*" { print $5 }
    $2 == "data" && $3 == "user_de" && $4 == "0" && $5 != "*" { print $5 }
    $2 == "data" && $3 == "media" && $4 == "0" && $5 == "Android" && $6 == "data" && $7 != "*" { print $7 }
  ' "$White_List" 2>/dev/null | sort | uniq -c >"$TMPD/wc.txt"

  pm list packages 2>/dev/null | sed 's/^package://' | sort >"$TMPD/installed.txt"

  # 合成一张「包名 黑 白」表：先把两份统计并成一行，再和已装列表 join。
  # 不用 awk 的 getline 读第二个文件——busybox 下行为不可靠。
  cat "$TMPD/bc.txt" | awk '{print $2"\t"$1"\t0"}' >"$TMPD/m.txt"
  cat "$TMPD/wc.txt" | awk '{print $2"\t0\t"$1}' >>"$TMPD/m.txt"
  awk -F'\t' '{ b[$1] += $2; w[$1] += $3 } END {
      for (k in b) printf "%s\t%d\t%d\n", k, b[k], w[k]
    }' "$TMPD/m.txt" | sort >"$TMPD/counts.txt"

  # 不用 join：busybox 没这个命令，而 `join ... || awk` 在
  # 「command not found」时返回值仍是 0，退化分支永远不会执行。
  awk -F'\t' '
    NR == FNR { c[$1] = $2"\t"$3; next }
    {
      if ($1 in c) {
        split(c[$1], a, "\t")
        if (a[1]+0 > 0 || a[2]+0 > 0) printf "%-40s %5d %5d\n", $1, a[1], a[2]
      }
    }
  ' "$TMPD/counts.txt" "$TMPD/installed.txt"
  printf '%s\n' "--------------------------------------------------"
  echo
  echo "整份上传：rules_upload.sh push --all"
  echo "按 APP  ：rules_upload.sh push --by=app"
  echo "指定 APP：rules_upload.sh push --by=app --only=com.tencent.mm,com.tencent.mobileqq"
  echo "自定义  ：rules_upload.sh push --custom=游戏缓存 --file=/sdcard/x.txt"
  exit 0
fi

# ---------- 组装 Gist ----------
files_json=""
cnt=0

json_escape() {
  $BB sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' -e 's/\t/\\t/g' "$1" \
    | $BB awk 'BEGIN{ORS="\\n"} {print}' | $BB sed 's/\\n$//'
}

add_file() {
  local fname="$1" src="$2" content
  [ -s "$src" ] || return 1
  content=$(json_escape "$src")
  [ -z "$content" ] && return 1
  [ -n "$files_json" ] && files_json="$files_json,"
  files_json="$files_json\"$fname\":{\"content\":\"$content\"}"
  cp -f "$src" "$TMPD/up_$fname" 2>/dev/null
  cnt=$((cnt + 1))
  echo "  + $fname  ($(wc -c <"$src" | tr -dc 0-9) B)"
  return 0
}

desc=""
if [ "$doall" = "y" ]; then
  desc="RegularlyClean full rules · $owner · $device_code"
  echo "整份上传（不按 APP 拆）"
  add_file "$owner-$device_code-blacklist.txt" "$Black_List" || echo "  黑名单为空"
  add_file "$owner-$device_code-whitelist.txt" "$White_List" || echo "  白名单为空"

elif [ "$by" = "app" ]; then
  desc="RegularlyClean app rules · $owner · $device_code"
  list=""
  if [ -n "$only" ]; then
    list=$(printf '%s' "$only" | tr ',' ' ')
    echo "指定 APP: $list"
  else
    echo "扫描本机已装应用，按 APP 分组…"
    pm list packages 2>/dev/null | sed 's/^package://' | sort >"$TMPD/all.txt"
    while IFS= read -r pkg; do
      extract_pkg "$pkg" "$Black_List" "$TMPD/b.txt"
      [ -s "$TMPD/b.txt" ] && echo "$pkg"
    done <"$TMPD/all.txt" >"$TMPD/picked.txt"
    list=$(cat "$TMPD/picked.txt")
  fi
  for pkg in $list; do
    extract_pkg "$pkg" "$Black_List" "$TMPD/b.txt"
    extract_pkg "$pkg" "$White_List" "$TMPD/w.txt"
    if [ -s "$TMPD/b.txt" ]; then
      {
        echo "# ============================================================"
        echo "# RegularlyClean · $pkg · 黑名单"
        echo "# 来源: $owner · 机型 $device_code"
        echo "# 导出: $(date '+%Y-%m-%d %H:%M')"
        echo "# ============================================================"
        grep -v '^#' "$TMPD/b.txt" | grep .
      } >"$TMPD/$pkg.txt"
      add_file "$owner-$device_code-$pkg.txt" "$TMPD/$pkg.txt" || true
    fi
    if [ -s "$TMPD/w.txt" ]; then
      {
        echo "# ============================================================"
        echo "# RegularlyClean · $pkg · 白名单"
        echo "# 来源: $owner · 机型 $device_code"
        echo "# ============================================================"
        grep -v '^#' "$TMPD/w.txt" | grep .
      } >"$TMPD/$pkg.white.txt"
      add_file "$owner-$device_code-$pkg.white.txt" "$TMPD/$pkg.white.txt" || true
    fi
  done

elif [ -n "$custom" ]; then
  [ -f "$file" ] || { echo "规则文件不存在: $file" >&2; exit 3; }
  cname=$(printf '%s' "$custom" | tr -c "$SAFE_SET" '_')
  desc="RegularlyClean custom rules · $owner · $device_code · $cname"
  echo "自定义分组: $cname"
  cp -f "$file" "$TMPD/custom.txt"
  add_file "$owner-$device_code-custom-$cname.txt" "$TMPD/custom.txt" \
    || { echo "文件为空" >&2; exit 3; }

else
  echo "必须指定一种上传方式：" >&2
  echo "  --all                        整份上传" >&2
  echo "  --by=app [--only=PKG,...]    按 APP 上传" >&2
  echo "  --custom=名称 --file=路径     自定义分组" >&2
  exit 2
fi

if [ "$cnt" -eq 0 ]; then
  echo "没有可上传的规则。"
  exit 5
fi

pub="true"
[ "$upload_public" != "y" ] && pub="false"
printf '{"description":"%s","public":%s,"files":{%s}}' "$desc" "$pub" "$files_json" >"$TMPD/body.json"
echo "请求体: $(wc -c <"$TMPD/body.json" | tr -dc 0-9) 字节，$cnt 个文件"

# ---------- 上传 ----------
# GitHub 2018 年就关闭了匿名创建 Gist，无 token 必然 401。
# 所以不再尝试匿名请求，直接明确报错并给出获取地址。
if [ -z "$upload_token" ]; then
  echo "上传需要 GitHub Token。" >&2
  echo >&2
  echo "1. 打开 https://github.com/settings/tokens" >&2
  echo "2. 生成 token，勾选权限：" >&2
  echo "     gist  —— 只上传到 Gist（最简单）" >&2
  echo "     repo  —— 上传到仓库 rules/authors/<ID>/（别人能按 APP 挑）" >&2
  echo "3. 填进 config.ini：" >&2
  echo "     upload_token=ghp_xxxx" >&2
  echo >&2
  echo "注：GitHub 已不支持匿名创建 Gist，无 token 无法上传。" >&2
  exit 6
fi

# 后端选择：gist（默认）或 repo
upload_backend=$(sed -n 's/^upload_backend=//p' "$config" 2>/dev/null | head -1)
case "$upload_backend" in
  repo|gist) ;;
  *) upload_backend=gist ;;
esac

echo "---- 上传（$upload_backend）----"

if [ "$upload_backend" = "gist" ]; then
  resp=$(/system/bin/curl -sS --connect-timeout 20 --max-time 120 -X POST \
    -H "Authorization: Bearer $upload_token" \
    -H "Accept: application/vnd.github+json" \
    -H "Content-Type: application/json" \
    --data-binary "@$TMPD/body.json" \
    https://api.github.com/gists 2>&1)

  case "$resp" in
    *'"html_url"'*) ;;
    *)
      echo "上传失败。服务端返回："
      printf '%s\n' "$resp" | head -20
      exit 7
      ;;
  esac

  gist_url=$(printf '%s' "$resp" | sed -n 's/.*"html_url"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -1)
  echo "Gist 地址: $gist_url"
  echo
  echo "按 APP 分发：把这些文件整理成 rules/authors/<你的ID>/ 结构，"
  echo "再跑 tools/build-registry.py 生成 registry.json。"
  logd "[upload] 规则已上传 Gist: $gist_url"
  echo
  echo "完成。"
  exit 0
fi

# ---- repo 后端：逐个文件提交到 rules/authors/<ID>/ ----
repo_slug=$(sed -n 's/^upload_repo=//p' "$config" 2>/dev/null | head -1)
[ -z "$repo_slug" ] && repo_slug="mariusarva/RegularlyClean"
author_id=$(printf '%s' "$owner" | tr -c "$SAFE_SET" '_')

echo "仓库: $repo_slug"
echo "目录: rules/authors/$author_id/"

api() {
  local method="$1" path="$2" data="$3"
  if [ -n "$data" ]; then
    /system/bin/curl -sS --connect-timeout 20 --max-time 90 -X "$method" \
      -H "Authorization: Bearer $upload_token" \
      -H "Accept: application/vnd.github+json" \
      -H "Content-Type: application/json" \
      --data-binary "@$data" \
      "https://api.github.com$path" 2>&1
  else
    /system/bin/curl -sS --connect-timeout 20 --max-time 90 -X "$method" \
      -H "Authorization: Bearer $upload_token" \
      -H "Accept: application/vnd.github+json" \
      "https://api.github.com$path" 2>&1
  fi
}

n_ok=0
n_bad=0

# 直接从临时目录里已生成的片段逐个提交（比解析 body.json 稳）
for f in "$TMPD"/up_*.txt; do
  [ -f "$f" ] || continue
  fname=$(basename "$f")
  fname=$(printf '%s' "$fname" | sed 's/^up_//')
  b64=$(base64 -w 0 "$f" 2>/dev/null || base64 "$f" | tr -d '\n')
  api_path="/repos/$repo_slug/contents/rules/authors/$author_id/$fname"

  # 先查是否已存在，取 sha 用于覆盖
  sha=$(api GET "$api_path" "" | sed -n 's/.*"sha"[[:space:]]*:[[:space:]]*"\([0-9a-f]*\)".*/\1/p' | head -1)

  {
    printf '{"message":"chore(rules): %s from %s","content":"%s"' "$fname" "$device_code" "$b64"
    [ -n "$sha" ] && printf ',"sha":"%s"' "$sha"
    printf '}'
  } >"$TMPD/put.json"

  r=$(api PUT "$api_path" "$TMPD/put.json")
  case "$r" in
    *'"content"'*|*'"commit"'*)
      echo "  OK   $fname"
      n_ok=$((n_ok + 1))
      ;;
    *)
      echo "  失败 $fname"
      printf '%s\n' "$r" | head -5
      n_bad=$((n_bad + 1))
      ;;
  esac
done

echo
echo "成功 $n_ok 个，失败 $n_bad 个"
logd "[upload] 规则已提交到 $repo_slug/rules/authors/$author_id/（$n_ok 成功）"
echo
echo "下一步：跑 tools/build-registry.py 更新 registry.json，别人才能按 APP 挑到你的规则。"
exit 0
