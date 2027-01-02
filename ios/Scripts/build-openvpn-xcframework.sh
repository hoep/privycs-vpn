#!/usr/bin/env bash
#
# Builds the OpenVPN 3 client core with OpenSSL and our C interface
# (ThirdParty/OpenVPNCore/Sources) as a static XCFramework for iOS (device and
# arm64 simulator), macOS and tvOS.
#
# Output: ios/ThirdParty/OpenVPNCore/OpenVPNCore.xcframework (gitignored)
#
# With "--mac FILE" it builds only the library for macOS, for the desktop app.
#
# Requires macOS with Xcode. Takes some minutes, most of it OpenSSL; CI caches
# the result by the contents of this script and the sources.
# To update a component, change version and checksum here and run
# ThirdParty/OpenVPNCore/Tests/run-tests.py.
set -euo pipefail

OPENVPN3=3.11.9
OPENVPN3_SHA=18cff8ea50407d0c48aa4826d118ac6bd9a5a932bf21aff8874ecf769b395bbe
OPENSSL=3.5.10
OPENSSL_SHA=809c73022dfbda5dc7c6c6908cb838d59cbbace61c02f4e6b5cbf0b3c456ca03
ASIO=1-24-0 # the release the patches of OpenVPN 3 are made for
ASIO_SHA=cbcaaba0f66722787b1a7c33afe1befb3a012b5af3ad7da7ff0f6b8c9b7a8a5b
LZ4=1.10.0
LZ4_SHA=537512904744b35e232912055ccf8ec66d768639ff3abe5788d90d792ec5f48b

ROOT="$(cd "$(dirname "$0")/../ThirdParty/OpenVPNCore" && pwd)"
OUT="$ROOT/OpenVPNCore.xcframework"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
JOBS="$(sysctl -n hw.ncpu)"

