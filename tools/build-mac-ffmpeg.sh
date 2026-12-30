#!/bin/bash
# Builds the ffmpeg sidecar for this Mac's architecture from the official
# ffmpeg.org source, into AutoSubs-App/src-tauri/binaries/ (git-ignored).
#
# Default configuration: LGPL-2.1-or-later, no external libraries. CaptionCentre
# only decodes and resamples audio, which FFmpeg's built-in decoders cover.
# The pinned SHA-256 is of the tarball whose signature was checked against the
# FFmpeg release key (FCF9 86EA 15E6 E293 A564 4F10 B432 2F04 D676 58D8).
set -euo pipefail

VERSION=8.1.4
SHA256=8155bdaf6640bfcec206d543a152832d1737a225eb64edf7d9e4f912f0f04bac

root="$(cd "$(dirname "$0")/.." && pwd)"
case "$(uname -m)" in
  arm64) triple=aarch64-apple-darwin ;;
  x86_64) triple=x86_64-apple-darwin ;;
  *) echo "unsupported architecture $(uname -m)" >&2; exit 1 ;;
esac
out="$root/AutoSubs-App/src-tauri/binaries/ffmpeg-$triple"
export MACOSX_DEPLOYMENT_TARGET=13.3

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
cd "$work"
curl -fsSL --retry 5 -o ffmpeg.tar.xz "https://ffmpeg.org/releases/ffmpeg-$VERSION.tar.xz"
echo "$SHA256  ffmpeg.tar.xz" | shasum -a 256 -c -
tar -xf ffmpeg.tar.xz
cd "ffmpeg-$VERSION"

# --disable-autodetect: nothing from the build machine (Homebrew) is linked in.
./configure \
  --disable-autodetect --enable-pthreads --enable-zlib \
  --disable-debug --disable-doc --disable-network \
  --disable-ffplay --disable-ffprobe \
  --extra-cflags="-mmacosx-version-min=13.3" \
  --extra-ldflags="-mmacosx-version-min=13.3"
make -j"$(sysctl -n hw.ncpu)" ffmpeg
strip ffmpeg

if ./ffmpeg -hide_banner -buildconf | grep -E -- '--enable-(gpl|nonfree)'; then
  echo "ffmpeg build is not LGPL" >&2; exit 1
fi
# Only system libraries may be linked, or the app fails on other Macs.
if otool -L ffmpeg | tail -n +2 | grep -vE '^[[:space:]]+(/usr/lib/|/System/)'; then
  echo "ffmpeg links to a non-system library" >&2; exit 1
fi
mkdir -p "$(dirname "$out")"
install -m 755 ffmpeg "$out"
cp COPYING.LGPLv2.1 "$(dirname "$out")/FFmpeg-LGPL-2.1.txt"
echo "OK  $("$out" -version | head -1) -> $out"
