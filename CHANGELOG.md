## v1.1

在线拉取与上传链路的收尾修复版。两个「点了没反应」的真因都在这一版里。

### 修复

1. **在线拉取卡死（真因：看门狗攥着输出管道）**
   `rules_fetch.sh` / `rules_upload.sh` 里的看门狗子 shell 直接继承了脚本的 stdout，
   而前端 `ksu.exec` 是靠读到 EOF 判定命令结束的。
   脚本主体早跑完了，`sleep 180` 还攥着那个管道，调用方一直等到超时才收到 EOF。
   实测：`sh rules_fetch.sh sources | cat` 12 秒超时 rc=124；
   改成 `> 文件` 则 0.07 秒正常返回；设备上堆了 7 个孤儿 `sleep 180`。
   修法：子 shell 加 `exec >/dev/null 2>&1 </dev/null`，超时判据改为「临时目录仍在才自杀」，防 PID 复用误杀。

2. **点上传卡死（真因：前端二次包装）**
   原代码 `wsh(bgCmd)`，而 `wsh` 定义是 `ex("sh " + W + " " + args)`，实际执行成
   `sh webui.sh nohup sh webui.sh rules-upload push --all`。
   `webui.sh` 拿到的 `$1` 是 `nohup`，落进 `*)` 分支打印 usage 后 exit 1，上传脚本从未启动。
   现场证据：`/data/local/tmp/.rc_upload.out` 内容只有一行 usage。
   修法：后台命令直接交 `ex()`，`nohup` 换 `setsid` 脱离进程组。

3. **日志断行「白 0 换行 0」**
   `tb=$(grep -c . "$f" || echo 0)`：空文件时 `grep -c` 输出 0 且退出码 1，`||` 再追加一个 0，
   变量变成 `"0\n0"`。改为先 `[ -s ]` 判空。

4. **release.yml 打包清单漏文件**
   清单里还写着早已删除的 `remote_rules.sh`，同时漏了 `rules_fetch.sh`、`rules_upload.sh`、`rules/`。
   照原清单打包会缺整组规则脚本。已改正并加校验。

5. **默认配置指错索引**
   `customize.sh` 生成 `rules_index` 指向旧 `rules/index.json`（1KB 清单），
   而脚本需要 `rules/registry.json`。已改为 `rules_registry`。

### 变更

- 新增 `upload_enabled` 开关（默认 `n`）。上传代码保留，WebUI 只显示拉取；
  改成 `y` 即恢复上传按钮与命令行上传。
- `prune_backups` 接入 pre-fetch / pre-restore，每类保留 5 份。

### 实测

| 命令 | 修前 | 修后 |
|---|---|---|
| `sources` | 12s 超时 | 0.10s |
| `list --by=author` | 超时 | 0.30s（缓存）/ 2.03s（`--refresh`） |
| `list --by=app --json` | 超时 | 正常 |
| `show app:com.tencent.mm` | — | 3.56s，7 条 |
| `pull author:mariusarva` | — | 2.18s |
| `pull app:com.tencent.mm --type=all` | — | 5.68s |

---

## v1.0

首个公开发布版。基于上游焕晨HChen/RegularlyClean，修掉若干会让功能静默失效的逻辑，并补全运行时保护。

### 修复（上游存在、本版已修）

1. **白名单判定失效，吞掉全部黑名单**
   `WHITE_ARR` 用 `|` 拼接后靠 `${rest#|}` 剥前导，在 busybox ash 下该展开对以 `|` 开头的串返回原值，
   遍历卡在原地、`w` 变空串，而空串的 `$w/*` 等价于 `/*`，`case` 匹配任意绝对路径 ——
   结果是**任何路径都被判为"白名单命中"**，黑名单一条都不生效。
   改为把归一化后的白名单写入缓存文件，判定时逐行 `read`。

2. **白名单父目录覆盖黑名单更具体的条目**
   白名单写了 `/data/media/0/Download`，黑名单里点名的 `Download/QuarkCloudDrive` 被一并保护。
   新增深度比较：黑名单命中层级比白名单更深时放行，同层级仍以白名单优先。

3. **crond 启动检测恒失败**
   `ps -A -o PID,CMD` 在 busybox 下无任何输出，导致「停旧实例」和「启动校验」两段全部失效：
   旧 crond 杀不掉、越积越多，校验恒报「运行失败」。改用读 `/proc` 枚举。

4. **APP 监测进程会与 create_crond 同进程组**
   `create_crond.sh` 被 Android freezer 冻结后（`wchan=do_freezer_trap`）一直挂着，
   监测进程被一并带走。改为 `setsid` 启动，自成会话。

5. **HyperOS 整组冻结 cgroup**
   `/apps/uid_<n>` 的 `cgroup.freeze=1` 会让 crond 与监测进程一起停在 `do_freezer_trap`：
   进程还在、`ps` 能看到，但定时和 APP 监测都不触发。新增 `unfreeze_pid`，启动时与每次清理时把这两个进程迁到 `/system`。

6. **定时规则写死，覆盖用户配置**
   `init.sh` 在规则文件缺失时写死 `*/10 7-23`，而 KSU 重装/重启会重建该目录，
   一丢就回落到写死值 —— 用户设的 `minute=60 / what_time=1-23` 静默失效。改为按 `config.ini` 推导。

7. **`list_crond_pids` 误杀调用方**
   调用方式是 `sh -c '<整段脚本>'` 时，调用方 `cmdline` 里带着 `crond` 和 `regularly.d` 两个词，
   匹配条件命中自己 → 脚本把自己 kill 掉（`exit 137`）。已排除 `$$` 与 `$PPID`。

8. **`restore` 丢掉备份包内的 `auto_blacklist.txt`**
   清空自动规则后恢复，包里明明存着一份却不还原。改为可选还原，`pre-restore` 也一并留存。

9. **Eta 运行时保护只匹配 `.beta` 包名**
   宿主正式包 `io.github.mangi.eta` 的 `cache/eta.db.lck`、`agent-runtime-transfer` 会被删。已覆盖正式包。

### 新增

- 首次安装自动生成 `config.ini` / `blacklist.txt` / `whitelist.txt`
  （上游只在数据区不存在时建空目录，缺 `config.ini` 会让 `clear.sh` 直接 `exit 1`）
- 在线更新：`updateJson` 指向本仓库，打 tag 自动出包并回写 `update.json`
- 默认黑名单 11 条缓存规则、默认白名单 13 条保护

### 说明

- 需要 KernelSU / APatch / Magisk，Android 上重启生效
- 默认不碰个人文件目录，清理目标仅 `cache` / `code_cache` / 系统日志