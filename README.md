<img src="assets/icon.svg" width="64" height="64" alt="">

# Paste

Paste 是 macOS 26 及以上版本的菜单栏剪贴板历史工具。按 ⇧⌘V 呼出面板，按空格预览选中项，按回车粘贴。菜单栏的「打开设置…」可配置快捷键、联网预览和历史保留时长。

## 构建与运行

需要 Rust 稳定版和提供 Swift 6.4 与 macOS 26 或更新 SDK 的 Xcode。在仓库根目录运行以下命令，生成带本机临时签名的应用。

```sh
export PATH="$HOME/.cargo/bin:$PATH"
./scripts/build-macos-app.sh
open dist/Paste.app
```

开发时可用独立数据目录启动，退出后历史保留在该目录中。

```sh
./scripts/build-macos-ffi.sh
swift run --package-path apps/macos PasteApp --data-dir "$(mktemp -d)"
```

## 测试

一键运行全链路静态检查、Rust/Swift 自动化测试与 `.app` 严格签名校验：

```sh
./scripts/check.sh
```

如需在已解锁桌面附加真实指针拖拽测试，执行 `./scripts/check.sh --native-drop`。也可按模块单独运行：

```sh
export PATH="$HOME/.cargo/bin:$PATH"
cargo fmt --all -- --check
cargo clippy --workspace --all-targets -- -D warnings
cargo test --workspace
./scripts/build-macos-ffi.sh
(cd apps/macos && swift build && swift test)
codesign --verify --strict --verbose dist/Paste.app  # 打包后执行
```

Created in [T3 Code](https://t3.codes).
