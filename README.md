# RegularlyClean · 定时清理

KernelSU / APatch / Magisk 通用的 Android 定时清理模块。
按 crond 定时清理指定缓存目录，也可以**打开 MT 管理器就自动清一次**。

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

## 在线更新

`module.prop` 里的 `updateJson` 指向本仓库，KernelSU / Magisk 检测到新版本会提示更新。

发新版流程：改 `module.prop` 的 `version` 与 `versionCode` → 提交 → 打 tag `vX.Y.Z` → 推 tag。
GitHub Actions 会自动打包、创建 Release、回写 `update.json`。

---

## 已知环境适配

- HyperOS 会把 `/apps/uid_<n>` 整个 cgroup `freeze=1`，模块的 crond 与监测进程会被一起冻住（进程在但不干活）。模块启动后会自动把这两个进程迁到 `/system` cgroup，并在每次清理时自愈。
- `busybox ash` 下 `case` 模式里的 `|` 会被当成"或"分隔符，`${var#*|}` 对以 `|` 开头的字符串不前进 —— 所以白名单判定不用字符串数组拼接，而是写缓存文件逐行读。

---

## 许可

跟随上游 [焕晨HChen/RegularlyClean](https://github.com/HChenX/RegularlyClean)。