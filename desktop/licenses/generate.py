#!/usr/bin/env python3
"""Collects the licence texts of everything in the desktop app.

Writes frontend/src/assets/licenses.json, which the app shows under Settings >
Open-Source Licenses. Run it after a change of Go or npm packages:

    (cd frontend && npm ci && npm run build) && python3 licenses/generate.py

With --check it only compares the package names with the file and fails if one is
missing, has gone, or has a licence that is not in ALLOWED. CI does that.
"""
import json
import os
import re
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

DESKTOP = Path(__file__).resolve().parent.parent
FRONTEND = DESKTOP / "frontend"
OUT = FRONTEND / "src/assets/licenses.json"
OURS = "github.com/hoep/"
# The OpenVPN core is the one of the iOS app.
IOS_TEXTS = "../ios/Core/Sources/PrivycsCore/Resources/licenses/"
# Nothing by others under GPL, LGPL or AGPL: see LICENSE_NOTES.md.
ALLOWED = {"MIT", "BSD", "ISC", "0BSD", "Apache-2.0", "MPL-2.0 OR Apache-2.0"}
LICENSE_FILE = re.compile(r"(?i)^(licen[sc]e|copying|notice)([.-]|$)")


def texts(folder: Path) -> str:
    files = sorted(f for f in folder.iterdir() if f.is_file() and LICENSE_FILE.match(f.name))
    files += sorted(f for f in folder.glob("licenses/*") if f.is_file())  # code taken over by the package
    return "\n\n----------\n\n".join(f.read_text(errors="replace").strip() for f in files)


def kind(text: str) -> str:
    """Strictest first, so that a file with several licences is not taken for the mildest."""
    flat = " ".join(text.split()).lower()
    for name, mark in (("GPL", "gnu general public license"), ("GPL", "gnu lesser general"), ("GPL", "gnu affero"),
                       ("MPL", "mozilla public license"), ("Apache-2.0", "apache license"),
                       ("BSD", "redistribution and use in source and binary forms"),
                       ("MIT", "permission is hereby granted, free of charge"),
                       ("ISC", "permission to use, copy, modify, and/or distribute"),
                       ("ISC", "permission to use, copy, modify, and distribute")):
        if mark in flat:
            return name
    return "?"


def go_list(system: str) -> str:
    env = dict(os.environ, GOOS=system, GOARCH="amd64", CGO_ENABLED="1")
    return subprocess.run(
        ["go", "list", "-tags", "desktop,production,webkit2_41", "-deps",
         "-f", "{{with .Module}}{{.Path}}|{{.Version}}|{{.Dir}}{{end}}", "."],
        cwd=DESKTOP, env=env, check=True, stdout=subprocess.PIPE, text=True).stdout


def go_modules() -> dict:
    found = {}
    with ThreadPoolExecutor() as pool:
        outputs = list(pool.map(go_list, ("linux", "darwin", "windows")))
    for out in outputs:
        for line in filter(None, out.splitlines()):
            path, version, folder = line.split("|")
            if path.startswith(OURS):
                continue
            # Its files say MIT, but it has no licence file of its own.
            text = (DESKTOP / "licenses/amneziawg-windows.txt").read_text() \
                if path == "github.com/amnezia-vpn/amneziawg-windows" else texts(Path(folder))
            found[path] = {"name": path, "version": version, "license": kind(text),
                           "url": "https://pkg.go.dev/" + path, "text": text}
    return found


