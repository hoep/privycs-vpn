#!/usr/bin/env python3
"""Patch the checkout of amneziawg-apple: path updates, and no Xray.

1. Stop WireGuardKit from rebinding its socket when the network did not change.

On cellular, iOS can report the same network path every 2-3 seconds. Upstream
answers every report with wgSetConfig + wgBumpSockets, that is a new socket and
a keepalive each time. See https://github.com/amnezia-vpn/amnezia-client/issues/3401

After this patch a report that repeats the last one is ignored for up to a
minute. Reports that differ, and the offline/online handling, work as before.

2. Leave out Xray. Upstream builds it into the same library; we do not use it,
and it brings in sagernet/sing, which is GPL-3.0 without a permission for the App
Store. What is left is checked against MODULES, so that an update cannot bring in
anything unnoticed. A new module needs an entry in ios/LICENSE_NOTES.md and in
Core/Sources/PrivycsCore/OpenSourceComponents.swift.

Usage: patch_wireguard_path_updates.py <checkout of amneziawg-apple>
"""
import os
import re
import subprocess
import sys
from pathlib import Path

FIELD = "    /// Adapter state.\n    private var state: State = .stopped\n"
ANCHOR = "        #if os(macOS)\n        if case .started(let handle, _) = self.state {\n            wgBumpSockets(handle)\n"

NEW_FIELD = """
    /// Privycs: last network path the sockets were bound for, and when.
    private var lastPath = ""
    private var lastPathAt = Date.distantPast
"""

CHECK = """        // Privycs: iOS repeats unchanged paths every few seconds on cellular.
        // Tunnel interfaces are left out, ours is one of them.
        let interfaces = path.availableInterfaces.filter { !$0.name.hasPrefix("utun") }.map { "\\($0.name)#\\($0.index)" }
        let currentPath = "\\(path.status) \\(interfaces) \\(path.gateways) v4=\\(path.supportsIPv4) v6=\\(path.supportsIPv6)"
        if case .started = self.state, currentPath == self.lastPath {
            let age = Date().timeIntervalSince(self.lastPathAt)
            if age >= 0 && age < 60 {
                self.logHandler(.verbose, "Network path unchanged, keeping the socket.")
                return
            }
        }
        self.lastPath = currentPath
        self.lastPathAt = Date()

"""


MODULES = {
    "github.com/amnezia-vpn/amneziawg-apple",
    "github.com/amnezia-vpn/amneziawg-go",
    "golang.org/x/crypto",
    "golang.org/x/net",
    "golang.org/x/sys",
}


def remove_xray(go: Path) -> None:
    (go / "api-xray.go").unlink()
    header = go / "wireguard.h"
    text, count = re.subn(r"^.*libxray.*\n", "", header.read_text(), flags=re.M | re.I)
    if count == 0:
        sys.exit(f"ERROR: no Xray functions in {header} (upstream changed)")
    header.write_text(text)
    env = dict(os.environ, GOOS="ios", GOARCH="arm64", CGO_ENABLED="1")
    found = set(subprocess.run(
        ["go", "list", "-deps", "-f", "{{with .Module}}{{.Path}}{{end}}", "."],
        cwd=go, env=env, check=True, stdout=subprocess.PIPE, text=True).stdout.split())
    if found != MODULES:
        sys.exit(f"ERROR: unexpected Go modules, check their licences: {sorted(found ^ MODULES)}")
    print("Xray removed.")


def main() -> None:
    remove_xray(Path(sys.argv[1]) / "Sources/WireGuardKitGo")
    path = Path(sys.argv[1]) / "Sources/WireGuardKit/WireGuardAdapter.swift"
    text = path.read_text()
    if NEW_FIELD in text:
        sys.exit(f"ERROR: {path} is already patched")
    for anchor in (FIELD, ANCHOR):
        if text.count(anchor) != 1:
            sys.exit(f"ERROR: path update patch does not match {path} (upstream changed)")
    text = text.replace(FIELD, FIELD + NEW_FIELD).replace(ANCHOR, CHECK + ANCHOR)
    path.write_text(text)
    print("WireGuardKit path update patch applied.")


if __name__ == "__main__":
    main()
