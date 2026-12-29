#!/usr/bin/env python3
"""Stop WireGuardKit from rebinding its socket when the network did not change.

On cellular, iOS can report the same network path every 2-3 seconds. Upstream
answers every report with wgSetConfig + wgBumpSockets, that is a new socket and
a keepalive each time. See https://github.com/amnezia-vpn/amnezia-client/issues/3401

After this patch a report that repeats the last one is ignored for up to a
minute. Reports that differ, and the offline/online handling, work as before.

Usage: patch_wireguard_path_updates.py <checkout of amneziawg-apple>
"""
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


def main() -> None:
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
