#!/system/bin/sh
# ============================================================
# RegularlyClean · 守护重建脚本（原 create_crond.sh）
# 2026-12-18 改：移除 crond 定时，只保留 APP 触发守护。
# 同时把自身迁出可被冻结的 cgroup，根治 WebUI 操作卡死。
# 保留原文件名，webui.sh 的 apply / restore 调用无需改动。
# ============================================================

# —— 冻结根治：先把自己迁到 /system cgroup ——
echo $$ >/sys/fs/cgroup/system/cgroup.procs 2>/dev/null

path=${0%\/*}
path=$(dirname "$path")

if [ -f "$path/module_path" ]; then
  module_path=$(cat "$path/module_path" 2>/dev/null)
else
  echo "-[!]: 未安装主模块！"
  exit 1
fi
MODDIR=$module_path
. "$MODDIR/utils.sh"
config=$path/config.ini

mkdir -p "$MODDIR/data/whitelist" "$MODDIR/data/date" 2>/dev/null
fix_perms 2>/dev/null

# ---------- 读 config ----------
if [ -f "$config" ]; then
  . "$config" || { echo "- [!]: 文件读取异常，请审查(config.ini)文件内容！"; exit 1; }
else
  echo "- [!]: 缺少$config文件"
  exit 1
fi

# 校验：保留原有校验，确保配置仍合法
case "$bigfile_auto_skip" in
y|n) echo "- [i]: 填写正确 | bigfile_auto_skip=$bigfile_auto_skip" ;;
*) echo "- [!]: 填写错误 | bigfile_auto_skip=$bigfile_auto_skip | 请填写y或n"; exit 1 ;;
esac
if [ "$bigfile_auto_skip" = "y" ]; then
  if [ "$bigfile_mb" -gt 0 ] 2>/dev/null; then
    echo "- [i]: 填写正确 | bigfile_mb=$bigfile_mb"
  else
    echo "- [!]: 填写错误 | bigfile_mb=$bigfile_mb | 请大于0"; exit 1
  fi
fi
case "$clear_mod" in
y|n) echo "- [i]: 填写正确 | clear_mod=$clear_mod" ;;
*) echo "- [!]: 填写错误 | clear_mod=$clear_mod | 请填写y或n"; exit 1 ;;
esac

# ---------- 清空定时规则（不再生成 crond 任务）----------
mkdir -p "$MODDIR/data/regularly.d" 2>/dev/null
: >"$MODDIR/data/regularly.d/root" 2>/dev/null
echo "- [i]: 定时清理已停用，crontab 规则已清空"

# ---------- 重启 APP 触发守护 ----------
restart_daemon() {
  local p i=0
  for p in $(list_daemon_pids); do
    echo "- [i]: 停止旧守护 | pid: $p"
    kill -9 "$p" 2>/dev/null
  done
  while [ -n "$(list_daemon_pids)" ] && [ "$i" -lt 20 ]; do sleep 0.1; i=$((i+1)); done
  if [ -f "$MODDIR/daemon.sh" ]; then
    ( cd / && setsid sh "$MODDIR/daemon.sh" </dev/null >/dev/null 2>&1 & )
  elif [ -x "$MODDIR/RegularlyClean" ]; then
    ( cd / && setsid "$MODDIR/RegularlyClean" </dev/null >/dev/null 2>&1 & )
  fi
  i=0
  while [ -z "$(list_daemon_pids)" ] && [ "$i" -lt 20 ]; do sleep 0.1; i=$((i+1)); done
  echo "- [i]: APP 触发守护已重启 | pid: $(list_daemon_pids | tr '\n' ' ')"
}
restart_daemon

# ---------- 迁出可冻结 cgroup ----------
unfreeze_module_procs
for p in $(list_daemon_pids); do unfreeze_pid "$p"; done

# 顺手清一次
if [ -f "$MODDIR/clear.sh" ]; then
  sh "$MODDIR/clear.sh" >/dev/null 2>&1
  echo "- [i]: 已执行一次清理"
fi

echo "- [i]: 全部完成（仅 APP 触发模式）"
exit 0
