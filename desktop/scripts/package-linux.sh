#!/usr/bin/env bash
# Builds the Linux app for the machine's own architecture and packages it:
# build/bin/privycs-vpn-linux-<arch>{,.deb,.rpm} plus .sha256 files.
# Used by desktop-build.yml and desktop-release.yml. Needs Go, Node, the Wails
# CLI and nfpm.
#
# Usage: package-linux.sh VERSION      (e.g. 1.1.5.136)
# Env:   LICENSE_PUBLIC_KEY_HEX        empty = license keys are rejected
set -euo pipefail
cd "$(dirname "$0")/.."

export VERSION="${1:?usage: package-linux.sh VERSION}"
ARCH="$(go env GOARCH)"; export ARCH
OUT="privycs-vpn-linux-$ARCH"

# webkit2_41: Ubuntu 24.04 and Debian 13 no longer have WebKitGTK 4.0.
wails build -tags webkit2_41 \
  -ldflags "-X main.AppVersion=v$VERSION -X main.licensePublicKeyHex=${LICENSE_PUBLIC_KEY_HEX:-}"

# The .rpm names its GUI libraries as sonames (see nfpm.yaml). Make sure the
# binary really links them, or no distro could satisfy the package.
needed="$(objdump -p build/bin/privycs-vpn | awk '/NEEDED/{print $2}')"
for so in $(grep -oE 'lib[a-zA-Z0-9._-]+\.so\.[0-9]+' nfpm.yaml | sort -u); do
  grep -qxF "$so" <<<"$needed" || {
    echo "::error::nfpm.yaml requires '$so' but the binary does not link it:"; echo "$needed"; exit 1; }
done

nfpm package --packager deb --target "build/bin/$OUT.deb"
nfpm package --packager rpm --target "build/bin/$OUT.rpm"
mv build/bin/privycs-vpn "build/bin/$OUT"
cd build/bin
for f in "$OUT" "$OUT.deb" "$OUT.rpm"; do sha256sum "$f" > "$f.sha256"; done
