#!/usr/bin/env python3
"""Package every app in apps/ for a release: one zip per app and the index apps.json.

    python3 tools/build.py --repo owner/name --tag r12 [--out dist]

Each apps/<id>/ must hold app.json (with "id" equal to the folder name, "name" and
"version") and its main file. The zips are reproducible (sorted entries, fixed
timestamps), so an unchanged app keeps its sha256 between releases. The download
addresses in apps.json point at the release `--tag` of `--repo`. Standard library only.
"""

import argparse
import hashlib
import json
import os
import re
import sys
import zipfile

ID = re.compile(r"^[a-z0-9][a-z0-9_-]{0,39}$")
VERSION = re.compile(r"^\d+(\.\d+)*$")
FIXED_TIME = (2020, 1, 1, 0, 0, 0)
KEEP = ("id", "name", "version", "description", "author", "devices", "min_khome")


def fail(message):
    sys.exit("build: " + message)


def check(app_dir, manifest):
    folder = os.path.basename(app_dir)
    if not ID.match(str(manifest.get("id", ""))) or manifest["id"] != folder:
        fail("%s: app.json's id must be the folder name (lowercase letters, digits, - and _)" % folder)
    if not isinstance(manifest.get("name"), str) or not manifest["name"]:
        fail("%s: app.json needs a name" % folder)
    if not VERSION.match(str(manifest.get("version", ""))):
        fail("%s: app.json needs a version like 1.0.0" % folder)
    main = manifest.get("main", "main.lua")
    if not os.path.isfile(os.path.join(app_dir, main)):
        fail("%s: %s is missing" % (folder, main))


def package(app_dir, out_dir):
    with open(os.path.join(app_dir, "app.json"), encoding="utf-8") as f:
        manifest = json.load(f)
    check(app_dir, manifest)
    app_id, version = manifest["id"], manifest["version"]
    name = "%s-%s.zip" % (app_id, version)
    path = os.path.join(out_dir, name)
    files = []
    for root, dirs, names in os.walk(app_dir):
        dirs[:] = sorted(d for d in dirs if not d.startswith("."))
        for n in sorted(names):
            if n.startswith("."):
                continue
            full = os.path.join(root, n)
            if os.path.islink(full):
                fail("%s: links aren't allowed (%s)" % (app_id, full))
            files.append(full)
    with zipfile.ZipFile(path, "w", zipfile.ZIP_DEFLATED) as z:
        for full in files:
            rel = os.path.relpath(full, app_dir).replace(os.sep, "/")
            info = zipfile.ZipInfo(app_id + "/" + rel, FIXED_TIME)
            info.compress_type = zipfile.ZIP_DEFLATED
            info.external_attr = 0o644 << 16
            with open(full, "rb") as f:
                z.writestr(info, f.read())
    with open(path, "rb") as f:
        data = f.read()
    entry = {k: manifest[k] for k in KEEP if k in manifest}
    entry.update(file=name, sha256=hashlib.sha256(data).hexdigest(), size=len(data))
    return entry


def main():
    p = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    p.add_argument("--repo", required=True, help="owner/name of the GitHub repository")
    p.add_argument("--tag", required=True, help="the release the files will be attached to")
    p.add_argument("--name", default=None, help="the repository's name as khome shows it")
    p.add_argument("--apps", default="apps")
    p.add_argument("--out", default="dist")
    a = p.parse_args()
    os.makedirs(a.out, exist_ok=True)
    base = "https://github.com/%s/releases/download/%s/" % (a.repo, a.tag)
    apps = []
    for d in sorted(os.listdir(a.apps)):
        full = os.path.join(a.apps, d)
        if os.path.isdir(full) and not d.startswith("."):
            entry = package(full, a.out)
            entry["url"] = base + entry.pop("file")
            apps.append(entry)
            print("packaged %s %s" % (entry["id"], entry["version"]))
    index = {"format": 1, "name": a.name or a.repo, "apps": apps}
    with open(os.path.join(a.out, "apps.json"), "w", encoding="utf-8") as f:
        json.dump(index, f, indent=2, ensure_ascii=False)
        f.write("\n")
    print("wrote %s with %d app(s)" % (os.path.join(a.out, "apps.json"), len(apps)))


if __name__ == "__main__":
    main()
