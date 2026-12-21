# 碎屏清理（BrokenClear）

KernelSU / APatch / Magisk 通用的 Android 缓存清理模块（模块 id 仍为 `RegularlyClean`）。

**v1.5.0 起移除定时清理（crond），只保留 APP 触发**：打开下方名单内的 APP（默认 MT 管理器）时清一次缓存目录。
同时根治了 WebUI 在 HyperOS 冻结机制下的卡死，并把守护进程改为不空转的 shell 实现。
更新通道首选 [CNB](https://cnb.cool/fta-fork/RegularlyClean)，GitHub 镜像同步发布作兜底。
**v1.6.0 起判定 + 删除引擎内置 Rust 二进制 `rc-core`**（aarch64 musl 静态 ELF，约 445KB）：
`clear.sh` 优先调它做黑名单展开与白名单/保护/危险路径判定并删除，缺文件或不可执行时自动回退 shell `main_for`。

- 原版作者：[焕晨HChen](https://github.com/HChenX/RegularlyClean)
- 本仓库：修掉原版若干失效逻辑 + 补全运行时保护 + 支持在线更新

---

## 安装

1. 下载 [Releases](https://github.com/mariusarva/RegularlyClean/releases) 里的 `RegularlyClean-x.y.z.zip`
2. KernelSU / APatch / Magisk 里安装，重启生效
3. 重启后模块卡片显示 `开始运行了`，或进 WebUI 看状态

首次安装会自动生成：

| 文件 | 内容 |
|---|---|
| `config.ini` | 完整默认配置（60 分钟、1–23 点、每天） |
| `blacklist.txt` | 11 条缓存规则（cache / code_cache / 系统日志） |
| `whitelist.txt` | 13 条保护（模块自保、个人数据目录、OTA 目录） |

---

## 默认规则

只碰 `cache`、`code_cache` 和系统日志，**不碰** `files`、`databases`、`shared_prefs`，也不碰个人文件目录。

```
/data/data/*/cache/&*
/data/data/*/code_cache/&*
/data/user/0/*/cache/&*
/data/user/0/*/code_cache/&*
/data/user_de/0/*/cache/&*
/data/user_de/0/*/code_cache/&*
/storage/emulated/0/Android/data/*/cache/&*
/storage/emulated/0/Android/data/*/code_cache/&*
/data/log/&*
/data/system/dropbox/&*
/data/cache/&*
```

默认白名单保护：`Download`、`DCIM`、`Pictures`、`Movies`、`Music`、`Documents`、`MT2`，
以及 `/data/cache/backup`、`backup_stage`、`recovery`（OTA 相关）。

**硬编码保护**（即使在黑名单里写了也不会删）：

- QQ 表情缓存与收藏表情（`cache/`、`files/ESEmoticon`、`files/QQEmoticon`、`files/emoji`、`databases/qqfav_*`、`databases/emoticon_service_kv*`）
- Eta 运行时目录（`eta.db.lck`、`agent-runtime-transfer` 等）
- 风控指纹目录 `app_turingdfp/`（腾讯系 SDK，不限包名）
- 模块自身路径

---

## 规则语法

```
/path/to/dir/&*   清空该目录下的全部子项（保留目录本身）
/path/to/dir      删除整个目录
行内 * 匹配任意名称，只能出现在末尾
# 开头是注释
```

### 白名单与黑名单的优先级

白名单只保护它写到的层级。黑名单规则**更具体**时会胜出：

```
白名单 /data/media/0/Download
黑名单 /data/media/0/Download/QuarkCloudDrive   → 会被删
```

黑名单和白名单写同一层路径时，白名单优先（手动豁免有效）。

---

## APP 监测

`config.ini` 里 `clear_mod=y` 时，打开指定包名（默认 `bin.mt.plus`、`bin.mt.plus.canary`）就触发一次清理。

注意：进程检测读的是 `dumpsys window` 的 `mFocusedApp`。应用跑在**虚拟屏**（display 2）时该字段为 `null`，不会触发——这是 Android 多屏字段特性，主屏正常。

---

## 在线拉取规则

WebUI 的「黑名单」页和「白名单」页各有一个 **在线拉取** 按钮，从本仓库 `rules/` 目录下载名单。

也可以命令行：

```sh
# 列出可选的规则集（按规则集 / APP / 上传人三种维度）
sh /data/adb/modules/RegularlyClean/rules_fetch.sh list --by=author
sh /data/adb/modules/RegularlyClean/rules_fetch.sh list --by=app

# 预览某个目标
sh /data/adb/modules/RegularlyClean/rules_fetch.sh show app:com.tencent.mm
sh /data/adb/modules/RegularlyClean/rules_fetch.sh show author:mariusarva

# 导入（--mode=merge 合并 / replace 覆盖；--type=black|white|all）
sh /data/adb/modules/RegularlyClean/rules_fetch.sh pull author:mariusarva --mode=merge --type=all
```

### 流程

```
下载 → 校验 → 备份 → 写入
```

**下载失败或校验不通过时，现有文件不会改动。** 校验项：

- 内容非空
- 有效规则行数 ≥ `rules_min_lines`（默认 5）
- 不含 HTML（地址失效时常见返回网页）
- 黑名单每条过一遍危险路径检查，含危险路径整份拒绝

覆盖前自动备份到 `backup/pre-rules-时间戳.tar.gz`，可在「备份」页恢复。
白名单无论 `replace` 还是 `merge`，最终都强制补上模块自保条目。

### 配置（config.ini）

```ini
rules_online=y
rules_url_black=https://raw.githubusercontent.com/mariusarva/RegularlyClean/main/rules/mariusarva-blacklist.txt
rules_url_white=https://raw.githubusercontent.com/mariusarva/RegularlyClean/main/rules/mariusarva-whitelist.txt
rules_mode=replace
rules_min_lines=5
```

- `rules_mode=replace` 整份替换；`merge` 合并到现有名单，已存在的行跳过
- 把 `rules_online` 设为 `n` 可整体关闭该功能
- 想换成自己的规则集，改两个 URL 即可（GitHub raw、Gitee raw、任意静态地址都行）

### 提供的规则集

| 文件 | 有效条目 | 说明 |
|---|---|---|
| `rules/mariusarva-blacklist.txt` | 128 | 只清 cache / code_cache / 各类日志目录，不碰 files / databases / shared_prefs |
| `rules/mariusarva-whitelist.txt` | 55 | 个人数据目录 + OTA 关键目录 |

## 在线更新

`module.prop` 里的 `updateJson` 指向本仓库，KernelSU / Magisk 检测到新版本会提示更新。

发新版流程：改 `module.prop` 的 `version` 与 `versionCode` → 提交 → 打 tag `vX.Y.Z` → 推 tag。
GitHub Actions 会自动打包、创建 Release、回写 `update.json`。

---

## 测试在线更新

仓库自带 `tools/check-update.py`，完整模拟模块管理器的更新检查流程，不用真装一遍。

```sh
# 在仓库根目录，用设备上的 module.prop 跑
cp /data/adb/modules/RegularlyClean/module.prop /tmp/local.prop
python3 tools/check-update.py /tmp/local.prop
```

它做的事和 KernelSU / Magisk 一致：

1. 读本地 `module.prop` 的 `versionCode`
2. 拉 `updateJson` 指向的 `update.json`
3. 比较 `versionCode`，判断是否有更新
4. 有更新则下载 `zipUrl`，检查压缩包完整性与关键文件是否齐全
5. 核对包内 `module.prop` 的 `id` / `versionCode` 与 `update.json` 是否一致

### 两种场景

**同版本**（预期「已是最新」）：

```sh
python3 tools/check-update.py /tmp/local.prop
```

**有更新**（预期「检测到新版本」+ 下载校验通过）：

```sh
sed 's/^versionCode=.*/versionCode=999/' /tmp/local.prop > /tmp/old.prop
python3 tools/check-update.py /tmp/old.prop
```

### 真机验证

装上一版，然后：

- **KernelSU**：模块页 → 右上角菜单 → 检查更新
- **Magisk**：模块页下拉刷新，或重启 Magisk App

模块管理器只比较 `versionCode`，所以**发新版务必递增它**（例如 1.0 → 1.1 用 1000 → 1100）。

### 手动核对端点

```sh
curl -s https://raw.githubusercontent.com/mariusarva/RegularlyClean/main/update.json
curl -sI https://github.com/mariusarva/RegularlyClean/releases/download/v1.0/RegularlyClean-1.0.zip | head -3
```

第一条应返回 `version` / `versionCode` / `zipUrl` / `changelog` 四个字段；
第二条应返回 `302` 跳转后 `200` 且 `Content-Length` 与实际包大小一致。

> `raw.githubusercontent.com` 有 CDN 缓存，刚发布的 `update.json` 可能延迟几十秒才刷新。
> 排查时优先用 `gh api repos/mariusarva/RegularlyClean/contents/update.json` 直读，绕过缓存。

## 已知环境适配

- HyperOS 会把 `/apps/uid_<n>` 整个 cgroup `freeze=1`，模块的 crond 与监测进程会被一起冻住（进程在但不干活）。模块启动后会自动把这两个进程迁到 `/system` cgroup，并在每次清理时自愈。
- `busybox ash` 下 `case` 模式里的 `|` 会被当成"或"分隔符，`${var#*|}` 对以 `|` 开头的字符串不前进 —— 所以白名单判定不用字符串数组拼接，而是写缓存文件逐行读。

---

## 许可

跟随上游 [焕晨HChen/RegularlyClean](https://github.com/HChenX/RegularlyClean)。