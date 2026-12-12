import AppKit
import Carbon.HIToolbox
import PasteCoreBridge
import SwiftUI
import Testing
@testable import PasteMacCore

private enum SimulatedFailure: Error { case write, read }

@MainActor
struct PinboardConsistencyTests {
    let source = ControlledDataSource()
    let first = Pinboard(id: "a", name: "工作", color: .teal, position: 0, itemCount: 2)
    let second = Pinboard(id: "b", name: "个人", color: .orange, position: 1, itemCount: 0)

    func panel(_ paste: @escaping @MainActor (String) -> Void = { _ in }) -> PanelViewModel {
        source.boards = [first, second]
        return PanelViewModel(dataSource: source, appIcons: AppIconCache(dataDirectory: .temporaryDirectory),
                              dragCoordinator: DeckDragCoordinator(pulseDuration: .seconds(60))) { id, _, _, _, _ in
            paste(id)
            return .pasted
        }
    }

    @Test func modalKeepsSelectionForAQueryThatFinishesBehindIt() async throws {
        let card = makeTestCard(id: "new")
        source.queryHandler = { _ in CardPage(items: [card], nextCursor: nil) }
        let model = panel()
        model.openPanel()
        model.dispatch(.openModal(.createPinboard(pinCardID: nil)))
        await model.queryTask?.value
        #expect(model.focusState.hasModalFocus)
        model.dispatch(.closeModal)
        #expect(model.focusState.selectedCardID == card.id)
        model.dispatch(.activateSearch(initialText: "sample"))
        model.dispatch(.openModal(.renameCard(cardID: card.id, currentTitle: nil)))
        await model.queryTask?.value
        model.dispatch(.escape(hasMarkedText: false))
        #expect(model.focusState.searchState?.query == "sample")
        #expect(model.focusState.selectedCardID == card.id)
    }

    @Test func leavingSearchKeepsTheSelectedTabVisibleInAnOverflowingStrip() async throws {
        _ = NSApplication.shared
        let model = panel()
        source.boards = (0..<36).map { index in
            Pinboard(id: "group-\(index)", name: "分组名称很长用于横向滚动测试\(index)",
                     color: .green, position: Int64(index), itemCount: 0)
        }
        let last = try #require(source.boards.last)
        model.openPanel()
        try await waitUntil { model.isCurrentPageReady && model.pinboards.count == 36 }
        model.stepDeck(-1, wraps: true)
        await model.queryTask?.value
        // Layout must not depend on the monitor width, another test clicking a
        // window, or a running WindowServer animation clock.
        let rect = CGRect(x: 0, y: 0, width: 620, height: PanelLayoutGeometry.panelHeight)
        let window = NSPanel(contentRect: rect, styleMask: [.nonactivatingPanel, .borderless],
                             backing: .buffered, defer: false)
        let view = NSHostingView(rootView: GlassDeckView(viewModel: model).transaction {
            $0.disablesAnimations = true
            $0.animation = nil
        })
        window.contentView = view
        window.setFrame(rect, display: true)
        defer {
            model.closePanel()
            window.contentView = nil
        }
        let drag = model.dragCoordinator
        func lastTabVisible() -> Bool {
            view.layoutSubtreeIfNeeded()
            guard let viewport = drag.pinboardViewport, let frame = drag.pinboardFrames[last.id] else { return false }
            return viewport.insetBy(dx: -1, dy: -1).contains(frame)
        }
        try await waitUntil { lastTabVisible() }
        let first = try #require(drag.pinboardFrames["group-0"])
        let viewport = try #require(drag.pinboardViewport)
        #expect(first.maxX < viewport.minX)
        model.dispatch(.activateSearch(initialText: "词"))
        try await waitUntil {
            view.layoutSubtreeIfNeeded()
            return drag.pinboardViewport == nil
        }
        model.dispatch(.escape(hasMarkedText: false))
        try await waitUntil { lastTabVisible() }
        #expect(model.activeDeck == .pinboard(id: last.id))
    }

