import AppKit
import PasteCoreBridge
import Testing
@testable import PasteMacCore

@MainActor
struct PasteStackCaptureTests {
    private func fixture() throws -> (TestStore, NSPasteboard, ClipboardMonitor, PasteStackSession) {
        let store = try TestStore()
        let board = NSPasteboard.withUniqueName()
        let monitor = ClipboardMonitor(board: board, engine: store.engine, icons: AppIconCache(dataDirectory: store.dir),
                                       settings: try store.engine.getSettings(),
                                       source: { SourceApplication(id: "editor", name: "Editor", icon: { nil }) })
        let stack = PasteStackSession()
        stack.onChange = { [weak stack, weak monitor] in
            monitor?.collect(for: stack?.phase == .closed ? nil : stack)
        }
        return (store, board, monitor, stack)
    }

    @Test func noPriorCopyOrInternalWriteAndNoDeduplicationInStack() async throws {
        let (store, board, monitor, stack) = try fixture()
        defer { monitor.stop(); board.releaseGlobally(); try? store.remove() }
        board.clearContents()
        board.setString("previous", forType: .string)
        stack.start()
        _ = try await monitor.poll()
        #expect(stack.entries.isEmpty)
        board.clearContents()
        board.setData(pixel, forType: .png)
        monitor.sampleStack()
        for text in ["A", "B", "A"] {
            board.clearContents()
            board.setString(text, forType: .string)
            monitor.sampleStack()
            monitor.sampleStack()
        }
        try await waitUntil { stack.entries.compactMap(\.card).count == 4 }
        #expect(stack.entries.first?.card?.kind == .image)
        #expect(stack.entries.dropFirst().compactMap { $0.card?.previewText } == ["A", "B", "A"])
        #expect(try store.engine.getStorageStats().itemCount == 4)
        let executor = PasteExecutor(engine: store.engine, board: board, monitor: monitor)
        try executor.copyText("self")
        _ = try await monitor.poll()
        #expect(stack.entries.count == 4)
        stack.pause()
        board.clearContents()
        board.setString("while paused", forType: .string)
        stack.start()
        _ = try await monitor.poll()
        #expect(stack.entries.count == 4)
        #expect(try store.engine.getStorageStats().itemCount == 5)
    }

    @Test func ambiguousClipboardOwnerPausesInsteadOfSendingTheOldHead() async throws {
        let store = try TestStore()
        let board = NSPasteboard.withUniqueName()
        let settings = try store.engine.updateSettings(patch: .init(ignoredApps: ["private"]))
        var reads = 0
        let monitor = ClipboardMonitor(board: board, engine: store.engine, icons: .init(dataDirectory: store.dir),
                                       settings: settings, source: {
            reads += 1
            let id = reads == 1 ? "editor" : "private"
            return .init(id: id, name: id, icon: { nil })
        })
        defer { monitor.stop(); board.releaseGlobally(); try? store.remove() }
        let stack = PasteStackSession()
        stack.add([makeTestCard(id: "old")])
        monitor.collect(for: stack)
        board.clearContents()
        board.setString("ambiguous", forType: .string)
        monitor.sampleStack()
        #expect(stack.phase == .paused)
        #expect(stack.beginDelivery() == nil)
        _ = try await monitor.poll()
        #expect(try store.engine.getStorageStats().itemCount == 0)
    }

    @Test func relaxingPrivacyWhileAnEmptyVersionIsPendingDoesNotReadItLater() async throws {
        let (store, board, monitor, stack) = try fixture()
        defer { monitor.stop(); board.releaseGlobally(); try? store.remove() }
        monitor.updateSettings(try store.engine.updateSettings(patch: .init(ignoredApps: ["editor"])))
        stack.start()
        board.clearContents()
        monitor.sampleStack()
        monitor.updateSettings(try store.engine.updateSettings(patch: .init(ignoredApps: [])))
        board.setString("private", forType: .string)
        _ = try await monitor.poll()
        #expect(stack.phase == .paused)
        #expect(stack.entries.isEmpty)
        #expect(try store.engine.getStorageStats().itemCount == 0)
    }

    @Test func delayedClipboardWriteMustStayWithTheSameSourceProcess() async throws {
        let store = try TestStore()
        let board = NSPasteboard.withUniqueName()
        var reads = 0
        let monitor = ClipboardMonitor(board: board, engine: store.engine, icons: .init(dataDirectory: store.dir),
                                       settings: try store.engine.getSettings(), source: {
            reads += 1
            return .init(id: "editor", name: "Editor", pid: reads == 1 ? 17 : 18, icon: { nil })
        })
        defer { monitor.stop(); board.releaseGlobally(); try? store.remove() }
        let stack = PasteStackSession()
        stack.start()
        monitor.collect(for: stack)
        board.clearContents()
        monitor.sampleStack()
        board.setString("unattributed", forType: .string)
        _ = try await monitor.poll()
        #expect(stack.phase == .paused)
        #expect(stack.entries.isEmpty)
        #expect(try store.engine.getStorageStats().itemCount == 0)
    }

