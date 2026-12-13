import AppKit
import PasteCoreBridge
import Testing
@testable import PasteMacCore

@MainActor
struct PasteStackTests {
    let a = makeTestCard(id: "A")
    let b = makeTestCard(id: "B")

    @Test func linkUpdatesReachPendingDuplicatesAndUndoWithoutInterruptingDelivery() throws {
        let stack = PasteStackSession()
        let link = makeCard(id: "link", kind: .link)
        var enriched = link
        enriched.metadata = .link(domain: "example.com", path: "/docs", title: "Docs", faviconBlobHash: "icon")
        stack.add([link, b, link])
        let ids = stack.entries.map(\.id)
        stack.remove(ids[2])
        let pending = try #require(stack.reserve())
        let delivery = try #require(stack.beginDelivery())
        stack.updateLink(enriched)
        stack.resolve(pending, result: .bumped(link))
        #expect(stack.delivery == delivery)
        #expect(stack.entries.compactMap(\.card) == [enriched, b, enriched])
        stack.finish(delivery, message: "重试")
        stack.restore()
        #expect(stack.entries.map(\.id) == ids + [pending])
        #expect(stack.entries.compactMap(\.card) == [enriched, b, enriched, enriched])
        stack.reconcile(stack.references, live: [b.id])
        stack.updateLink(enriched)
        #expect(stack.readyCount == 1)
    }

