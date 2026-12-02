#!/system/bin/sh
# ============================================================
# RegularlyClean · 规则下载（统一入口）
#
# 设计原则：按「方向」分脚本，不按「粒度」分。
#   本脚本只管下载与查看，上传见 rules_upload.sh。
#   整份规则集和单个 APP 走同一套代码 —— 底层都是
#   「下载若干 txt → 拼接 → 校验 → 备份 → 写入」。
#
# 用法：
#   rules_fetch.sh list [--by=set|app|author] [--author=ID] [--app=PKG]
#   rules_fetch.sh show <目标> [--type=black|white|all]
#   rules_fetch.sh pull <目标...> --mode=merge|replace [--type=black|white|all]
#   rules_fetch.sh sources                  列出自定义的额外来源
#   rules_fetch.sh add-source <名称> <registry-url>
#   rules_fetch.sh del-source <名称>
#
# 目标写法（统一前缀，避免位置参数混淆）：
#   author:mariusarva          该上传人的全部 APP 规则
#   app:com.tencent.mm         该 APP 在所有上传人处的规则
#   app:com.tencent.mm@mariusarva   指定上传人的该 APP
#   all                        所有来源的全部规则
#
# 示例：
#   rules_fetch.sh list --by=app
#   rules_fetch.sh list --by=author
#   rules_fetch.sh show app:com.tencent.mm
#   rules_fetch.sh pull app:com.tencent.mm app:com.tencent.mobileqq --mode=merge
#   rules_fetch.sh pull author:mariusarva --mode=replace
# ============================================================

