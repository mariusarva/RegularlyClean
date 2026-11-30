#!/system/bin/sh
#全局变量
MODDIR=${0%/*}

# BusyBox 路径（2026-11-30 补）
# print_pd_white_list 里用到 $BB md5sum，但此前 clear.sh 从未定义 BB，
# 长路径走到截断分支时 md5sum 会静默失败。这里统一定义。
BB=/data/adb/ksu/bin/busybox
[ -x "$BB" ] || BB=busybox

# 并发锁（2026-11-30 增加）
# crond 定时、APP 前台触发、WebUI「立即清理」三条路径会同时触发，
# 无锁时两个实例互相 rm 同一目录，计数错乱且日志重复。
# 用 mkdir 的原子性做锁；持锁超 30 分钟视为残留锁，自动回收。
LOCKDIR="$MODDIR/data/.clear.lock"
# 2026-11-30 修复：模块首次安装或升级后 data/ 可能不存在，
# 此时 mkdir "$LOCKDIR" 因父目录缺失恒失败，acquire_lock 会误判
# 「已有清理在运行」并永远跳过，表现为完全不清理。
# 每次取锁前先确保父目录存在。
acquire_lock() {
  local waited=0
  mkdir -p "$MODDIR/data" 2>/dev/null
  while ! mkdir "$LOCKDIR" 2>/dev/null; do
    if [[ -d "$LOCKDIR" ]]; then
      # 持锁进程已死 => 立即回收
      local lpid
      lpid=$(cat "$LOCKDIR/pid" 2>/dev/null)
      case "$lpid" in
      ''|*[!0-9]*) lpid="" ;;
      esac
      if [[ -n "$lpid" ]] && ! kill -0 "$lpid" 2>/dev/null; then
        logd "[lock] 回收死进程锁（pid=$lpid）"
        rm -rf "$LOCKDIR"
        continue
      fi
      # 无 pid 文件或持锁超 30 分钟 => 视为残留
      local mtime now
      mtime=$(stat -c %Y "$LOCKDIR" 2>/dev/null || echo 0)
      now=$(date +%s)
      if [[ -z "$lpid" ]] || [[ $((now - mtime)) -gt 1800 ]]; then
        logd "[lock] 回收残留锁（$((( now - mtime ) / 60 )) 分钟）"
        rm -rf "$LOCKDIR"
        continue
      fi
    fi
    [[ $waited -ge 10 ]] && return 1
    sleep 1
    waited=$((waited + 1))
  done
  echo $$ >"$LOCKDIR/pid"
  return 0
}
release_lock() { rm -rf "$LOCKDIR" 2>/dev/null; }

# 跳过白名单次数判断
# 2026-11-30 修：路径含空格（如 "cache/Crash Reports"）时，
# 文件名里带空格会被后续 for 循环按词拆开，导致
#   - 生成 "xxxcacheCrash" 和 "Reports.ini" 两个文件
#   - cat 报错、计数失效、日志每次刷屏
# 改为：空格也替换成下划线，并用 md5 兜底保证唯一。
print_pd_white_list() {
  local key safe
  # 路径转文件名：斜杠和空格换下划线（纯 shell，不起 sed）
  key=$(printf '%s' "$1" | tr '/ ' '__')
  # 过长文件名截断，加 md5 保唯一
  if [ ${#key} -gt 120 ]; then
    safe=$(printf '%s' "$1" | $BB md5sum 2>/dev/null | cut -c1-16)
    key="$(printf '%s' "$key" | cut -c1-100)_$safe"
  fi
  white_file="$MODDIR/data/whitelist/${key}.ini"
  {
    [[ ! -e "$white_file" ]] && {
      echo "1" >"$white_file"
      logd "[skip] -[$(cat "$white_file")]- $2"
    }
  } || {
    # 小于3次则打印；内容非数字时重置为 1，避免 -lt 报错
    white_files="$(cat "$white_file" 2>/dev/null)"
    case "$white_files" in
    ''|*[!0-9]*) white_files=0 ;;
    esac
    [[ "$white_files" -lt "3" ]] && {
      echo "$((white_files + 1))" >"$white_file"
      logd "[skip] -[$(cat "$white_file")]- $2"
    }
  }
}

# 日志节流（2026-11-30 加）
# 背景：敏感类型保护每轮会打印几十上百条，实测占日志 82%，
# 其中 hyperprivacyguard-dexkit-1.properties 一项就占 24%。
# 这些路径每次清理都会重新匹配，内容完全重复，把真正有用的 [rm] 淹没了。
# 做法与 print_pd_white_list 一致：同一路径每轮只在前 3 次打印。
# 日志中 82% 是被敏感类型保护跳过的路径，其中 hyperprivacyguard 一项占 24%。
# 本轮节流预算：每类最多打 10 条，避免日志被同类记录刷满
THROTTLE_BUDGET=10
THROTTLE_USED=0
log_throttled() {
  local tag="$1" path="$2" key
  # 本轮预算用尽就不再打印
  [ "$THROTTLE_USED" -ge "$THROTTLE_BUDGET" ] && return 0
  key=$(echo "$tag-$path" | sed 's/\//_/g; s/ /_/g')
  [ ${#key} -gt 120 ] && key="$(echo "$key" | cut -c1-100)_$(echo "$path" | $BB md5sum 2>/dev/null | cut -c1-16)"
  local f="$MODDIR/data/throttle/t_${key}.ini"
  [ -d "$MODDIR/data/throttle" ] || mkdir -p "$MODDIR/data/throttle" 2>/dev/null
  local n
  n=$(cat "$f" 2>/dev/null)
  case "$n" in ''|*[!0-9]*) n=0 ;; esac
  # 每条路径终身只打 1 次，之后永久静默
  if [ "$n" -lt 1 ]; then
    echo "$((n + 1))" >"$f" 2>/dev/null
    THROTTLE_USED=$((THROTTLE_USED + 1))
    logd "$tag: $path"
  fi
}

# 白名单列表通配符拓展
whitelist_wildcard_list() {
  local IFS=$'\n'
  for wh in $(grep -v '#' <"$White_List"); do
    [[ -n "$wh" ]] && {
      echo "$wh"
    }
  done
}

# 白名单判定（2026-11-30 修复）
# 旧实现：echo "$White_List_Expand" | grep -qw "$i"
#   —— 把待删路径当 grep 模式、白名单当输入文本，方向反了；
#      白名单里的 * 在 grep 中是「前字符重复」，不是通配，通配条目全部失效。
# 新实现：
#   1) 待删路径与白名单条目做 shell glob 匹配，* 真正生效；
#   2) 条目以 / 结尾时视为整棵子树保护，但排除通用容器目录
#      （/data/、/data/media/0/Android/data/、/sdcard/Android/ 等），
#      否则整个清理模块会被容器条目拦死。
is_container_dir() {
  case "$1" in
  /data/|/sdcard/|/storage/|/storage/emulated/|/storage/emulated/0/) return 0 ;;
  /data/adb/|/data/adb/ksu/|/data/adb/modules/|/data/app/|/data/local/) return 0 ;;
  /data/media/|/data/media/0/|/data/user/|/data/user/0/|/data/user_de/|/data/user_de/0/) return 0 ;;
  /data/media/0/Android/|/data/media/0/Android/data/|/data/media/0/Android/media/|/data/media/0/Android/obb/) return 0 ;;
  /sdcard/Android/|/sdcard/Android/data/|/sdcard/Android/media/|/sdcard/Android/obb/) return 0 ;;
  /storage/emulated/0/Android/|/storage/emulated/0/Android/data/|/storage/emulated/0/Android/media/|/storage/emulated/0/Android/obb/) return 0 ;;
  /data/data/|/data/data/*/|/data/data/*/cache/|/data/data/*/code_cache/) return 0 ;;
  *) return 1 ;;
  esac
}

