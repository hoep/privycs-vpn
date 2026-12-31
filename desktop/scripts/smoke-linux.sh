#!/usr/bin/env bash
# Installs a package on a clean system and checks that the app starts. Run it
# as root in a throwaway container:
#   docker run --rm -v "$PWD:/w:ro" ubuntu:24.04 bash /w/scripts/smoke-linux.sh /w/build/bin/X.deb
set -euo pipefail
pkg="${1:?usage: smoke-linux.sh PACKAGE}"

case "$pkg" in
  *.deb)
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    # Without the recommended VPN tools: the app must start without them.
    apt-get install -y -qq --no-install-recommends "$pkg" xvfb xauth dbus >/dev/null ;;
  *.rpm)
    dnf install -y -q --setopt=install_weak_deps=False "$pkg" xorg-x11-server-Xvfb xorg-x11-xauth dbus-daemon >/dev/null ;;
  *) echo "unknown package type: $pkg" >&2; exit 2 ;;
esac

rc=0
timeout 15 dbus-run-session -- xvfb-run -a /usr/local/bin/privycs-vpn >/tmp/app.log 2>&1 || rc=$?
# 124 = still running when the time was up. The log line proves that the
# program itself got going, not just xvfb.
if [ "$rc" != 124 ] || ! grep -q "Privycs VPN starting" /tmp/app.log; then
  echo "::error::the app did not start (exit code $rc)"; tail -40 /tmp/app.log; exit 1
fi
grep "Privycs VPN starting" /tmp/app.log