MODDIR=${0%/*}
[ -d "$MODDIR/data" ] || MODDIR=/data/adb/modules/RegularlyClean
. "$MODDIR/utils.sh"

BB=/data/adb/ksu/bin/busybox
[ -x "$BB" ] || BB=busybox

Black_List="$path/blacklist.txt"
White_List="$path/whitelist.txt"
SELF_DIR="$path/sources"          # 自定义来源（用户自己加的 registry）

eval "$($BB sed -n '/^is_dangerous_path() {/,/^}/p' "$MODDIR/clear.sh")"

# ---------- 配置 ----------
# 只认 rules_registry。
# 曾经为兼容旧配置回落到 rules_index，但 rules_index 指向的是早期的
# rules/index.json（1KB 的规则集清单），而本脚本需要 rules/registry.json
# （上传人×APP 双维度聚合索引）。回落导致拉到错误文件、app 列表为空。
# 若用户只配了 rules_index，按规则集语义给出提示并改用默认 registry。
registry_url=$(sed -n 's/^rules_registry=//p' "$config" 2>/dev/null | head -1)
if [ -z "$registry_url" ]; then
  _legacy=$(sed -n 's/^rules_index=//p' "$config" 2>/dev/null | head -1)
  case "$_legacy" in
    *rules/index.json)
      echo "提示: config.ini 的 rules_index 指向旧的 rules/index.json，" >&2
      echo "      本脚本使用 rules/registry.json，已改用默认地址。" >&2
      echo "      如需自定义，请在 config.ini 增加 rules_registry=<registry.json 地址>" >&2
      ;;
    '') ;;
    *)
      # 用户显式配了别的 registry 地址，尊重它
      registry_url="$_legacy"
      ;;
  esac
  unset _legacy
fi
[ -z "$registry_url" ] && registry_url=https://raw.githubusercontent.com/mariusarva/RegularlyClean/main/rules/registry.json
min_lines=$(sed -n 's/^rules_min_lines=//p' "$config" 2>/dev/null | head -1)
case "$min_lines" in ''|*[!0-9]*) min_lines=1 ;; esac

# ash 不支持 $'\t'（会语法错误），用 printf 造制表符
TAB=$(printf '\t')
# REG_DIR 的固定位置（reg_prepare 内也会算一次，这里供早期调用兜底）
REG_DIR="${TMPD}/reg"

TMPD="$MODDIR/data/.fetch.tmp"
rm -rf "$TMPD" 2>/dev/null
mkdir -p "$TMPD" 2>/dev/null || { echo "无法创建临时目录"; exit 4; }
trap 'rm -rf "$TMPD" 2>/dev/null; kill -9 ${WATCHDOG:-} 2>/dev/null' EXIT INT TERM HUP

# 全局看门狗：单次操作最多 180 秒。
# 拉取要走网络，某个请求卡在 pipe_read 会让脚本永久挂住，
# 前端就表现为「卡死」。
# 2026-11-30 修（真因）：原来这个子 shell 直接继承脚本的 stdout，
# 而前端 ksu.exec / shell 管道是靠「读到 EOF」判定命令结束的。
# 脚本主体早就跑完了，可看门狗子 shell 里的 `sleep 180` 还攥着那个管道，
# 于是调用方一直等到 180 秒后才收到 EOF —— 表现为「拉取卡死」。
# 实测：`sh rules_fetch.sh sources | cat` 12 秒超时无返回，
#       改成 `>文件` 则 0.07 秒正常结束；设备上堆了 6 个孤儿 sleep 180。
# 修法：看门狗子 shell 一律把 fd 重定向到 /dev/null，不再持有调用方管道；
#       超时自杀前先确认自己的临时目录还在（防 PID 复用误杀）。
(
  exec >/dev/null 2>&1 </dev/null
  sleep 180
  if [ -d "$TMPD" ]; then
    kill -9 $$ 2>/dev/null
  fi
) &
WATCHDOG=$!

fetch_url() {
  local url="$1" out="$2" code
  rm -f "$out"
  [ -z "$url" ] && return 1
  # 不用 curl -f：404 时 -f 会直接失败，但配合 --max-time 在某些网络下
  # 会一直等到超时才返回（实测 38 秒）。改成自己判 HTTP 码，200 才算成功，
  # 其余立刻放弃，避免列表/预览被单个不存在的文件拖死。
  if [ -x /system/bin/curl ]; then
    code=$(/system/bin/curl -sS -L -o "$out" -w '%{http_code}' \
      --connect-timeout 8 --max-time 25 "$url" 2>/dev/null)
    if [ "$code" = "200" ] && [ -s "$out" ]; then
      return 0
    fi
    rm -f "$out"
  fi
  $BB wget -q -T 20 -O "$out" "$url" 2>/dev/null && [ -s "$out" ] && return 0
  rm -f "$out" 2>/dev/null
  return 1
}

# ---------- 参数解析（全部具名） ----------
cmd="${1:-}"
[ $# -gt 0 ] && shift

by="set"; author_filter=""; app_filter=""; mode=""; type=""; refresh=0; out_json=0; show_all=0
targets=""
while [ $# -gt 0 ]; do
  case "$1" in
    --by=*)     by="${1#--by=}" ;;
    --author=*) author_filter="${1#--author=}" ;;
    --app=*)    app_filter="${1#--app=}" ;;
    --mode=*)   mode="${1#--mode=}" ;;
    --type=*)   type="${1#--type=}" ;;
    --refresh)  refresh=1 ;;
    --all)      show_all=1 ;;
    --json)     out_json=1 ;;
    -*)         echo "未知参数: $1" >&2; exit 2 ;;
    *)          targets="$targets $1" ;;
  esac
  shift
done
[ -z "$type" ] && type="black"

case "$cmd" in
  list|show|pull|sources|add-source|del-source) ;;
  *)
    echo "用法: rules_fetch.sh list|show|pull|sources|add-source|del-source ..." >&2
    exit 2
    ;;
esac

# ---------- 索引读取 ----------
# registry 结构：{authors:[{id,base,apps:[{pkg,name,black,white}]}], apps:[{pkg,name,sources:[{author,base,...}]}]}
# 压掉换行后按对象起点切块，逐块取字段。纯 sed/awk，不依赖 jq。

# registry 持久缓存。
# 每次切维度都重新下载 23KB JSON 要 3 秒以上，实测 list 三次共 8.7 秒。
# 改为缓存到 data/registry.cache，默认 10 分钟内直接用缓存，
# 只有显式 --refresh 或缓存过期才重新下载。
REG_CACHE="$MODDIR/data/registry.cache"
REG_TTL=$(sed -n 's/^rules_cache_ttl=//p' "$config" 2>/dev/null | head -1)
case "$REG_TTL" in ''|*[!0-9]*) REG_TTL=600 ;; esac

load_registry() {
  local url="$1" out="$2" age=0 now mt
  rm -rf "$TMPD/reg" 2>/dev/null

  if [ -f "$REG_CACHE" ] && [ -s "$REG_CACHE" ]; then
    now=$(date +%s)
    mt=$(stat -c %Y "$REG_CACHE" 2>/dev/null || echo 0)
    case "$mt" in ''|*[!0-9]*) mt=0 ;; esac
    age=$((now - mt))
    if [ "$refresh" != "1" ] && [ "$age" -lt "$REG_TTL" ]; then
      cp -f "$REG_CACHE" "$out" 2>/dev/null && [ -s "$out" ] && {
        echo "（使用缓存，${age}s 前更新；加 --refresh 可强制刷新）" >&2
        return 0
      }
    fi
  fi

  if fetch_url "$url" "$out"; then
    cp -f "$out" "$REG_CACHE" 2>/dev/null
    return 0
  fi
  # 下载失败时退化为旧缓存（有总比没有好）
  if [ -f "$REG_CACHE" ] && [ -s "$REG_CACHE" ]; then
    cp -f "$REG_CACHE" "$out" 2>/dev/null
    echo "（网络失败，使用旧缓存）" >&2
    return 0
  fi
  return 1
}

# 列出某个 registry 里所有 author 的 id
reg_authors() {
  reg_prepare "$1"
  cut -f1 "$REG_DIR/authors.tsv" 2>/dev/null | grep -v '^$' | sort -u
}

# 从 registry 取某个 author 的 base 与统计
# 从超长单行里取字段。
# busybox sed 处理 22KB 单行要 7.6 秒，awk 只要 7ms，差三个数量级。
# 所有从 registry 单行取值的操作一律用 awk，禁止用 sed。
pick_str() {
  awk -v k="$2" '{
    if (match($0, "\"" k "\": \"[^\"]*\"")) {
      s = substr($0, RSTART, RLENGTH)
      sub(/.*: "/, "", s); sub(/"$/, "", s); print s; exit
    }
  }' <<EOF_PICK
$1
EOF_PICK
}

pick_num() {
  awk -v k="$2" '{
    if (match($0, "\"" k "\": [0-9]+")) {
      s = substr($0, RSTART, RLENGTH)
      sub(/.*: /, "", s); print s; exit
    }
  }' <<EOF_PICK
$1
EOF_PICK
}

reg_author_field() {
  local f="$1" id="$2" key="$3" blk
  reg_prepare "$f"
  blk=$(grep -F "$id$TAB" "$REG_DIR/authors.tsv" 2>/dev/null | head -1 | cut -f2-)
  [ -z "$blk" ] && return 1
  pick_str "$blk" "$key"
}

# 取 author 对象里的数值字段（app_count / black_total / white_total）
# registry 解析缓存。
# 教训：把整份 23KB 压行后存进 shell 变量，再当 awk 参数反复传，
# 在 ash 里会慢到不可用（每个字段一次，实测直接超时）。
# 改为一次性把 authors / apps 两段各切成「一行一个对象」的临时文件，
# 之后所有查询都是 grep 单个文件，几十毫秒。
REG_DIR=""
reg_prepare() {
  local f="$1"
  # REG_DIR 用固定路径，不靠变量在函数/管道间传递。
  # collect 会在管道子 shell 里执行，函数内赋值传不出来，
  # 用固定路径后任何子 shell 都能直接访问。
  REG_DIR="${TMPD:-$MODDIR/data/.fetch.tmp}/reg"
  mkdir -p "$REG_DIR" 2>/dev/null
  [ -f "$REG_DIR/.done" ] && return 0
  $BB tr -d '\n\r' <"$f" 2>/dev/null >"$REG_DIR/flat.txt"
  # authors 段：每个对象一行（以 "id": 起，到下一个 "id": 前）
  $BB awk '{
    n = split($0, a, /"id": "/)
    for (i = 2; i <= n; i++) { s = a[i]; sub(/".*/,"",s); print s "\t" a[i] }
  }' "$REG_DIR/flat.txt" >"$REG_DIR/authors.tsv" 2>/dev/null
  # apps 段：每个对象一行
  $BB awk '{
    n = split($0, a, /"pkg": "/)
    for (i = 2; i <= n; i++) { s = a[i]; sub(/".*/,"",s); print s "\t" a[i] }
  }' "$REG_DIR/flat.txt" >"$REG_DIR/apps.tsv" 2>/dev/null
  : >"$REG_DIR/.done"
}

reg_flat() {
  printf '%s' ""
}

reg_author_num() {
  local f="$1" id="$2" key="$3" blk
  reg_prepare "$f"
  blk=$(grep -F "$id$TAB" "$REG_DIR/authors.tsv" 2>/dev/null | head -1 | cut -f2-)
  [ -z "$blk" ] && return 1
  pick_num "$blk" "$key"
}

# 取 app 维度下某 pkg 的 sources（author 列表 + base）
reg_app_sources() {
  local f="$1" pkg="$2" flat blk
  flat=$($BB tr -d '\n\r' <"$f" 2>/dev/null)
  blk=$(printf '%s' "$flat" | $BB awk -v p="\"pkg\": \"$pkg\"" 'BEGIN{RS="{"} index($0,p){print; exit}')
  [ -z "$blk" ] && return 1
  # 该块里所有 author 与 base 成对出现
  printf '%s' "$blk" | $BB awk '{
    n=split($0,a,/"author": "/)
    for(i=2;i<=n;i++){
      s=a[i]
      sub(/".*/,"",s)
      print s
    }
  }'
}

# ---------- 组装下载清单 ----------
# 输出每行：<kind>|<url>
# kind = black / white

emit_author() {
  local id="$1" regfile="$2" base="$3" blk pkg
  # author 级目标直接用该人的合并文件 __all__*.txt：
  # 42 个 APP 逐个下载要 84 次请求，会拖到超时。
  # 合并文件由 tools/build-registry.py 预生成，一次请求搞定。
  reg_prepare "$regfile"
  blk=$(grep -F "$id$TAB" "$REG_DIR/authors.tsv" 2>/dev/null | head -1 | cut -f2-)
  [ -z "$blk" ] && return 1
  echo "black|${base}__all__.txt"
  echo "white|${base}__all__.white.txt"
  return 0
}

emit_app() {
  local pkg="$1" regfile="$2" onlyauthor="$3" blk a b
  # 直接查 apps.tsv 里含 "author" 的那行。
  # 不能用 RS="{" 在整份 JSON 里找：authors 段的 apps 数组里也有
  # "pkg": "<pkg>"，会先命中那里，而那里没有 author 字段。
  reg_prepare "$regfile"
  blk=$(grep -F "$pkg$TAB" "$REG_DIR/apps.tsv" 2>/dev/null | grep 'author' | head -1 | cut -f2-)
  [ -z "$blk" ] && return 1
  printf '%s' "$blk" \
    | $BB awk '{ n=split($0,a,/"author": "/); for(i=2;i<=n;i++){ s=a[i]; sub(/".*/,"",s); print s } }' \
    | while IFS= read -r a; do
        [ -z "$a" ] && continue
        [ -n "$onlyauthor" ] && [ "$a" != "$onlyauthor" ] && continue
        b=$(reg_author_field "$regfile" "$a" base)
        [ -z "$b" ] && continue
        echo "black|${b}${pkg}.txt"
        echo "white|${b}${pkg}.white.txt"
      done
}

# ---------- list ----------
# 输出 JSON 列表。三个维度各自一个结构：
#   author: {"ok":true,"by":"author","items":[{"id","device","apps","black","white"}]}
#   app:    {"ok":true,"by":"app","items":[{"pkg","name","authors":[...]}]}
#   set:    {"ok":true,"by":"set","items":[{"id","device","base"}]}
do_list_json() {
  local regfile="$1" first=1

  case "$by" in
    author)
      printf '{"ok":true,"by":"author","items":['
      reg_authors "$regfile" | while IFS= read -r id; do
        dv=$(reg_author_field "$regfile" "$id" device)
        ac=$(reg_author_num "$regfile" "$id" app_count)
        bt=$(reg_author_num "$regfile" "$id" black_total)
        wt=$(reg_author_num "$regfile" "$id" white_total)
        nm=$(reg_author_field "$regfile" "$id" name)
        [ -n "$author_filter" ] && [ "$id" != "$author_filter" ] && continue
        if [ "$first" = "1" ]; then first=0; else printf ','; fi
        printf '{"id":"%s","name":"%s","device":"%s","apps":%s,"black":%s,"white":%s}' \
          "$id" "${nm:-$id}" "${dv:-}" "${ac:-0}" "${bt:-0}" "${wt:-0}"
      done
      printf ']}\n'
      ;;
    app)
      printf '{"ok":true,"by":"app","items":['
      # 每个 APP 一行，带各来源条数，按总条数降序。
      # 之前只抽 author 不抽条数：界面看不出这个 APP 有多少规则，
      # 排序也退化成字母序（.um 1 条排第一，夸克 10 条反而靠后）。
      grep 'author' "$REG_DIR/apps.tsv" 2>/dev/null | awk -F'	' \
        -v af="$author_filter" -v pk="$app_filter" '
        {
          pkg = $1
          if (pk != "" && pkg != pk) next
          rest = $0; sub(/^[^	]*	/, "", rest)
          nm = pkg
          if (match(rest, /"name": "[^"]*"/)) {
            t = substr(rest, RSTART, RLENGTH); sub(/.*: "/,"",t); sub(/"$/,"",t); nm = t
          }
          n = split(rest, seg, /"author": "/)
          srcs = ""; tot = 0; cnt = 0
          for (i = 2; i <= n; i++) {
            a = seg[i]; sub(/".*/, "", a)
            if (af != "" && a != af) continue
            b = 0; w = 0
            if (match(seg[i], /"black": [0-9]+/)) { x = substr(seg[i], RSTART, RLENGTH); sub(/.*: /,"",x); b = x+0 }
            if (match(seg[i], /"white": [0-9]+/)) { y = substr(seg[i], RSTART, RLENGTH); sub(/.*: /,"",y); w = y+0 }
            srcs = srcs (cnt ? "," : "") "{\"author\":\"" a "\",\"black\":" b ",\"white\":" w "}"
            tot += b; cnt++
          }
          if (af != "" && cnt == 0) next
          printf "%d\t%s\t%s\t%s\n", tot, pkg, nm, srcs
        }' | sort -rn | while IFS="$(printf '\t')" read -r tot pkg nm srcs; do
          if [ "$first" = "1" ]; then first=0; else printf ','; fi
          printf '{"pkg":"%s","name":"%s","total":%s,"sources":[%s]}' "$pkg" "$nm" "$tot" "$srcs"
        done
      printf ']}\n'
      ;;
    *)
      printf '{"ok":true,"by":"set","items":['
      reg_authors "$regfile" | while IFS= read -r id; do
        dv=$(reg_author_field "$regfile" "$id" device)
        bs=$(reg_author_field "$regfile" "$id" base)
        nm=$(reg_author_field "$regfile" "$id" name)
        [ -n "$author_filter" ] && [ "$id" != "$author_filter" ] && continue
        if [ "$first" = "1" ]; then first=0; else printf ','; fi
        printf '{"id":"%s","name":"%s","device":"%s","base":"%s"}' \
          "$id" "${nm:-$id}" "${dv:-}" "${bs:-}"
      done
      printf ']}\n'
      ;;
  esac
}

do_list() {
  local regfile="$TMPD/registry.json"

  # JSON 模式：只输出机器可解析的数据，不带任何说明文字。
  # 前端按行切分人类可读输出会把「地址:」「(使用缓存…)」「预览：」等
  # 提示行也当成数据条目，界面上就会冒出一堆假「上传人」。
  if [ "$out_json" = "1" ]; then
    load_registry "$registry_url" "$regfile" 2>/dev/null || {
      printf '{"ok":false,"error":"registry 拉取失败"}\n'
      return 5
    }
    reg_prepare "$regfile"
    do_list_json "$regfile"
    return $?
  fi

  echo "=== 拉取聚合索引 ==="
  echo "地址: $registry_url"
  if ! load_registry "$registry_url" "$regfile"; then
    echo "索引拉取失败（网络不可用或地址无法访问）"
    return 5
  fi
  echo

  case "$by" in
    author)
      printf '%-18s %-10s %6s %8s %8s\n' "上传人" "机型" "APP数" "黑名单" "白名单"
      printf '%s\n' "----------------------------------------------------------------"
      reg_authors "$regfile" | while IFS= read -r id; do
        dv=$(reg_author_field "$regfile" "$id" device)
        ac=$(reg_author_num "$regfile" "$id" app_count)
        bt=$(reg_author_num "$regfile" "$id" black_total)
        wt=$(reg_author_num "$regfile" "$id" white_total)
        printf '%-18s %-10s %6s %8s %8s\n' "$id" "${dv:-?}" "${ac:-?}" "${bt:-?}" "${wt:-?}"
      done
      printf '%s\n' "----------------------------------------------------------------"
      echo "按 APP 看明细：rules_fetch.sh list --by=app --author=<ID>"
      ;;
    app)
      # 一次 awk 生成全部行，不逐行起 grep/sed。
      # 原实现 84 行 × 2 次 grep = 168 个子进程，实测 2.7 秒。
      reg_prepare "$regfile"
      printf '%-38s %-16s %s\n' "包名" "名称" "来源（上传人）"
      printf '%s\n' "--------------------------------------------------------------------------"
      # apps.tsv 每行是 "<pkg>\t<该 pkg 的对象片段>"
      # 过滤掉不含 author 的行（那是 authors 段里的 apps 数组，没有来源信息）
      grep 'author' "$REG_DIR/apps.tsv" 2>/dev/null \
        | awk -F'\t' -v af="$author_filter" -v pk="$app_filter" '{
            pkg = $1
            if (pk != "" && pkg != pk) next
            rest = $0
            sub(/^[^\t]*\t/, "", rest)
            # 名称
            nm = pkg
            if (match(rest, /"name": "[^"]*"/)) {
              t = substr(rest, RSTART, RLENGTH); sub(/.*: "/, "", t); sub(/"$/, "", t); nm = t
            }
            # 所有 author
            n = split(rest, arr, /"author": "/)
            srcs = ""
            for (i = 2; i <= n; i++) {
              a = arr[i]; sub(/".*/, "", a)
              if (af != "" && a != af) continue
              srcs = srcs a " "
            }
            if (af != "" && srcs == "") next
            printf "%-38s %-16s %s\n", pkg, nm, srcs
          }'
      printf '%s\n' "--------------------------------------------------------------------------"
      ;;
    *)
      # 默认按规则集（整份配置）列出
      printf '%-18s %-10s %s\n' "上传人" "机型" "整份规则"
      printf '%s\n' "----------------------------------------------------------------"
      reg_authors "$regfile" | while IFS= read -r id; do
        dv=$(reg_author_field "$regfile" "$id" device)
        b=$(reg_author_field "$regfile" "$id" base)
        printf '%-18s %-10s %s\n' "$id" "${dv:-?}" "${b:-?}"
      done
      printf '%s\n' "----------------------------------------------------------------"
      echo "整份拉取：rules_fetch.sh pull author:<ID> --mode=merge"
      ;;
  esac
  echo
  echo "预览：rules_fetch.sh show app:<包名>  或  author:<ID>"
  echo "下载：rules_fetch.sh pull <目标...> --mode=merge|replace [--type=black|white|all]"
  return 0
}