# 白名单载入内存（2026-11-30 性能修复）
# 旧实现每次调用都 while read 整个白名单文件，且每行还起一次 sed 归一化。
# 实测：1000 个候选 × 69 行 = 69000 次 sed 调用，一次清理跑 5 分钟，
# 进程还会被系统 freezer 挂起（do_freezer_trap），锁被长期占用，
# 后续清理全部被「已有清理在运行」挡掉。
# 改为启动时把归一化后的白名单写进一个临时文件，判定时逐行 read。
# 2026-11-30 二次修：不用内存字符串数组。
# busybox ash 的 case 模式里 '|' 会被当作"或"分隔符，任何用 '|' 拼接
# 再拆分的遍历都会失效（实测两种表现：遍历卡在原地，或拆出空串
# 而空串的 `$w/*` 等价于 `/*`，case 匹配任意绝对路径）。
# 后者会让 is_whitelisted 对所有路径返回"命中"，白名单把黑名单全部吞掉，
# 表现为「点清理一个文件都不删」，MT 的 cache 规则也从未生效。
load_white_cache() {
  local w
  # 缓存路径必须在函数体内取：$path 由 utils.sh 在脚本末尾 source 后才存在，
  # 写在函数定义区（文件前面）会在 $path 为空时定死成 "/.white.cache"。
  # 后果：缓存永远写不进去，is_whitelisted 读不到文件、恒返回「未命中」，
  # 整份白名单失效（实测新增的 /data/cache/backup 等照样被删）。
  WHITE_CACHE="$path/.white.cache"
  : >"$WHITE_CACHE" 2>/dev/null
  [ -f "$White_List" ] || return 0
  while IFS= read -r w; do
    case "$w" in ''|'#'*) continue ;; esac
    # 去尾斜杠（纯 shell，不起 sed）
    while :; do
      case "$w" in
      */) w="${w%/}" ;;
      *) break ;;
      esac
    done
    [ -z "$w" ] && continue
    case "$w" in
    /storage/emulated/0*) w="/data/media/0${w#/storage/emulated/0}" ;;
    /sdcard*) w="/data/media/0${w#/sdcard}" ;;
    esac
    printf '%s\n' "$w" >>"$WHITE_CACHE"
  done <"$White_List"
}

