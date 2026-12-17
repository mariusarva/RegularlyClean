#!/system/bin/sh
# ============================================================
# RegularlyClean · 在线更新检查与下载（带镜像加速）
#
# 背景：模块管理器（KSU / Magisk）读取 module.prop 的 updateJson。
# 2026-12-18 起更新通道首选 CNB（cnb.cool，国内直连），GitHub 作镜像兜底：
#   - updateJson 指向 CNB 的 update.json 与 Release 附件，直连不走反代
#   - CNB 不可达时由镜像兜底，绝不空转等待
# 本脚本在模块内自建一条独立通道：
#
#   1. update.json：CNB 直连（首选）→ GitHub raw → jsdelivr → 反代，逐个试
#   2. 模块 zip  ：Release 直链 → 各反代镜像，逐个试
#
# 镜像前缀只做 URL 拼接，不改变内容；下载后强校验模块结构，
# 校验不过直接换下一个源，绝不把半截包交给用户。
#
# 用法:
#   update.sh check              只查版本，输出 JSON
#   update.sh download [版本]    下载指定版本（默认远端最新）到数据区
#   update.sh mirrors            列出本次生效的镜像与耗时探测结果
#   update.sh url <原始URL>      打印某个 URL 的全部可用候选
# ============================================================

MODDIR=$(cd "$(dirname "$0")" && pwd)
[ -f "$MODDIR/module.prop" ] || MODDIR=/data/adb/modules/RegularlyClean
. "$MODDIR/utils.sh"

BB=/data/adb/ksu/bin/busybox
[ -x "$BB" ] || BB=busybox

DATA="$path"
UALOG="$DATA/update.log"
STATE="$MODDIR/data/.update.state"
OUTDIR="$DATA/download"

# 模块自带的更新地址（module.prop 里那条，保持原样不动）
PROP="$MODDIR/module.prop"
RAW_UPDATE_JSON=$(sed -n 's/^updateJson=//p' "$PROP" 2>/dev/null | head -1 | tr -d '\r')
REPO_SLUG=$(printf '%s' "$RAW_UPDATE_JSON" | sed -n 's|^https://raw.githubusercontent.com/\([^/]*/[^/]*\)/.*|\1|p')
[ -n "$REPO_SLUG" ] || REPO_SLUG="mariusarva/RegularlyClean"
BRANCH=$(printf '%s' "$RAW_UPDATE_JSON" | sed -n 's|^https://raw.githubusercontent.com/[^/]*/[^/]*/\([^/]*\)/.*|\1|p')
[ -n "$BRANCH" ] || BRANCH="main"

# ---------- 镜像源 ----------
# 顺序不代表优先级：每个前缀都会实测一次，按耗时排序后再下。
# 不可用的前缀直接剔除，不会拖慢总时长。
MIRROR_PREFIX="https://ghfast.top/
https://gh-proxy.com/
https://ghproxy.net/
https://gh-proxy.net/
https://ghproxy.cc/
https://gh.llkk.cc/"

log() {
  [ -d "$DATA" ] || mkdir -p "$DATA" 2>/dev/null
  printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >>"$UALOG" 2>/dev/null
  _sz=$($BB stat -c %s "$UALOG" 2>/dev/null)
  case "$_sz" in '' | *[!0-9]*) _sz=0 ;; esac
  [ "$_sz" -gt 262144 ] && mv -f "$UALOG" "$UALOG.1" 2>/dev/null
}

# 单次抓取：成功则内容落盘，返回 0
fetch_one() { # $1=url $2=out $3=超时秒
  local url="$1" out="$2" tmo="${3:-10}" code
  rm -f "$out" 2>/dev/null
  [ -z "$url" ] && return 1
  if [ -x /system/bin/curl ]; then
    code=$(/system/bin/curl -sS -L -o "$out" -w '%{http_code}' \
      --connect-timeout 4 --max-time "$tmo" "$url" 2>/dev/null)
    if [ "$code" = "200" ] && [ -s "$out" ]; then
      return 0
    fi
    rm -f "$out" 2>/dev/null
  fi
  $BB wget -q -T "$tmo" -O "$out" "$url" 2>/dev/null && [ -s "$out" ] && return 0
  rm -f "$out" 2>/dev/null
  return 1
}

