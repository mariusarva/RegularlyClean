## v1.6.2

修复 `utils.sh` 在 `/proc` 遍历里 toybox `tr` 遇已退出进程 EOF 死循环吃满单核。

### 修复

- 根因：遍历 `/proc/<pid>` 时目标进程可能已退出（TOCTOU），toybox `tr` 在
  空输入 EOF 上不退出，纯用户态死循环占满约 98% 单核，`clear.sh` 整条链挂死。
- `utils.sh` 三处 `tr` 前加 `[ -r ]` 预判并套 `timeout 1`：
  `list_crond_pids`、`list_daemon_pids` 读 `$d/cmdline`，`unfreeze_pid` 读
  `/proc/$p/cgroup`。
- `daemon.sh` 新增 `CLEAR_TIMEOUT`（有 `timeout` 时取 `timeout 120`），调用
  `clear.sh` 时套上外层兜底。
- `clear.sh` / `webui.sh` 未改动（其中的 `printf | tr`、`dumpsys | ... | tr -d ' '`
  走管道输入，非该 EOF 路径）。

---

## v1.6.1

修复 Eta/Fta 运行时保护漏配包名 `io.github.spfn.eta`。

### 修复

- `clear.sh` 硬保护 `main_for()` 白名单分支新增 `*/io.github.spfn.eta/*`（与
  `io.github.mangi.eta` 同分支，走 `Eta运行时保护` 拦截并跳过清理）；
  `rc-core` 的 `hard_protect()` 同步补 `/io.github.spfn.eta/`，重新构建
  aarch64-musl 二进制覆盖内置 `rc-core`。
- 此前每轮清理的黑名单展开会删掉
  `/data/data/io.github.spfn.eta/cache/agent-runtime-transfer`、`WebView`、
  `Crash Reports`、`oat_primary` 及 `/data/user_de/0/io.github.spfn.eta/cache/*`，
  导致 Fta 运行时缓存每轮被清。修复后这些路径全部判定 `[拦截]`。
### 变更

- 在线黑/白名单与规则索引全部从 GitHub raw 迁到 CNB raw
  （`https://cnb.cool/fta-fork/RegularlyClean/-/git/raw/main/rules/`）：
  `customize.sh` 默认 `rules_url_black` / `rules_url_white` / `rules_registry`、
  `rules_fetch.sh` 的 `registry_url` 兜底、`remote_rules.sh` 的 `rules_index` 默认、
  `app_rules.sh` 的 `apps_index` / `apps_base`、`rules/index.json`、
  `rules/apps/index.json` 与 `tools/build-registry.py` 的 `RAW` 常量；
  重新生成 `rules/registry.json`，`authors[].base` 与 `apps[].sources[].base`
  全部指向 CNB raw。国内直连更快，GitHub 仓库仍作镜像保留。
- 其余行为不变（版本 1.6.1 / 1601，更新通道仍为 CNB）。

---

## v1.6.0

判定 + 删除引擎切换为 Rust 二进制 `rc-core`（内置于模块，缺失时自动回退 shell `main_for`）。

### 变更

- 新增 `rc-core`（aarch64 musl 静态 ELF，约 445KB）随包发布，`clear.sh` 优先调用
  `rc-core clean --data <数据区>` 完成黑名单展开、白名单/保护/危险路径判定与删除，
  stdout 逐行返回 `[删除] DIR|FILE <path>`，`clear.sh` 据此计数与写日志。
- 模块目录缺少 `rc-core` 或不可执行时，自动回退原 shell `main_for`，行为不变。
- 语义与 shell 版逐条比对一致：真机 preview 0 差异、沙箱 clear 0 差异、
  apply/clean 沙箱删除集合与 dry-run `[将删]` 集合一致（删后目录快照 diff 0）。
- 性能约 17×（单次判定 7 ms vs 117 ms，省掉逐候选 fork busybox 与重复读白名单）。
- `customize.sh` 给 `rc-core` 设 0755；发布工作流打包清单与校验循环加入 `rc-core`。
- 其余行为不变（暂停/锁/日志轮转/亮屏检查/统计/描述/在线更新通道均保持原样）。

---

## v1.5.4

修复底部导航图标与文字错位。

### 修复

- v1.5.2 删除「计划」按钮后，导航图标仍按 `nth-of-type` 顺序绑定，导致每个图标往前错一位
  （黑名单显示 ⏱、白名单显示 🚫、规则集显示 🛡…）。
- 改为按 `data-p` 属性绑定：概览🏠、黑名单🚫、白名单🛡、规则集📄、备份📦、日志💾，
  与按钮数量/顺序彻底解耦。

---

## v1.5.3

修复 v1.5.2 概览页脚本错误。

### 修复