    @Test func deckTransitionWaitsForTheWinningSnapshotAndDisablesOldActions() async throws {
        let old = makeTestCard(id: "history")
        let latest = makeTestCard(id: "latest")
        var held: CheckedContinuation<CardPage, Never>?
        source.queryHandler = { filter in
            switch filter.scope {
            case .history: return CardPage(items: [old], nextCursor: nil)
            case .pinboard(id: "a"): return await withCheckedContinuation { held = $0 }
            default: return CardPage(items: [latest], nextCursor: nil)
            }
        }
        let model = panel()
        model.openPanel()
        try await waitUntil { model.isCurrentPageReady && model.pinboards.count == 2 }
        let version = try #require(model.displayedPage?.version)
        let isOriginalCardActive = model.cardInteractionCheck(id: old.id, version: version)
        #expect(isOriginalCardActive())
        model.stepDeck(1, wraps: false)
        try await waitUntil { held != nil }
        let slowRead = model.queryTask
        #expect(model.displayedPage?.deck == .history)
        #expect(model.displayedPage?.cards == [old])
        #expect(!isOriginalCardActive())
        #expect(await model.executePaste(id: old.id) == nil)
        model.stepDeck(1, wraps: false)
        await model.queryTask?.value
        held?.resume(returning: CardPage(items: [], nextCursor: nil))
        await slowRead?.value
        #expect(model.displayedPage?.deck == .pinboard(id: second.id))
        #expect(model.cards == [latest])
        #expect(model.deckTransitionDirection == 1)
        model.dispatch(.selectDeck(.history))
        await model.queryTask?.value
        #expect(model.deckTransitionDirection == -1)
        #expect(!isOriginalCardActive())
        let newVersion = try #require(model.displayedPage?.version)
        let isCurrentCardActive = model.cardInteractionCheck(id: old.id, version: newVersion)
        #expect(isCurrentCardActive())
        model.dispatch(.openModal(.createPinboard(pinCardID: nil)))
        model.dispatch(.closeModal)
        #expect(!isCurrentCardActive())
        #expect(model.cardInteractionCheck(id: old.id, version: newVersion)())
    }

    @Test func delayedCreationRespectsNavigationAndOnlyReadsTheFinalPage() async throws {
        var resume: CheckedContinuation<Void, Never>?
        var scopes: [QueryScope] = []
        source.onCreate = { await withCheckedContinuation { resume = $0 } }
        source.queryHandler = { filter in
            scopes.append(filter.scope)
            return CardPage(items: [], nextCursor: nil)
        }
        let model = panel()
        model.openPanel()
        try await waitUntil { model.isCurrentPageReady && model.pinboards.count == 2 }
        model.createPinboard(name: "稍后", color: .blue, pinCardID: nil)
        try await waitUntil { resume != nil }
        model.stepDeck(1, wraps: false)
        model.stepDeck(1, wraps: false)
        resume?.resume()
        try await waitUntil { model.isCurrentPageReady && model.pinboards.count == 3 }
        #expect(model.activeDeck == .pinboard(id: second.id))
        #expect(scopes == [.history, .pinboard(id: second.id)])
        source.onCreate = nil
        model.createPinboard(name: "立即", color: .orange, pinCardID: nil)
        try await waitUntil { model.isCurrentPageReady && model.pinboards.count == 4 }
        let created = try #require(model.pinboards.last)
        #expect(model.activeDeck == .pinboard(id: created.id))
        #expect(scopes == [.history, .pinboard(id: second.id), .pinboard(id: created.id)])
    }

    @Test func allRecordsRemovesOnlyTheCardThatLostItsFinalReference() async throws {
        var retained = makeTestCard(id: "also-in-history")
        retained.pinboardIds = [first.id]
        var orphan = makeTestCard(id: "pinned-only")
        orphan.pinboardIds = [first.id]
        orphan.inHistory = false
        let items = [orphan, retained]
        source.queryHandler = { _ in CardPage(items: items, nextCursor: nil) }
        let model = panel()
        model.openPanel()
        try await waitUntil { model.isCurrentPageReady && !model.pinboards.isEmpty }
        model.dispatch(.activateSearch(initialText: nil))
        model.dispatch(.setSearchScope(.all))
        await model.queryTask?.value
        model.setPinned(false, boardID: first.id, cardID: orphan.id)
        model.setPinned(false, boardID: first.id, cardID: retained.id)
        #expect(model.cards.map(\.id) == [retained.id])
        #expect(model.cards.first?.pinboardIds == [])
        #expect(model.focusState.selectedCardID == retained.id)
        model.closePanel()
    }