    @Test func onlyReadyEntriesCountAndRevocationEndsTheLastRestoreWindow() throws {
        let stack = PasteStackSession()
        stack.add([a, b])
        let pending = try #require(stack.reserve())
        #expect(stack.readyCount == 2)
        stack.remove(pending)
        let first = try #require(stack.beginDelivery())
        stack.finish(first, message: "仅已复制", copiedForManualPaste: true)
        stack.reconcile(stack.references, live: ["B"])
        #expect(stack.copied == nil)
        #expect(stack.readyCount == 1)
        #expect(stack.phase == .running)
        stack.remove(first.entryID)
        stack.sent(try #require(stack.beginDelivery()))
        #expect(stack.phase == .completed)
        stack.reconcile(stack.references, live: [])
        #expect(stack.phase == .closed)
        #expect(!stack.canRestore)
    }

    @Test func orderedOccurrencesSurviveReorderRemovalAndUndo() throws {
        let stack = PasteStackSession()
        stack.add([a, b, a])
        let ids = stack.entries.map(\.id)
        #expect(stack.cards == ["A", "B", "A"])
        #expect(Set(ids).count == 3)
        stack.move(ids[2], to: 0)
        #expect(stack.entries.map(\.id) == [ids[2], ids[0], ids[1]])
        stack.remove(ids[0])
        #expect(stack.entries.map(\.id) == [ids[2], ids[1]])
        stack.restore()
        #expect(stack.entries.map(\.id) == [ids[2], ids[0], ids[1]])
        #expect(!stack.canRestore)
        stack.remove(ids[2])
        stack.end()
        stack.restore()
        #expect(stack.entries.isEmpty)
        #expect(stack.phase == .closed)
    }

    @Test func editingTheTailKeepsManualConfirmationForTheCopiedHead() throws {
        let stack = PasteStackSession()
        stack.add([a, b, a])
        let ids = stack.entries.map(\.id)
        let copy = try #require(stack.beginDelivery(.copy))
        stack.finish(copy, message: "请手动粘贴", copiedForManualPaste: true)

        stack.move(ids[2], to: 1)
        #expect(stack.copied == ids[0])
        stack.remove(ids[1])
        #expect(stack.copied == ids[0])
        stack.restore()
        #expect(stack.copied == ids[0])
        stack.advanceManually()
        stack.advanceManually()
        #expect(stack.entries.map(\.id) == [ids[2], ids[1]])
        #expect(stack.copied == nil)
    }

    @Test func replacingTheHeadRevokesConfirmationEvenForTheSameCard() throws {
        let stack = PasteStackSession()
        stack.add([a, a])
        let ids = stack.entries.map(\.id)
        func copyHead() throws {
            let copy = try #require(stack.beginDelivery(.copy))
            stack.finish(copy, message: "请手动粘贴", copiedForManualPaste: true)
        }

        try copyHead()
        stack.remove(ids[0])
        #expect(stack.copied == nil)
        try copyHead()
        stack.restore()
        #expect(stack.copied == nil)
        try copyHead()
        stack.move(ids[1], to: 0)
        #expect(stack.copied == nil)
        stack.move(ids[0], to: 0)
        stack.advanceManually()
        #expect(stack.entries.map(\.id) == ids)
    }

    @Test func onlyCommittedDeliveriesAdvanceTheHeadAndLastCanBeRestored() throws {
        let stack = PasteStackSession()
        stack.add([a])
        let first = try #require(stack.beginDelivery())
        #expect(stack.beginDelivery() == nil)
        stack.add([b])
        stack.remove(first.entryID)
        #expect(stack.cards == ["A", "B"])
        stack.sent(first)
        #expect(stack.cards == ["B"])
        stack.sent(first)
        #expect(stack.cards == ["B"])
        stack.restore()
        #expect(stack.cards == ["A", "B"])
        stack.remove(first.entryID)
        let last = try #require(stack.beginDelivery())
        stack.sent(last)
        #expect(stack.phase == .completed)
        #expect(stack.beginDelivery() == nil)
        stack.restore()
        #expect(stack.phase == .running)
        #expect(stack.cards == ["B"])
        stack.sent(try #require(stack.beginDelivery()))
        stack.add([a])
        #expect(!stack.canRestore)
        #expect(stack.cards == ["A"])
    }

    @Test func lateCapturesAndDeliveriesCannotCrossPauseOrEnd() throws {
        let stack = PasteStackSession()
        stack.add([a])
        let waiting = try #require(stack.reserve())
        let inFlight = try #require(stack.beginDelivery())
        stack.pause()
        #expect(stack.phase == .paused)
        #expect(stack.reserve() == nil)
        stack.add([a])
        #expect(stack.phase == .paused)
        #expect(stack.beginDelivery() == nil)
        stack.start()
        stack.resolve(waiting, result: .inserted(b))
        stack.sent(inFlight)
        #expect(stack.cards == ["A", "A"])
        let old = try #require(stack.beginDelivery())
        stack.end()
        stack.add([a, b])
        stack.sent(old)
        #expect(stack.cards == ["A", "B"])
    }

    @Test func removingPendingRowDoesNotSuppressPrivacyPauseOrAffectFutureSessions() throws {
        let stack = PasteStackSession()
        stack.add([a])
        let removed = try #require(stack.reserve())
        stack.remove(removed)
        stack.resolve(removed, result: .ignored(.sensitive))
        #expect(stack.phase == .paused)
        stack.start()
        let previous = try #require(stack.reserve())
        stack.pause()
        let historyOnly = try #require(stack.trackCapture(collecting: false))
        stack.start()
        stack.resolve(previous, result: .ignored(.ignoredApp))
        stack.resolve(historyOnly, result: .ignored(.sensitive))
        #expect(stack.phase == .running)
        #expect(stack.cards == ["A"])
    }

    @Test func onlyFailedAutomaticDeliveryCanOfferRetryForItsOriginalPosition() throws {
        let stack = PasteStackSession()
        stack.add([a, a])
        for reason in [IgnoreReason.tooLarge, .unsupported, .empty] {
            let pending = try #require(stack.reserve())
            stack.resolve(pending, result: .ignored(reason))
            #expect(stack.notice != nil)
            #expect(stack.retryableDelivery == nil)
            #expect(stack.cards == ["A", "A"])
        }
        let failed = try #require(stack.beginDelivery())
        stack.finish(failed, message: "无法发送")
        #expect(stack.retryableDelivery == failed)
        let retry = try #require(stack.beginDelivery())
        #expect(stack.retryableDelivery == nil)
        stack.finish(retry, message: "无法发送")
        #expect(stack.retryableDelivery == retry)
        #expect(stack.retryableDelivery != failed)
        stack.move(retry.entryID, to: 1)
        #expect(stack.retryableDelivery == nil)
        let manual = try #require(stack.beginDelivery(.copy))
        stack.finish(manual, message: "无法复制")
        #expect(stack.retryableDelivery == nil)
        let another = try #require(stack.beginDelivery())
        stack.finish(another, message: "仅已复制", copiedForManualPaste: true)
        #expect(stack.retryableDelivery == nil)
        let last = try #require(stack.beginDelivery())
        stack.finish(last, message: "无法发送")
        let other = try #require(stack.entries.last)
        stack.reconcile([other.id: "A"], live: [])
        #expect(stack.notice == "无法发送")
        #expect(stack.retryableDelivery == last)
        stack.reconcile([last.entryID: last.cardIDs[0]], live: [])
        #expect(stack.retryableDelivery == nil)
        #expect(stack.notice == nil)
    }

    @Test func pendingCopyRetainsItsPositionAndBumpsRemainDistinct() throws {
        let stack = PasteStackSession()
        stack.start()
        let slow = try #require(stack.reserve())
        stack.start()
        stack.add([b])
        #expect(stack.beginDelivery() == nil)
        stack.resolve(slow, result: .inserted(a))
        let again = try #require(stack.reserve())
        stack.resolve(again, result: .bumped(a))
        #expect(stack.cards == ["A", "B", "A"])
        let revived = try #require(stack.reserve())
        stack.resolve(revived, result: .inserted(a))
        #expect(stack.entries.map { $0.card?.id } == [nil, "B", nil, "A"])
        #expect(stack.beginDelivery() == nil)
        #expect(stack.entries.first?.isUnavailable == true)
        let filtered = try #require(stack.reserve())
        stack.resolve(filtered, result: .ignored(.sensitive))
        #expect(stack.phase == .paused)
        #expect(stack.entries.count == 4)
    }

    @Test func livenessInvalidatesVisibleAndRestorableOccurrencesOnlyInCheckedSnapshot() throws {
        let stack = PasteStackSession()
        stack.add([a, a, b])
        stack.sent(try #require(stack.beginDelivery()))
        let check = stack.references
        stack.add([a])
        stack.reconcile(check, live: ["B"])
        #expect(stack.entries.map { $0.card?.id } == [nil, "B", "A"])
        #expect(!stack.canRestore)
        stack.remove(try #require(stack.entries.first).id)
        #expect(!stack.canRestore)
        let delivery = try #require(stack.beginDelivery())
        stack.reconcile(stack.references, live: ["A"])
        stack.sent(delivery)
        #expect(stack.entries.map { $0.card?.id } == [nil, "A"])
    }

    @Test func failedSaveLeavesAnUnregisteredLegacyShortcutDisabled() throws {
        let store = try TestStore()
        defer { try? store.remove() }
        let saved = try store.engine.updateSettings(patch: .init(shortcut: .custom(value: "⌘V")))
        var active: String?
        var attempts: [String] = []
        let model = SettingsViewModel(engine: store.engine, settings: saved, register: { value in
            active = value
            attempts.append(value ?? "default")
        }, login: { _ in }, persist: { _ in throw CocoaError(.fileWriteOutOfSpace) })
        model.shortcutRestorePoint = { action in
            #expect(action == .history)
            let previous = active
            return { active = previous }
        }
        #expect(throws: CocoaError.self) { try model.setShortcut("ctrl+opt+k") }
        #expect(attempts == ["ctrl+opt+k"])
        #expect(active == nil)
        #expect(model.settings.shortcut == "⌘V")
    }

    @Test func restorePointKeepsTheActualShortcutOrRestoresTheDisabledState() throws {
        _ = NSApplication.shared
        let manager = GlobalHotkeyManager {}
        defer { manager.stop() }
        let disabled = manager.restorePoint()
        for key in ["cmd+v", "⌘C"] {
            #expect(throws: HotkeyShortcut.Failure.self) { try manager.register(key) }
            #expect(manager.registrationID == nil)
        }
        let original = "cmd+ctrl+option+shift+8"
        try manager.register(original)
        let restore = manager.restorePoint()
        try manager.register("cmd+ctrl+option+shift+9")
        try restore()
        let restored = try #require(manager.registrationID)
        try manager.register(original)
        #expect(manager.registrationID?.id == restored.id)
        try disabled()
        #expect(manager.registrationID == nil)
    }

    @Test func pasteAllYieldsToAnExistingCustomGlobalShortcut() throws {
        let store = try TestStore()
        defer { try? store.remove() }
        var settings = try store.engine.getSettings()
        #expect(GlobalShortcut.allowsStackPasteAll(in: settings))
        settings.shortcut = "⌃⌥⌘V"
        #expect(!GlobalShortcut.allowsStackPasteAll(in: settings))
        settings.shortcut = nil
        settings.stackShortcut = "command+ctrl+option+v"
        #expect(!GlobalShortcut.allowsStackPasteAll(in: settings))
        settings.stackShortcut = "opt+cmd+v"
        #expect(GlobalShortcut.allowsStackPasteAll(in: settings))
    }

    @Test func stackShortcutPersistsIndependentlyAndRollsBackConflicts() throws {
        let store = try TestStore()
        defer { try? store.remove() }
        var registered: [String?] = []
        let model = SettingsViewModel(engine: store.engine, settings: try store.engine.getSettings(),
                                      register: { _ in }, login: { _ in }, registerStack: { registered.append($0) })
        #expect(model.tokens(for: .stack) == ["⇧", "⌘", "C"])
        #expect(GlobalShortcut.stack.title == "Paste Stack")
        #expect(GlobalShortcut.history.title == "打开 Paste")
        for reserved in ["cmd+shift+v", "⌘V", "command+c"] {
            #expect(throws: HotkeyShortcut.Failure.self) { try model.setShortcut(reserved, for: .stack) }
        }
        #expect(registered.isEmpty)
        try model.setShortcut("ctrl+opt+k", for: .stack)
        #expect(throws: HotkeyShortcut.Failure.self) { try model.setShortcut("option+control+k") }
        #expect(try store.engine.getSettings().stackShortcut == "ctrl+opt+k")
        let failing = SettingsViewModel(engine: store.engine, settings: model.settings, register: { _ in }, login: { _ in },
                                        registerStack: { registered.append($0) }, persist: { _ in throw CocoaError(.fileWriteOutOfSpace) })
        #expect(throws: CocoaError.self) { try failing.setShortcut("cmd+j", for: .stack) }
        #expect(registered == ["ctrl+opt+k", "cmd+j", "ctrl+opt+k"])
        try model.setShortcut(nil, for: .stack)
        #expect(try store.engine.getSettings().stackShortcut == nil)
    }
}

private extension PasteStackSession {
    var cards: [String] { entries.compactMap { $0.card?.id } }
}

extension PasteStackTests {
    @Test func reversePreservesOccurrencesAndAnInFlightBatchConsumesOnlyItsSnapshot() throws {
        let stack = PasteStackSession()
        stack.add([a, a, b])
        let original = stack.entries.map(\.id)
        stack.togglePlain()
        stack.reverse()
        #expect(stack.entries.map(\.id) == Array(original.reversed()))
        let request = try #require(stack.beginDelivery(count: 3))
        #expect(request.cardIDs == ["B", "A", "A"] && request.plain)
        stack.reverse()
        stack.togglePlain()
        #expect(stack.plain)
        #expect(stack.entries.map(\.id) == request.entryIDs)
        stack.add([b])
        stack.sent(request)
        #expect(stack.cards == ["B"])
        stack.restore()
        #expect(stack.cards == ["B", "A", "A", "B"])
        #expect(Array(stack.entries.prefix(3).map(\.id)) == request.entryIDs)
        stack.end()
        stack.start()
        #expect(stack.entries.isEmpty && !stack.canRestore && !stack.plain)
    }

    @Test func batchRequiresAllLiveItemsAndManualConfirmationTracksTheEntirePrefix() throws {
        let stack = PasteStackSession()
        stack.add([a, b, a])
        let copy = try #require(stack.beginDelivery(.copy, count: 3))
        stack.finish(copy, message: "已复制", copiedForManualPaste: true)
        stack.move(copy.entryIDs[1], to: 2)
        stack.advanceManually()
        #expect(stack.copied == nil && stack.cards == ["A", "A", "B"])
        let pending = try #require(stack.reserve())
        #expect(!stack.canSendAll && stack.beginDelivery(count: 4) == nil)
        stack.remove(pending)
        let request = try #require(stack.beginDelivery(count: 3))
        stack.reconcile(stack.references, live: ["A"])
        stack.sent(request)
        #expect(stack.entries.count == 3 && !stack.canSendAll && !stack.canRestore)
    }
}

extension PasteStackTests {
    @Test func externalDragOnlyConsumesTheAcceptedOccurrence() async throws {
        let stack = PasteStackSession()
        stack.add([a, a, b])
        let ids = stack.entries.map(\.id)
        let payload = try await PasteExecutor.representations(of: .text(text: "A", rich: nil), plain: false, forDrag: true)
        let exported = StackExport(id: ids[1], payload: payload)
        #expect(exported.canExport)
        #expect(payload.items.first?.string(forType: .string) == "A")
        exported.finish([], in: stack)
        StackExport(id: ids[0], payload: nil).finish(.copy, in: stack)
        StackExport(id: ids[2], payload: payload, reordered: true).finish(.move, in: stack)
        #expect(stack.entries.map(\.id) == ids && !stack.canRestore)
        exported.finish(.copy, in: stack)
        #expect(stack.entries.map(\.id) == [ids[0], ids[2]])
        stack.restore()
        #expect(stack.entries.map(\.id) == ids)
        stack.end()
        stack.add([a])
        exported.finish(.copy, in: stack)
        #expect(stack.cards == ["A"])
    }
}
