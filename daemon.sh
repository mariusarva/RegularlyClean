#!/system/bin/sh
# ============================================================
# RegularlyClean · 守护进程（shell 实现）
#
# 替代原 C 二进制 RegularlyClean，功能对齐，开销大幅下降：
#   1. 前台应用检测改读 /dev/cpuset/top-app/cgroup.procs（约 9ms/轮，零 su 调用）
#      原实现每轮对每个包名执行 su -c "dumpsys window | grep ... | grep ..."，
#      单轮拉起约 5 个进程，c_while=10 时日均约 1.7 万次 su、8 万个短命进程。
#   2. 循环计时改为墙钟补偿：原 C 版 bl sleep 后不检查返回值，
#      被 SIGCONT 等信号中断会提前返回，低电量下系统频繁冻结/解冻时退化为空转。
#   3. 配置项与 C 版完全兼容（c_while / c_clear_sleep / clear_mod /
#      clear_only_once / manager_control / clear），切换无需改 config.ini。
# ============================================================

# 启动即迁出可冻结 cgroup（HyperOS 整组冻结 apps/uid_<n> 会连坐守护）
echo $$ >/sys/fs/cgroup/system/cgroup.procs 2>/dev/null

MODDIR=$(cd "$(dirname "$0")" && pwd)
. "$MODDIR/utils.sh"

DATA="$path"
CFG="$DATA/config.ini"

# clear.sh 外层兜底：内部 toybox tr 仍可能异常时避免整条清理链挂死
CLEAR_TIMEOUT=""
command -v timeout >/dev/null 2>&1 && CLEAR_TIMEOUT="timeout 120"

cfg() { sed -n "s/^$1=//p" "$CFG" 2>/dev/null | head -1 | tr -d '\r'; }

C_WHILE=$(cfg c_while)
case "$C_WHILE" in '' | *[!0-9]*) C_WHILE=5 ;; esac
[ "$C_WHILE" -lt 1 ] 2>/dev/null && C_WHILE=1

C_SLEEP=$(cfg c_clear_sleep)
case "$C_SLEEP" in '' | *[!0-9]*) C_SLEEP=120 ;; esac

CLEAR_MOD=$(cfg clear_mod)
ONLY_ONCE=$(cfg clear_only_once)
MGR=$(cfg manager_control)

# clear="..." 多行包名列表
PKGS=$(sed -n '/^clear="/,/^"$/p' "$CFG" 2>/dev/null | sed '1d;$d' | tr -d ' \t\r"' | grep -v '^$')

logd "[I] --守护启动(shell) c_while=${C_WHILE}s clear_sleep=${C_SLEEP}s clear_mod=${CLEAR_MOD} only_once=${ONLY_ONCE} pkgs=[$(echo $PKGS)]"

# 前台应用检测：读 top-app cpuset，再按 oom_score_adj 过滤
# 只认 oom_score_adj == 0 的进程：top-app 组里还混着 adj=-1000 的持久守护
# （如 bin.mt.plus 的 mtio daemon）和 adj=100 的可见进程，不做这层过滤会持续误判。
# 全部用 shell 内建 read，不 fork cat/tr：tgid 行数 × 2 次 fork 会让单轮开销涨到 190ms。
top_app_hit() {
  local f pid cl want adj
  for f in /dev/cpuset/top-app/cgroup.procs /sys/fs/cgroup/cpuset/top-app/cgroup.procs; do
    [ -r "$f" ] || continue
    while read -r pid; do
      [ -n "$pid" ] || continue
      adj=""
      { read -r adj <"/proc/$pid/oom_score_adj"; } 2>/dev/null
      [ "$adj" = "0" ] || continue
      cl=""
      { read -r cl <"/proc/$pid/cmdline"; } 2>/dev/null
      [ -n "$cl" ] || continue
      # 收紧匹配：cmdline 首段必须等于包名或 "<包名>:<子进程>"，
      # 避免把命令行里恰好带包名字样的 shell 进程误判成前台。
      for want in $PKGS; do
        case "$cl" in
        "$want" | "$want":*)
          printf '%s\n' "$want"
          return 0
          ;;
        esac
      done
    done <"$f"
    return 1
  done
  return 1
}

# 墙钟秒（读 /proc/uptime，不 fork date）
now_s() {
  local u
  { read -r u _ </proc/uptime; } 2>/dev/null
  printf '%s\n' "${u%%.*}"
}

last_clear=0
last_fg=""
cleared=0

while :; do
  { read -r _up _ </proc/uptime; } 2>/dev/null
  round_start=${_up%%.*}

  # 管理器停用模块 → 退出，等下次开机 service.sh 重新判断
  if [ "$MGR" = "y" ] && [ -f "$MODDIR/disable" ]; then
    logd "[Stop] --检测到 disable，守护退出"
    exit 0
  fi

  if [ -f "$MODDIR/data/pause" ]; then
    :
  elif [ "$CLEAR_MOD" != "y" ]; then
    :
  else
    fg=$(top_app_hit)
    if [ -n "$fg" ]; then
      { read -r _up2 _ </proc/uptime; } 2>/dev/null
      now=${_up2%%.*}
      if [ "$ONLY_ONCE" = "y" ] && [ "$cleared" = "1" ] && [ "$fg" = "$last_fg" ]; then
        : # 同一前台会话已清理过
      elif [ $((now - last_clear)) -ge "$C_SLEEP" ]; then
        logd "[I] --应用: $fg 进入前台，触发清理"
        $CLEAR_TIMEOUT sh "$MODDIR/clear.sh" >/dev/null 2>&1 &
        last_clear=$now
        last_fg="$fg"
        cleared=1
      fi
    else
      cleared=0
      last_fg=""
    fi
  fi

  # 墙钟补偿：即使 sleep 被信号中断，也补足到 c_while，不会加速空转
  while :; do
    { read -r _up3 _ </proc/uptime; } 2>/dev/null
    el=$((${_up3%%.*} - round_start))
    [ "$el" -ge "$C_WHILE" ] && break
    sleep $((C_WHILE - el))
  done
done
