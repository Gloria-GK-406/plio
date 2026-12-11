#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="$HOME/.cargo/bin:$PATH"

skip_bundle=0
run_native_drop=0
for arg in "$@"; do
    case "$arg" in
        --skip-bundle) skip_bundle=1 ;;
        --native-drop) run_native_drop=1 ;;
        -h|--help)
            echo "Usage: ./scripts/check.sh [--skip-bundle] [--native-drop]"
            exit 0
            ;;
        *)
            echo "Unknown option: $arg" >&2
            exit 2
            ;;
    esac
done

echo "==> 1/5 Rust fmt & clippy"
cargo fmt --all -- --check
cargo clippy --workspace --all-targets -- -D warnings

echo "==> 2/5 Rust tests"
cargo test --workspace

echo "==> 3/5 Build macOS UniFFI bindings"
./scripts/build-macos-ffi.sh

echo "==> 4/5 Swift build & tests"
(cd apps/macos && swift build && swift test)

if [ "$run_native_drop" -eq 1 ]; then
    echo "==> 4b/5 Native desktop drag-drop test"
    PASTE_NATIVE_DROP_TEST=1 swift test --package-path apps/macos --filter NativeDropTests
else
    echo "note: skipped NativeDropTests (run with --native-drop on an unlocked macOS GUI session)"
fi

if [ "$skip_bundle" -eq 0 ]; then
    echo "==> 5/5 Build & strictly verify dist/Paste.app"
    ./scripts/build-macos-app.sh
    codesign --verify --strict --verbose dist/Paste.app
else
    echo "==> 5/5 Skipped dist/Paste.app bundle (--skip-bundle)"
fi

echo "All checks passed."
