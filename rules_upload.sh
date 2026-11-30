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

# 并发锁。
# 教训：只用 kill -0 判断持锁进程是否活着不够 ——
# Android 会把进程冻结（wchan=do_freezer_trap），进程还在、kill -0 成功，
# 但永远不干活也不释放锁，后续全部被挡。实测堆了 5 个进程互锁。
# 现在三重判据：PID 存活 + 未冻结 + 未超过 300 秒。
LOCKD="$MODDIR/data/.upload.lock"
LOCK_MAX=300
_locked=0
if mkdir "$LOCKD" 2>/dev/null; then
  _locked=1
else
  _lp=$(cat "$LOCKD/pid" 2>/dev/null)
  _lt=$(cat "$LOCKD/ts" 2>/dev/null)
  case "$_lp" in ''|*[!0-9]*) _lp="" ;; esac
  case "$_lt" in ''|*[!0-9]*) _lt=0 ;; esac
  _now=$(date +%s)
  _age=$((_now - _lt))
  _stale=0
  if [ -z "$_lp" ]; then
    _stale=1
  elif ! kill -0 "$_lp" 2>/dev/null; then
    _stale=1
  elif [ "$_age" -gt "$LOCK_MAX" ]; then
    _stale=1
  else
    _w=$(cat /proc/$_lp/wchan 2>/dev/null)
    case "$_w" in
      *freezer*) _stale=1 ;;
    esac
  fi
  if [ "$_stale" = "1" ]; then
    rm -rf "$LOCKD" 2>/dev/null
    mkdir "$LOCKD" 2>/dev/null && _locked=1
  fi
fi
if [ "$_locked" != "1" ]; then
  echo "已有上传在进行（pid $(cat "$LOCKD/pid" 2>/dev/null)），请等它结束再试。" >&2
  exit 20
fi
echo $$ >"$LOCKD/pid"
date +%s >"$LOCKD/ts"
trap 'rm -rf "$LOCKD" 2>/dev/null; rm -rf "$TMPD" 2>/dev/null' EXIT INT TERM HUP

# 全局看门狗：整个上传最多 300 秒，超时自杀。
# 没有这个上限时，某个 curl 卡在 pipe_read 会让脚本永久挂住，
# 锁也不释放，后续操作全被挡住（实测发生过）。
# 2026-11-30 修：子 shell 必须把 fd 全部改到 /dev/null。
# 否则 `sleep 300` 会一直攥着调用方的 stdout 管道，
# 脚本早跑完了调用方还在等 EOF —— 前端看到的就是「点上传卡死」。
(
  exec >/dev/null 2>&1 </dev/null
  sleep 300
  if [ -d "$LOCKD" ] && [ "$(cat "$LOCKD/pid" 2>/dev/null)" = "$$" ]; then
    kill -9 $$ 2>/dev/null
  fi
) &
WATCHDOG=$!
trap 'rm -rf "$LOCKD" 2>/dev/null; rm -rf "$TMPD" 2>/dev/null; kill -9 $WATCHDOG 2>/dev/null' EXIT INT TERM HUP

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
    # 和 scan 同一套 awk 统计。
    # 原实现 502 个包 × 2 次 extract_pkg（每次读整个名单），实测 13 秒起，
    # 而这段又在管道里跑，前端等不到就表现为「卡死」。
    awk -F'/' '
      /^#/ || NF < 5 { next }
      $2 == "data" && $3 == "data" && $4 != "*" { print $4 }
      $2 == "data" && $3 == "user" && $4 == "0" && $5 != "*" { print $5 }
      $2 == "data" && $3 == "user_de" && $4 == "0" && $5 != "*" { print $5 }
      $2 == "data" && $3 == "media" && $4 == "0" && $5 == "Android" && $6 == "data" && $7 != "*" { print $7 }
    ' "$Black_List" 2>/dev/null | sort -u >"$TMPD/haspkg.txt"
    pm list packages 2>/dev/null | sed 's/^package://' | sort >"$TMPD/all.txt"
    awk 'NR==FNR{c[$1]=1;next} ($1 in c){print $1}' "$TMPD/haspkg.txt" "$TMPD/all.txt" >"$TMPD/picked.txt"
    list=$(cat "$TMPD/picked.txt")
    echo "共 $(printf '%s\n' "$list" | grep -c .) 个 APP 有规则"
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

# ---- repo 后端：一次 Git Tree 提交全部文件 ----
# 原实现每个文件发 2 次请求（GET 查 sha + PUT 提交），
# 42 个 APP = 84 个文件 = 168 次请求，每次都约 1 秒，
# 前端等不到结果就超时；且 PUT contents 必须带 sha，缺了就 422。
# 改用 Git Data API：N 次 blob + 1 次 tree + 1 次 commit + 1 次更新 ref。
repo_slug=$(sed -n 's/^upload_repo=//p' "$config" 2>/dev/null | head -1)
[ -z "$repo_slug" ] && repo_slug="mariusarva/RegularlyClean"
author_id=$(printf '%s' "$owner" | tr -c "$SAFE_SET" '_')
branch=$(sed -n 's/^upload_branch=//p' "$config" 2>/dev/null | head -1)
[ -z "$branch" ] && branch="main"

echo "仓库: $repo_slug"
echo "目录: rules/authors/$author_id/"
echo "分支: $branch"

