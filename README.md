<img src="assets/icon.svg" width="64" height="64" alt="">

# Paste

Paste 是 macOS 26 及以上版本的菜单栏剪贴板历史工具。点击菜单栏图标或按 ⇧⌘V 呼出面板，按空格预览选中项，按回车粘贴。右键点击菜单栏图标后选择「打开设置…」，可配置快捷键、联网预览和历史保留时长。

## 构建与运行

需要 Rust 稳定版和提供 Swift 6.4 与 macOS 26 或更新 SDK 的 Xcode。在仓库根目录运行以下命令。

```sh
export PATH="$HOME/.cargo/bin:$PATH"
./scripts/build-macos-app.sh
open dist/Paste.app
```

本地构建优先使用登录钥匙串中名为 `Paste Local Development` 的代码签名证书。可用「钥匙串访问」的「证书助理」创建同名自签名代码签名证书并在当前用户下设置信任。首次切换到此签名后，需在系统设置的「辅助功能」里重新授权一次。没有该证书的机器会使用临时签名。

制作 GitHub Release 安装包时，用 `./scripts/build-macos-app.sh --adhoc` 显式生成临时签名版本。发布包升级后，用户可能需要重新授予辅助功能权限。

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

Rust 测试阶段默认最多运行 300 秒，可通过 `PASTE_RUST_TEST_TIMEOUT_SECONDS` 调整。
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
