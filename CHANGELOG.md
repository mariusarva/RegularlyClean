## v7.3.0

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