# ---------- 组装并下载 ----------
collect() {
  local regfile="$TMPD/registry.json" t kind
  for t in $targets; do
    case "$t" in
      all)
        reg_authors "$regfile" | while IFS= read -r id; do
          b=$(reg_author_field "$regfile" "$id" base)
          [ -n "$b" ] && emit_author "$id" "$regfile" "$b"
        done
        ;;
      author:*)
        id="${t#author:}"
        b=$(reg_author_field "$regfile" "$id" base)
        if [ -z "$b" ]; then
          echo "找不到上传人: $id" >&2
          continue
        fi
        emit_author "$id" "$regfile" "$b"
        ;;
      app:*)
        rest="${t#app:}"
        pkg="${rest%%@*}"
        onlya=""
        case "$rest" in *@*) onlya="${rest#*@}" ;; esac
        emit_app "$pkg" "$regfile" "$onlya"
        ;;
      *)
        # 裸 ID 当作上传人处理：WebUI 的「预览」传的就是 author 名，
        # 不带 author: 前缀，原来直接落到"无法识别"分支。
        if grep -qF "$t$TAB" "$REG_DIR/authors.tsv" 2>/dev/null; then
          emit_author "$t" "$regfile" "$(reg_author_field "$regfile" "$t" base)"
        else
          echo "无法识别的目标: $t（应为 author:ID / app:PKG / all）" >&2
        fi
        ;;
    esac
  done
}