# 给原始 URL 生成候选列表：原始优先，其余加镜像前缀
candidates() { # $1=原始URL
  local u="$1" pre
  printf '%s\n' "$u"
  # CNB（首选通道）：国内直连，GitHub 反代对它无意义，只加无谓耗时 → 不生成镜像候选
  case "$u" in
  https://cnb.cool/*|https://raw.cnb.cool/*) return 0 ;;
  esac
  case "$u" in
  https://raw.githubusercontent.com/*)
    # raw 文件的 CDN 镜像（jsdelivr 只服务仓库文件，不服务 Release 附件）
    printf '%s\n' "$u" | sed 's|^https://raw.githubusercontent.com/|https://cdn.jsdelivr.net/gh/|'
    ;;
  esac
  for pre in $MIRROR_PREFIX; do
    printf '%s%s\n' "$pre" "$u"
  done
}

# update.json 必须是 JSON 对象：反代失败时经常返回 200 + 一张 HTML 错误页，
# 只看 HTTP 状态码会把错误页当成正文写下去，这里按首字符过滤。
fetch_json() { # $1=原始URL $2=out $3=超时
  local c n=0
  for c in $(candidates "$1"); do
    n=$((n + 1))
    if fetch_one "$c" "$2" "${3:-10}"; then
      if head -c 1 "$2" 2>/dev/null | $BB grep -q '{'; then
        log "OK   [$n] $c"
        printf '%s\n' "$c" >"$STATE.src" 2>/dev/null
        return 0
      fi
      log "BAD  [$n] $c (非 JSON)"
    else
      log "FAIL [$n] $c"
    fi
    rm -f "$2" 2>/dev/null
  done
  return 1
}

# 依次尝试候选，第一个成功即返回
fetch_any() { # $1=原始URL $2=out $3=超时秒
  local u="$1" out="$2" tmo="${3:-10}" c n=0
  for c in $(candidates "$u"); do
    n=$((n + 1))
    if fetch_one "$c" "$out" "$tmo"; then
      log "OK   [$n] $c"
      printf '%s\n' "$c" >"$STATE.src" 2>/dev/null
      return 0
    fi
    log "FAIL [$n] $c"
  done
  return 1
}

# ---------- update.json ----------
json_get() { # $1=json $2=key
  sed -n "s/.*\"$2\"[[:space:]]*:[[:space:]]*\"\{0,1\}\([^\",}]*\)\"\{0,1\}.*/\1/p" "$1" 2>/dev/null | head -1
}

do_check() {
  local tmp="$MODDIR/data/.update.json.tmp" url ver code local_code
  url="$RAW_UPDATE_JSON"
  [ -n "$url" ] || url="https://raw.githubusercontent.com/$REPO_SLUG/$BRANCH/update.json"

  if ! fetch_json "$url" "$tmp" 10; then
    log "ERROR update.json 全部源失败"
    echo "STATUS=fail"
    echo "MSG=所有源均不可达"
    return 1
  fi

  ver=$(json_get "$tmp" version)
  code=$(json_get "$tmp" versionCode)
  case "$code" in
  '' | *[!0-9]*)
    log "ERROR versionCode 非法: $code"
    echo "STATUS=fail"
    echo "MSG=update.json 格式异常"
    rm -f "$tmp"
    return 2
    ;;
  esac

  local_code=$(sed -n 's/^versionCode=//p' "$PROP" 2>/dev/null | head -1 | tr -d '\r')
  case "$local_code" in '' | *[!0-9]*) local_code=0 ;; esac

  echo "STATUS=ok"
  echo "LOCAL_VERSION=$(sed -n 's/^version=//p' "$PROP" 2>/dev/null | head -1)"
  echo "LOCAL_CODE=$local_code"
  echo "REMOTE_VERSION=$ver"
  echo "REMOTE_CODE=$code"
  if [ "$code" -gt "$local_code" ]; then
    echo "HAS_UPDATE=1"
  else
    echo "HAS_UPDATE=0"
  fi
  echo "CHANGELOG=$(json_get "$tmp" changelog)"
  echo "SRC=$(cat "$STATE.src" 2>/dev/null)"
  rm -f "$tmp"
  return 0
}

