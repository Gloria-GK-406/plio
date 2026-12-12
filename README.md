<img src="assets/icon.svg" width="64" height="64" alt="">

# Paste

Paste 是 macOS 26 及以上版本的菜单栏剪贴板历史工具。点击菜单栏图标或按 ⇧⌘V 呼出面板，按空格预览选中项，按回车粘贴。右键点击菜单栏图标后选择「打开设置…」，可配置快捷键、联网预览和历史保留时长。

## 分组

点击面板顶栏的「+」创建分组。将卡片拖到分组标签，或右键选择「固定到」，同一张卡片可以放进多个分组。拖动标签可调整分组顺序，在组内左右拖动卡片可调整卡片顺序。粘贴不会改变手动排好的顺序。

- 用 `⌘[`、`⌘]` 切换相邻分组，用 `⌃Tab`、`⇧⌃Tab` 循环切换。每次重新唤起都从「剪贴板历史」开始。
- 直接输入或按 `⌘F` 搜索当前分组。点搜索框右侧的范围菜单可改搜「全部记录」。右键「重命名…」可给卡片加可搜索的标题，留空保存即可恢复默认标题。粘贴内容始终取自原文。
- 历史过期、清空历史或在历史页按 `Delete` 都会保留已固定的卡片。在分组内按 `Delete` 只移出当前分组。已离开历史的卡片在移出最后一个分组时删除。「彻底删除」会同时从历史和所有分组移除。

首次打开旧数据库会自动升级到 v5 并重建全文索引，保留原文、标题、分组关系和手动顺序。旧版本无法直接打开升级后的数据库。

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
在已解锁桌面执行 `./scripts/check.sh --native-drop`，可额外验证拖到其他应用、拖入分组、组内双向排序和标签排序。测试期间请勿移动指针。也可按模块单独运行以下命令。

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