# ---------- show ----------
do_show() {
  local regfile="$TMPD/registry.json"
  [ -z "$targets" ] && { echo "用法: rules_fetch.sh show <目标>" >&2; return 2; }
  echo "=== 拉取聚合索引 ==="
  load_registry "$registry_url" "$regfile" || { echo "索引拉取失败"; return 5; }
  reg_prepare "$regfile"
  echo

  collect >"$TMPD/plan.txt" 2>/dev/null
  if [ ! -s "$TMPD/plan.txt" ]; then
    echo "找不到目标：$targets（可用 rules_fetch.sh list 查看）" >&2
    return 8
  fi
  _found=0
  sort -u "$TMPD/plan.txt" | while IFS='|' read -r kind url; do
    [ -z "$url" ] && continue
    case "$type" in black) [ "$kind" != "black" ] && continue ;; white) [ "$kind" != "white" ] && continue ;; esac
    if ! fetch_url "$url" "$TMPD/one.txt"; then
      continue   # 不存在就静默跳过，APP 不一定有白名单
    fi
    n=$(grep -v '^#' "$TMPD/one.txt" 2>/dev/null | grep -c .)
    [ "$n" = "0" ] && continue
    : >"$TMPD/found.flag"
    echo "---- $kind · $url"
    echo "      $n 条"
    # 预览默认只显示前 20 条：KSU 的 webui exec 对单次输出长度有限制，
    # 整份 123 条一次性回传会被截断、严重时整个调用直接失败，
    # 前端表现为「点了预览没有任何反应」。要看全部在命令行加 --all。
    _lim=20
    [ "$show_all" = "1" ] && _lim=100000
    grep -v '^#' "$TMPD/one.txt" 2>/dev/null | grep . | head -n "$_lim" | sed 's/^/     /'
    if [ "$n" -gt "$_lim" ]; then
      echo "     …… 共 $n 条，此处只显示前 $_lim 条（命令行加 --all 看全部）"
    fi
    echo
  done
  if [ ! -f "$TMPD/found.flag" ]; then
    echo "目标存在但没有可显示的规则：$targets" >&2
    return 8
  fi
  return 0
}

