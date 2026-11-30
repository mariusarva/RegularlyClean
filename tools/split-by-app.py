#!/usr/bin/env python3
"""把整份黑名单按 APP 拆成 apps/<包名>.txt，并生成 apps/index.json。

用法：
    python3 tools/split-by-app.py [源黑名单] [输出目录]

拆分规则：
- 规则里出现 /data/data/<pkg>、/data/user/0/<pkg>、/data/user_de/0/<pkg>、
  /data/media/0/Android/data/<pkg> 的，归到该 pkg
- 通配包名（如 /data/data/*/cache/&*）无法归属具体 APP，单独归到 __common__
- 白名单同理拆成 apps/<pkg>.white.txt，没有对应项的 APP 不生成白名单文件

产出：
    <out>/index.json          清单（含每个 APP 的规则数与中文名）
    <out>/<pkg>.txt           该 APP 的黑名单
    <out>/<pkg>.white.txt     该 APP 的白名单（可选）
"""
import json
import os
import re
import sys

# 常见 APP 的中文名，用于在线列表里显示。不在表里的用包名兜底。
APP_NAMES = {
    "com.tencent.mm": "微信",
    "com.tencent.mobileqq": "QQ",
    "com.tencent.androidqqmail": "QQ邮箱",
    "com.quark.clouddrive": "夸克网盘",
    "com.coolapk.market": "酷安",
    "com.larus.nova": "番茄小说",
    "com.eg.android.AlipayGphone": "支付宝",
    "org.telegram.messenger.web": "Telegram",
    "com.bytedance.android.doubaoime": "豆包输入法",
    "com.miui.cloudbackup": "小米云备份",
    "com.miui.voiceassist": "小爱语音助手",
    "com.miui.home": "系统桌面",
    "com.miui.securitycenter": "手机管家",
    "com.miui.player": "音乐",
    "com.miui.notes": "笔记",
    "com.miui.carlink": "CarWith",
    "com.miui.core": "MIUI 核心组件",
    "com.xiaomi.smarthome": "米家",
    "com.xiaomi.aicr": "小米智能助理",
    "com.xiaomi.finddevice": "查找设备",
    "com.android.browser": "浏览器",
    "com.android.fileexplorer": "文件管理",
    "com.android.calendar": "日历",
    "com.android.contacts": "联系人",
    "com.android.deskclock": "时钟",
    "com.android.mms": "短信",
    "com.android.soundrecorder": "录音机",
    "com.autonavi.minimap": "高德地图",
    "com.mipay.wallet": "小米钱包",
    "com.sdu.didi.psnger": "滴滴出行",
    "com.tmri.app.main": "交管12123",
    "com.xiaofeiji.app.disk": "小飞机网盘",
    "cn.ninebot.ninebot": "九号出行",
    "li.songe.gkd.plus": "GKD",
    "bin.mt.plus": "MT管理器",
    "bin.mt.plus.canary": "MT管理器(测试)",
    "android": "系统 android 进程",
    "System": "系统进程",
    ".um": "友盟 SDK",
}

PKG_RE = re.compile(r'/data/(?:data|user/0|user_de/0|media/0/Android/data)/([A-Za-z0-9._]+)')
COMMON = "__common__"


def classify(line):
    """返回该规则归属的包名；通配或无法归属返回 COMMON。"""
    m = PKG_RE.search(line)
    if not m:
        return COMMON
    pkg = m.group(1)
    if pkg in ("*", ".", ".."):
        return COMMON
    return pkg


def read_rules(path):
    out = []
    for raw in open(path, encoding="utf-8"):
        s = raw.rstrip("\n")
        st = s.strip()
        if not st or st.startswith("#"):
            continue
        out.append(st)
    return out


def split_file(src, outdir, suffix, header_tpl):
    if not os.path.isfile(src):
        return {}
    buckets = {}
    for line in read_rules(src):
        buckets.setdefault(classify(line), []).append(line)
    for pkg, rules in buckets.items():
        fn = os.path.join(outdir, pkg + suffix)
        with open(fn, "w", encoding="utf-8") as f:
            f.write(header_tpl.format(pkg=pkg, n=len(rules)))
            for r in rules:
                f.write(r + "\n")
    return {k: len(v) for k, v in buckets.items()}


def main():
    src_black = sys.argv[1] if len(sys.argv) > 1 else "rules/mariusarva-blacklist.txt"
    src_white = sys.argv[2] if len(sys.argv) > 2 else "rules/mariusarva-whitelist.txt"
    outdir = sys.argv[3] if len(sys.argv) > 3 else "rules/apps"

    os.makedirs(outdir, exist_ok=True)

    head_b = (
        "# ============================================================\n"
        "# RegularlyClean · 黑名单片段 · {pkg}\n"
        "# 共 {n} 条规则，来源 mariusarva 实机配置\n"
        "# 可单独下载，也可在 WebUI「规则集」页按 APP 勾选\n"
        "# ============================================================\n"
    )
    head_w = (
        "# ============================================================\n"
        "# RegularlyClean · 白名单片段 · {pkg}\n"
        "# 共 {n} 条规则，来源 mariusarva 实机配置\n"
        "# ============================================================\n"
    )

    nb = split_file(src_black, outdir, ".txt", head_b)
    nw = split_file(src_white, outdir, ".white.txt", head_w)

    # 清单
    apps = []
    for pkg in sorted(set(nb) | set(nw)):
        if pkg == COMMON:
            continue
        apps.append({
            "pkg": pkg,
            "name": APP_NAMES.get(pkg, pkg),
            "black": nb.get(pkg, 0),
            "white": nw.get(pkg, 0),
        })
    apps.sort(key=lambda a: (-a["black"], a["pkg"]))

    idx = {
        "updated": __import__("datetime").date.today().isoformat(),
        "source": "mariusarva",
        "base": "https://raw.githubusercontent.com/mariusarva/RegularlyClean/main/rules/apps/",
        "common": {
            "name": "通用（不限 APP）",
            "black": nb.get(COMMON, 0),
            "white": nw.get(COMMON, 0),
            "blacklist": COMMON + ".txt",
            "whitelist": COMMON + ".white.txt",
        },
        "apps": apps,
    }
    with open(os.path.join(outdir, "index.json"), "w", encoding="utf-8") as f:
        json.dump(idx, f, ensure_ascii=False, indent=2)
        f.write("\n")

    print("输出目录:", outdir)
    print("APP 数:", len(apps))
    print("通用规则: 黑 %d / 白 %d" % (nb.get(COMMON, 0), nw.get(COMMON, 0)))
    print("规则合计: 黑 %d / 白 %d" % (sum(nb.values()), sum(nw.values())))
    print()
    for a in apps[:15]:
        print("  %-42s %-14s 黑%-3d 白%d" % (a["pkg"], a["name"], a["black"], a["white"]))


if __name__ == "__main__":
    main()
