#!/bin/bash
# ONNX Runtime for the Intel Mac build, into vendor-cache/ (git-ignored).
#
# The `ort` crate has no Intel Mac library to link, so the mac-x86_64 feature
# loads libonnxruntime.dylib at run time. Without that file every model except
# Whisper, and speaker labels, hangs (AutoSubs issue #1052). This fetches
# Microsoft's official build, which tauri.macos-intel.conf.json bundles.
#
# 1.23.2 is the last release Microsoft built for Intel Macs, and `ort` asks for
# 1.24 by default. The version is a cargo feature (api-NN) in ort's defaults,
# and transcribe-rs turns those on, so the Intel build uses a copy of the same
# ort release with the default changed to api-23. Windows and Apple Silicon use
# the unmodified crate.
set -euo pipefail

ONNX=1.23.2
ONNX_SHA256=d10359e16347b57d9959f7e80a225a5b4a66ed7d7e007274a15cae86836485a6
ORT=2.0.0-rc.12
ORT_SHA256=d7de3af33d24a745ffb8fab904b13478438d1cd52868e6f17735ef6e1f8bf133 # as in Cargo.lock

root="$(cd "$(dirname "$0")/.." && pwd)"
cache="$root/vendor-cache"
mkdir -p "$cache"; cd "$cache"

fetch() { # url file sha256
  curl -fsSL --retry 5 -A "CaptionCentre-build" -o "$2" "$1"
  echo "$3  $2" | shasum -a 256 -c -
}
fetch "https://github.com/microsoft/onnxruntime/releases/download/v$ONNX/onnxruntime-osx-x86_64-$ONNX.tgz" onnx-mac.tgz "$ONNX_SHA256"
fetch "https://static.crates.io/crates/ort/ort-$ORT.crate" ort.crate "$ORT_SHA256"

rm -rf onnxruntime-mac-x86_64 ort-api23
mkdir onnxruntime-mac-x86_64
tar -xzf onnx-mac.tgz -C onnxruntime-mac-x86_64 --strip-components 2
cp onnxruntime-mac-x86_64/lib/libonnxruntime.$ONNX.dylib onnxruntime-mac-x86_64/libonnxruntime.dylib

tar -xzf ort.crate; mv "ort-$ORT" ort-api23
[ "$(grep -c '^    "api-24",$' ort-api23/Cargo.toml)" = 1 ] || { echo "ort's default features changed" >&2; exit 1; }
sed -i.bak 's/^    "api-24",$/    "api-23",/' ort-api23/Cargo.toml

cat >> "$root/AutoSubs-App/src-tauri/.cargo/config.toml" <<TOML

[patch.crates-io]
ort = { path = "$cache/ort-api23" }
TOML
echo "OK  ONNX Runtime $ONNX for Intel Macs"
