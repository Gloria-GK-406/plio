import AppKit
import PasteCoreBridge
import Synchronization
import Testing
@testable import PasteMacCore

// Model the synchronous FFI calls sharing the Rust database mutex during a clear.
private final class LockedEngine: PasteEngine, @unchecked Sendable {
    let database = NSLock()
    let holding = Mutex(false)
    let release = DispatchSemaphore(value: 0)
    let blockedReads = Mutex(0)
    let onSecondBlockedRead = Mutex<(@MainActor @Sendable () -> Void)?>(nil)
    let mainThreadReads = Mutex(0)
    let mainThreadWrites = Mutex(0)
    let failWrite = Mutex(false)
    let paused = Mutex(false)
    let saved = Mutex<Settings?>(nil)
    let captured = Mutex<[String]>([])

    override func clearHistory() {
        database.withLock {
            holding.withLock { $0 = true }
            // Only the test releases the lock. Keep a watchdog for a main-thread deadlock.
            _ = release.wait(timeout: .now() + 30)
            holding.withLock { $0 = false }
        }
    }

    private func read<T>(_ value: T) -> T {
        if holding.withLock({ $0 }) {
            let count = blockedReads.withLock { $0 += 1; return $0 }
            if Thread.isMainThread { mainThreadReads.withLock { $0 += 1 } }
            if count == 2, let notify = onSecondBlockedRead.withLock({ $0 }) {
                DispatchQueue.main.async { notify() }
            }
        }
        return database.withLock { value }
    }

    override func isCapturePaused() -> Bool { read(paused.withLock { $0 }) }
    override func monitorState() -> MonitorState {
        read(.init(settings: saved.withLock { $0! }, paused: paused.withLock { $0 }, imageTextRevision: 0))
    }
    override func getSettings() -> Settings { read(saved.withLock { $0! }) }
    override func updateSettings(patch: SettingsPatch) throws -> Settings {
        if Thread.isMainThread { mainThreadWrites.withLock { $0 += 1 } }
        if failWrite.withLock({ $0 }) { throw PasteError.Storage(message: "disk full") }
        return database.withLock {
            saved.withLock {
                if let enabled = patch.imageTextSearch { $0?.imageTextSearch = enabled }
                return $0!
            }
        }
    }
    override func getStorageStats() -> StorageStats { read(StorageStats(itemCount: 0, totalBytes: 0)) }
    override func ingest(snapshot: RawClipboardSnapshot) -> IngestResult {
        if let text = snapshot.text { captured.withLock { $0.append(text) } }
        return .ignored(.sensitive)
    }
}

@MainActor @Test func clearingImageTextIndexIsOffMainAndOnlyPublishesOnSuccess() async throws {
    let store = try TestStore()
    defer { try? store.remove() }
    let engine = LockedEngine(noPointer: .init())
    let settings = try store.engine.updateSettings(patch: .init(imageTextSearch: true))
    engine.saved.withLock { $0 = settings }
    let model = SettingsViewModel(engine: engine, settings: settings, register: { _ in }, login: { _ in })
    var published: [Bool] = []
    model.onSave = { published.append($0.imageTextSearch) }
    engine.failWrite.withLock { $0 = true }
    await #expect(throws: PasteError.self) { try await model.setImageTextSearch(false) }
    #expect(model.settings.imageTextSearch)
    #expect(published.isEmpty)
    #expect(model.pendingImageTextSearch == nil)
    #expect(!model.isSavingImageTextSearch)
    #expect(model.imageTextSearchSubtitle.contains("保留原图"))
    engine.failWrite.withLock { $0 = false }
    let clear = Task { try await engine.clearHistoryOffMain() }
    defer { engine.release.signal() }
    try await waitUntil { engine.holding.withLock { $0 } }
    let update = Task { try await model.setImageTextSearch(false) }
    try await waitUntil { model.pendingImageTextSearch == false }
    #expect(model.isSavingImageTextSearch)
    #expect(model.imageTextSearchSubtitle.contains("正在移除"))
    model.observeImageTextSearch(false)
    #expect(model.settings.imageTextSearch)
    try await model.setImageTextSearch(true)
    #expect(engine.holding.withLock { $0 })
    #expect(published.isEmpty)
    engine.release.signal()
    try await clear.value
    try await update.value
    #expect(model.pendingImageTextSearch == nil)
    #expect(engine.mainThreadWrites.withLock { $0 } == 0)
    #expect(!model.settings.imageTextSearch)
    #expect(published == [false])
    #expect(!model.isSavingImageTextSearch)
    model.observeImageTextSearch(true)
    #expect(model.settings.imageTextSearch)
    model.observeImageTextSearch(false)
    #expect(!model.settings.imageTextSearch)
    #expect(published == [false])
}