api() {
  local method="$1" path="$2" data="$3" body
  if [ -n "$data" ]; then
    body=$(cat "$data" 2>/dev/null)
    /system/bin/curl -sS --connect-timeout 15 --max-time 60 -X "$method" \
      -H "Authorization: Bearer $upload_token" \
      -H "Accept: application/vnd.github+json" \
      -H "Content-Type: application/json" \
      -d "$body" \
      "https://api.github.com$path" 2>&1
  else
    /system/bin/curl -sS --connect-timeout 15 --max-time 60 -X "$method" \
      -H "Authorization: Bearer $upload_token" \
      -H "Accept: application/vnd.github+json" \
      "https://api.github.com$path" 2>&1
  fi
}

ref=$(api GET "/repos/$repo_slug/git/ref/heads/$branch" "")
base_sha=$(printf '%s' "$ref" | sed -n 's/.*"sha"[[:space:]]*:[[:space:]]*"\([0-9a-f]*\)".*/\1/p' | head -1)
if [ -z "$base_sha" ]; then
  echo "取分支 HEAD 失败：" >&2
  printf '%s\n' "$ref" | head -5 >&2
  exit 9
fi
echo "HEAD: $(printf '%s' "$base_sha" | cut -c1-7)"

commit_info=$(api GET "/repos/$repo_slug/git/commits/$base_sha" "")
# tree 的 sha 在下一行（JSON 带缩进），必须 -A1 跨行取
base_tree=$(printf '%s' "$commit_info" | grep -A1 '"tree"' | grep -o '[0-9a-f]\{40\}' | head -1)
if [ -z "$base_tree" ]; then
  echo "取 base tree 失败" >&2
  exit 9
fi
echo "base tree: $(printf '%s' "$base_tree" | cut -c1-7)"

entries=""
n_ok=0
total=$(ls -1 "$TMPD"/up_*.txt 2>/dev/null | wc -l | tr -dc 0-9)
[ -z "$total" ] && total=0
cur=0
for f in "$TMPD"/up_*.txt; do
  [ -f "$f" ] || continue
  cur=$((cur + 1))
  fname=$(basename "$f")
  fname=$(printf '%s' "$fname" | sed 's/^up_//')
  fname=$(printf '%s' "$fname" | sed "s/^${owner}-${device_code}-//")
  b64=$(base64 -w 0 "$f" 2>/dev/null)
  [ -z "$b64" ] && b64=$(base64 "$f" 2>/dev/null | tr -d '\n')

  printf '{"content":"%s","encoding":"base64"}' "$b64" >"$TMPD/blob.json"
  r=$(api POST "/repos/$repo_slug/git/blobs" "$TMPD/blob.json")
  bsha=$(printf '%s' "$r" | sed -n 's/.*"sha"[[:space:]]*:[[:space:]]*"\([0-9a-f]*\)".*/\1/p' | head -1)
  if [ -z "$bsha" ]; then
    echo "  [$cur/$total] blob 失败: $fname" >&2
    continue
  fi
  [ -n "$entries" ] && entries="$entries,"
  entries="$entries{\"path\":\"rules/authors/$author_id/$fname\",\"mode\":\"100644\",\"type\":\"blob\",\"sha\":\"$bsha\"}"
  n_ok=$((n_ok + 1))
  echo "  [$cur/$total] $fname"
  # 进度写入文件，WebUI 可轮询
  printf 'PROGRESS:%s:%s\012' "$((cur * 90 / total))" "上传 $cur/$total" >"$MODDIR/data/.upload.progress" 2>/dev/null
done

if [ -z "$entries" ]; then
  echo "没有可提交的文件" >&2
  exit 5
fi

printf '{"base_tree":"%s","tree":[%s]}' "$base_tree" "$entries" >"$TMPD/tree.json"
rt=$(api POST "/repos/$repo_slug/git/trees" "$TMPD/tree.json")
tsha=$(printf '%s' "$rt" | sed -n 's/.*"sha"[[:space:]]*:[[:space:]]*"\([0-9a-f]*\)".*/\1/p' | head -1)
if [ -z "$tsha" ]; then
  echo "建 tree 失败：" >&2
  printf '%s\n' "$rt" | head -5 >&2
  exit 10
fi
printf 'PROGRESS:93:提交中\012' >"$MODDIR/data/.upload.progress" 2>/dev/null

printf '{"message":"chore(rules): upload %d files from %s","tree":"%s","parents":["%s"]}' \
  "$n_ok" "$device_code" "$tsha" "$base_sha" >"$TMPD/commit.json"
rc=$(api POST "/repos/$repo_slug/git/commits" "$TMPD/commit.json")
csha=$(printf '%s' "$rc" | sed -n 's/.*"sha"[[:space:]]*:[[:space:]]*"\([0-9a-f]*\)".*/\1/p' | head -1)
if [ -z "$csha" ]; then
  echo "建 commit 失败：" >&2
  printf '%s\n' "$rc" | head -5 >&2
  exit 11
fi

printf '{"sha":"%s"}' "$csha" >"$TMPD/ref.json"
rr=$(api PATCH "/repos/$repo_slug/git/refs/heads/$branch" "$TMPD/ref.json")
case "$rr" in
  *'"ref"'*|*'"object"'*)
    echo "已提交: $(printf '%s' "$csha" | cut -c1-7)"
    ;;
  *)
    echo "更新分支失败：" >&2
    printf '%s\n' "$rr" | head -5 >&2
    exit 12
    ;;
esac
printf 'PROGRESS:100:完成\012' >"$MODDIR/data/.upload.progress" 2>/dev/null

echo
echo "成功 $n_ok 个文件，1 次提交"
logd "[upload] 规则已提交到 $repo_slug/rules/authors/$author_id/（$n_ok 个）"
echo
echo "下一步：跑 tools/build-registry.py 更新 registry.json，别人才能按 APP 挑到你的规则。"
exit 0