fetch() { # name url sha256
  curl -sSfL --retry 3 -o "$WORK/$1.tgz" "$2"
  echo "$3  $WORK/$1.tgz" | shasum -a 256 -c - >/dev/null || { echo "ERR: checksum of $1"; exit 1; }
  mkdir -p "$WORK/$1"
  tar xzf "$WORK/$1.tgz" -C "$WORK/$1" --strip-components=1
}
echo "==> OpenVPN $OPENVPN3, OpenSSL $OPENSSL, asio $ASIO, lz4 $LZ4"
fetch openvpn3 "https://github.com/OpenVPN/openvpn3/archive/refs/tags/release/$OPENVPN3.tar.gz" "$OPENVPN3_SHA"
fetch openssl "https://github.com/openssl/openssl/releases/download/openssl-$OPENSSL/openssl-$OPENSSL.tar.gz" "$OPENSSL_SHA"
fetch asio "https://github.com/chriskohlhoff/asio/archive/refs/tags/asio-$ASIO.tar.gz" "$ASIO_SHA"
fetch lz4 "https://github.com/lz4/lz4/releases/download/v$LZ4/lz4-$LZ4.tar.gz" "$LZ4_SHA"
for p in "$WORK"/openvpn3/deps/asio/patches/*.patch; do
  patch -s -p1 -d "$WORK/asio" < "$p"
done

slice() { # name sdk arch openssl-target minimum-version-flag
  local name=$1 sdk=$2 arch=$3 target=$4 min=$5
  local dir="$WORK/$name" log="$WORK/$name.log"
  local sysroot cc cxx flags
  sysroot="$(xcrun --sdk "$sdk" --show-sdk-path)"
  cc="$(xcrun --sdk "$sdk" -f clang)"; cxx="$(xcrun --sdk "$sdk" -f clang++)"
  flags=(-arch "$arch" -isysroot "$sysroot" "$min" -O2 -fvisibility=hidden -ffunction-sections -fdata-sections)
  mkdir -p "$dir/ssl" "$dir/obj"

  # No engines, modules, command-line tools or configuration files: none of it
  # can exist inside an app extension. Old protocols and ciphers stay out.
  (cd "$dir/ssl" && CC="$cc" CFLAGS="${flags[*]}" "$WORK/openssl/Configure" "$target" \
      no-shared no-tests no-apps no-docs no-module no-dso no-engine no-legacy no-autoload-config \
      no-async no-comp no-ssl3 no-ssl3-method no-dtls no-srp no-psk no-idea no-rc2 no-rc4 no-bf no-cast \
      no-seed no-md2 no-mdc2 no-whirlpool no-camellia no-aria no-sm2 no-sm3 no-sm4 no-gost no-ocb no-siv \
      no-cms no-ts no-ct no-quic no-http no-slh-dsa no-ui-console \
      --prefix="$dir/install" --openssldir=/var/empty &&
    make -j"$JOBS" build_libs && make install_dev) >"$log" 2>&1 || { tail -40 "$log"; return 1; }

  local core=("${flags[@]}" -std=c++20 -w
    -DASIO_STANDALONE -DUSE_ASIO -DASIO_APPLE_NAT64 -DHAVE_LZ4 -DUSE_OPENSSL -DUSE_TUN_BUILDER
    -I"$WORK/openvpn3" -I"$WORK/asio/asio/include" -I"$WORK/lz4/lib" -I"$dir/install/include" -I"$ROOT/Sources")
  "$cxx" "${core[@]}" -c "$ROOT/Sources/privycs_openvpn.cpp" -o "$dir/obj/privycs_openvpn.o" &
  local pid=$!
  "$cxx" "${core[@]}" -c "$WORK/openvpn3/openvpn/crypto/data_epoch.cpp" -o "$dir/obj/data_epoch.o"
  "$cc" "${flags[@]}" -c "$WORK/lz4/lib/lz4.c" -o "$dir/obj/lz4.o"
  wait "$pid"

  # One object that shows nothing but our interface, so that no symbol can
  # clash with another library in the extension.
  grep -oE 'pvovpn_[a-z_]+\(' "$ROOT/Sources/privycs_openvpn.h" | tr -d '(' | sort -u | sed 's/^/_/' > "$dir/exported"
  xcrun --sdk "$sdk" ld -r -arch "$arch" -exported_symbols_list "$dir/exported" \
    -o "$dir/obj/all.o" "$dir/obj/privycs_openvpn.o" "$dir/obj/data_epoch.o" "$dir/obj/lz4.o" \
    "$dir/install/lib/libssl.a" "$dir/install/lib/libcrypto.a"
  xcrun --sdk "$sdk" libtool -static -o "$dir/libOpenVPNCore.a" "$dir/obj/all.o"
  echo "==> $name: $(du -h "$dir/libOpenVPNCore.a" | cut -f1)"
}

mac() { # output file, both architectures
  slice mac-arm64 macosx arm64 darwin64-arm64-cc -mmacosx-version-min=12.0
  slice mac-x86_64 macosx x86_64 darwin64-x86_64-cc -mmacosx-version-min=12.0
  mkdir -p "$(dirname "$1")"
  lipo -create "$WORK/mac-arm64/libOpenVPNCore.a" "$WORK/mac-x86_64/libOpenVPNCore.a" -output "$1"
}

if [ "${1:-}" = --mac ]; then
  mac "$2"
  exit
fi

slice ios iphoneos arm64 ios64-xcrun -miphoneos-version-min=15.0
slice ios-simulator iphonesimulator arm64 iossimulator-arm64-xcrun -mios-simulator-version-min=15.0
slice tvos appletvos arm64 ios64-xcrun -mtvos-version-min=17.0
mac "$WORK/mac/libOpenVPNCore.a"

mkdir -p "$WORK/include"
cp "$ROOT/Sources/privycs_openvpn.h" "$ROOT/Sources/module.modulemap" "$WORK/include/"
rm -rf "$OUT"
xcodebuild -create-xcframework \
  -library "$WORK/ios/libOpenVPNCore.a" -headers "$WORK/include" \
  -library "$WORK/ios-simulator/libOpenVPNCore.a" -headers "$WORK/include" \
  -library "$WORK/tvos/libOpenVPNCore.a" -headers "$WORK/include" \
  -library "$WORK/mac/libOpenVPNCore.a" -headers "$WORK/include" \
  -output "$OUT"
