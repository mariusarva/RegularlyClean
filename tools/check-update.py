#!/usr/bin/env python3
"""模拟 KernelSU / Magisk 的在线更新检查，用于本地验证 update.json 是否可用。

用法：
    python3 tools/check-update.py [本地 module.prop 路径]

流程与模块管理器一致：
    1. 读本地 module.prop 的 versionCode
    2. 拉取 updateJson 指向的 update.json
    3. 比较 versionCode，判断是否有更新
    4. 有更新则下载 zipUrl，校验是否为合法模块包
"""
import json
import os
import subprocess
import sys
import tempfile
import urllib.request
import zipfile

DEFAULT_PROP = "/data/adb/modules/RegularlyClean/module.prop"
UPDATE_URL = "https://raw.githubusercontent.com/mariusarva/RegularlyClean/main/update.json"
REQUIRED = ["module.prop", "clear.sh", "utils.sh", "customize.sh", "RegularlyClean",
            "webroot/index.html", "scheduled_tasks/create_crond.sh", "remote_rules.sh"]


def read_prop(path):
    d = {}
    with open(path, encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            k, v = line.split("=", 1)
            d[k.strip()] = v.strip()
    return d


def main():
    prop_path = sys.argv[1] if len(sys.argv) > 1 else DEFAULT_PROP
    if not os.path.isfile(prop_path):
        print("本地 module.prop 不存在:", prop_path)
        return 2

    local = read_prop(prop_path)
    lv = local.get("version", "?")
    lc = local.get("versionCode", "0")
    print("=== 本地 ===")
    print("  version     :", lv)
    print("  versionCode :", lc)
    print("  updateJson  :", local.get("updateJson", "(未配置)"))

    if not local.get("updateJson"):
        print("\n本地没有 updateJson，模块管理器不会检查更新。")
        return 1

    print("\n=== 拉取 update.json ===")
    print("  URL:", UPDATE_URL)
    try:
        req = urllib.request.Request(UPDATE_URL, headers={"User-Agent": "update-check"})
        with urllib.request.urlopen(req, timeout=45) as r:
            raw = r.read()
        print("  HTTP 200，%d 字节" % len(raw))
    except Exception as e:
        print("  拉取失败:", e)
        return 3

    try:
        info = json.loads(raw)
    except Exception as e:
        print("  JSON 解析失败:", e)
        return 4

    print("\n=== 远端 ===")
    missing = [k for k in ("version", "versionCode", "zipUrl", "changelog") if k not in info]
    for k in ("version", "versionCode", "zipUrl", "changelog"):
        print("  %-12s: %s" % (k, info.get(k, "(缺)")))
    if missing:
        print("  !! 缺少字段:", ", ".join(missing))
        return 5

    if not isinstance(info["versionCode"], int):
        print("  !! versionCode 不是整数，模块管理器会解析失败")
        return 6

    print("\n=== 版本比较 ===")
    try:
        local_code = int(lc)
    except ValueError:
        print("  本地 versionCode 不是整数:", lc)
        return 7
    print("  本地 %d  vs  远端 %d" % (local_code, info["versionCode"]))

    if info["versionCode"] <= local_code:
        print("\n结果：已是最新，不会提示更新。")
        print("（想验证有更新的情形，把远端 versionCode 调到 > %d 再发版）" % local_code)
        return 0

    print("\n结果：检测到新版本 v%s，开始下载" % info["version"])

    print("\n=== 下载 zipUrl ===")
    print("  URL:", info["zipUrl"])
    try:
        req = urllib.request.Request(info["zipUrl"], headers={"User-Agent": "update-check"})
        with urllib.request.urlopen(req, timeout=180) as r:
            data = r.read()
        print("  下载完成，%d 字节" % len(data))
    except Exception as e:
        print("  下载失败:", e)
        return 8

    print("\n=== 校验包结构 ===")
    tmp = tempfile.NamedTemporaryFile(suffix=".zip", delete=False)
    tmp.write(data)
    tmp.close()
    try:
        with zipfile.ZipFile(tmp.name) as z:
            names = set(z.namelist())
            bad = z.testzip()
            if bad:
                print("  !! 压缩包损坏，首个坏文件:", bad)
                return 9
            print("  压缩包完整，%d 个条目" % len(names))
            ok = True
            for f in REQUIRED:
                if f in names:
                    print("  OK   ", f)
                else:
                    print("  缺!!  ", f)
                    ok = False
            prop = read_prop_from_zip(z)
            print("\n=== 包内 module.prop ===")
            for k in ("id", "version", "versionCode", "author"):
                print("  %-12s: %s" % (k, prop.get(k, "(缺)")))
            if prop.get("versionCode") != str(info["versionCode"]):
                print("  !! 包内 versionCode 与 update.json 不一致")
                ok = False
            if prop.get("id") != local.get("id"):
                print("  !! 包内 id 与本地不一致，模块管理器会拒绝更新")
                ok = False
    finally:
        os.unlink(tmp.name)

    print("\n结果：%s" % ("更新链路完整可用" if ok else "链路有问题，见上面 !! 项"))
    return 0 if ok else 10


def read_prop_from_zip(z):
    d = {}
    with z.open("module.prop") as f:
        for line in f.read().decode("utf-8", "replace").splitlines():
            line = line.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            k, v = line.split("=", 1)
            d[k.strip()] = v.strip()
    return d


sys.exit(main())
