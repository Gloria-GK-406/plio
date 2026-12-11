import AppKit
import ApplicationServices
import PasteCoreBridge
import SwiftUI
import UniformTypeIdentifiers

@MainActor @Observable
final class SettingsViewModel {
    private let engine: PasteEngine
    private var revision: UInt64 = 0
    var onSave: (PasteCoreBridge.Settings) -> Void = { _ in }
    private let register: (String?) throws -> Void
    private let login: (Bool) throws -> Void
    private(set) var settings: PasteCoreBridge.Settings
    private let persist: (SettingsPatch) throws -> PasteCoreBridge.Settings
    private var effectiveShortcut: String?
    var shortcutDraft: String
    var trusted = AXIsProcessTrusted()

    init(
        engine: PasteEngine, settings saved: PasteCoreBridge.Settings, register: @escaping (String?) throws -> Void,
        login: @escaping (Bool) throws -> Void,
        persist: ((SettingsPatch) throws -> PasteCoreBridge.Settings)? = nil
    ) {
        self.engine = engine
        self.register = register
        self.login = login
        self.persist = persist ?? engine.updateSettings
        settings = saved
        effectiveShortcut = saved.shortcut
        shortcutDraft = saved.shortcut ?? "⇧⌘V"
    }

    func save(_ patch: SettingsPatch) throws {
        settings = try persist(patch)
        revision &+= 1
        onSave(settings)
    }

    func setShortcut(_ value: String?) throws {
        let previous = effectiveShortcut
        defer { resetShortcutDraft() }
        _ = try HotkeyShortcut.parse(value ?? "⇧⌘V")
        try register(value)
        effectiveShortcut = value
        try save(.init(shortcut: value.map { .custom(value: $0) } ?? .platformDefault)) {
            try register(previous)
            effectiveShortcut = previous
        }
    }

    func setLogin(_ enabled: Bool) throws {
        try login(enabled)
        try save(.init(launchAtLogin: enabled)) { try login(settings.launchAtLogin) }
    }

    private func save(_ patch: SettingsPatch, rollback: () throws -> Void) throws {
        do { try save(patch) }
        catch let original {
            do { try rollback() }
            catch { throw SettingsFailure.rollback(original, error) }
            throw original
        }
    }

    func resetShortcutDraft() { shortcutDraft = effectiveShortcut ?? "⇧⌘V" }

    func refresh(draftOnShow: String) async throws {
        revision &+= 1
        let request = revision
        let latest = try await engine.readSettings()
        guard !Task.isCancelled, request == revision else { return }
        settings = latest
        if shortcutDraft == draftOnShow { shortcutDraft = latest.shortcut ?? "⇧⌘V" }
    }

    func addIgnoredApp(_ input: String) throws {
        let id = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, id.utf8.allSatisfy({ $0.isBundleIDCharacter }) else {
            throw SettingsFailure.invalidBundleID
        }
        guard !settings.ignoredApps.contains(where: { $0.caseInsensitiveCompare(id) == .orderedSame })
        else { return }
        try save(.init(ignoredApps: settings.ignoredApps + [id]))
    }
    func removeIgnoredApp(_ id: String) throws {
        try save(.init(ignoredApps: settings.ignoredApps.filter { $0 != id }))
    }
    func observePermission() async {
        while !Task.isCancelled {
            trusted = AXIsProcessTrusted()
            do { try await Task.sleep(for: .seconds(1)) } catch { return }
        }
    }
}

private enum SettingsFailure: LocalizedError {
    case invalidBundleID
    case rollback(any Error, any Error)
    var errorDescription: String? {
        switch self {
        case .invalidBundleID: "请输入有效的 App Bundle ID，例如 com.example.Editor。"
        case let .rollback(save, restore): "保存失败（\(save.localizedDescription)）。恢复原设置也失败（\(restore.localizedDescription)）。"
        }
    }
}
extension UInt8 {
    fileprivate var isBundleIDCharacter: Bool {
        switch self {
        case 45, 46, 48...57, 65...90, 97...122: true
        default: false
        }
    }
}