- v1.5.2 迁入概览页的 HTML 片段里，闭合标签被误写成字面量 `<\/...>`，浏览器按文本解析导致
  `segMod` / `segOnce` / `segSkip` 等节点不存在，`segBind()` 读 `null.children` 抛 TypeError，
  页面顶部报「运行出错」。本版把 34 处字面量改回真实 `</...>`，DOM 正常闭合。
- node 语法检查、seg id 唯一性、页面/按钮/圆点数量一致性均复核通过。

---

## v1.5.2

取消「计划」Tab，把里面的配置并入概览页。

### 变更

- 删除「计划」导航按钮与对应页面（`#p1`）；概览页新增「APP 监测清理」「高级选项」「写入配置」三块，按「运行状态 → 配置 → 模块播报 → 在线更新」顺序排列。
- 原 `#p1` 的压缩布局样式改挂到 `#cfgArea`，只作用于迁入的配置区，不影响概览页其它卡片。
- 页面数 `PAGES` 7→6，导航按钮、圆点指示器、页面切换索引同步为 6 个，翻页逻辑保持用 DOM 下标（不依赖 data-p 数字）。
- JS 的 fillPlan / 保存并应用等原样保留，进入概览页时照常填充与提交。

---

## v1.5.1

移除 WebUI「计划」页里已失效的定时设置。

### 变更

- 删除「每多少分钟 / 运行时段 / 每隔几天」三个输入框及对应 JS 读写与校验——
  定时清理已在 v1.5.0 移除，保留这些控件只会误导。「保存并应用」不再写 minute / what_time / what_day。
- APP 监测、高级选项等其余配置不受影响。

---

## v1.5.0

碎屏清理（BrokenClear）：移除定时，根治卡死，守护不空转。

### 破坏性变更

- **定时清理（crond）已移除**。`init.sh` / `state.sh` / `create_crond.sh` 不再启动 crond，
  crontab 规则清空。清理改为只由 APP 触发守护进程执行。
- **模块改名**：KernelSU 卡片显示「碎屏清理」，WebUI 显示「BrokenClear」。
  `id` 保持 `RegularlyClean` 不变，避免被管理器当成新模块重装丢配置。

### 修复

- **WebUI 卡死根治**：KSU App(uid 10411) 的 cgroup 被 HyperOS 整组冻结时，
  WebUI 派生的 shell 继承 `apps/uid_*` 卡在 `do_freezer_trap`。现在 `webui.sh`
  与 `create_crond.sh` 启动即把自身迁到 `/system` cgroup，子进程一并继承。
- **守护不空转**：开机守护由 C 二进制 `RegularlyClean` 改为 shell 版 `daemon.sh`
  （墙钟补偿，sleep 被信号中断不会退化成空转），并在启动时迁出可冻结 cgroup。
  `service.sh` / `state.sh` / `create_crond.sh` 的守护启动全部同步切换。

### 变更

- **更新通道首选 CNB**：`updateJson` 指向 `cnb.cool/fta-fork/RegularlyClean`，
  `update.json` 的 zipUrl / changelog 同步改 CNB；GitHub 仓库继续镜像发布作兜底。
  `update.sh` 对 CNB 地址直连、不套 GitHub 反代。
- WebUI 文案清除上一轮遗留的定时描述，运行状态显示「定时清理：已移除」。

---

## v1.4.5

修复「在线更新」卡片不显示，按钮排成一行。

### 修复

- **在线更新卡片被上传开关连带隐藏**。v1.4.4 的新卡片用了 `id="upCard"`，
  与既有的「上传我的规则」卡片重名。`getElementById` 只返回第一个匹配，
  `applyUploadVisibility()` 拿到的正是新卡片，于是 `upload_enabled=n` 时
  每次刷新状态都把它设为 `hidden`，概览页上一个按钮都看不见。
  - 在线更新卡片改 `onlineUpCard`
  - 上传卡片改 `uploadCard`，函数按新 id 取值
  - 9 个相关 id 全部复检唯一

### 变更

- 在线更新的三个按钮从两列网格 `grid2btn` 改为三列 `grid3btn`，
  排成一行不再换行；字号 12.5px、间距 6px，`nowrap` + 省略号防溢出
- 概览页卡片顺序调整为「运行状态 → 模块播报 → 在线更新」，
  常用的一键清理按钮上移，更新入口放到最下方

---

## v1.4.4

更新渠道增加镜像加速。

### 新增

- **`update.sh`**：模块内置的更新检查与下载通道，不依赖管理器
  - `check` 查版本，输出可解析的 `KEY=VALUE`
  - `download [版本]` 下载模块包到 `数据区/download/`
  - `mirrors` 逐源测速，列出当前哪些镜像可用
  - `url <原始URL>` 打印某地址的全部候选源
