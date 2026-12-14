# Plio 仓库开发指南

## 目录导航

- `core/paste-core/` — 跨平台共享 Rust 剪贴板引擎（SQLite WAL + FTS5、CAS Blob 存储、隐私过滤、链接元数据抓取 Worker、保留期 GC）
- `core/paste-ffi/` — UniFFI 桥接层（向 Swift 暴露 `PasteEngine` 契约）
- `apps/macos/` — macOS 26/27 原生客户端（Swift 6.4 严格并发、AppKit 非激活 `NSPanel`、SwiftUI Liquid Glass 面板、拖拽与设置窗口）
- `scripts/` — 构建、FFI 绑定生成、`.app` 原子打包与全链路校验脚本

## 高频命令

- **一键全链路静态检查、测试与打包验签**：`./scripts/check.sh`（跳过 `.app` 打包用 `--skip-bundle`；在已解锁桌面附加真实拖拽测试用 `--native-drop`）
- **单独运行 Rust 命令**：非登录 shell 默认不含 `$HOME/.cargo/bin`，执行前先 `export PATH="$HOME/.cargo/bin:$PATH"`
- **改动 Rust FFI 后**：必须先运行 `./scripts/build-macos-ffi.sh` 重新生成 `apps/macos/Generated/` 与 `libpaste_ffi.a`，再编译或测试 `apps/macos`
- **真实桌面指针拖拽测试**：`PASTE_NATIVE_DROP_TEST=1 swift test --package-path apps/macos --filter NativeDropTests`（需桌面未锁屏，锁屏会立即快速失败）

## 更新日志

- 每个包含用户可见变更的 PR 都要同步更新根目录 `CHANGELOG.md` 的 `## Unreleased`。用简体中文描述用户能做什么、哪些行为发生了变化，平台特有的改动标注 macOS 或 Windows。
- 按需使用 `### 新功能`、`### 体验优化`、`### 问题修复` 等三级标题。合并重复条目，保留同一 PR 中的不同功能。纯内部重构、测试和文档改动可省略。
- 仅在准备发布时将待发布条目整理到对应的二级版本标题（如 `## 1.1.0`），顶部保留 `## Unreleased`。核对 PR 和提交记录以检查遗漏，不要直接复制提交标题作为发布文案。发布前运行 `python3 -B scripts/generate-changelog.py v1.1.0` 预览，使用实际 Tag 替换示例。

## 跨层架构不变量

1. **SQLite 写锁外执行慢 I/O**：文件存在性探测（`stat`/`try_exists`）、图片解码与链接网络抓取严禁在持有数据库锁期间执行。
2. **锁外写回必须校代/取消状态**：任何在锁外完成的异步解码或网络补全，写回前必须校验 `clear_generation` 或对应开关/取消标记，防止 `clear_history` 或关闭联网后旧结果回写复活。
3. **CAS `blobs/` 不可直接暴露给外部**：拖拽图片出面板时必须导出带扩展名的独立临时副本（位于 `blobs/` 之外），避免目标应用移动或修改内部内容寻址原件。