def npm_packages() -> dict:
    """Packages that the bundler really puts into the app, plus the CSS of Tailwind."""
    with tempfile.TemporaryDirectory() as tmp:
        subprocess.run(["npx", "vite", "build", "--sourcemap", "--outDir", tmp, "--emptyOutDir"],
                       cwd=FRONTEND, check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        names = {"tailwindcss"}
        for f in Path(tmp).rglob("*.map"):
            for source in json.loads(f.read_text())["sources"]:
                if m := re.search(r".*node_modules/((?:@[^/]+/)?[^/]+)", source):
                    names.add(m[1])
    found = {}
    for name in names:
        folder = FRONTEND / "node_modules" / name
        package = json.loads((folder / "package.json").read_text())
        text = texts(folder)
        if name == "@headlessui/vue":  # not in the package
            text = (DESKTOP / "licenses/headlessui.txt").read_text()
        declared = re.sub(r"^BSD-.*", "BSD", package["license"].strip("()"))
        found[name] = {"name": name, "version": package["version"], "license": declared,
                       "url": "https://www.npmjs.com/package/" + name, "text": text}
    return found


def others() -> dict:
    read = lambda p: (DESKTOP / p).read_text()
    go = Path(subprocess.run(["go", "env", "GOROOT"], check=True, stdout=subprocess.PIPE, text=True).stdout.strip())
    return {e["name"]: e for e in (
        {"name": "Go", "version": "", "license": "BSD", "url": "https://go.dev", "text": (go / "LICENSE").read_text()},
        {"name": "Wintun (Windows)", "version": "0.14.1", "license": "Prebuilt Binaries License",
         "url": "https://www.wintun.net", "text": read("licenses/wintun.txt")},
        {"name": "OpenVPN 3 Core (macOS)", "version": "3.11.9", "license": "MPL-2.0",
         "url": "https://github.com/OpenVPN/openvpn3/tree/release/3.11.9", "text": read(IOS_TEXTS + "openvpn3.txt")},
        {"name": "OpenSSL (macOS)", "version": "3.5.10", "license": "Apache-2.0",
         "url": "https://github.com/openssl/openssl", "text": read(IOS_TEXTS + "openssl.txt")},
        {"name": "Asio (macOS)", "version": "1.24.0", "license": "BSL-1.0",
         "url": "https://github.com/chriskohlhoff/asio", "text": read(IOS_TEXTS + "asio.txt")},
        {"name": "LZ4 (macOS)", "version": "1.10.0", "license": "BSD-2-Clause",
         "url": "https://github.com/lz4/lz4", "text": read(IOS_TEXTS + "lz4.txt")},
        {"name": "Inter", "version": "", "license": "OFL-1.1", "url": "https://github.com/rsms/inter",
         "text": read("frontend/src/assets/fonts/OFL-Inter.txt")},
        {"name": "Fira Code", "version": "", "license": "OFL-1.1", "url": "https://github.com/tonsky/FiraCode",
         "text": read("frontend/src/assets/fonts/OFL-FiraCode.txt")},
        {"name": "IP to Country Lite by db-ip.com", "version": "2026-04", "license": "CC BY 4.0",
         "url": "https://db-ip.com/db/lite.php",
         "text": "IP to Country Lite by db-ip.com, licensed under the Creative Commons Attribution 4.0 "
                 "International License: https://creativecommons.org/licenses/by/4.0/"},
    )}


def main() -> None:
    with ThreadPoolExecutor() as pool:
        go, npm = pool.submit(go_modules), pool.submit(npm_packages)
        packages = {**go.result(), **npm.result()}
    bad = [f'{p["name"]}: {p["license"]}' for p in packages.values() if p["license"] not in ALLOWED or not p["text"]]
    if bad:
        sys.exit("ERROR: licence unknown, not allowed or without a text:\n  " + "\n  ".join(bad))
    everything = {**packages, **others()}
    if "--check" in sys.argv:
        listed = {e["name"] for e in json.loads(OUT.read_text())}
        if listed != set(everything):
            sys.exit(f"ERROR: run licenses/generate.py, {OUT.name} differs: {sorted(listed ^ set(everything))}")
        print(f"{len(listed)} components, all listed.")
        return
    entries = sorted(everything.values(), key=lambda e: e["name"].lower())
    OUT.write_text(json.dumps(entries, ensure_ascii=False, indent=1) + "\n")
    print(f"{len(entries)} components, {OUT.stat().st_size} bytes")


if __name__ == "__main__":
    main()
