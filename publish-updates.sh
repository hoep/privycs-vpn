#!/usr/bin/env bash
#
# publish-updates.sh — tell the installed apps about a release and fill the
# Linux package repositories. See updates/README.md.
#
# Usage:  ./publish-updates.sh [TAG]     default: the latest GitHub release
# Env:    UPDATES_DEST   target folder   (default /var/www/privycs-updates)
#         UPDATES_KEYS   signing keys    (default ~/.config/privycs-update-signing)
#         UPDATES_BASE   public address  (default https://www.privycs.com/updates)
#         UPDATES_FILES  folder with the release files, instead of downloading
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"

REPO=hoep/privycs-vpn
DEST="${UPDATES_DEST:-/var/www/privycs-updates}"
KEYS="${UPDATES_KEYS:-$HOME/.config/privycs-update-signing}"
BASE="${UPDATES_BASE:-https://www.privycs.com/updates}"
TAG="${1:-}"
export GNUPGHOME="$KEYS/gnupg"

die() { echo "ERROR: $*" >&2; exit 1; }
[ -f "$KEYS/update-ed25519.key" ] || die "no signing key in $KEYS, see updates/README.md"
GPGKEY="$(gpg --batch --list-secret-keys --with-colons 2>/dev/null | awk -F: '/^fpr/{print $10; exit}')"
[ -n "$GPGKEY" ] || die "no GPG key in $GNUPGHOME"

WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
SRC="$WORK/release"; OUT="$WORK/out"
mkdir -p "$SRC" "$OUT"/{files,linux/apt,linux/rpm/x86_64,linux/rpm/aarch64}

if [ -n "${UPDATES_FILES:-}" ]; then
  cp "$UPDATES_FILES"/privycs-vpn-* "$SRC/"
else
  [ -n "$TAG" ] || TAG="$(gh release view --repo "$REPO" --json tagName -q .tagName)"
  echo "Release $TAG"
  gh release download "$TAG" --repo "$REPO" --dir "$SRC" \
    --pattern 'privycs-vpn-windows-amd64-setup-*.exe*' --pattern 'privycs-vpn-darwin-*.zip*' \
    --pattern 'privycs-vpn-linux-*.deb*' --pattern 'privycs-vpn-linux-*.rpm*'
fi
(cd "$SRC" && sha256sum --quiet -c ./*.sha256) || die "a release file does not match its checksum"

# --- packages for the apps, and the signed manifest ---------------------------
cp "$SRC"/privycs-vpn-windows-amd64-setup-*.exe "$SRC"/privycs-vpn-darwin-*.zip "$OUT/files/"
# The Linux app only needs the version, its packages come from the repository.
(cd desktop && go run scripts/updatemanifest/main.go -key "$KEYS/update-ed25519.key" \
   -dir "$SRC" -base "$BASE/files" -stores ../updates/stores.json -out "$OUT/manifest.json")

# --- apt ------------------------------------------------------------------------
for arch in amd64 arm64; do
  mkdir -p "$OUT/linux/apt/pool/$arch"
  cp "$SRC"/privycs-vpn-linux-$arch-*.deb "$OUT/linux/apt/pool/$arch/"
done
(
  cd "$OUT/linux/apt"
  for arch in amd64 arm64; do
    d="dists/stable/main/binary-$arch"; mkdir -p "$d"
    apt-ftparchive packages "pool/$arch" > "$d/Packages"
    [ -s "$d/Packages" ] || die "no $arch package for apt"
    gzip -9nk "$d/Packages"
  done
  apt-ftparchive -o APT::FTPArchive::Release::Origin="Privycs" \
    -o APT::FTPArchive::Release::Label="Privycs VPN" \
    -o APT::FTPArchive::Release::Suite=stable -o APT::FTPArchive::Release::Codename=stable \
    -o APT::FTPArchive::Release::Architectures="amd64 arm64" \
    -o APT::FTPArchive::Release::Components=main release dists/stable > "$WORK/Release"
  mv "$WORK/Release" dists/stable/Release
  gpg --batch --yes -u "$GPGKEY" --clearsign -o dists/stable/InRelease dists/stable/Release
  gpg --batch --yes -u "$GPGKEY" -abo dists/stable/Release.gpg dists/stable/Release
)

# --- rpm ------------------------------------------------------------------------
cp "$SRC"/privycs-vpn-linux-amd64-*.rpm "$OUT/linux/rpm/x86_64/"
cp "$SRC"/privycs-vpn-linux-arm64-*.rpm "$OUT/linux/rpm/aarch64/"
docker build -q -t privycs-createrepo - >/dev/null <<'D'
FROM debian:13
RUN apt-get update -qq && apt-get install -y -qq --no-install-recommends createrepo-c rpm-common
D
docker run --rm --network none -u "$(id -u):$(id -g)" -v "$OUT/linux/rpm:/r" privycs-createrepo \
  sh -ec 'for a in x86_64 aarch64; do createrepo_c -q /r/$a; done'
for a in x86_64 aarch64; do
  gpg --batch --yes -u "$GPGKEY" -abo "$OUT/linux/rpm/$a/repodata/repomd.xml.asc" "$OUT/linux/rpm/$a/repodata/repomd.xml"
done

gpg --batch --armor --export "$GPGKEY" > "$OUT/linux/privycs-vpn.asc"
cat > "$OUT/linux/privycs-vpn.sources" <<S
Types: deb
URIs: $BASE/linux/apt
Suites: stable
Components: main
Signed-By: /usr/share/keyrings/privycs-vpn.asc
S
# The signature of the repository index covers the checksum of every package.
cat > "$OUT/linux/privycs-vpn.repo" <<S
[privycs-vpn]
name=Privycs VPN
baseurl=$BASE/linux/rpm/\$basearch
enabled=1
gpgcheck=0
repo_gpgcheck=1
gpgkey=$BASE/linux/privycs-vpn.asc
S

# --- put it online ----------------------------------------------------------------
# Prepare the new folder completely, then swap, so nobody sees half a release.
chmod -R u=rwX,go=rX "$OUT"
SUDO=""; [ -w "$(dirname "$DEST")" ] || SUDO=sudo
$SUDO rm -rf "$DEST.new" "$DEST.old"
$SUDO cp -r "$OUT" "$DEST.new"
if [ -e "$DEST" ]; then $SUDO mv "$DEST" "$DEST.old"; fi
$SUDO mv "$DEST.new" "$DEST"
$SUDO rm -rf "$DEST.old"
echo "Published to $DEST"

[ -n "${UPDATES_FILES:-}" ] && exit 0
for f in manifest.json linux/apt/dists/stable/InRelease linux/rpm/x86_64/repodata/repomd.xml; do
  curl -fsS "$BASE/$f" | cmp -s - "$OUT/$f" \
    || die "$BASE/$f does not show the new content. Is the block from updates/nginx.conf active?"
done
echo "Live: $BASE/manifest.json"