- **镜像自动回退**。候选顺序：原始地址 → jsdelivr CDN → `ghfast.top` /
  `gh-proxy.com` / `ghproxy.net` / `gh-proxy.net` / `ghproxy.cc` / `gh.llkk.cc`，
  逐个试到通为止。镜像只做 URL 前缀拼接，不改变内容。
- **WebUI「在线更新」卡片**：当前版本 / 远端版本 / 更新状态 + 检查更新、
  下载更新、镜像测速三个按钮。
- WebUI 新增 `webui.sh update {check|download|mirrors}` 后端入口。

### 修复

- **反代返回 200 但内容是 HTML 错误页**。实测 `gh-proxy.net` 对 raw 文件返回
  一张 195 字节的 HTML，HTTP 状态码是 200，只看状态码会把错误页当 update.json
  写下去。现在校验首字符必须是 `{`，否则换下一个源。
- 下载包强校验：`unzip -t` 完整性 + 必需文件存在性（`module.prop`、
  `customize.sh`、`clear.sh`、`utils.sh`、`daemon.sh`），不过就换源重试。

### 实测（本机，raw 直连不可用）

```
FAIL  https://raw.githubusercontent.com/.../update.json
FAIL  https://cdn.jsdelivr.net/gh/.../update.json
OK    https://ghfast.top/https://raw.githubusercontent.com/.../update.json
```

即：不加镜像时更新入口在本机完全不可用，加镜像后才能取到 1.4.3 的版本信息
并成功下载 95,851 B 的模块包。

---

## v1.4.3

守护进程改为 shell 实现，修复低电量下的空进程风暴。

### 修复

- **前台检测不再调用 su**。原 C 守护每轮对每个配置包名执行
  `su -c "dumpsys window | grep <包名> | grep mFocusedApp"`，单次拉起 5 个进程
  （su → sh → dumpsys → grep → grep），`c_while=10` 且配 2 个包时
  日均约 1.7 万次 su、8 万个短命进程。改为读 `/dev/cpuset/top-app/cgroup.procs`
  并用 shell 内建 `read` 解析，单轮约 1.9ms、零 fork、零 su。
- **循环计时改墙钟补偿**。原 C 版 `bl sleep` 后不检查返回值，`sleep()` 被信号中断
  会提前返回剩余秒数（POSIX 语义，libc 不重试）。低电量下系统频繁冻结/解冻后台进程，
  SIGCONT 每次中断就提前一轮，最坏退化为忙等空转。新版每轮以 `/proc/uptime`
  校准，睡眠不足则补足，从结构上消除这种退化。
- **top-app 组需按 `oom_score_adj` 过滤**。该组里混有 `adj=-1000` 的持久守护
  （如 MT 管理器的 `mtio daemon`）和 `adj=100` 的可见进程，直接匹配会持续误判为前台。
  现只认 `adj=0`，且 cmdline 首段必须等于包名或 `<包名>:<子进程>`，
  避免命令行里带包名字样的 shell 进程被误判。
- **`c_clear_sleep` 默认 4 → 120**。原值配合 `c_while=5` 时几乎每轮轮询都触发一次
  `clear.sh`，而单次 clear.sh 会 fork 数十个进程，是进程堆积的主因。

### 变更

- 新增 `daemon.sh`，`service.sh` 改为拉起它；C 二进制 `RegularlyClean` 保留在包内
  供回退，不再被启动
- `utils.sh` 的 `list_daemon_pids` / `killAll` 同时识别 shell 守护与旧 C 进程
- `c_while` 默认 5 → 30
- 配置键完全兼容，升级后仍读同一份 `config.ini`

### 实测

| 指标 | C 版 | shell 版 |
|---|---|---|
| 60–120 秒窗口总 CPU | 610ms / 60s（10.2 ms/s） | 230ms / 120s（1.92 ms/s） |
| 单轮前台检测 | 37–48 ms + 5 个进程 | 约 1.9 ms，零 fork |
| 日均 su 调用 | 约 17,280 次 | 0 |

---

## v1.4.2

权限收紧 + 定时规则修复。

### 修复

- **定时规则分钟字段越界**：`config.ini` 的 `minute` 允许填到 60，`init.sh` 直接拼成 `*/60`，超出 cron 合法域 0-59（busybox crond 退化为只命中 0 分）。现在 `minute=0` 与 `60` 一律生成 `0`，非法值回落 `*/10`；默认配置改为 `minute=0`
- **0 点整点被漏掉**：默认 `what_time=1-23` 不含 0，每天 00:00-00:59 这一小时不清理。默认值改为 `0-23`
- 日志时间戳用 `date '+%g/%m/%d'`，`%g` 是 ISO 两位年份，显示成 `26/12/14`；改为 `%Y`
- `init.sh` 回显多行 crontab 时，第二行没有时间戳前缀混进日志，改用 `tr '\n' ';'` 压成单行

### 安全