# ---------- pull ----------
do_pull() {
  local regfile="$TMPD/registry.json"
  [ -z "$targets" ] && { echo "至少给一个目标" >&2; return 2; }
  case "$mode" in
    merge|replace) ;;
    *) echo "必须显式给出 --mode=merge 或 --mode=replace（不替你猜）" >&2; return 2 ;;
  esac
  case "$type" in black|white|all) ;; *) echo "--type 只能是 black/white/all" >&2; return 2 ;; esac

  echo "=== 拉取聚合索引 ==="
  load_registry "$registry_url" "$regfile" || { echo "索引拉取失败"; return 5; }
  reg_prepare "$regfile"
  echo "导入方式: $([ "$mode" = merge ] && echo 合并（原有规则保留） || echo 覆盖（原有规则被替换，自动备份）)"
  echo "规则类型: $type"
  echo

  local mb="$TMPD/m.black" mw="$TMPD/m.white" nb=0 nw=0 got
  : >"$mb"; : >"$mw"

  collect >"$TMPD/plan.txt" 2>/dev/null
  sort -u "$TMPD/plan.txt" >"$TMPD/plan.sorted.txt"
  mv -f "$TMPD/plan.sorted.txt" "$TMPD/plan.txt"
  echo "=== 下载 ==="
  while IFS='|' read -r kind url; do
    [ -z "$url" ] && continue
    case "$type" in
      black) [ "$kind" != "black" ] && continue ;;
      white) [ "$kind" != "white" ] && continue ;;
    esac
    got=$(fetch_url "$url" "$TMPD/one.txt" && grep -v '^#' "$TMPD/one.txt" 2>/dev/null | grep -c . || echo 0)
    [ "$got" = "0" ] && continue
    grep -v '^#' "$TMPD/one.txt" 2>/dev/null | grep . >>"$TMPD/raw.$kind"
    case "$kind" in
      black) nb=$((nb + got)) ;;
      white) nw=$((nw + got)) ;;
    esac
    echo "  + $kind  $got 条  ${url##*/}"
  done <"$TMPD/plan.txt"

  [ -f "$TMPD/raw.black" ] && sort -u "$TMPD/raw.black" >"$mb"
  [ -f "$TMPD/raw.white" ] && sort -u "$TMPD/raw.white" >"$mw"

  local tb tw
  # 2026-11-30 修：原来写的是
  #   tb=$(grep -c . "$mb" 2>/dev/null || echo 0)
  # grep -c 在空文件上会输出 0 但退出码为 1，于是 || echo 0 再追加一个 0，
  # 变量变成 "0\n0"，日志里就成了「黑 10 / 白 0 换行 0」这种断行。
  # 改用显式判空，不再依赖退出码。
  if [ -s "$mb" ]; then tb=$(grep -c . "$mb" 2>/dev/null); else tb=0; fi
  if [ -s "$mw" ]; then tw=$(grep -c . "$mw" 2>/dev/null); else tw=0; fi
  case "$tb" in ''|*[!0-9]*) tb=0 ;; esac
  case "$tw" in ''|*[!0-9]*) tw=0 ;; esac
  echo
  echo "去重后: 黑 $tb 条 / 白 $tw 条"
  if [ "$tb" = "0" ] && [ "$tw" = "0" ]; then
    echo "没有拉到任何规则，本地文件未改动。"
    return 6
  fi

  # 危险路径校验
  local bad=""
  for f in "$mb" "$mw"; do
    [ -s "$f" ] || continue
    while IFS= read -r line; do
      [ -z "$line" ] && continue
      if [ "$f" = "$mw" ]; then
        # 白名单是"保护"语义，写 /data/adb/modules/<模块>/ 属于合法的模块自保条目。
        # 原来复用 is_dangerous_path 判黑名单的标准，把 /data/adb/* 一并拒掉，
        # 结果在线规则集只要带自保条目就永远导不进来（报"含危险路径 /data/adb/"）。
        # 白名单只拦根级与系统树，不拦 /data/adb/modules/<具体模块>。
        case "$line" in
        ''|'/'|'/data'|'/data/'|'/storage'|'/storage/'|'/sdcard'|'/sdcard/'|\
        '/system'|'/system/'|'/vendor'|'/vendor/'|'/product'|'/product/')
          bad="$line"; break 2 ;;
        esac
      else
        if is_dangerous_path "$line"; then bad="$line"; break 2; fi
      fi
    done <"$f"
  done
  if [ -n "$bad" ]; then
    echo "含危险路径，已拒绝：$bad"
    echo "本地文件未改动。"
    return 7
  fi

  # 备份
  local ts _bk
  ts=$(date +%Y%m%d-%H%M%S)
  mkdir -p "$path/backup" 2>/dev/null
  _bk=""
  [ -f "$Black_List" ] && _bk="$_bk blacklist.txt"
  [ -f "$White_List" ] && _bk="$_bk whitelist.txt"
  if [ -n "$_bk" ]; then
    $BB tar -czf "$path/backup/pre-fetch-$ts.tar.gz" -C "$path" $_bk 2>/dev/null \
      && echo "已备份: pre-fetch-$ts.tar.gz"
    # 保留最近 5 份 pre-fetch，避免反复导入堆积
    prune_backups 5 "$path/backup"
  fi

  apply_one "$mb" "$Black_List" "黑名单"
  apply_one "$mw" "$White_List" "白名单"

  logd "[fetch] 规则导入完成（$targets，$mode，黑 $tb / 白 $tw）"
  echo
  echo "完成。"
  return 0
}

