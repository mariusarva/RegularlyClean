#!/system/bin/sh
# ============================================================
# RegularlyClean · 安装脚本（KernelSU / APatch / Magisk 通用）
# 首次安装时初始化数据区，升级时保留用户配置
# ============================================================

SKIPUNZIP=0

# 版本号从 module.prop 读，不写死。
# 原来硬编码 7.2.1（上游版本），装上 1.1 的包也打印 7.2.1，
# 让人误以为装错了版本。
_VER=$(grep -E '^version=' "$MODPATH/module.prop" 2>/dev/null | cut -d= -f2)
[ -z "$_VER" ] && _VER="未知"
ui_print "- RegularlyClean 定时清理 $_VER"
ui_print "- 作者: 焕晨HChen | 修改 Mari0us"

DATA=/data/media/0/Android/RegularlyClean

# 数据区：首次安装才建，升级不动
if [ ! -d "$DATA" ]; then
  ui_print "- 首次安装，初始化数据目录"
  mkdir -p "$DATA/backup" "$DATA/scheduled_tasks"
else
  ui_print "- 已存在数据目录，保留现有配置"
fi

# 模块运行数据目录：必须在安装时就建好。
# 2026-11-30 修复：之前打包排除了 data/，装完目录不存在，
# clear.sh 的锁目录 mkdir 因父目录缺失恒失败，导致清理永远跳过。
mkdir -p "$MODPATH/data/regularly.d" "$MODPATH/data/whitelist" "$MODPATH/data/date" 2>/dev/null
# 权限收紧：安装时不再 0777，避免任意应用改写清理范围
find "$MODPATH/data" -type d -exec chmod 0755 {} + 2>/dev/null
find "$MODPATH/data" -type f -exec chmod 0644 {} + 2>/dev/null

# 首次安装生成默认配置（2026-11-30 分发修复）
# 原版只在数据区不存在时建空目录，不生成任何配置文件，后果：
#   缺 config.ini    -> clear.sh 直接 exit 1，一轮都不跑（看起来"装了但不动"）
#   缺 whitelist.txt -> 白名单判定全空，最后一道保险不存在
#   缺 blacklist.txt -> 没有任何清理目标
# 给自己用没事（数据区早就有），给别人全新安装必须补齐。
if [ ! -f "$DATA/config.ini" ]; then
  ui_print "- 生成默认 config.ini"
  cat >"$DATA/config.ini" <<'RC_DEFAULT_CFG'
# 定时每多少分钟运行一次 (必填: 数字1到60)
# 示例 (意思时每隔10分钟执行一次)
# minute=10
minute=60

# 模块运行范围
# 注意: 这里没有24点，只有0到23点，不要填错咯!
# 示例 (意思时在7-23点间运行)
# what_time=1-23
what_time=1-23

# 定时每隔几天运行一次
# 只可以填一个数字。(范围限制：1-31)
# 示例 (意思是每隔三天执行一次)
# what_day=
what_day=1

# 面具/KSU端控制功能。
# 可以在管理器端控制模块是否运行。
manager_control=y

# APP监测功能。
# 打开此功能后，当你打开指定APP就会触发清理。
# 默认包名为MT管理器，打开MT管理器即可自动清理文件，主打眼不见心不烦。

# 是否开启APP监测功能。
clear_mod=y

# 处于目标APP中只清理一次。
clear_only_once=n

# 监测APP的包名，每行一个写在"号内部。
# 请不要动"号！
clear="
bin.mt.plus
bin.mt.plus.canary
"

# 大文件跳过模式 (安全模式)
# 防止设置黑名单路径时删除可能的个人文件。
bigfile_auto_skip=n

# 当文件超过这个大小时会自动跳过清理，单位是MB。
bigfile_mb=20

# C 程序 Debug 模式。
# 正常情况不需要开启。
c_debug=n

# 调试功能。
# 一般情况不需要调整。

# 守护进程积极性。
# 每次循环间隔时间(秒)。越小越灵敏，但前台检测次数也越多。
# 默认 30：日均约 2880 次检测（改版后单次约 1.9ms，无 fork 无 su）。
c_while=30

