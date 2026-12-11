#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."

identity='Paste Local Development'
case "${1:-}" in
    '') ;;
    --adhoc) identity=- ;;
    *) echo "Usage: $0 [--adhoc]" >&2; exit 2 ;;
esac
if [[ "$identity" != - ]] && ! security find-certificate -c "$identity" >/dev/null 2>&1; then
    echo "No Paste Local Development certificate found. Building with an ad-hoc signature."
    identity=-
fi

./scripts/build-macos-ffi.sh
swift build --package-path apps/macos -c release --product PasteApp
products=$(swift build --package-path apps/macos -c release --show-bin-path)

mkdir -p dist
tmp=$(mktemp -d dist/.paste-build.XXXXXXXX)
trap 'rm -rf "$tmp"' EXIT
staged="$tmp/Paste.app"
bundle="$staged/Contents"
mkdir -p "$bundle/MacOS" "$bundle/Resources"
install -m 755 "$products/PasteApp" "$bundle/MacOS/PasteApp"
install -m 644 apps/macos/Sources/PasteMacCore/Sounds/{Copy,Paste}.aiff "$bundle/Resources/"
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
codesign --force --sign "$identity" "$staged"
codesign --verify --strict --verbose "$staged"

# Both directories are on the same volume. A failed swap leaves the installed bundle intact.
swift - "$staged" dist/Paste.app <<'SWIFT'
import Darwin

let staged = CommandLine.arguments[1], destination = CommandLine.arguments[2]
if renamex_np(staged, destination, UInt32(RENAME_EXCL)) != 0 {
    guard errno == EEXIST, renamex_np(staged, destination, UInt32(RENAME_SWAP)) == 0 else {
        perror("publish Paste.app")
        exit(1)
    }
}
SWIFT