apply_one() {
  local src="$1" target="$2" label="$3" before after added line head_keep work
  [ -s "$src" ] || return 0
  before=$(grep -v '^#' "$target" 2>/dev/null | grep -c .)

  # 关键：先在临时文件里拼好完整内容，最后用 mv 原子替换。
  # 原实现 replace 分支用 cp -f 直接覆盖目标，
  # 中途被 kill（超时、息屏冻结）会留下半成品 ——
  # 实测把 blacklist.txt 写成了 0 条。
  work="$TMPD/apply.$label.tmp"
  : >"$work" || return 1

  if [ "$mode" = "merge" ]; then
    # 合并：先抄现有内容，再追加不重复的新行
    [ -f "$target" ] && cat "$target" >"$work"
    added=0
    while IFS= read -r line; do
      [ -z "$line" ] && continue
      grep -qxF "$line" "$work" 2>/dev/null && continue
      printf '%s\n' "$line" >>"$work"
      added=$((added + 1))
    done <"$src"
  else
    # 覆盖：保留原文件头部注释，正文换成新规则
    [ -f "$target" ] && grep '^#' "$target" 2>/dev/null >"$work"
    cat "$src" >>"$work"
    added=-1
  fi

  # 白名单补自保条目（写进临时文件，不碰目标）
  if [ "$target" = "$White_List" ]; then
    for p in \
      /data/media/0/Android/RegularlyClean/ \
      /storage/emulated/0/Android/RegularlyClean/ \
      /data/adb/modules/RegularlyClean/; do
      grep -qxF "$p" "$work" 2>/dev/null || printf '%s\n' "$p" >>"$work"
    done
  fi

  {
    printf '\n# ---- 下载记录 ----\n'
    printf '# 目标: %s\n' "$targets"
    printf '# 时间: %s\n' "$(date '+%Y-%m-%d %H:%M')"
    printf '# 模式: %s\n' "$mode"
  } >>"$work"

  # 内容为空或异常时不覆盖目标
  if [ ! -s "$work" ]; then
    echo "$label: 生成内容为空，已中止（目标未改动）"
    rm -f "$work" 2>/dev/null
    return 1
  fi

  chmod 0666 "$work" 2>/dev/null
  # mv 在同一文件系统内是原子操作，要么全换、要么不动
  mv -f "$work" "$target" || { echo "$label: 写入失败"; rm -f "$work"; return 1; }

  if [ "$mode" = "merge" ]; then
    echo "$label: 合并完成（新增 $added 条，原有规则保留）"
  else
    echo "$label: 已整份替换（原有规则已丢弃，可从备份恢复）"
  fi

  after=$(grep -v '^#' "$target" 2>/dev/null | grep -c .)
  echo "$label: 现有 $( [ -z "$before" ] && echo 0 || echo "$before" ) -> $after 条有效规则"
}