    @Test func failedFileReadShowsAnErrorWithoutStartingAnInternalDrag() async throws {
        var file = makeTestCard(id: "files")
        file.kind = .files
        file.metadata = .files(count: 1, firstName: "sample.txt")
        let page = CardPage(items: [file], nextCursor: nil)
        source.queryHandler = { _ in page }
        source.onDetail = { _ in throw SimulatedFailure.read }
        let model = panel()
        let controller = PastePanelController(viewModel: model)
        controller.show()
        defer { controller.hide(animated: false) }
        let window = try #require(controller.searchField.window)
        let root = try #require(window.contentView)
        func dragSource(in view: NSView) -> CardDragSource.SourceView? {
            (view as? CardDragSource.SourceView) ?? view.subviews.lazy.compactMap { dragSource(in: $0) }.first
        }
        try await waitUntil {
            root.layoutSubtreeIfNeeded()
            return !model.pinboards.isEmpty && dragSource(in: root) != nil
        }
        let view = try #require(dragSource(in: root))
        func mouse(_ type: NSEvent.EventType, x: CGFloat) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(with: type, location: NSPoint(x: x, y: 120),
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        }
        view.mouseDown(with: try mouse(.leftMouseDown, x: 100))
        view.mouseDragged(with: try mouse(.leftMouseDragged, x: 130))
        try await waitUntil { model.lastHUDNotice != nil }
        view.mouseUp(with: try mouse(.leftMouseUp, x: 130))
        #expect(model.lastHUDNotice == .readFailed)
        #expect(model.dragCoordinator.draggingCardID == nil)
        #expect(model.focusState.isVisible)
    }