@MainActor final class SettingsWindowController {
    private let window: NSWindow
    private var refreshTask: Task<Void, Never>?
    private let model: SettingsViewModel
    init(model: SettingsViewModel, history: HistoryClearAction) {
        self.model = model
        window = NSWindow(
            contentViewController: NSHostingController(rootView: SettingsView(model: model, historyAction: history)))
        window.title = "Paste 设置"
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.isReleasedWhenClosed = false
        window.center()
    }
    func show() {
        refreshTask?.cancel()
        let draft = model.settings.shortcut ?? "⇧⌘V"
        model.shortcutDraft = draft
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        refreshTask = Task { [model, window] in
            do { try await model.refresh(draftOnShow: draft) }
            catch {
                guard !Task.isCancelled, window.isVisible else { return }
                AppCoordinator.presentError(error)
            }
        }
    }

    func close() {
        refreshTask?.cancel()
        window.close()
    }
}

private struct SettingsView: View {
    @Bindable var model: SettingsViewModel
    let historyAction: HistoryClearAction
    @State private var bundleID = ""
    @State private var errorMessage: String?
    @State private var confirmClear = false

    var body: some View {
        TabView {
            general.tabItem { Label("通用", systemImage: "gearshape") }
            history.tabItem { Label("历史与隐私", systemImage: "clock") }
            permissions.tabItem { Label("权限", systemImage: "hand.raised") }
        }
        .padding(14).frame(width: 560, height: 510)
        .alert(
            "无法应用设置",
            isPresented: .init(get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })
        ) {
            Button("好") { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private var general: some View {
        Form {
            Section {
                Toggle("登录时启动 Paste", isOn: binding(\.launchAtLogin, model.setLogin))
                    .disabled(Bundle.main.bundleURL.pathExtension != "app")
                if Bundle.main.bundleURL.pathExtension != "app" {
                    Text("从 Paste.app 启动后可设置开机自启。").foregroundStyle(.secondary)
                }
                Toggle("提示音", isOn: binding(\.soundEnabled) { try model.save(.init(soundEnabled: $0)) })
            }
            Section("全局呼出快捷键") {
                TextField("快捷键", text: $model.shortcutDraft).onSubmit { applyShortcut() }
                HStack {
                    ShortcutRecorder(reject: model.resetShortcutDraft) {
                        model.shortcutDraft = $0
                        applyShortcut()
                    }
                    Spacer()
                    Button("恢复默认") {
                        attempt {
                            try model.setShortcut(nil)
                        }
                    }
                    Button("保存") { applyShortcut() }
                }
                Text("至少包含 ⌘、⌃、⌥ 中的一项。").foregroundStyle(.secondary)
            }
        }.formStyle(.grouped)
    }

    private var history: some View {
        Form {
            Picker(
                "保留时长", selection: binding(\.retentionPolicy) { try model.save(.init(retentionPolicy: $0)) }
            ) {
                Text("24 小时").tag(RetentionPolicy.hours24)
                Text("7 天").tag(RetentionPolicy.days7)
                Text("30 天").tag(RetentionPolicy.days30)
                Text("永久").tag(RetentionPolicy.forever)
            }
            Picker(
                "单条体积上限", selection: binding(\.maxItemBytes) { try model.save(.init(maxItemBytes: $0)) }
            ) {
                ForEach([10, 25, 50, 100], id: \.self) { Text("\($0) MB").tag(UInt64($0) * 1024 * 1024) }
            }
            Toggle(
                "联网获取链接标题与图标", isOn: binding(\.linkPreviews) { try model.save(.init(linkPreviews: $0)) })
            Section("忽略的 App") {
                Text("始终忽略系统密码、钥匙串访问、1Password、Bitwarden 和 KeePassXC。").foregroundStyle(.secondary)
                ForEach(model.settings.ignoredApps, id: \.self) { id in
                    HStack {
                        Text(id)
                        Spacer()
                        Button("移除") { attempt { try model.removeIgnoredApp(id) } }
                    }
                }
                HStack {
                    TextField("Bundle ID", text: $bundleID).onSubmit { addBundleID() }
                    Button("添加") { addBundleID() }.disabled(bundleID.isEmpty)
                    Button("选择 App…") { chooseApp() }
                }
            }
            Button("清空全部历史…", role: .destructive) { confirmClear = true }
                .disabled(historyAction.isRunning)
                .alert("清空全部剪贴板历史？", isPresented: $confirmClear) {
                    Button("取消", role: .cancel) {}
                    Button("清空全部历史", role: .destructive) { historyAction.run() }
                } message: {
                    Text("此操作会删除所有历史记录，无法撤销。")
                }
        }.formStyle(.grouped)
    }

    private var permissions: some View {
        Form {
            LabeledContent("辅助功能", value: model.trusted ? "已授权" : "未授权")
            Button("刷新状态") { model.trusted = AXIsProcessTrusted() }
            Button("打开系统辅助功能设置") { NSWorkspace.shared.open(HUDNotice.accessibilitySettingsURL) }
        }
        .formStyle(.grouped)
        .task { await model.observePermission() }
    }

    private func attempt(_ action: () throws -> Void) {
        do { try action() } catch { errorMessage = error.localizedDescription }
    }

    private func binding<T>(
        _ key: KeyPath<PasteCoreBridge.Settings, T>, _ set: @escaping (T) throws -> Void
    ) -> Binding<T> {
        Binding(get: { model.settings[keyPath: key] }, set: { value in attempt { try set(value) } })
    }

    private func applyShortcut() { attempt { try model.setShortcut(model.shortcutDraft) } }
    private func addBundleID() {
        attempt {
            try model.addIgnoredApp(bundleID)
            bundleID = ""
        }
    }
    private func chooseApp() {
        let picker = NSOpenPanel()
        picker.allowedContentTypes = [.applicationBundle]
        picker.directoryURL = URL(fileURLWithPath: "/Applications")
        if picker.runModal() == .OK {
            attempt {
                try model.addIgnoredApp(picker.url.flatMap(Bundle.init(url:))?.bundleIdentifier ?? "")
            }
        }
    }
}

struct ShortcutRecorder: NSViewRepresentable {
    let reject: () -> Void
    let record: (String) -> Void
    func makeNSView(context: Context) -> RecorderButton {
        RecorderButton(title: "录制快捷键", target: nil, action: nil)
    }
    func updateNSView(_ button: RecorderButton, context: Context) {
        button.target = button
        button.action = #selector(RecorderButton.begin)
        button.record = record
        button.reject = reject
    }
    final class RecorderButton: NSButton {
        var record: ((String) -> Void)?
        var reject: (() -> Void)?
        private var recording = false
        override var acceptsFirstResponder: Bool { true }
        @objc func begin() {
            window?.makeFirstResponder(self)
            recording = true
            title = "请按快捷键…"
        }
        override func resignFirstResponder() -> Bool {
            finish()
            return super.resignFirstResponder()
        }
        private func finish() {
            recording = false
            title = "录制快捷键"
        }
        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            if recording {
                keyDown(with: event)
                return true
            }
            return super.performKeyEquivalent(with: event)
        }
        override func keyDown(with event: NSEvent) {
            guard recording else {
                super.keyDown(with: event)
                return
            }
            if event.keyCode == 53 {
                finish()
                return
            }
            guard
                let value = HotkeyShortcut.configuration(keyCode: event.keyCode, flags: event.modifierFlags)
            else {
                reject?()
                title = "组合无效，请重新录制"
                NSSound.beep()
                return
            }
            finish()
            record?(value)
        }
    }
}
