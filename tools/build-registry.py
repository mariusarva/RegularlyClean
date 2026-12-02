#!/usr/bin/env python3
"""生成 rules/registry.json —— 在线规则集的唯一聚合索引。

把「上传人」和「APP」两个维度都写进同一份文件，
rules_fetch.sh 只读这一份就能按任一维度列出、筛选、下载。

用法：
    python3 tools/build-registry.py [rules 根目录]

目录约定（每个上传人一个目录）：
    rules/authors/<author>/index.json     该人的清单（本脚本读这个）
    rules/authors/<author>/<pkg>.txt      该人的 APP 黑名单片段
    rules/authors/<author>/<pkg>.white.txt

产物：
    rules/registry.json
"""
import json
import os
import sys
import datetime

RAW = "https://raw.githubusercontent.com/mariusarva/RegularlyClean/main/rules/"


def read_json(p):
    with open(p, encoding="utf-8") as f:
        return json.load(f)


def main():
    root = sys.argv[1] if len(sys.argv) > 1 else "rules"
    authors_dir = os.path.join(root, "authors")
    authors = []
    app_map = {}

    if os.path.isdir(authors_dir):
        for name in sorted(os.listdir(authors_dir)):
            d = os.path.join(authors_dir, name)
            idxp = os.path.join(d, "index.json")
            if not os.path.isfile(idxp):
                continue
            meta = read_json(idxp)
            aid = meta.get("id", name)
            base = RAW + "authors/%s/" % name
            apps = []
            for a in meta.get("apps", []):
                pkg = a["pkg"]
                apps.append({
                    "pkg": pkg,
                    "name": a.get("name", pkg),
                    "black": a.get("black", 0),
                    "white": a.get("white", 0),
                    "blacklist": pkg + ".txt",
                    "whitelist": pkg + ".white.txt",
                })
                app_map.setdefault(pkg, {"pkg": pkg, "name": a.get("name", pkg), "sources": []})
                app_map[pkg]["sources"].append({
                    "author": aid,
                    "base": base,
                    "black": a.get("black", 0),
                    "white": a.get("white", 0),
                })
            # 同时生成该人的合并文件，供 author 级整份下载（避免 42 个 APP 逐个请求）
            for kind, suffix in (("black", ".txt"), ("white", ".white.txt")):
                outp = os.path.join(d, "__all__" + suffix)
                lines = [
                    "# ============================================================",
                    "# RegularlyClean · %s · 全部%s规则" % (aid, "黑名单" if kind == "black" else "白名单"),
                    "# 由 tools/build-registry.py 合并，供整份下载使用",
                    "# ============================================================",
                ]
                for a in meta.get("apps", []):
                    fp = os.path.join(d, a["pkg"] + suffix)
                    if not os.path.isfile(fp):
                        continue
                    for line in open(fp, encoding="utf-8"):
                        t = line.strip()
                        if t and not t.startswith("#"):
                            lines.append(t)
                with open(outp, "w", encoding="utf-8") as f:
                    f.write("\n".join(lines) + "\n")

            authors.append({
                "id": aid,
                "name": meta.get("name", aid),
                "device": meta.get("device", "unknown"),
                "desc": meta.get("desc", ""),
                "base": base,
                "apps": apps,
                "app_count": len(apps),
                # 总数必须含 common（通配/系统路径）部分。
                # 原来只 sum(per-app)，WebUI 上显示成「黑 62 / 白 11」，
                # 而实际整份是 123 / 56，差的那部分全在 common 里。
                "black_total": sum(x["black"] for x in apps) + ((meta.get("common") or {}).get("black") or 0),
                "white_total": sum(x["white"] for x in apps) + ((meta.get("common") or {}).get("white") or 0),
                "common": meta.get("common"),
            })

    reg = {
        "updated": datetime.date.today().isoformat(),
        "schema": 1,
        "authors": authors,
        "apps": sorted(app_map.values(), key=lambda x: (-len(x["sources"]), x["pkg"])),
    }

    out = os.path.join(root, "registry.json")
    with open(out, "w", encoding="utf-8") as f:
        json.dump(reg, f, ensure_ascii=False, indent=2)
        f.write("\n")

    print("输出:", out)
    print("上传人:", len(authors))
    for a in authors:
        print("  %-16s %-10s %3d 个 APP / 黑 %d / 白 %d"
              % (a["id"], a["device"], a["app_count"], a["black_total"], a["white_total"]))
    print("APP 总数:", len(reg["apps"]))


if __name__ == "__main__":
    main()