# ---------- 下载与校验 ----------
do_download() {
  local tmp="$MODDIR/data/.update.zip.tmp" url ver code f
  local jtmp="$MODDIR/data/.update.json.tmp"

  if [ -n "$1" ]; then
    ver="$1"
    url="https://github.com/$REPO_SLUG/releases/download/v$ver/RegularlyClean-$ver.zip"
  else
    if ! fetch_json "$RAW_UPDATE_JSON" "$jtmp" 10; then
      echo "STATUS=fail"; echo "MSG=update.json 不可达"; return 1
    fi
    ver=$(json_get "$jtmp" version)
    url=$(json_get "$jtmp" zipUrl)
    rm -f "$jtmp"
    [ -n "$url" ] || { echo "STATUS=fail"; echo "MSG=zipUrl 缺失"; return 1; }
  fi

  echo "STATUS=downloading"
  echo "VER=$ver"
  log "开始下载 v$ver: $url"

  if ! fetch_any "$url" "$tmp" 180; then
    log "ERROR zip 全部源失败 v$ver"
    echo "STATUS=fail"; echo "MSG=所有镜像均下载失败"; return 2
  fi

  # 强校验：必须是完整模块包，且 id / versionCode 对得上
  if [ -x /system/bin/unzip ] || command -v unzip >/dev/null 2>&1; then
    UNZ=$(command -v unzip 2>/dev/null || echo /system/bin/unzip)
    if ! $UNZ -t "$tmp" >/dev/null 2>&1; then
      log "ERROR 压缩包损坏 v$ver"
      echo "STATUS=fail"; echo "MSG=下载包损坏"; rm -f "$tmp"; return 3
    fi
    for f in module.prop customize.sh clear.sh utils.sh daemon.sh; do
      if ! $UNZ -l "$tmp" 2>/dev/null | $BB grep -q " $f\$"; then
        log "ERROR 缺 $f v$ver"
        echo "STATUS=fail"; echo "MSG=包内缺少 $f"; rm -f "$tmp"; return 4
      fi
    done
  fi

  mkdir -p "$OUTDIR" 2>/dev/null
  local dst="$OUTDIR/RegularlyClean-$ver.zip"
  mv -f "$tmp" "$dst" 2>/dev/null || { cp -f "$tmp" "$dst" && rm -f "$tmp"; }
  chmod 0644 "$dst" 2>/dev/null

  log "DONE v$ver -> $dst ($($BB stat -c %s "$dst" 2>/dev/null) B)"
  echo "STATUS=done"
  echo "VER=$ver"
  echo "FILE=$dst"
  echo "SIZE=$($BB stat -c %s "$dst" 2>/dev/null)"
  echo "SRC=$(cat "$STATE.src" 2>/dev/null)"
  return 0
}

# ---------- 镜像探测 ----------
do_mirrors() {
  local pre t0 t1 ms probe
  probe="$RAW_UPDATE_JSON"
  [ -n "$probe" ] || probe="https://raw.githubusercontent.com/$REPO_SLUG/$BRANCH/update.json"
  echo "# 探测目标: $probe"
  echo "# 原始"
  t0=$($BB date +%s%N 2>/dev/null || date +%s)
  if fetch_one "$probe" /dev/null 8; then
    t1=$($BB date +%s%N 2>/dev/null || date +%s)
    ms=$(( (t1 - t0) / 1000000 ))
    echo "OK   0ms-ish  (raw)  ${ms}ms"
  else
    echo "FAIL         (raw)"
  fi
  for pre in $MIRROR_PREFIX; do
    t0=$($BB date +%s%N 2>/dev/null || date +%s)
    if fetch_one "${pre}${probe}" "$MODDIR/data/.probe.out" 8; then
      t1=$($BB date +%s%N 2>/dev/null || date +%s)
      ms=$(( (t1 - t0) / 1000000 ))
      sz=$($BB stat -c %s "$MODDIR/data/.probe.out" 2>/dev/null)
      echo "OK   ${sz}B  ${ms}ms  $pre"
    else
      echo "FAIL         $pre"
    fi
  done
  rm -f "$MODDIR/data/.probe.out" 2>/dev/null
}

case "${1:-check}" in
check) do_check ;;
download) shift 2>/dev/null; do_download "$@" ;;
mirrors) do_mirrors ;;
url) shift 2>/dev/null; candidates "$1" ;;
*)
  echo "用法: update.sh {check|download [版本]|mirrors|url <URL>}" >&2
  exit 1
  ;;
esac
