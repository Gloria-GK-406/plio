#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

./scripts/build-macos-ffi.sh
swift build --package-path apps/macos -c release --product PasteApp
products=$(swift build --package-path apps/macos -c release --show-bin-path)

bundle=dist/Paste.app/Contents
mkdir -p "$bundle/MacOS" "$bundle/Resources"
install -m 755 "$products/PasteApp" "$bundle/MacOS/PasteApp"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
iconset="$tmp/Paste.iconset"
mkdir "$iconset"
sips -s format png -z 1024 1024 assets/icon.svg --out "$tmp/master.png" >/dev/null
for size in 16 32 128 256 512; do
    sips -z "$size" "$size" "$tmp/master.png" --out "$iconset/icon_${size}x${size}.png" >/dev/null
    retina=$((2 * size))
    sips -z "$retina" "$retina" "$tmp/master.png" --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$iconset" -o "$bundle/Resources/Paste.icns"
cat > "$bundle/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
    <key>CFBundleIdentifier</key><string>com.paste.app</string>
    <key>CFBundleExecutable</key><string>PasteApp</string>
    <key>CFBundleName</key><string>Paste</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>CFBundleShortVersionString</key><string>1.0</string>
    <key>CFBundleVersion</key><string>1</string>
    <key>CFBundleIconFile</key><string>Paste.icns</string>
    <key>LSUIElement</key><true/>
    <key>LSMinimumSystemVersion</key><string>26.0</string>
</dict></plist>
PLIST
plutil -lint "$bundle/Info.plist"
codesign --force --sign - dist/Paste.app
codesign --verify --strict --verbose dist/Paste.app
