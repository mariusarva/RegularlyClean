#!/system/bin/sh
# ============================================================
# RegularlyClean · 操作按钮（KSU/Magisk 模块卡片上的「操作」）
# 一键切换 暂停 / 恢复，不需要进 WebUI
# ============================================================

MODDIR=$(cd "$(dirname "$0")" && pwd)
[ -d "$MODDIR" ] || MODDIR=/data/adb/modules/RegularlyClean
DATA=/data/media/0/Android/RegularlyClean
FLAG="$MODDIR/data/pause"
PROP="$MODDIR/module.prop"
LOG="$DATA/log.txt"

logd() { echo "[$(date '+%g/%m/%d %H:%M')] | $1" >> "$LOG"; }
setdesc() { sed -i "/^description=/c description=$1" "$PROP"; }

mkdir -p "$MODDIR/data"

if [ -f "$FLAG" ]; then
  rm -f "$FLAG"
  setdesc "CROND: [ 已恢复运行，等待下次清理 ]"
  logd "[pause] 已手动恢复清理"
  echo "✅ 已恢复清理"
  echo "下次定时到点即正常执行；也可以回 WebUI 点「立即清理」。"
else
  printf 'at=%s\n' "$(date '+%Y-%m-%d %H:%M')" > "$FLAG"
  setdesc "CROND: [ 已暂停 · 再点一次操作恢复 ]"
  logd "[pause] 已手动暂停清理"
  echo "⏸ 已暂停清理"
  echo "定时清理与打开 APP 触发的清理都会跳过；日志轮转照常。"
  echo "再点一次「操作」即恢复。"
fi

echo
echo "当前状态: $([ -f "$FLAG" ] && echo 暂停中 || echo 运行中)"
echo "暂停标记: $FLAG"