    @Test func onlyCapturePolicyChangesRevokeAWritingVersion() throws {
        let (store, board, monitor, stack) = try fixture()
        defer { monitor.stop(); board.releaseGlobally(); try? store.remove() }
        stack.start()
        monitor.updateSettings(try store.engine.updateSettings(patch: .init(ignoredApps: ["other"])))
        #expect(stack.phase == .running)
        for change in [SettingsPatch(ignoreConcealed: false), .init(ignoreTransient: false), .init(maxItemBytes: 1024)] {
            stack.start()
            board.clearContents()
            monitor.sampleStack()
            monitor.updateSettings(try store.engine.updateSettings(patch: .init(soundEnabled: true)))
            #expect(stack.phase == .running)
            monitor.updateSettings(try store.engine.updateSettings(patch: change))
            #expect(stack.phase == .paused)
            #expect(monitor.lastChange == board.changeCount)
        }
    }

    @Test func clearThenDelayedWriteWithSameVersionIsNotLost() async throws {
        let (store, board, monitor, stack) = try fixture()
        defer { monitor.stop(); board.releaseGlobally(); try? store.remove() }
        stack.start()
        board.clearContents()
        let version = board.changeCount
        monitor.sampleStack()
        // Simulate the next empty poll explicitly. A suspended runner can wake
        // after the producer's entire grace period even for a short sleep.
        monitor.sampleStack()
        #expect(monitor.lastChange != version)
        board.setString("late value", forType: .string)
        #expect(board.changeCount == version)
        monitor.sampleStack()
        try await waitUntil { stack.entries.first?.card?.previewText == "late value" }
        #expect(stack.entries.count == 1)
        let hidden = NSPasteboardItem()
        hidden.setString("exclude", forType: .string)
        hidden.setData(Data(), forType: .init("org.nspasteboard.ConcealedType"))
        board.clearContents()
        board.writeObjects([hidden])
        try await waitUntil { stack.phase == .paused }
        #expect(stack.entries.count == 1)
        #expect(try store.engine.getStorageStats().itemCount == 1)
    }

    @Test func recaptureDuringPauseDoesNotReviveDeletedStackEntries() async throws {
        let (store, board, monitor, stack) = try fixture()
        defer { monitor.stop(); board.releaseGlobally(); try? store.remove() }
        stack.start()
        board.clearContents()
        board.setString("repeat", forType: .string)
        _ = try await monitor.poll()
        let original = try #require(stack.entries.first?.card)
        stack.add([original])
        stack.remove(try #require(stack.entries.last?.id))
        stack.pause()
        try store.engine.deleteItemPermanently(id: original.id)
        board.clearContents()
        board.setString("repeat", forType: .string)
        _ = try await monitor.poll()
        stack.start()
        #expect(stack.entries.first?.isUnavailable == true)
        #expect(!stack.canRestore)
        #expect(stack.entries.count == 1)
        #expect(stack.beginDelivery() == nil)
    }

    @Test func exceedingCaptureBudgetPausesInsteadOfSilentlySkippingTheHead() async throws {
        let (store, board, monitor, stack) = try fixture()
        defer { monitor.stop(); board.releaseGlobally(); try? store.remove() }
        stack.start()
        for i in 1...33 {
            board.clearContents()
            board.setString("copy \(i)", forType: .string)
            monitor.sampleStack()
            if i == 32 { #expect(stack.phase == .running) }
        }
        #expect(stack.phase == .paused)
        #expect(stack.notice?.contains("可能有内容未加入") == true)
        try await waitUntil { monitor.canReplaceCurrentCopy }
        #expect(stack.entries.isEmpty)
        #expect(try store.engine.getStorageStats().itemCount == 32)
    }

    @Test func clearFromAnotherEngineRevokesOldSessionIncludingUndo() async throws {
        let (store, board, monitor, stack) = try fixture()
        defer { monitor.stop(); board.releaseGlobally(); try? store.remove() }
        stack.add([makeTestCard(id: "old"), makeTestCard(id: "later")])
        stack.remove(try #require(stack.entries.first).id)
        let other = try PasteEngine.open(dataDir: store.dir.path, deviceId: "other", eventListener: nil)
        try other.clearHistory()
        _ = try await monitor.poll()
        #expect(stack.phase == .closed)
        #expect(!stack.canRestore)
        #expect(stack.entries.isEmpty)
    }
}
