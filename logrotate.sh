#!/system/bin/sh
# ============================================================
# RegularlyClean · 日志轮转
# 触发条件（任一满足）：
#   1) log.txt 行数 > log_keep_lines
#   2) log.txt 大小 > log_max_kb（KB）
# 处理方式：保留最近 log_keep_lines 行；若仍超过大小上限，再按字节裁尾。
# 写入用「截断原文件」而非替换 inode，正在追加写的进程不会断。
# 用法：logrotate.sh [--force]
#   --force 忽略 log_auto 开关，强制按阈值轮转一次（WebUI 手动按钮用）
# ============================================================

DATA=/data/media/0/Android/RegularlyClean
LOG="$DATA/log.txt"
CFG="$DATA/config.ini"
BB=/data/adb/ksu/bin/busybox
[ -x "$BB" ] || BB=busybox

val() { sed -n "s/^$1=//p" "$CFG" 2>/dev/null | head -1 | tr -d '\r'; }
num() { case "$1" in ''|*[!0-9]*) echo "$2" ;; *) echo "$1" ;; esac; }

[ -f "$LOG" ] || exit 0

force=0
[ "$1" = "--force" ] && force=1
auto=$(val log_auto)
[ -z "$auto" ] && auto=y
[ "$auto" = "y" ] || [ "$force" = "1" ] || exit 0

maxkb=$(num "$(val log_max_kb)" 512)
keep=$(num "$(val log_keep_lines)" 500)
[ "$maxkb" -lt 8 ] && maxkb=8
[ "$keep" -lt 20 ] && keep=20

size=$($BB wc -c < "$LOG" | tr -dc 0-9)
lines=$($BB wc -l < "$LOG" | tr -dc 0-9)
[ -z "$size" ] && exit 0
[ -z "$lines" ] && lines=0

over=0
[ "$size" -gt $((maxkb * 1024)) ] && over=1
[ "$lines" -gt "$keep" ] && over=1
[ "$over" = "0" ] && exit 0

TMP="$DATA/.logrotate.$$"
$BB tail -n "$keep" "$LOG" > "$TMP" 2>/dev/null || { rm -f "$TMP"; exit 1; }

# 行数达标但单行很长时，再按字节裁尾，保证不超上限
sz2=$($BB wc -c < "$TMP" | tr -dc 0-9)
if [ -n "$sz2" ] && [ "$sz2" -gt $((maxkb * 1024)) ]; then
  $BB tail -c $((maxkb * 1024)) "$TMP" > "$TMP.2" 2>/dev/null && mv -f "$TMP.2" "$TMP"
fi

kept=$($BB wc -l < "$TMP" | tr -dc 0-9)
[ -z "$kept" ] && kept=0
marker="[$(date '+%g/%m/%d %H:%M')] | [rotate] 日志超过阈值（${lines} 行 / $((size / 1024)) KB，上限 ${keep} 行 / ${maxkb} KB），已保留最近 ${kept} 行"
printf '%s\n' "$marker" > "$TMP.head"
cat "$TMP.head" "$TMP" > "$TMP.all" 2>/dev/null || cp -f "$TMP" "$TMP.all"

# 原地截断写入，保持 inode 不变
cat "$TMP.all" > "$LOG"
rm -f "$TMP" "$TMP".* "$TMP"
echo "rotated lines=$lines size=$size keep=$keep maxkb=$maxkb"
exit 0