- **权限从 0777 收紧到 0755/0644**：`service.sh`、`init.sh`、`state.sh`、`customize.sh`、`webroot/webui.sh` 共 7 处 `chmod -R 0777` 与 8 处 `chmod 0666`，等于把黑名单、白名单、配置文件交给任意应用改写。新增 `utils.sh` 的 `fix_perms()` 统一处理：目录 0755、普通文件 0644、脚本与主程序 0755
- `init.sh` 每次运行都会把 `data/` 重置回 0777，是权限反弹的根源，一并替换为 `fix_perms`

### 变更

- `c_while` 5 → 10：C 守护每 5 秒轮询一次，实测 43 分钟累计子进程 CPU 54.4 秒；改 10 秒后 60 秒窗口增量 470ms（约 0.78% 单核），主进程自身占用仍为 0
- 13 个脚本的 `MODDIR=${0%/*}` 改为 `MODDIR=$(cd "$(dirname "$0")" && pwd)`：原写法在相对路径调用时（如 `cd 模块目录 && sh clear.sh`）会把 `MODDIR` 解析成脚本名本身，后续 `. utils.sh` 直接失败
- `rules_online=y` 补上调度入口：`init.sh` 生成 crontab 时追加 `30 3 * * 1 rules_fetch.sh pull author:mariusarva --mode=merge`。此前该开关只存在于配置，脚本里没有任何调用点，在线规则实际从不刷新

---

## v1.4.1

日志页精简，规则自检下线。

### 移除

- **规则自检整体撤掉**：日志页按钮、`webui.sh` 的 `check` / `check-status` 两个分支、`preview.sh` 里的 `do_check` 与 `--check` 入口全部删除；概览页说明文字同步去掉
- `preview.sh` 恢复为纯预览脚本（v1.3 曾整体删除，这里只带回预览部分，不带自检）

### 日志页

- 按钮从 4 个减到 2 个：刷新 / 清空日志，等宽并排一行
- 查看深度改为 `300 行` / `1000 行` 分段切换，不再占用独立按钮；只影响读取 log.txt 末尾的行数，不动轮转阈值
- 手动「按阈值轮转」移入「轮转设置」折叠区，与阈值配置同处

### 轮转设置

- 重排为三行：自动轮转（关/开 分段）→ 保留行数 / 大小上限两列 → 保存设置 / 按阈值轮转 等宽并排
- 数值范围移入输入框 placeholder，去掉冗余副标题
- 删掉一条把日志页按钮压成单列的过时 CSS（`#p5 > .card:last-of-type .btns:last-of-type{grid-template-columns:1fr}`，原先是给自检独占整行用的）

### 修复

- 黑/白名单页点「清空」时，执行结果被写到概览页的输出区，当场看不到。现在写入后自动切回概览页
- 打包清单补上 `preview.sh` 与 `webroot` 断言：v1.4 的 zip 缺这个脚本，装上后「清理预览」会报错

---

## v1.3

界面重做 + 规则集稳定性修复。

### 界面

- **底部导航栏**：原来顶部的七个标签移到底部，图标 + 文字，选中态胶囊高亮
- **Material 3 视觉**：无边框大圆角卡片、纯色背景分层、胶囊按钮，去掉全部渐变与投影
- **配色收敛**：主按钮、分段选中、底栏选中统一为中性深灰，青绿高亮全部移除
- **顶部精简**：模块图标与 KSU 卡片重复，隐藏；标题压缩成一行
- **去掉预览按钮**：输出区此前挂在默认隐藏的上传卡片里，永远看不到，功能一并移除，规则集只保留「整份导入」

### 沉浸（edge-to-edge）

- `html` 补背景色——只给 `body` 设背景时，WebView 画布按白色填充，深色页面上下一露两条色带
- `theme-color` 与页面背景同色
- 安全区改用 KSU 注入的 `var(--safe-area-inset-*)`，`env()` 在 WebView 里恒为 0
- `@import "/internal/insets.css"`
- 视口高度三层兜底：`100vh` → `100dvh` → `var(--vh)`，配合 JS 在 resize / orientationchange / visualViewport 时写入

### 规则集

- **列表卡死**：索引缓存过期后每次请求都重新下载，网络抖动时白等 8 秒超时才回落，连点几次就堆进程。缓存 TTL 从 10 分钟延长到 1 小时，且失败回落时给缓存续期，不再反复重试
- **`loadRules is not defined`**：`/*` 注释块缺少 `*/`，把后面的函数定义整段吞掉。已修复

### 其他

- 移除 `preview.sh`（预览功能下线）
- 脚本注释清理，去掉日期式改动说明与长段解释

---

## v1.2

清理链路与规则集页的集中修复版。这一版解决的是「功能在、但静默失效」的一类问题——进程还在、日志还在，实际什么都没干。

### 清理链路