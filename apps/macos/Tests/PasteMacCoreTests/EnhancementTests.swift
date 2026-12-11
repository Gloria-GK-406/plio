import AppKit
import PasteCoreBridge
import Testing

@testable import PasteMacCore

@MainActor @Test func fileAvailabilityAndDragPayloadTrackDeletion() async throws {
    let store = try TestStore()
    defer { try? store.remove() }
    let source = PasteEngineBackend(engine: store.engine, dataDirectory: store.dir)
    let file = store.dir.appendingPathComponent("附件.txt")
    try Data().write(to: file)
    let result = try store.engine.ingest(
        snapshot: .init(sourceAppId: "test", sourceAppName: "Test", files: [file.path]))
    guard case .inserted(let card) = result else {
        Issue.record("缺少测试卡片")
        return
    }
    let status = FileAvailability(id: card.id, source: source)
    try await status.refresh()
    #expect(!status.hasMissingFiles)
    let payload = try await source.dragItems(id: card.id)
    #expect(payload.first?.string(forType: .fileURL) == file.absoluteString)
    try FileManager.default.removeItem(at: file)
    try await status.refresh(maxAge: .zero)
    #expect(status.hasMissingFiles)
    #expect(try await source.dragItems(id: card.id).isEmpty)
}

@MainActor @Test func settingsPersistAndApplyAcceptedShortcutOnly() throws {
    let store = try TestStore()
    defer { try? store.remove() }
    var registered: [String?] = []
    let model = SettingsViewModel(
        engine: store.engine, settings: try store.engine.getSettings(), register: { registered.append($0) }, login: { _ in })
    try model.setShortcut("cmd+opt+k")
    #expect(throws: HotkeyShortcut.Failure.self) { try model.setShortcut("shift+k") }
    #expect(registered == ["cmd+opt+k"])
    try model.addIgnoredApp("  com.example.Editor  ")
    try model.addIgnoredApp("com.example.editor")
    try model.save(
        .init(
            retentionPolicy: .hours24, maxItemBytes: 10 * 1024 * 1024, linkPreviews: false,
            soundEnabled: true))
    let reopened = try PasteEngine.open(dataDir: store.dir.path, deviceId: "test", eventListener: nil)
    let settings = try reopened.getSettings()
    #expect(settings == model.settings)
    #expect(settings.shortcut == "cmd+opt+k" && !settings.linkPreviews && settings.soundEnabled)
    #expect(settings.ignoredApps == ["com.example.Editor"])
    #expect(
        try reopened.ingest(
            snapshot: .init(sourceAppId: "com.example.Editor", sourceAppName: "Editor", text: "private"))
            == .ignored(.ignoredApp))
    try model.removeIgnoredApp("com.example.Editor")
    #expect(try reopened.getSettings().ignoredApps.isEmpty)
}

@MainActor @Test func dragPreservesOriginalTextImageURLAndColor() async throws {
    let store = try TestStore()
    defer { try? store.remove() }
    let engine = store.engine
    _ = try engine.updateSettings(patch: .init(linkPreviews: false))
    let source = PasteEngineBackend(engine: engine, dataDirectory: store.dir)
    let long = String(repeating: "abc🙂", count: 5000)
    for string in [long, "https://example.org/a?q=a", "#12ABCDEF"] {
        let result = try engine.ingest(
            snapshot: .init(sourceAppId: "test", sourceAppName: "Test", text: string))
        guard case .inserted(let card) = result else {
            Issue.record("缺少卡片")
            return
        }
        let items = try await source.dragItems(id: card.id)
        #expect(items.count == 1)
        #expect(items[0].string(forType: .string) == string)
        if card.kind == .link { #expect(items[0].string(forType: .URL) == string) }
    }
    let result = try engine.ingest(
        snapshot: .init(sourceAppId: "test", sourceAppName: "Test", image: pixel))
    guard case .inserted(let card) = result else {
        Issue.record("缺少图片")
        return
    }
    let items = try await source.dragItems(id: card.id)
    #expect(items.first?.data(forType: .png) == pixel)
    let path = try #require(items.first?.string(forType: .fileURL).flatMap(URL.init(string:)))
    #expect(try Data(contentsOf: path) == pixel)
}

@MainActor @Test func settingsEntryOpensAndReusesNativeWindow() throws {
    _ = NSApplication.shared
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let coordinator = try AppCoordinator(
        dataDirectory: dir, board: .init(name: .init(UUID().uuidString)))
    defer { coordinator.stop() }
    coordinator.onShowSettings()
    let first = try #require(NSApp.windows.first { $0.title == "Paste 设置" && $0.isVisible })
    first.contentView?.layoutSubtreeIfNeeded()
    first.close()
    coordinator.onShowSettings()
    #expect(first.isVisible)
}

@MainActor @Test func recorderConfigurationRejectsShiftOnlyAndSupportsHardwareKeys() throws {
    let key = try HotkeyShortcut.parse("cmd+opt+k")
    let recorded = try #require(
        HotkeyShortcut.configuration(keyCode: UInt16(key.keyCode), flags: [.option, .command]))
    #expect(try HotkeyShortcut.parse(recorded) == key)
    #expect(HotkeyShortcut.configuration(keyCode: UInt16(key.keyCode), flags: []) == nil)
    #expect(HotkeyShortcut.configuration(keyCode: UInt16(key.keyCode), flags: [.shift]) == nil)
    #expect(HotkeyShortcut.configuration(keyCode: .max, flags: [.command]) == nil)
    #expect(throws: HotkeyShortcut.Failure.self) { try HotkeyShortcut.parse("shift+v") }
    #expect(HotkeyShortcut.Failure.invalidShortcut.localizedDescription.contains("⌘"))
}

