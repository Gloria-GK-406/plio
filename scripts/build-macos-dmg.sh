#!/bin/bash
# Package the exact ad-hoc app that passed check.sh --ci.
set -euo pipefail
cd "$(dirname "$0")/.."
version=${PLIO_VERSION:?Set PLIO_VERSION to the version without the v prefix}
app=dist/Plio.app
plist="$app/Contents/Info.plist"
[[ "$(plutil -extract PlioVersion raw "$plist")" == "$version" ]]
[[ "$(plutil -extract CFBundleShortVersionString raw "$plist")" == "${version%%-*}" ]]
[[ "$(lipo -archs "$app/Contents/MacOS/Plio")" == arm64 ]]
codesign --verify --strict --verbose "$app"
codesign -dv "$app" 2>&1 | grep -Fx 'Signature=adhoc'

tmp=$(mktemp -d "$PWD/dist/.plio-dmg.XXXXXXXX")
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/root"
ditto "$app" "$tmp/root/Plio.app"
ln -s /Applications "$tmp/root/Applications"
hdiutil create -quiet -volname Plio -srcfolder "$tmp/root" -fs HFS+ -format UDZO "$tmp/Plio.dmg"
hdiutil verify -quiet "$tmp/Plio.dmg"
mv "$tmp/Plio.dmg" "dist/Plio-$version-macOS-arm64.dmg"