# 在目标APP内两次清理之间的最小间隔(秒)。
# 原默认 4 秒与 c_while=5 配合时，几乎每轮轮询都会触发一次清理，
# 单次 clear.sh 会 fork 数十个进程，是低电量下进程堆积的主要来源。
c_clear_sleep=120
# 日志自动轮转 (y/n)
# 每次清理前检查 log.txt，超过下面任一阈值就自动裁剪。
log_auto=y

# 日志保留行数上限。
log_keep_lines=3000

# 日志文件大小上限，单位 KB。
log_max_kb=2048

# 锁文件保护 (y/n)
# 自动匹配规则时跳过 .lock/.lck/.pid 文件。
# 这类文件是应用并发控制的标志，应用运行时删掉可能造成状态不一致。
auto_keep_lock=y
# ---------- 在线规则（黑名单 / 白名单远程下载） ----------
# 是否允许从网络拉取名单（y/n）
rules_online=y

# 黑名单远程地址，留空则不启用
rules_url_black=https://raw.githubusercontent.com/mariusarva/RegularlyClean/main/rules/mariusarva-blacklist.txt

# 白名单远程地址，留空则不启用
rules_url_white=https://raw.githubusercontent.com/mariusarva/RegularlyClean/main/rules/mariusarva-whitelist.txt

# 拉取模式
#   replace = 整份替换（白名单会强制补模块自保条目）
#   merge   = 合并到现有名单，已存在的行跳过
rules_mode=replace

# 远程规则最少有效行数，低于该值视为下载异常，拒绝写入
rules_min_lines=5

# 规则集聚合索引地址（rules/registry.json，上传人 × APP 双维度）
# 注意：不是 rules/index.json。旧清单只有 1KB 规则集列表，
# 本版脚本需要 registry.json，指错会导致 APP 列表为空。
rules_registry=https://raw.githubusercontent.com/mariusarva/RegularlyClean/main/rules/registry.json

# 上传入口开关（y = WebUI 显示上传按钮；n = 只保留在线拉取）
upload_enabled=n

# ---------- 规则上传（导出到 GitHub Gist） ----------
# GitHub Personal Access Token，勾选 gist 权限。留空走匿名 gist。
upload_token=
# 上传可见性：y = 公开，n = 私有
upload_public=y
# 上传者标识，留空则自动取 GitHub 用户名（需要 upload_token）
upload_name=

# 上传后端：gist = 上传到 Gist（只勾 gist 权限即可）
#           repo = 提交到仓库 rules/authors/<ID>/（需 repo 权限，别人能按 APP 挑）
upload_backend=gist

# repo 后端使用的仓库（owner/name），仅 upload_backend=repo 时生效
upload_repo=mariusarva/RegularlyClean
RC_DEFAULT_CFG
fi

if [ ! -f "$DATA/blacklist.txt" ]; then
  ui_print "- 生成默认黑名单（11 条缓存规则，可自行增删）"
  cat >"$DATA/blacklist.txt" <<'RC_DEFAULT_BL'
# ============================================================
# RegularlyClean 黑名单（默认规则）
# 语法：
#   /path/to/dir/&*   清空该目录下的全部子项
#   /path/to/dir      删除整个目录
#   行内 * 匹配任意名称，只能出现在末尾
#   以 # 开头为注释
# 下面只碰 cache / code_cache / 系统日志，
# 不碰 files / databases / shared_prefs，也不碰个人文件目录
# ============================================================

# ---------- 应用缓存与编译缓存（全应用通配） ----------
/data/data/*/cache/&*
/data/data/*/code_cache/&*
/data/user/0/*/cache/&*
/data/user/0/*/code_cache/&*
/data/user_de/0/*/cache/&*
/data/user_de/0/*/code_cache/&*

# ---------- 外部存储应用缓存 ----------
/storage/emulated/0/Android/data/*/cache/&*
/storage/emulated/0/Android/data/*/code_cache/&*

# ---------- 系统日志与崩溃报告 ----------
/data/log/&*
/data/system/dropbox/&*
/data/cache/&*

# 说明：
#   QQ 表情缓存、Eta 运行时目录、风控指纹目录（app_turingdfp）
#   在 clear.sh 内是硬编码保护，上面这些通配规则清不到它们。
#   /data/cache/backup、backup_stage、recovery 在默认白名单里，
#   也不会被 /data/cache/&* 清掉。
# 想更激进就把 cache 换成 files，但那是应用数据，自己判断。
RC_DEFAULT_BL
fi

