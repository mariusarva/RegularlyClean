#!/usr/bin/env python3
"""CNB Release 发布：建/复用 release，上传模块 zip 附件，确认上传。

用法：python3 tools/cnb-publish-release.py <version> <zip路径>
环境变量：CNB_TOKEN（流水线内置临时令牌）、CNB_REPO_SLUG（默认 fta-fork/RegularlyClean）、
CNB_API_ENDPOINT（默认 https://api.cnb.cool）、CNB_BRANCH（默认 main）。
附件名固定 RegularlyClean-<版本>.zip，update.json 的 zipUrl 按这个文件名直拼。
"""
import json
import os
import re
import shutil
import sys
import urllib.error
import urllib.request
import zipfile

if len(sys.argv) < 3:
    sys.exit("用法: cnb-publish-release.py <version> <zip路径>")

VERSION = sys.argv[1].lstrip("v")
ZIP = sys.argv[2]

TOKEN = os.environ.get("CNB_TOKEN") or ""
if not TOKEN:
    sys.exit("缺 CNB_TOKEN（流水线内置临时令牌未注入）")
REPO = os.environ.get("CNB_REPO_SLUG") or "fta-fork/RegularlyClean"
BASE = (os.environ.get("CNB_API_ENDPOINT") or "https://api.cnb.cool").rstrip("/")
BRANCH = (os.environ.get("CNB_BRANCH") or "main").strip() or "main"
TAG = "v" + VERSION
ASSET = "RegularlyClean-%s.zip" % VERSION

# ---- 包内容校验：module.prop 版本一致 + rc-core/module.prop 在包内 ----
if not os.path.isfile(ZIP):
    sys.exit("找不到 zip: " + ZIP)
try:
    with zipfile.ZipFile(ZIP) as zf:
        names = set(zf.namelist())
        for need in ("module.prop", "rc-core", "clear.sh", "customize.sh", "update.sh"):
            if need not in names:
                sys.exit("zip 内缺少 %s: %s" % (need, ZIP))
        prop = zf.read("module.prop").decode("utf-8", "replace")
except (OSError, KeyError, zipfile.BadZipFile) as exc:
    sys.exit("zip 校验失败 %s %s" % (ZIP, exc))

m = re.search(r"^version=(.+)$", prop, re.M)
if not m or m.group(1).strip() != VERSION:
    sys.exit("module.prop version=%s 与发布版本 %s 不一致" %
             ((m.group(1).strip() if m else "?"), VERSION))
mc = re.search(r"^versionCode=(\d+)", prop, re.M)
print("包校验通过: version=%s versionCode=%s rc-core 在包内" %
      (VERSION, mc.group(1) if mc else "?"), flush=True)

# ---- 附件名固定 RegularlyClean-<版本>.zip ----
if os.path.basename(ZIP) != ASSET:
    renamed = os.path.join(os.path.dirname(os.path.abspath(ZIP)), ASSET)
    shutil.copyfile(ZIP, renamed)
    ZIP = renamed


def api(method, path, body=None, timeout=120):
    data = json.dumps(body).encode() if body is not None else None
    req = urllib.request.Request(BASE + path, data=data, method=method)
    req.add_header("Authorization", "Bearer " + TOKEN)
    req.add_header("Content-Type", "application/json")
    req.add_header("Accept", "application/vnd.cnb.api+json")
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            raw = resp.read()
            return resp.status, (json.loads(raw) if raw else None)
    except urllib.error.HTTPError as exc:
        return exc.code, exc.read().decode("utf-8", "replace")[:400]


def body_text():
    for cand in ("CHANGELOG.md", os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "CHANGELOG.md")):
        if os.path.isfile(cand):
            try:
                text = open(cand, encoding="utf-8").read()
            except OSError:
                continue
            mm = re.search(r"^##\s+v" + re.escape(VERSION) + r"\b.*?(?=^##\s|\Z)",
                           text, re.M | re.S)
            if mm:
                return mm.group(0).strip()
    return "碎屏清理 v" + VERSION


status, existing = api("GET", "/%s/-/releases/tags/%s" % (REPO, TAG))
release_id = None
if status == 200 and isinstance(existing, dict) and existing.get("id"):
    release_id = existing["id"]
    print("release 已存在:", release_id, flush=True)
elif status not in (200, 404):
    sys.exit("查询 release 失败 %s %s" % (status, existing))
else:
    status, created = api("POST", "/%s/-/releases" % REPO, {
        "tag_name": TAG,
        "target_commitish": BRANCH,
        "name": TAG,
        "body": body_text(),
        "draft": False,
        "prerelease": False,
        "make_latest": "true",
    })
    if status not in (200, 201) or not isinstance(created, dict):
        sys.exit("建 release 失败 %s %s" % (status, created))
    release_id = created["id"]
    print("release 新建:", release_id, flush=True)

size = os.path.getsize(ZIP)
status, up = api("POST", "/%s/-/releases/%s/asset-upload-url" % (REPO, release_id), {
    "asset_name": ASSET,
    "size": size,
    "overwrite": True,
    "ttl": 0,
})
if status not in (200, 201) or not isinstance(up, dict):
    sys.exit("取上传地址失败 %s %s" % (status, up))

put = urllib.request.Request(up["upload_url"], data=open(ZIP, "rb").read(), method="PUT")
put.add_header("Content-Length", str(size))
with urllib.request.urlopen(put, timeout=600) as resp:
    print("上传附件:", resp.status, ASSET, size, flush=True)

verify = up["verify_url"]
path = verify.split(BASE, 1)[-1] if verify.startswith(BASE) else verify
if "ttl=" not in path:
    path += ("&" if "?" in path else "?") + "ttl=0"
status, _ = api("POST", path, {})
if status not in (200, 201):
    sys.exit("确认上传失败 %s" % status)

status, rel = api("GET", "/%s/-/releases/%s" % (REPO, release_id))
assets = [(a.get("name"), a.get("size"), a.get("hash_value")) for a in (rel or {}).get("assets", [])]
print("发布完成:", TAG, release_id, assets, flush=True)
