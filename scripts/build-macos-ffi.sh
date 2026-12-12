#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="$HOME/.cargo/bin:$PATH"
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$PWD/target}"
export MACOSX_DEPLOYMENT_TARGET=26.0
export CFLAGS="${CFLAGS:+$CFLAGS }-mmacosx-version-min=$MACOSX_DEPLOYMENT_TARGET"
cargo build --locked --release -p paste-ffi
lib="$CARGO_TARGET_DIR/release"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
"$lib/uniffi_bindgen" generate --library "$lib/libpaste_ffi.dylib" --language swift --no-format --out-dir "$tmp"
app=apps/macos
mkdir -p "$app"/{Generated/{PasteCoreBridge,paste_ffiFFI},Libraries}
install -m 644 "$app/BridgeSupport/HistoryQuery.swift" "$app/Generated/PasteCoreBridge/"
install -m 644 "$tmp/paste_ffi.swift" "$app/Generated/PasteCoreBridge/"
install -m 644 "$tmp/paste_ffiFFI.h" "$app/Generated/paste_ffiFFI/"
install -m 644 "$tmp/paste_ffiFFI.modulemap" "$app/Generated/paste_ffiFFI/module.modulemap"
install -m 644 "$lib/libpaste_ffi.a" "$app/Libraries/"