# ---------- 自定义来源 ----------
do_sources() {
  mkdir -p "$SELF_DIR" 2>/dev/null
  echo "=== 内置来源 ==="
  echo "  $registry_url"
  echo
  echo "=== 自定义来源 ==="
  local any=n
  for f in "$SELF_DIR"/*.url; do
    [ -f "$f" ] || continue
    echo "  $(basename "$f" .url)  <-  $(cat "$f")"
    any=y
  done
  [ "$any" = "n" ] && echo "  （无）"
  echo
  echo "添加：rules_fetch.sh add-source <名称> <registry-url>"
  echo "删除：rules_fetch.sh del-source <名称>"
  echo
  echo "自定义来源里的规则与内置来源一样参与 list / show / pull，"
  echo "目标写成 author:<ID> 即可（ID 取自该来源 registry 的 authors[].id）。"
}

# ---------- 分发 ----------
# 每个分支的返回值要传出去：末尾不能再无条件 exit 0，
# 否则前端拿到的 errno 永远是 0，失败也当成功。
rc=0
case "$cmd" in
  list)       do_list   || rc=$? ;;
  show)       do_show   || rc=$? ;;
  pull)       do_pull   || rc=$? ;;
  sources)    do_sources || rc=$? ;;
  add-source)
    name="${targets%% *}"; url="${targets#* }"
    [ -z "$name" ] || [ -z "$url" ] || [ "$name" = "$url" ] && { echo "用法: add-source <名称> <registry-url>" >&2; exit 2; }
    mkdir -p "$SELF_DIR" 2>/dev/null
    printf '%s' "$url" >"$SELF_DIR/$name.url"
    echo "已添加来源: $name -> $url"
    ;;
  del-source)
    name="${targets%% *}"
    [ -z "$name" ] && { echo "用法: del-source <名称>" >&2; exit 2; }
    rm -f "$SELF_DIR/$name.url"
    echo "已删除来源: $name"
    ;;
esac
exit $rc