@MainActor @Test func clearLockLeavesPollingMenuAndSettingsResponsive() async throws {
    _ = NSApplication.shared
    let store = try TestStore()
    defer { try? store.remove() }
    let engine = LockedEngine(noPointer: .init())
    let settings = try store.engine.getSettings()
    engine.saved.withLock { $0 = settings }
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let notifications = NotificationCenter()
    let source = Mutex("old")
    let monitor = ClipboardMonitor(board: board, engine: engine, icons: AppIconCache(dataDirectory: store.dir), settings: settings,
        source: { source.withLock { .init(id: $0, name: $0, icon: { nil }) } }, activations: notifications)
    let model = SettingsViewModel(engine: engine, settings: settings, register: { _ in }, login: { _ in })
    // The simulated clear waits for the test itself. Give it a dedicated
    // thread so it cannot occupy a worker needed by the real async reads.
    let clear = HistoryClearAction(clear: {
        await withCheckedContinuation { completion in
            Thread.detachNewThread {
                engine.clearHistory()
                completion.resume()
            }
        }
    }, onError: { _ in Issue.record("清空失败") })
    let window = SettingsWindowController(model: model, history: clear)
    defer { window.close() }
    clear.run()
    defer { engine.release.signal() }
    try await waitUntil { engine.holding.withLock { $0 } }
    monitor.start()
    board.clearContents()
    board.setString("before switch", forType: .string)
    source.withLock { $0 = "new" }
    notifications.post(name: NSWorkspace.didActivateApplicationNotification, object: nil)
    // Cancel periodic polling before yielding. Only the explicit poll below
    // can now enter the database before we request the settings refresh.
    monitor.stop()
    let poll = Task { try await monitor.poll() }
    try await waitUntil { engine.blockedReads.withLock { $0 == 1 } }
    // The second read comes from the settings window. Check visibility and
    // release the lock on the main queue, without waiting for a polling task.
    var releasedWhileVisible = false
    let releaseOnMain: @MainActor @Sendable () -> Void = {
        releasedWhileVisible = engine.holding.withLock { $0 } &&
            NSApp.windows.contains { $0.delegate === window && $0.title == "Plio 设置" && $0.isVisible }
        engine.release.signal()
    }
    engine.onSecondBlockedRead.withLock { $0 = releaseOnMain }
    defer { engine.onSecondBlockedRead.withLock { $0 = nil } }
    engine.saved.withLock { $0?.shortcut = "opt+j" }
    window.show()
    #expect(model.shortcutDraft == "⇧⌘V")
    _ = try await poll.value
    #expect(releasedWhileVisible)
    #expect(engine.blockedReads.withLock { $0 >= 2 })
    #expect(engine.mainThreadReads.withLock { $0 } == 0)
    try await waitUntil { !clear.isRunning && model.shortcutDraft == "opt+j" }
}

@MainActor @Test func stalePausedReadCannotConsumeCopyAfterResume() async throws {
    let store = try TestStore()
    defer { try? store.remove() }
    let engine = LockedEngine(noPointer: .init())
    let settings = try store.engine.getSettings()
    engine.saved.withLock { $0 = settings }
    engine.paused.withLock { $0 = true }
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let monitor = ClipboardMonitor(board: board, engine: engine, icons: AppIconCache(dataDirectory: store.dir), settings: settings, paused: true,
                                   source: { .init(id: "editor", name: "Editor", icon: { nil }) })
    let clear = Task { try await engine.clearHistoryOffMain() }
    defer { engine.release.signal() }
    try await waitUntil { engine.holding.withLock { $0 } }
    let stale = Task { try await monitor.poll() }
    try await waitUntil { engine.blockedReads.withLock { $0 > 0 } }
    engine.paused.withLock { $0 = false }
    monitor.observePause(false)
    board.clearContents()
    board.setString("after resume", forType: .string)
    engine.release.signal()
    try await clear.value
    _ = try await stale.value
    _ = try await monitor.poll()
    #expect(engine.captured.withLock { $0 } == ["after resume"])
}