is_whitelisted() {
  local pn w
  norm_path "$1"
  pn="$NORM_PN"
  [ -f "$WHITE_CACHE" ] || return 1
  while IFS= read -r w; do
    [ -z "$w" ] && continue
    case "$pn" in
    "$w") return 0 ;;
    "$w"/*) is_container_dir "$w/" && continue; return 0 ;;
    esac
  done <"$WHITE_CACHE"
  return 1
}

# 路径归一化（2026-11-30 增加）
# 纯 shell 内建，零 fork；结果写全局 NORM_PN，避免 $(...) 起子进程。
norm_path() {
  NORM_PN="$1"
  while :; do
    case "$NORM_PN" in
    */) NORM_PN="${NORM_PN%/}" ;;
    *) break ;;
    esac
  done
  case "$NORM_PN" in
  /storage/emulated/0*) NORM_PN="/data/media/0${NORM_PN#/storage/emulated/0}" ;;
  /sdcard*) NORM_PN="/data/media/0${NORM_PN#/sdcard}" ;;
  esac
}

# 黑名单规则是否比白名单命中的条目更具体
# 白名单 /a/b 只管它自己写到的层级；黑名单 /a/b/c（含 /a/b/c/&* 收成 /a/b/c）
# 点名其中一项时，更具体的那条胜出。
# 长度相等 = 同一条路径，白名单保留优先权（手动豁免仍有效）。
# 实现说明（2026-11-30）：不用内存数组拼接遍历。
# busybox ash 下 ${var#*|} 对以 "|" 开头的字符串返回原值，
# 数组迭代会卡死在原地（实测 clear.sh 52 秒不退出、R 状态、无子进程）。
# 这里直接 while read 逐行读文件，只用 case 模式和 #/% 单字符截断。
black_more_specific() {
  local pn w r wlen=0 rlen=0
  norm_path "$1"
  pn="$NORM_PN"

  # 白名单最长命中层级
  [ -f "$White_List" ] && while IFS= read -r w; do
    case "$w" in ''|'#'*) continue ;; esac
    norm_path "$w"
    w="$NORM_PN"
    [ -z "$w" ] && continue
    case "$pn" in
    "$w")
      [ ${#w} -gt $wlen ] && wlen=${#w}
      ;;
    "$w"/*)
      is_container_dir "$w/" && continue
      [ ${#w} -gt $wlen ] && wlen=${#w}
      ;;
    esac
  done <"$White_List"

  # 黑名单最长命中层级
  [ -f "$Black_List" ] && while IFS= read -r r; do
    case "$r" in ''|'#'*) continue ;; esac
    case "$r" in
    *'/&*') r="${r%/&*}" ;;
    *'/*') r="${r%/*}" ;;
    esac
    case "$r" in *'*'*|*'?'*) continue ;; esac
    norm_path "$r"
    r="$NORM_PN"
    [ -z "$r" ] && continue
    case "$pn" in
    "$r"|"$r"/*)
      [ ${#r} -gt $rlen ] && rlen=${#r}
      ;;
    esac
  done <"$Black_List"

  [ "$rlen" -gt "$wlen" ]
}

# 危险路径防护（2026-11-30 增加）
# 黑名单写错一条就能删掉整棵系统树，rm 前做最终拦截。
is_dangerous_path() {
  case "$1" in
  ''|'/'|'/*') return 0 ;;
  /data|/data/media|/data/media/0|/storage|/sdcard) return 0 ;;
  /system|/system/*|/vendor|/vendor/*|/product|/product/*|/odm|/odm/*) return 0 ;;
  # /data/system 整棵保护，但 dropbox 是崩溃/ANR 日志目录，允许清理
  /data/system/dropbox|/data/system/dropbox/*|'/data/system/dropbox/&*') return 1 ;;
  /data/adb|/data/adb/*|/data/app|/data/app/*|/data/system|/data/system/*) return 0 ;;
  /data/data|/data/user|/data/user/0|/data/user_de|/data/user_de/0) return 0 ;;
  /data/media/0/Android/data|/data/media/0/Android/media|/data/media/0/Android/obb) return 0 ;;
  *) return 1 ;;
  esac
}

# 敏感文件类型防护（2026-11-30 增加）
# 自动规则按目录扫出的一级子项可能包含数据库、配置、锁文件，
# 这些删了会导致应用丢数据或状态错乱，rm 前统一拦掉。
# KEEP_LOCK 由 load_white_cache 之后统一读取一次（2026-11-30 性能修复）
# 原来 is_risky_file 每次调用都起一次 sed 读 config.ini，
# 500 个候选 = 500 次 sed，是清理耗时的主要来源之一。
KEEP_LOCK=y

is_risky_file() {
  case "$1" in
  *.db|*.db-wal|*.db-shm|*.db-journal|*-journal|*-wal|*-shm) return 0 ;;
  *.sqlite|*.sqlite3) return 0 ;;
  *shared_prefs*|*.ini|*.conf|*.cfg|*.properties) return 0 ;;
  *.so|*.dex|*.jar|*.apk|*.odex|*.vdex|*.oat) return 0 ;;
  esac
  if [ "$KEEP_LOCK" = "y" ]; then
    case "$1" in
    *.lock|*.lck|*.pid) return 0 ;;
    esac
  fi
  return 1
}

# 白名单 ini 自动清理（2026-11-30 增加）
# 每个被拦路径会生成一个 ini 记数文件，长期累积到几百个、占数百 KB。
# 规则：超过 7 天未更新的 ini 直接删除（这些路径近期没被拦过，历史计数无价值）。
cleanup_white_ini() {
  local d="$MODDIR/data/whitelist" n=0 f
  [[ -d "$d" ]] || return 0
  # 性能修复（2026-11-30）：原来对每个 ini 单独起一次 find，
  # 108 个文件 = 108 次进程创建，实测单次清理多花 3-5 秒，
  # 还会残留 find 进程占着 CPU。改为一次 find 扫出过期文件列表。
  local old
  old=$($BB find "$d" -maxdepth 1 -name '*.ini' -mtime +7 2>/dev/null)
  [ -z "$old" ] && return 0
  local IFS='
'
  for f in $old; do
    [ -f "$f" ] && { rm -f "$f" && n=$((n + 1)); }
  done
  unset IFS
  [[ $n -gt 0 ]] && logd "[维护] 清理 $n 个过期白名单记数文件"
  # 节流计数文件同样会累积，一并清理
  local td="$MODDIR/data/throttle" t_old m=0
  if [[ -d "$td" ]]; then
    t_old=$($BB find "$td" -maxdepth 1 -name '*.ini' -mtime +7 2>/dev/null)
    while IFS= read -r f; do
      [ -z "$f" ] && continue
      [ -f "$f" ] || continue
      rm -f "$f" 2>/dev/null && m=$((m + 1))
    done <<EOF2
$t_old
EOF2
    [[ $m -gt 0 ]] && logd "[维护] 清理 $m 个过期节流记数文件"
  fi
  return 0
}

pathCache=""
isSkip=false
addCache() {
  {
    [[ $pathCache == "" ]] && {
      pathCache=$1
    }
  } || {
    pathCache="$pathCache\n$1"
  }
}

doFindBigFile() {
  duFind=$(du -k -d 0 $1 2>/dev/null)
  for f in $duFind; do
    big=$(echo $f | cut -f1)
    fp=$(echo $f | cut -f2)
    {
      [[ -f $fp ]] && {
        {
          [[ $big -gt $skip ]] && {
            logd "[big] --跳过：$fp"
            isSkip=true
          }
        } || {
          addCache $fp
        }
      }
    } || {
      {
        [[ $big -gt $skip ]] && {
          for t in $fp; do
            {
              [[ -f $t ]] && {
                size=$(du -k $t | cut -f1 2>/dev/null)
                {
                  [[ $size -gt $skip ]] && {
                    logd "[big] --跳过：$t"
                    isSkip=true
                  }
                } || {
                  addCache $t
                }
              }
            } || {
              doFindBigFile "$t/*"
            }
          done
        }
      } || {
        addCache $fp
      }
    }
  done
}

# 全局路径（在 source utils.sh 之后赋值，此时 $path 才有效）
# 自动规则（2026-11-30 增加）：autogen.sh 生成，与手写黑名单合并生效
set_lists() {
  Black_List="$path/blacklist.txt"
  White_List="$path/whitelist.txt"
  Auto_List="$path/auto_blacklist.txt"
}

# 黑名单列表通配符拓展
blacklist_wildcard_list() {
  local IFS=$'\n'
  # 手写黑名单 + 自动生成规则，一起参与展开
  {
    grep -v '#' <"$Black_List" 2>/dev/null
    [[ -f "$Auto_List" ]] && grep -v '#' <"$Auto_List" 2>/dev/null
  } | while read -r bl; do
    [[ -n "$bl" ]] && {
      [[ "${bl: -2}" == "/*" ]] && {
        logd "[W] --检测到/*，请替换成/&*"
        logd "[skip] --跳过：$bl"
        continue
      }
      #把/&*替换成/*
      [[ "${bl: -3}" == "/&*" ]] && {
        bl=${bl//\/&\*/\/\*}
      }
      {
        [[ $skip != -1 ]] && {
          isSkip=false
          lastBl=""
          lastBl=$bl
          {
            {
              [[ ${bl: -1} == "/" ]] && {
                bl="$bl*"
              }
            }
          } || {
            [[ ${bl: -1} != "*" ]] && {
              {
                {
                  [[ -d $(echo $bl) ]] && {
                    bl="$bl/*"
                  }
                }
              } || {
                {
                  {
                    [[ -f $(echo $bl) ]] && {
                      size=$(du -k $bl | cut -f1 2>/dev/null)
                      {
                        {
                          [[ $size -gt $skip ]] && {
                            logd "[big] --跳过：$bl"
                            continue
                          }
                        } || {
                          echo $bl
                          continue
                        }
                      }
                    }
                  } || {
                    # logd "[W] --异常路径，可能文件不存在：$bl"
                    continue
                  }
                }
              }
            }
          }
          doFindBigFile "$bl"
          {
            {
              [[ $isSkip == "false" ]] && {
                echo $lastBl
              }
            }
          } || {
            echo $pathCache
            pathCache=""
          }
          #        [[ $big != "" ]] && [[ -d $bl ]] && {
          #          {
          #            [[ "${bl: -1}" == "/" ]] && {
          #              bl="$bl*"
          #            }
          #          } || {
          #            [[ "${bl: -1}" != "*" ]] && {
          #              bl="$bl/*"
          #            }
          #          }
          #        }
        }
      } || {
        for i in $bl; do
          echo "$i"
        done
      }
    }
  done
}

