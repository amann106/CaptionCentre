#!/bin/bash
# Wraps a built CaptionCentre.app in an installer package.
#   Mac-Package/build-pkg.sh <CaptionCentre.app> <version> <output.pkg>
set -euo pipefail
app="$1"; version="$2"; out="$3"
here="$(cd "$(dirname "$0")" && pwd)"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir "$work/root"
ditto "$app" "$work/root/CaptionCentre.app"
chmod +x "$here/Scripts/postinstall"

# By default the installer "relocates" a bundle to wherever another copy of the
# app already is (Downloads, for one). Always install to /Applications.
pkgbuild --analyze --root "$work/root" "$work/component.plist"
/usr/libexec/PlistBuddy -c "Set :0:BundleIsRelocatable false" "$work/component.plist"

pkgbuild --identifier com.captioncentre.app.pkg \
  --version "$version" \
  --install-location /Applications \
  --root "$work/root" \
  --component-plist "$work/component.plist" \
  --scripts "$here/Scripts" \
  "$out"