    @Test func modalLetsOptionDigitsReachTheFieldEditor() async throws {
        let model = panel()
        let controller = PastePanelController(viewModel: model)
        model.openPanel()
        var settings = try await source.getSettings()
        settings.quickPasteModifier = .option
        model.applySettings(settings)
        model.dispatch(.openModal(.createPinboard(pinCardID: nil)))
        let key = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .option,
            timestamp: 0, windowNumber: 0, context: nil, characters: "™", charactersIgnoringModifiers: "2",
            isARepeat: false, keyCode: UInt16(kVK_ANSI_2)))
        #expect(!controller.handlePanelKeyDownForTesting(key))
        #expect(model.focusState.hasModalFocus)
    }

    @Test func unpinRemovesTheShortcutSlotEvenBehindAnotherWrite() async throws {
        var cards = [makeTestCard(id: "old"), makeTestCard(id: "next")]
        cards[0].pinboardIds = [first.id]
        cards[1].pinboardIds = [first.id]
        var resume: CheckedContinuation<Void, Never>?
        source.queryHandler = { _ in CardPage(items: cards, nextCursor: nil) }
        source.onPin = { _, _ in
            await withCheckedContinuation { resume = $0 }
            return true
        }
        source.onUnpin = { _, id in cards.removeAll { $0.id == id } }
        var pasted: [String] = []
        let model = panel { pasted.append($0) }
        model.openPanel()
        try await waitUntil { model.isCurrentPageReady && model.pinboards.count == 2 }
        model.dispatch(.selectDeck(.pinboard(id: first.id)))
        try await waitUntil { model.canReorderActivePinboard }
        model.setPinned(true, boardID: second.id, cardID: "next")
        try await waitUntil { resume != nil }
        model.dispatch(.deleteCard(cardID: nil))
        #expect(model.cards.map(\.id) == ["next"])
        #expect(model.focusState.selectedCardID == "next")
        model.dispatch(.quickPaste(slot: 1, plainText: false))
        try await waitUntil { !pasted.isEmpty }
        resume?.resume()
        #expect(pasted == ["next"])
    }

    @Test func failedReorderRollsBackWhenReloadAlsoFailsAndRetainsLaterEdits() async throws {
        let items = [makeTestCard(id: "first"), makeTestCard(id: "last")]
        let cursor = CardCursor.pinboard(position: 1, addedAt: 1, id: "last")
        var resume: CheckedContinuation<Void, Never>?
        source.queryHandler = { _ in
            return CardPage(items: items, nextCursor: cursor)
        }
        source.onMove = {
            await withCheckedContinuation { resume = $0 }
            throw SimulatedFailure.write
        }
        let model = panel()
        model.openPanel()
        try await waitUntil { model.isCurrentPageReady && model.pinboards.count == 2 }
        model.dispatch(.selectDeck(.pinboard(id: first.id)))
        try await waitUntil { model.canReorderActivePinboard }
        source.queryHandler = { _ in throw SimulatedFailure.read }
        model.moveCardInActivePinboard(cardID: "first", to: 1)
        #expect(model.cards.map(\.id) == ["last", "first"])
        try await waitUntil { resume != nil }
        model.renameCard(id: "last", title: "新标题")
        #expect(model.cards.first?.customTitle == "新标题")
        resume?.resume()
        try await waitUntil { model.lastQueryError != nil }
        #expect(model.cards.map(\.id) == ["first", "last"])
        #expect(model.cards.last?.customTitle == "新标题")
        #expect(model.nextCursor == cursor)
        #expect(model.isCurrentPageReady)
    }

    @Test(arguments: [true, false])
    func failedPinCannotDestroyTheOnlyRemainingReference(fromHistory: Bool) async throws {
        let store = try TestStore()
        defer { try? store.remove() }
        let engine = store.engine
        let model = panel()
        guard case let .inserted(card) = try engine.ingest(snapshot: .init(
            sourceAppId: "app", sourceAppName: "App", text: "保留原记录"
        )) else {
            Issue.record("未插入样例")
            return
        }
        let original = try engine.createPinboard(name: "原分组", color: .green)
        let target = try engine.createPinboard(name: "新分组", color: .blue)
        if !fromHistory {
            _ = try engine.pinItem(pinboardId: original.id, itemId: card.id)
            try engine.deleteItem(id: card.id)
        }
        source.boards = try engine.listPinboards()
        source.queryHandler = { try engine.queryCards(filter: $0) }
        var resume: CheckedContinuation<Void, Never>?
        source.onPin = { _, _ in
            await withCheckedContinuation { resume = $0 }
            throw SimulatedFailure.write
        }
        var protected: Bool?
        source.onRemoval = { item, board, preserve in
            protected = preserve
            try engine.removeItemReference(itemId: item, pinboardId: board, requireRetained: preserve)
        }
        model.openPanel()
        try await waitUntil { model.isCurrentPageReady && model.pinboards.count == 2 }
        if !fromHistory {
            model.dispatch(.selectDeck(.pinboard(id: original.id)))
            try await waitUntil { model.isCurrentPageReady }
        }
        model.pinCardFromDrag(cardID: card.id, to: target.id)
        try await waitUntil { resume != nil }
        #expect(model.cards.first?.pinboardIds.contains(target.id) == true)
        model.dispatch(.deleteCard(cardID: nil))
        #expect(model.cards.isEmpty)
        resume?.resume()
        try await waitUntil { protected != nil && model.cards.count == 1 && model.queryTask == nil }
        #expect(protected == true)
        #expect(model.cards.first?.pinboardIds == (fromHistory ? [] : [original.id]))
        #expect(model.lastHUDNotice == .lastReferenceProtected)
        try engine.runMaintenanceGc()
        #expect(try engine.loadItemDetail(id: card.id) == .text(text: "保留原记录", rich: nil))
    }

    @Test(arguments: [true, false])
    func historyClearWaitsForQueuedPinsAndAbortsOnPinFailure(fails: Bool) async throws {
        let store = try TestStore()
        defer { try? store.remove() }
        let engine = store.engine
        let model = panel()
        guard case let .inserted(card) = try engine.ingest(snapshot: .init(
            sourceAppId: "app", sourceAppName: "App", text: "清空时保护"
        )) else {
            Issue.record("未插入样例")
            return
        }
        let board = try engine.createPinboard(name: "工作", color: .purple)
        source.boards = [board]
        source.queryHandler = { try engine.queryCards(filter: $0) }
        var resume: CheckedContinuation<Void, Never>?
        source.onRename = { id, title in
            await withCheckedContinuation { resume = $0 }
            return try engine.renameItem(id: id, title: title)
        }
        var attemptedPin = false
        source.onPin = { boardID, cardID in
            attemptedPin = true
            if fails { throw SimulatedFailure.write }
            return try engine.pinItem(pinboardId: boardID, itemId: cardID)
        }
        var error: String?
        let clear = HistoryClearAction(panel: model, clear: { try await engine.clearHistoryOffMain() },
                                       onError: { error = $0.localizedDescription })
        model.openPanel()
        try await waitUntil { model.isCurrentPageReady && model.pinboards.count == 1 }
        model.renameCard(id: card.id, title: "待固定")
        try await waitUntil { resume != nil }
        model.pinCardFromDrag(cardID: card.id, to: board.id)
        model.closePanel()
        clear.run()
        clear.run()
        await Task.yield()
        #expect(clear.isRunning && !attemptedPin)
        resume?.resume()
        try await waitUntil { !clear.isRunning }
        #expect(attemptedPin)
        #expect((error != nil) == fails)
        #expect(try engine.queryCards(filter: .init()).items.count == (fails ? 1 : 0))
        #expect(try engine.queryCards(filter: .init(scope: .pinboard(id: board.id))).items.count == (fails ? 0 : 1))
        #expect(try engine.loadItemDetail(id: card.id) == .text(text: "清空时保护", rich: nil))
    }

    @Test(arguments: [true, false])
    func failedEditSurvivesPreviewButNotPanelReopen(reopen: Bool) async throws {
        let model = panel()
        let card = makeTestCard(id: "card")
        source.queryHandler = { _ in CardPage(items: [card], nextCursor: nil) }
        var resume: CheckedContinuation<Void, Never>?
        source.onRename = { _, _ in
            await withCheckedContinuation { resume = $0 }
            throw SimulatedFailure.write
        }
        model.openPanel()
        try await waitUntil { model.isCurrentPageReady }
        model.renameCard(id: card.id, title: "待保存")
        try await waitUntil { resume != nil }
        model.dispatch(.requestPreview(cardID: card.id))
        #expect(model.focusState.hasModalFocus)
        model.dispatch(.closePreview)
        if reopen {
            model.closePanel()
            model.openPanel()
        }
        resume?.resume()
        try await waitUntil { model.isCurrentPageReady && model.cards.first?.customTitle == nil }
        #expect((model.lastHUDNotice == nil) == reopen)
    }

    @Test func successfulReorderCanRetryFailedRefreshPastTheOldPageEnd() async throws {
        let model = panel()
        let items = (0..<41).map { makeTestCard(id: "card-\($0)") }
        let cursor = CardCursor.pinboard(position: 39, addedAt: 1, id: "card-39")
        var reordered = false
        var failOnce = true
        source.onMove = { reordered = true }
        source.queryHandler = { filter in
            if reordered && failOnce {
                failOnce = false
                throw SimulatedFailure.read
            }
            var result = items
            if reordered { result.swapAt(0, 1) }
            let count = min(result.count, Int(filter.limit))
            return CardPage(items: Array(result.prefix(count)), nextCursor: count < result.count ? cursor : nil)
        }
        model.openPanel()
        try await waitUntil { model.isCurrentPageReady && !model.pinboards.isEmpty }
        model.dispatch(.selectDeck(.pinboard(id: first.id)))
        try await waitUntil { model.canReorderActivePinboard }
        #expect(model.cards.count == 40)
        model.moveCardInActivePinboard(cardID: "card-0", to: 1)
        try await waitUntil { model.lastQueryError != nil }
        #expect(model.isCurrentPageReady && model.nextCursor == nil)
        #expect(model.cards.first?.id == "card-1")
        model.reloadCards()
        await model.queryTask?.value
        #expect(model.lastQueryError == nil)
        #expect(model.cards.last?.id == "card-40")
        #expect(model.focusState.selectedCardID == "card-0")
    }

    @Test func lateLinkEventsCannotReplaceNewerTitleOrMembership() async throws {
        var card = makeTestCard(id: "link")
        card.kind = .link
        card.pinboardIds = [first.id]
        card.customTitle = "自定义"
        card.metadata = .link(domain: "example.org", path: "/", title: nil, faviconBlobHash: nil)
        source.queryHandler = { _ in CardPage(items: [card], nextCursor: nil) }
        let model = panel()
        model.openPanel()
        await model.queryTask?.value
        var late = card
        late.customTitle = nil
        late.pinboardIds = []
        late.metadata = .link(domain: "example.org", path: "/", title: "页面", faviconBlobHash: nil)
        model.engineDidUpdateItem(late)
        #expect(model.cards.first?.metadata == late.metadata)
        #expect(model.cards.first?.customTitle == card.customTitle)
        #expect(model.cards.first?.pinboardIds == card.pinboardIds)
        late.updatedAt -= 1
        late.metadata = card.metadata
        model.engineDidUpdateItem(late)
        #expect(model.cards.first?.metadata != card.metadata)
    }

    @Test func delayedDuplicateDropCannotCancelNewFeedbackOrLeakAcrossSessions() async throws {
        let card = makeTestCard(id: "card")
        source.queryHandler = { _ in CardPage(items: [card], nextCursor: nil) }
        var resume: CheckedContinuation<Bool, Never>?
        var completed = 0
        source.onPin = { _, _ in
            let added = await withCheckedContinuation { resume = $0 }
            completed += 1
            return added
        }
        let model = panel()
        model.openPanel()
        try await waitUntil { model.isCurrentPageReady && model.pinboards.count == 2 }
        model.pinCardFromDrag(cardID: card.id, to: first.id)
        try await waitUntil { resume != nil }
        model.pinCardFromDrag(cardID: card.id, to: second.id)
        resume?.resume(returning: false)
        resume = nil
        try await waitUntil { resume != nil }
        #expect(model.dragCoordinator.recentlyDroppedPinboardID == second.id)
        #expect(model.lastHUDNotice == nil)
        model.closePanel()
        model.openPanel()
        resume?.resume(returning: false)
        try await waitUntil { completed == 2 && model.isCurrentPageReady }
        #expect(model.dragCoordinator.recentlyDroppedPinboardID == nil)
        #expect(model.lastHUDNotice == nil)
    }
}
