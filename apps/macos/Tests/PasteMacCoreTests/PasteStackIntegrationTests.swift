import AppKit
import PasteCoreBridge
import Testing
@testable import PasteMacCore

@MainActor
struct PasteStackIntegrationTests {
    @MainActor private final class Editor {
        var active = SourceApplication(id: "editor", name: "Editor", pid: 42, icon: { nil })
    }

    @Test func openLeavesCurrentCopyAloneAndResumeSkipsPendingCopy() async throws {
        let store = try TestStore()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally(); try? store.remove() }
        let settings = try store.engine.updateSettings(patch: .init(ignoredApps: ["private"]))
        let monitor = ClipboardMonitor(board: board, engine: store.engine, icons: .init(dataDirectory: store.dir),
                                       settings: settings)
        let executor = PasteExecutor(engine: store.engine, board: board, monitor: monitor)
        let editor = Editor()
        let controller = PasteStackController(engine: store.engine, monitor: monitor, executor: executor,
                                              source: { editor.active }, canPost: { true })
        defer { controller.stop() }
        board.clearContents()
        board.setString("old value", forType: .string)
        controller.toggle()
        _ = try await monitor.poll()
        #expect(controller.session.entries.isEmpty)
        #expect(board.string(forType: .string) == "old value")
        board.clearContents()
        board.setString("selected", forType: .string)
        _ = try await monitor.poll()
        try await waitUntil { controller.session.entries.first?.card?.previewText == "selected" }
        controller.toggle()
        #expect(controller.session.phase == .paused)
        board.clearContents()
        board.setString("while paused", forType: .string)
        controller.toggle()
        _ = try await monitor.poll()
        #expect(controller.session.entries.count == 1)
        controller.session.end()
        editor.active = SourceApplication(id: "PRIVATE", name: "Private", pid: 43, icon: { nil })
        controller.toggle()
        #expect(controller.session.phase == .paused)
    }

    @Test func firstQueueCreatedWhileCaptureIsPausedStillObservesRemoteClear() async throws {
        let store = try TestStore()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally(); try? store.remove() }
        try store.engine.setCapturePaused(untilEpochMs: .max)
        let monitor = ClipboardMonitor(board: board, engine: store.engine, icons: .init(dataDirectory: store.dir),
                                       settings: try store.engine.getSettings(), paused: true)
        let executor = PasteExecutor(engine: store.engine, board: board, monitor: monitor)
        let controller = PasteStackController(engine: store.engine, monitor: monitor, executor: executor)
        defer { controller.stop() }
        controller.add([makeTestCard(id: "old")])
        #expect(controller.session.phase == .paused)
        let other = try PasteEngine.open(dataDir: store.dir.path, deviceId: "other", eventListener: nil)
        try other.clearHistory()
        _ = try await monitor.poll()
        #expect(controller.session.phase == .closed)
        #expect(controller.session.entries.isEmpty)
    }

    @Test func coordinatorStopsOnConfirmationAndRetainsThePinnedCard() async throws {
        _ = NSApplication.shared
        let store = try TestStore()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally(); try? store.remove() }
        _ = try store.engine.updateSettings(patch: .init(pasteMode: .copyToClipboard))
        let coordinator = try AppCoordinator(dataDirectory: store.dir, board: board)
        defer { coordinator.stop() }
        let engine = coordinator.engine
        guard case let .inserted(card) = try engine.ingest(snapshot: .init(sourceAppId: "a", sourceAppName: "A", text: "A"))
        else { Issue.record("缺少测试卡片"); return }
        let group = try engine.createPinboard(name: "保留", color: .orange)
        _ = try engine.pinItem(pinboardId: group.id, itemId: card.id)
        coordinator.togglePanel()
        let model = coordinator.panelViewModel
        try await waitUntil { model.isCurrentPageReady && model.cards.count == 1 }
        coordinator.invokeShortcut(.stack)
        #expect(coordinator.panel?.isVisible == false)
        let session = coordinator.stack.session
        #expect(session.entries.first?.card?.id == card.id)
        #expect(SettingsViewModel.clearHistoryAlertMessage(for: nil).contains("Paste Stack"))
        coordinator.clearHistory.run()
        #expect(session.phase == .closed)
        #expect(!coordinator.stack.armed)
        try await waitUntil { !coordinator.clearHistory.isRunning }
        #expect(try engine.liveItemIds(ids: [card.id]) == [card.id])
        #expect(coordinator.stack.add([card]))
        try engine.deleteItemPermanently(id: card.id)
        try await waitUntil { session.entries.first?.isUnavailable == true }
        coordinator.stop()
        #expect(session.phase == .closed)
    }

    @Test func failedManualCopyKeepsTheHeadWithoutOfferingAnAutomaticRetry() async throws {
        let store = try TestStore()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally(); try? store.remove() }
        let engine = store.engine
        let monitor = ClipboardMonitor(board: board, engine: engine, icons: .init(dataDirectory: store.dir),
                                       settings: try engine.getSettings())
        guard case let .inserted(card) = try engine.ingest(snapshot: .init(sourceAppId: "a", sourceAppName: "A", text: "A"))
        else { Issue.record("缺少测试卡片"); return }
        let failures: [(Error, String)] = [
            (PasteExecutor.Failure.clipboardChanged, "剪贴板已变化"),
            (CancellationError(), "发送已取消"),
            (PasteExecutor.Failure.writeFailed, "无法发送")
        ]
        let version = board.changeCount
        for (failure, message) in failures {
            let executor = PasteExecutor(engine: engine, board: board, monitor: monitor, readDetail: { _ in throw failure })
            let controller = PasteStackController(engine: engine, monitor: monitor, executor: executor, canPost: { false })
            defer { controller.stop() }
            controller.add([card])
            controller.copyHead()
            let session = controller.session
            try await waitUntil { session.delivery == nil }
            #expect(session.notice?.hasPrefix(message) == true)
            #expect(session.entries.first?.card?.id == card.id)
            #expect(session.copied == nil)
            #expect(session.retryableDelivery == nil)
            #expect(board.changeCount == version)
        }
    }

    @Test func manualConfirmationAndLiveHistoryIncludingUndo() async throws {
        let store = try TestStore()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally(); try? store.remove() }
        let settings = try store.engine.updateSettings(patch: .init(pasteMode: .copyToClipboard))
        let monitor = ClipboardMonitor(board: board, engine: store.engine, icons: .init(dataDirectory: store.dir),
                                       settings: settings)
        let executor = PasteExecutor(engine: store.engine, board: board, monitor: monitor)
        let controller = PasteStackController(engine: store.engine, monitor: monitor, executor: executor,
                                              canPost: { false })
        defer { controller.stop() }
        guard case let .inserted(a) = try store.engine.ingest(snapshot: .init(sourceAppId: "a", sourceAppName: "A", text: "A")),
              case let .inserted(b) = try store.engine.ingest(snapshot: .init(sourceAppId: "b", sourceAppName: "B", text: "B"))
        else { Issue.record("缺少测试卡片"); return }
        let session = controller.session
        controller.add([a, b])
        #expect(controller.manualReason != nil)
        #expect(!controller.armed)
        controller.copyHead()
        try await waitUntil { session.copied != nil }
        #expect(board.string(forType: .string) == "A")
        #expect(session.entries.compactMap { $0.card?.id } == [a.id, b.id])
        session.advanceManually()
        #expect(controller.manualReason != nil)
        #expect(session.canRestore)
        #expect(session.entries.first?.card == b)
        controller.historyChanged()
        try store.engine.deleteItemPermanently(id: a.id)
        try store.engine.deleteItemPermanently(id: b.id)
        controller.historyChanged()
        try await waitUntil { session.entries.first?.isUnavailable == true && !session.canRestore }
        #expect(session.entries.count == 1)
        #expect(session.entries.first?.card == nil)
        #expect(session.beginDelivery() == nil)
        controller.beginClear()
        #expect(controller.manualReason == nil)
        #expect(session.phase == .closed)
        controller.toggle()
        #expect(session.phase == .closed)
        await controller.endClear()
        controller.toggle()
        #expect(session.phase == .running)
        #expect(session.entries.isEmpty)
        #expect(controller.manualReason != nil)
        controller.add([makeTestCard(id: "fresh")])
        let sent = try #require(session.beginDelivery())
        session.finish(sent, message: "已复制", copiedForManualPaste: true)
        session.advanceManually()
        #expect(session.phase == .completed)
        #expect(controller.manualReason == nil)
        session.restore()
        #expect(controller.manualReason != nil)
        session.end()
        #expect(controller.manualReason == nil)
    }
}