if [ ! -f "$DATA/whitelist.txt" ]; then
  ui_print "- 生成默认白名单（模块自保 + 个人数据目录）"
  cat >"$DATA/whitelist.txt" <<'RC_DEFAULT_WL'
# ============================================================
# RegularlyClean 白名单
# 这里列出的路径永不被清理，整棵子树保护
# 白名单只保护它写到的层级：写 /a/b 时，黑名单里更具体的 /a/b/c 仍会被删
# ============================================================
# 模块自保（勿删）：数据区被清会导致配置、备份、日志全丢
/data/media/0/Android/RegularlyClean/
/storage/emulated/0/Android/RegularlyClean/
/data/adb/modules/RegularlyClean/

# 个人数据目录（默认不清理）
/data/media/0/Download
/data/media/0/DCIM
/data/media/0/Pictures
/data/media/0/Movies
/data/media/0/Music
/data/media/0/Documents
/data/media/0/MT2

# OTA / recovery 关键目录
/data/cache/backup
/data/cache/backup_stage
/data/cache/recovery
RC_DEFAULT_WL
fi


# create_crond.sh 必须存在于数据区：
# 所有脚本读的是 $path/scheduled_tasks/create_crond.sh（$path=数据区）。
# 模块包里带了一份，安装时拷过去；数据区已有则保留用户的。
if [ -f "$MODPATH/scheduled_tasks/create_crond.sh" ]; then
  mkdir -p "$DATA/scheduled_tasks" 2>/dev/null
  if [ ! -f "$DATA/scheduled_tasks/create_crond.sh" ]; then
    cp -f "$MODPATH/scheduled_tasks/create_crond.sh" "$DATA/scheduled_tasks/create_crond.sh"
    chmod 0755 "$DATA/scheduled_tasks/create_crond.sh"
    ui_print "- 已部署 create_crond.sh 到数据区"
  else
    ui_print "- 数据区已有 create_crond.sh，保留"
  fi
fi

# module_path 供 create_crond.sh / state.sh 反查模块目录
echo -n "$MODPATH" >"$DATA/module_path" 2>/dev/null

# 白名单自保条目：清空白名单后数据区会失去保护被自己删掉，
# 安装时就把模块自身路径写进白名单。
if [ -f "$DATA/whitelist.txt" ]; then
  grep -qxF "/data/media/0/Android/RegularlyClean/" "$DATA/whitelist.txt" 2>/dev/null || {
    printf '%s\n' "# 模块自保（勿删）：数据区被清会导致配置、备份、日志全丢" >>"$DATA/whitelist.txt"
    printf '%s\n' "/data/media/0/Android/RegularlyClean/" >>"$DATA/whitelist.txt"
    printf '%s\n' "/storage/emulated/0/Android/RegularlyClean/" >>"$DATA/whitelist.txt"
    printf '%s\n' "/data/adb/modules/RegularlyClean/" >>"$DATA/whitelist.txt"
  }
fi

# 权限
set_perm_recursive "$MODPATH" 0 0 0755 0644
set_perm "$MODPATH/RegularlyClean" 0 0 0755
[ -f "$MODPATH/rc-core" ] && set_perm "$MODPATH/rc-core" 0 0 0755
for f in clear.sh autogen.sh preview.sh init.sh service.sh state.sh action.sh logrotate.sh utils.sh uninstall.sh daemon.sh update.sh; do
  [ -f "$MODPATH/$f" ] && set_perm "$MODPATH/$f" 0 0 0755
done
[ -f "$MODPATH/webroot/webui.sh" ] && set_perm "$MODPATH/webroot/webui.sh" 0 0 0755
[ -f "$MODPATH/scheduled_tasks/create_crond.sh" ] && set_perm "$MODPATH/scheduled_tasks/create_crond.sh" 0 0 0755

# 数据区：root（WebUI 以 root 运行）可读写，其余仅只读
if [ -d "$DATA" ]; then
  find "$DATA" -type d -exec chmod 0755 {} + 2>/dev/null
  find "$DATA" -type f -exec chmod 0644 {} + 2>/dev/null
fi

ui_print "- 安装完成，重启后生效"
ui_print "- 首次启动会自动生成定时规则，可在 WebUI 调整"
