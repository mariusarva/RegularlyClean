#!/system/bin/sh
# ============================================================
# RegularlyClean · 初始化
# 2026-12-18 改：定时清理已移除，不再启动 crond。
# APP 触发守护由 service.sh 直接 setsid 拉起，本脚本只做
# 目录/权限/规则文件初始化。
# ============================================================
MODDIR=$(cd "$(dirname "$0")" && pwd)

. "$MODDIR"/utils.sh

# 模块安装\/升级后 data\/ 可能整体不存在
mkdir -p "$MODDIR/data/regularly.d" "$MODDIR/data/whitelist" "$MODDIR/data/date" 2>/dev/null
fix_perms

logd "初始化完成！"

# 清空历史定时规则，确保旧 crond 被误拉起时也无任务可执行
: >"$MODDIR/data/regularly.d/root" 2>/dev/null
: >"$MODDIR/data/crond_data" 2>/dev/null

return 0 2>/dev/null || exit 0