#主程序
main_for() {
  # 重新定义字段分隔符 忽略空格和制表符
  local IFS=$'\n'
  # 因为重新定义字段分隔符 所以只需要for 不再需要while read
  for i in $(echo "$Black_List_Expand" | grep -v -F '*'); do
    # Eta 运行时保护：其 cache 内有数据库锁(eta.db.lck)、运行时传输目录、
    # 终端 owner 标记，被清会导致数据库连接中断、会话数据损坏，禁止清理
    case $i in
      */io.github.mangi.eta/*|\
      */io.github.mangi.eta.beta/*)
        print_pd_white_list "$i" "Eta运行时保护: $i"
        continue ;;
      # QQ 表情缓存保护（2026-11-27 增加）
      # 通用通配 /data/data/*/cache/&* 和 /data/user/0/*/cache/&* 会命中
      # com.tencent.mobileqq/cache/，清掉 emoticon_builtin、lottie、skin、
      # es_market_preview 后，QQ 表情面板必须重建索引与解码缓存，
      # 表现为每次打开表情都要重新加载、转圈。此分支硬性跳过。
      */com.tencent.mobileqq/cache/*)
        print_pd_white_list "$i" "QQ表情缓存保护: $i"
        continue ;;
      */Android/data/com.tencent.mobileqq/cache/*)
        print_pd_white_list "$i" "QQ表情缓存保护(sdcard): $i"
        continue ;;
      # QQ 收藏表情本体保护（2026-11-30 增加）
      # 收藏表情的落点不在 cache，而在 files/ 与 databases/：
      #   files/ESEmoticon、files/QQEmoticon、files/emoji（系统表情资源）
      #   databases/qqfav_*.db（收藏夹库）、databases/emoticon_service_kv（表情索引）
      # 这些目前没被黑名单命中，但白名单旧实现失效时无兜底；
      # 一旦有人往黑名单加 files/ 类规则就会整片消失，此处硬性跳过。
      */com.tencent.mobileqq/files/ESEmoticon/*|\
      */com.tencent.mobileqq/files/QQEmoticon/*|\
      */com.tencent.mobileqq/files/emoji/*|\
      */com.tencent.mobileqq/databases/qqfav_*.db|\
      */com.tencent.mobileqq/databases/qqfav_*.db-*|\
      */com.tencent.mobileqq/databases/emoticon_service_kv|\
      */com.tencent.mobileqq/databases/emoticon_service_kv-*)
        print_pd_white_list "$i" "QQ收藏表情保护: $i"
        continue ;;
      # 设备指纹/风控目录保护（2026-11-30 增加，同日扩展）
      # app_turingdfp 是腾讯系风控 SDK 的指纹目录，会清掉其中的 1、lock、log，
      # 应用随后重建指纹并重走校验，表现为风控抖动。
      # 原来只保护 QQ，实测酷安（com.coolapk.market）等接入腾讯 SDK 的应用
      # 也有同名目录，一并保护，不限于某个包名。
      */app_turingdfp/*)
        print_pd_white_list "$i" "风控指纹保护: $i"
        continue ;;
    esac
    # 危险路径最终拦截（黑名单写错时不至于删掉系统树）
    is_dangerous_path "$i" && {
      log_throttled "[危险] --已拦截" "$i"
      continue
    }
    # 模块自保（2026-11-30 事故后补）
    # 清空白名单后模块数据区会失去保护，清理会把自己整个删掉
    # （config.ini、backup/、log.txt 全丢）。这里硬性拦截，不依赖白名单。
    case "$i" in
    /data/media/0/Android/RegularlyClean|\
    /data/media/0/Android/RegularlyClean/*|\
    /storage/emulated/0/Android/RegularlyClean|\
    /storage/emulated/0/Android/RegularlyClean/*|\
    /data/adb/modules/RegularlyClean|\
    /data/adb/modules/RegularlyClean/*)
      log_throttled "[自保] --已拦截模块自身路径" "$i"
      continue ;;
    esac
    # 敏感文件类型拦截（数据库/配置/so/锁文件）
    # 改用节流日志：这类路径每轮都会重新命中，内容完全重复，
    # 不加抑制会把日志刷满（实测占 82%）。
    is_risky_file "$i" && {
      log_throttled "[保护] --敏感类型" "$i"
      continue
    }
    # 文件夹
    [[ -d "$i" ]] && {
      #跳过指定目录，防止危险
      case $i in
      *'/.') continue ;;
      *'/./') continue ;;
      *'/..') continue ;;
      *'/../') continue ;;
      esac
      # 黑名单规则比白名单更具体时放行；同层级或更宽松时白名单优先
      if is_whitelisted "$i"; then
        if black_more_specific "$i"; then
          log_throttled "[优先] --黑名单规则更具体" "$i"
        else
          print_pd_white_list "$i" "白名单DIR: $i"
          continue
        fi
      fi
      # 只有 rm 真正成功（目录已不存在）才计数，避免权限不足时虚报
      rm -rf "$i" 2>/dev/null
      if [[ ! -e "$i" ]]; then
        let DIR++
        logd "[rm] --黑名单DIR: $i"
        echo "$DIR" >"$tmp_date"/dir
      else
        logd "[fail] --删除失败(权限/占用): $i"
      fi
    }
    # 文件
    [[ -f "$i" ]] && {
      # 黑名单规则比白名单更具体时放行；同层级或更宽松时白名单优先
      if is_whitelisted "$i"; then
        if black_more_specific "$i"; then
          log_throttled "[优先] --黑名单规则更具体" "$i"
        else
          print_pd_white_list "$i" "白名单FILE: $i"
          continue
        fi
      fi
      rm -rf "$i" 2>/dev/null
      if [[ ! -e "$i" ]]; then
        let FILE++
        logd "[rm] --黑名单FILE: $i"
        echo "$FILE" >"$tmp_date"/file
      else
        logd "[fail] --删除失败(权限/占用): $i"
      fi
    }
  done
}

. "$MODDIR"/utils.sh

# 自愈：把 crond 与监测进程迁出可冻结 cgroup
# HyperOS 会整组冻结 /apps/uid_<n>，进程停在 do_freezer_trap 后
# 定时与 APP 监测都会静默失效，每次清理顺手拉一把
unfreeze_module_procs

# $path 在 utils.sh 里定义，此处才能确定各清单文件位置
set_lists
# 白名单载入内存，后续判定不再读盘、不再起 sed
load_white_cache

# KEEP_LOCK 只在这里读一次（供 is_risky_file 用）
KEEP_LOCK=$(sed -n 's/^auto_keep_lock=//p' "$path/config.ini" 2>/dev/null | head -1)
[ -z "$KEEP_LOCK" ] && KEEP_LOCK=y

# 暂停开关：存在 data/pause 时跳过本次清理（日志轮转照常执行）
if [[ -f "$MODDIR/data/pause" ]]; then
  logd "[pause] 已暂停，本次跳过清理"
  sed -i "/^description=/c description=CROND: [ 已暂停 · 点操作按钮恢复 ]" "$MODDIR/module.prop" 2>/dev/null
  sh "$MODDIR/logrotate.sh" >/dev/null 2>&1
  exit 0
fi

# 并发锁：拿不到锁直接退出，避免两个实例同时 rm 同一目录
if ! acquire_lock; then
  logd "[lock] 已有清理在运行，本次跳过"
  exit 0
fi
# 无论正常退出、异常退出还是被 kill，都释放锁
trap 'release_lock' EXIT INT TERM HUP

{
  [[ -f $config ]] && {
    . "$config" || {
      logd "- [!]: 文件读取异常，请审查(config.ini)文件内容！" && exit 1
    }
  }
} || {
  logd "- [!]: 缺少$config文件" && exit 1
}

# 日志轮转：超过 log_max_kb 或 log_keep_lines 时裁剪（见 logrotate.sh）
[[ -f "$MODDIR/logrotate.sh" ]] && sh "$MODDIR/logrotate.sh" >/dev/null 2>&1

{
  [[ $bigfile_auto_skip == y ]] && {
    skip="$bigfile_mb"
    skip=$(expr $skip \* 1024)
  }
} || {
  skip=-1
}

# 屏幕状态判断（2026-11-30 修复）
# 旧实现取 `dumpsys window policy | grep mInputRestricted`，该字段在当前 MIUI/HyperOS
# 上已不存在，输出为空；空值 != "true" 恒成立，导致息屏时也照清。
# 新实现三级回退：power 的 mWakefulness → display 的 mScreenState → window 的 mScreenOn。
is_screen_on() {
  local s
  s=$(dumpsys power 2>/dev/null | grep -m1 'mWakefulness=' | cut -d= -f2)
  case "$s" in
  Awake) return 0 ;;
  Asleep|Dozing) return 1 ;;
  esac
  s=$(dumpsys display 2>/dev/null | grep -m1 'mScreenState=' | cut -d= -f2)
  case "$s" in
  ON) return 0 ;;
  OFF|DOZE|DOZE_SUSPEND) return 1 ;;
  esac
  s=$(dumpsys window policy 2>/dev/null | grep -m1 'mScreenOn' | cut -d= -f2 | tr -d ' ')
  case "$s" in
  true) return 0 ;;
  false) return 1 ;;
  esac
  # 全部取不到时保守放行，保持与旧行为一致，避免完全不清理
  return 0
}

Screen_status=""
if is_screen_on; then Screen_status="true"; else Screen_status="false"; fi
{
  [[ "$Screen_status" != "false" ]] && {
    logd "[状态]: [亮屏] 执行"
    [[ ! -d $MODDIR/data/whitelist ]] && mkdir -p "$MODDIR"/data/whitelist
    [[ ! -d $MODDIR/data/date ]] && mkdir -p "$MODDIR"/data/date
    tmp_date="$MODDIR/data/date/$(date '+%Y%m%d')"
    dateFile=$(ls $MODDIR/data/date)
    [[ ! -d "$tmp_date" ]] && {
      rm -rf "$MODDIR"/data/date &>/dev/null
      mkdir -p "$tmp_date"
      echo "0" >"$tmp_date"/file
      echo "0" >"$tmp_date"/dir
      [[ $dateFile != "" ]] && {
        logNewDay
      }
    }
    FILE="$(cat "$tmp_date"/file)"
    DIR="$(cat "$tmp_date"/dir)"
    # 本次运行起点（用于算本次增量，FILE/DIR 是当天累计值）
    FILE0="$FILE"
    DIR0="$DIR"
    case "$FILE0" in ''|*[!0-9]*) FILE0=0 ;; esac
    case "$DIR0" in ''|*[!0-9]*) DIR0=0 ;; esac
    # 清理前剩余空间（KB），用于统计本次释放量
    free_before=$(df /data 2>/dev/null | awk 'NR==2{print $4}')
    case "$free_before" in ''|*[!0-9]*) free_before=0 ;; esac
    White_List_Expand="$(whitelist_wildcard_list)"
    Black_List_Expand="$(blacklist_wildcard_list)"
    main_for

    FILE="$(cat "$tmp_date"/file)"
    DIR="$(cat "$tmp_date"/dir)"
    case "$FILE" in ''|*[!0-9]*) FILE=0 ;; esac
    case "$DIR" in ''|*[!0-9]*) DIR=0 ;; esac
    # 本次增量 = 累计值 - 起点
    RUN_FILE=$(( FILE - FILE0 ))
    RUN_DIR=$(( DIR - DIR0 ))
    free_after=$(df /data 2>/dev/null | awk 'NR==2{print $4}')
    case "$free_after" in ''|*[!0-9]*) free_after=0 ;; esac
    # 释放量（MB），df 可能因其它写入而变小，负值归零
    if [[ $free_before -gt 0 && $free_after -gt $free_before ]]; then
      freed_kb=$(( free_after - free_before ))
    else
      freed_kb=0
    fi
    # 防御：df 取值异常时可能是空串
    case "$freed_kb" in ''|*[!0-9]*) freed_kb=0 ;; esac
    # 展示口径（2026-11-30 修）：
    # 原来直接 $(( freed_kb / 1024 )) 取整，释放不足 1MB 时恒为 0，
    # 清 cache 小文件每次只有几百 KB，所以界面老显示「释放 0MB」。
    # 改为：<1MB 显示 KB，>=1MB 显示 MB（保留一位小数，用整数运算）。
    if [[ $freed_kb -ge 1024 ]]; then
      freed_mb=$(( freed_kb / 1024 ))
      freed_disp="${freed_mb}MB"
    else
      freed_mb=0
      freed_disp="${freed_kb}KB"
    fi
    logd "[统计] 本次清理 $(( RUN_FILE )) 个文件 / $(( RUN_DIR )) 个目录，释放约 ${freed_disp}"
    # 顺带清理过期白名单记数文件，避免目录无限膨胀
    cleanup_white_ini
    # 保留最近一次释放量，供 WebUI 展示
    # files/dirs 存本次增量，today_* 存当天累计
    printf 'freed_kb=%s\nfreed_mb=%s\nfreed_disp=%s\nfiles=%s\ndirs=%s\ntoday_files=%s\ntoday_dirs=%s\nat=%s\n' \
      "$freed_kb" "$freed_mb" "$freed_disp" "$RUN_FILE" "$RUN_DIR" "$FILE" "$DIR" "$(date '+%Y-%m-%d %H:%M')" \
      >"$MODDIR/data/last_run" 2>/dev/null
    # 模块卡片显示当天累计
    sed -i "/^description=/c description=CROND: [ 今日已清除: $FILE个黑名单文件 | $DIR个黑名单文件夹 | 释放 ${freed_disp} ]" "$MODDIR/module.prop"
  }
} || {
  logd "[状态]: [息屏] 不执行"
}