@MainActor @Test func recordingButtonAcceptsShortcutAndEscapeCancels() throws {
    _ = NSApplication.shared
    let recorder = ShortcutRecorder.RecorderButton()
    var values: [String] = []
    recorder.record = { values.append($0) }
    let key = try HotkeyShortcut.parse("cmd+k")
    func event(code: UInt16, flags: NSEvent.ModifierFlags = [.command]) throws -> NSEvent {
        try #require(
            NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: flags, timestamp: 0,
                windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
                isARepeat: false, keyCode: code))
    }
    var rejected = 0
    recorder.reject = { rejected += 1 }
    recorder.begin()
    for flags: NSEvent.ModifierFlags in [[], [.shift]] {
        #expect(recorder.performKeyEquivalent(with: try event(code: UInt16(key.keyCode), flags: flags)))
    }
    #expect(values.isEmpty && rejected == 2)
    #expect(recorder.performKeyEquivalent(with: try event(code: UInt16(key.keyCode))))
    #expect(values == ["cmd+k"])
    recorder.begin()
    recorder.keyDown(with: try event(code: 53))
    #expect(values == ["cmd+k"])
}

@MainActor @Test func permissionsRefreshAndLoginApply() async throws {
    let store = try TestStore()
    defer { try? store.remove() }
    var loginValues: [Bool] = []
    let model = SettingsViewModel(
        engine: store.engine, settings: try store.engine.getSettings(), register: { _ in }, login: { loginValues.append($0) })
    try model.setLogin(true)
    #expect(loginValues == [true])
    #expect(try store.engine.getSettings().launchAtLogin)
    model.trusted = !AXIsProcessTrusted()
    let observer = Task { await model.observePermission() }
    await Task.yield()
    observer.cancel()
    await observer.value
    #expect(model.trusted == AXIsProcessTrusted())
}

@MainActor @Test func dragExportIsAnIndependentImageAndSurvivesHistoryGC() async throws {
    let store = try TestStore()
    defer { try? store.remove() }
    let source = PasteEngineBackend(engine: store.engine, dataDirectory: store.dir)
    guard case let .inserted(card) = try store.engine.ingest(snapshot: .init(sourceAppId: "a", sourceAppName: "A", image: pixel)),
          case let .image(path, _, _, _) = try store.engine.loadItemDetail(id: card.id)
    else { Issue.record("缺少原图"); return }
    let hash = URL(fileURLWithPath: path).lastPathComponent
    let items = try await source.dragItems(id: card.id)
    let export = try #require(items.first?.string(forType: .fileURL).flatMap(URL.init(string:)))
    try #require(!export.resolvingSymlinksInPath().path.hasPrefix(store.dir.resolvingSymlinksInPath().appendingPathComponent("blobs").path + "/"))
    defer { try? FileManager.default.removeItem(at: export) }
    #expect(export.pathExtension == "png")
    #expect(try Data(contentsOf: export) == pixel)
    #expect(items.first?.data(forType: .png) == pixel)
    let edited = Data("external save".utf8)
    try edited.write(to: export)
    #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == pixel)
    guard case let .image(after, _, _, _) = try store.engine.loadItemDetail(id: card.id) else { Issue.record("缺少原图"); return }
    #expect(URL(fileURLWithPath: after).lastPathComponent == hash)
    try store.engine.clearHistory()
    try store.engine.runMaintenanceGc()
    #expect(!FileManager.default.fileExists(atPath: path))
    #expect(try Data(contentsOf: export) == edited)
}

