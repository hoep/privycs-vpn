#!/usr/bin/env bash
# Runs loopback.cpp against an OpenVPN server on this machine (needs sudo and
# the openvpn program).   loopback.sh LIBRARY... (what to link besides ours)
# With SIMULATOR=<id of a device> the client runs in the iOS simulator, which
# takes the same paths through the core as an iPhone. The device is not booted:
# a whole simulated iPhone slows the build machine down for the rest of the job.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
WORK="$(mktemp -d)"
OPENVPN="$(command -v openvpn || ls /opt/homebrew/opt/openvpn/sbin/openvpn /usr/local/opt/openvpn/sbin/openvpn 2>/dev/null | head -1)"
trap 'sudo kill "$(sudo cat "$WORK/pid")" 2>/dev/null || true; sudo rm -rf "$WORK"' EXIT

COMPILE=(c++) RUN=()
if [ -n "${SIMULATOR:-}" ]; then
  COMPILE=(xcrun --sdk iphonesimulator clang++ -target arm64-apple-ios17.0-simulator)
  RUN=(xcrun simctl spawn --standalone "$SIMULATOR")
fi
"${COMPILE[@]}" -std=c++20 -O1 -I"$HERE/../Sources" "$HERE/loopback.cpp" "$@" -o "$WORK/client"
cd "$WORK"
openssl req -x509 -newkey rsa:2048 -nodes -keyout ca.key -out ca.crt -days 2 -subj /CN=ca 2>/dev/null
for n in server client; do
  openssl req -newkey rsa:2048 -nodes -keyout $n.key -out $n.csr -subj /CN=$n 2>/dev/null
  printf 'keyUsage=digitalSignature,keyEncipherment\nextendedKeyUsage=%sAuth\n' $n > $n.ext
  openssl x509 -req -in $n.csr -CA ca.crt -CAkey ca.key -CAcreateserial -days 2 -sha256 -extfile $n.ext -out $n.crt 2>/dev/null
done
sudo "$OPENVPN" --daemon --writepid "$WORK/pid" --log "$WORK/log" --cd "$WORK" --dev tun --proto udp --local 127.0.0.1 --port 21194 \
  --server 10.90.1.0 255.255.255.0 --topology subnet --ca ca.crt --cert server.crt --key server.key --dh none \
  --keepalive 2 10 --sndbuf 1000000 --rcvbuf 1000000
{
  printf 'client\ndev tun\nproto udp\nremote 127.0.0.1 21194\nremote-cert-tls server\n'
  for b in ca:ca.crt cert:client.crt key:client.key; do echo "<${b%%:*}>"; cat "${b#*:}"; echo "</${b%%:*}>"; done
} > client.ovpn
sleep 2
# macOS has no `timeout`.
perl -e 'alarm shift; exec @ARGV or die "$!"' 180 ${RUN[@]+"${RUN[@]}"} "$WORK/client" "$WORK/client.ovpn" || { sudo tail -30 "$WORK/log"; exit 1; }