extension PasteStackIntegrationTests {
    @Test func manualBatchWritesFIFOOnceAndRestoresTheSameOccurrences() async throws {
        let store = try TestStore()
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally(); try? store.remove() }
        _ = try store.engine.updateSettings(patch: .init(pasteMode: .copyToClipboard))
        let app = try AppCoordinator(dataDirectory: store.dir, board: board)
        defer { app.stop() }
        guard case let .inserted(a) = try store.engine.ingest(snapshot: .init(sourceAppId: "a", sourceAppName: "A", text: "alpha")),
              case let .inserted(b) = try store.engine.ingest(snapshot: .init(sourceAppId: "b", sourceAppName: "B", text: "beta"))
        else { Issue.record("缺少测试卡片"); return }
        app.stack.add([a, b, b])
        let session = app.stack.session
        let ids = session.entries.map(\.id)
        session.togglePlain()
        app.stack.pasteAll()
        try await waitUntil { session.delivery == nil }
        #expect(board.string(forType: .string) == "alpha\nbeta\nbeta")
        #expect(session.entries.map(\.id) == ids && session.copied == ids.first)
        session.advanceManually()
        #expect(session.phase == .completed && session.canRestore)
        session.restore()
        #expect(session.entries.map(\.id) == ids)
    }
}