@MainActor @Test func filePreviewAndCardShareResultsAndKeepLastKnownStatusOnError() async throws {
    let store = try TestStore()
    defer { try? store.remove() }
    let source = PasteEngineBackend(engine: store.engine, dataDirectory: store.dir)
    let file = store.dir.appendingPathComponent("shared-status.txt")
    guard case let .inserted(card) = try store.engine.ingest(snapshot: .init(sourceAppId: "a", sourceAppName: "A", files: [file.path])) else { Issue.record("缺少文件"); return }
    let model = PanelViewModel(dataSource: source, appIcons: AppIconCache(dataDirectory: store.dir)) { _,_,_ in .missingFiles }
    let status = model.fileStatus(for: card.id)
    let missing = [FileReference(path: file.path, exists: false)]
    #expect(try await status.refresh() == missing)
    try Data().write(to: file)
    #expect(try await model.fileStatus(for: card.id).refresh() == missing)
    #expect(status.hasMissingFiles)
    _ = NSApplication.shared
    let preview = PreviewPanelController()
    let parent = NSPanel(contentRect: .init(x: 0, y: 0, width: 400, height: 300), styleMask: .nonactivatingPanel, backing: .buffered, defer: false)
    preview.show(card, parent: parent, model: model)
    defer { preview.hide() }
    let deadline = ContinuousClock.now + .seconds(1)
    while preview.detail == nil && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
    #expect(preview.detail == .files(files: missing))
    #expect(try await source.dragItems(id: card.id).count == 1)
    try store.engine.deleteItem(id: card.id)
    #expect(try await status.refresh(maxAge: .zero) == missing)
    #expect(model.fileStatus(for: card.id).hasMissingFiles)
}

@Test func dragExportCleanupExpiresOnlyOldExports() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let exports = DragImageExports(directory: dir)
    let fresh = try exports.write(pixel, fileExtension: "png")
    let start = Date()
    exports.removeExpired(now: start)
    #expect(FileManager.default.fileExists(atPath: fresh.path))
    exports.removeExpired(now: start.addingTimeInterval(8 * 86400))
    #expect(!FileManager.default.fileExists(atPath: fresh.path))
}

@MainActor @Test func settingsSaveFailureRestoresEffectiveShortcutAndLogin() async throws {
    let store = try TestStore()
    defer { try? store.remove() }
    let original = NSError(domain: "persist", code: 1)
    let rollback = NSError(domain: "restore", code: 2)
    var rejectRollback = false
    var shortcuts: [String?] = []
    var loginStates: [Bool] = []
    let model = SettingsViewModel(engine: store.engine, settings: try store.engine.getSettings(), register: { value in
        shortcuts.append(value)
        if value == nil && rejectRollback { throw rollback }
    }, login: { value in
        loginStates.append(value)
        if !value && rejectRollback { throw rollback }
    }, persist: { _ in throw original })
    model.shortcutDraft = "cmd+k"
    #expect(throws: original) { try model.setShortcut(model.shortcutDraft) }
    #expect(shortcuts == ["cmd+k", nil] && model.shortcutDraft == "⇧⌘V")
    #expect(throws: original) { try model.setLogin(true) }
    #expect(loginStates == [true, false])
    rejectRollback = true
    for change in [{ try model.setShortcut("cmd+b") }, { try model.setLogin(true) }] {
        do {
            try change()
            Issue.record("应报告保存及回滚错误")
        } catch {
            #expect(error.localizedDescription.contains(original.localizedDescription))
            #expect(error.localizedDescription.contains(rollback.localizedDescription))
        }
    }
    #expect(model.shortcutDraft == "cmd+b")
    _ = try store.engine.updateSettings(patch: .init(shortcut: .custom(value: "opt+k")))
    try await model.refresh(draftOnShow: model.shortcutDraft)
    #expect(model.shortcutDraft == "opt+k")
}

@MainActor @Test func clearActionRejectsDuplicateAndAllowsRetryAfterFailure() async throws {
    var failures = 0
    let action = HistoryClearAction(clear: { throw CocoaError(.fileWriteNoPermission) }, onError: { _ in failures += 1 })
    action.run()
    action.run()
    #expect(action.isRunning)
    try await waitUntil { !action.isRunning }
    #expect(failures == 1)
    action.run()
    try await waitUntil { !action.isRunning }
    #expect(failures == 2)
}

@MainActor @Test func statusMenuDismissesDeckAndClearUpdatesVisibleHistory() async throws {
    _ = NSApplication.shared
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let board = NSPasteboard.withUniqueName()
    defer { try? FileManager.default.removeItem(at: dir); board.releaseGlobally() }
    let coordinator = try AppCoordinator(dataDirectory: dir, board: board)
    defer { coordinator.stop() }
    _ = try coordinator.engine.ingest(snapshot: .init(sourceAppId: "a", sourceAppName: "A", text: "clear"))
    coordinator.togglePanel()
    try await waitUntil { coordinator.panelViewModel.isCurrentPageReady && coordinator.panelViewModel.cards.count == 1 }
    #expect(coordinator.panelViewModel.cards.count == 1)
    let menuBar = StatusBarController(coordinator: coordinator)
    defer { menuBar.remove() }
    menuBar.menuWillOpen(NSMenu())
    #expect(coordinator.panel?.isVisible == false)
    coordinator.togglePanel()
    try await waitUntil { coordinator.panelViewModel.isCurrentPageReady && coordinator.panelViewModel.cards.count == 1 }
    coordinator.clearHistory.run()
    coordinator.clearHistory.run()
    try await waitUntil { !coordinator.clearHistory.isRunning && coordinator.panelViewModel.emptyState == .noHistory }
    #expect(try coordinator.engine.queryCards(filter: .init()).items.isEmpty)
}
