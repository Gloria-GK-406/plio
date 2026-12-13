import AppKit
import PasteCoreBridge
@testable import PasteMacCore
import class SwiftUI.NSHostingView
import Testing

// Mount one card strip at a time. Each window pumps the same AppKit run loop.
@Suite(.serialized)
@MainActor
struct LiveCardArrivalTests {
    private let source = GatedQueryDataSource()
    private let head = makeCard(id: "head", updatedAt: 10)
    private let older = makeCard(id: "older", updatedAt: 9)

    private func enqueue(_ cards: [CardSummary]) {
        source.enqueue(CardPage(items: cards, nextCursor: nil))
    }

    private func open(_ cards: [CardSummary]) async -> PanelViewModel {
        let vm = PanelViewModel(dataSource: source, appIcons: AppIconCache(dataDirectory: .temporaryDirectory)) { _, _, _ in .pasted }
        enqueue(cards)
        vm.openPanel()
        await vm.queryTask?.value
        return vm
    }

    private func update(_ vm: PanelViewModel, event: CardSummary, page: [CardSummary]) async {
        enqueue(page)
        vm.engineDidUpdateItem(event, cause: .capture)
        await vm.queryTask?.value
    }

    @Test func captureKeepsTheInlineTitleAttachedUntilItsCardDisappears() async {
        let model = await open([head, older])
        defer { model.closePanel() }
        model.selectCard(older.id)
        model.beginCardRename(id: older.id)
        model.dispatch(.updateCardTitleDraft(id: older.id, title: "草稿"))
        let target = model.scrollTarget
        let new = makeCard(id: "new", updatedAt: 11)
        await update(model, event: new, page: [new, head, older])
        #expect(model.focusState.cardTitleDraft?.title == "草稿")
        #expect(model.focusState.selectedCardID == older.id)
        #expect(model.scrollTarget == target)
        enqueue([new, head])
        model.engineDidChangeHistory()
        await model.queryTask?.value
        #expect(model.focusState.acceptsDeckSwitch)
        #expect(model.focusState.cardTitleDraft == nil)
        #expect(model.cardRemovalRevision == 0)
    }

    @Test func linkTitleCanEnterAndLeaveSearchWithoutAPhantomCapture() async throws {
        let forwarder = EngineEventForwarder()
        let store = try TestStore(listener: forwarder)
        defer { try? store.remove() }
        _ = try store.engine.updateSettings(patch: .init(linkPreviews: false))
        let link = RawClipboardSnapshot(sourceAppId: "browser", sourceAppName: "Browser", text: "https://example.org")
        guard case let .inserted(card) = try store.engine.ingest(snapshot: link) else {
            Issue.record("Expected link")
            return
        }
        let backend = PasteEngineBackend(engine: store.engine, dataDirectory: store.dir)
        let vm = PanelViewModel(dataSource: backend, appIcons: AppIconCache(dataDirectory: store.dir)) { _, _, _ in .pasted }
        forwarder.attach(vm)
        vm.openPanel()
        await vm.queryTask?.value
        vm.dispatch(.activateSearch(initialText: "orchard"))
        await vm.queryTask?.value
        #expect(vm.emptyState == .noSearchResults)

        try store.engine.updateLinkMetadata(id: card.id, title: "Orchard", faviconBlobHash: nil)
        try await waitUntil { vm.cards.first?.id == card.id }
        #expect(vm.arrivals.active.isEmpty)
        #expect(vm.focusState.searchState?.selectedCardID == card.id)
        // A subsequent copy of the already-titled link really does match.
        _ = try store.engine.ingest(snapshot: link)
        try await waitUntil { vm.arrivals.revision == 1 }
        #expect(vm.arrivals.active[card.id]?.kind == .bumped)
        try store.engine.updateLinkMetadata(id: card.id, title: "Garden", faviconBlobHash: nil)
        try await waitUntil { vm.emptyState == .noSearchResults }
        #expect(vm.focusState.searchState?.selectedCardID == nil)
        #expect(vm.arrivals.active.isEmpty)

        _ = try store.engine.ingest(snapshot: .init(sourceAppId: "notes", sourceAppName: "Notes", text: "orchard"))
        try await waitUntil { vm.cards.first?.previewText == "orchard" }
        #expect(vm.focusState.searchState?.selectedCardID == vm.cards.first?.id)
        #expect(vm.arrivals.active.count == 1)
    }

    @Test func linkCoverAppearsInPlaceWithoutChangingSelectionOrPastedURL() async {
        let link = makeCard(id: "link", kind: .link, preview: "https://wallhaven.cc/", updatedAt: 9)
        let vm = await open([head, link])
        let selected = vm.focusState.selectedCardID
        var updated = link
        updated.metadata = .link(domain: "wallhaven.cc", path: "/", title: "Awesome Wallpapers - wallhaven.cc",
                                 faviconBlobHash: "icon")
        updated.thumbnailPath = "/tmp/cover"
        vm.engineDidUpdateItem(updated, cause: .linkMetadata)
        #expect(vm.cards == [head, updated])
        #expect(vm.focusState.selectedCardID == selected)
        #expect(vm.arrivals.active.isEmpty)
        #expect(LinkLabel.headline("Awesome Wallpapers - wallhaven.cc", domain: "wallhaven.cc", fallback: link.previewText)
                == "Awesome Wallpapers")
        #expect(LinkLabel.headline(nil, domain: "wallhaven.cc", fallback: link.previewText) == link.previewText)
        #expect(LinkLabel.domain("www.bilibili.com") == "bilibili.com")
    }

    @Test func reloadCannotRollBackNewerLinkMetadata() async throws {
        let link = makeCard(id: "link", kind: .link, updatedAt: 9)
        var updated = link
        updated.metadata = .link(domain: "example.com", path: "/docs", title: "Latest", faviconBlobHash: nil)
        let vm = await open([link])
        source.holdQueries.withLock { $0 = true }
        vm.engineDidUpdateItem(head, cause: .capture)
        let stale = vm.queryTask
        try await waitUntil { source.hasWaitingQuery }
        source.holdQueries.withLock { $0 = false }
        enqueue([head, updated])
        vm.engineDidUpdateItem(updated, cause: .linkMetadata)
        source.releaseNext(with: .init(items: [head, link], nextCursor: nil))
        await stale?.value
        await vm.queryTask?.value
        #expect(vm.cards == [head, updated])
        #expect(vm.arrivals.active.keys.sorted() == [head.id])
    }

    @Test(arguments: [false, true])
    func closingPreviewSelectsAndPastesTheLatestCapture(searching: Bool) async throws {
        let store = try TestStore()
        defer { try? store.remove() }
        func capture(_ number: Int) throws {
            _ = try store.engine.ingest(snapshot: .init(sourceAppId: "app", sourceAppName: "App", text: "sample \(number)"))
        }
        for number in 1...40 { try capture(number) }
        var pasted: [String] = []
        let backend = PasteEngineBackend(engine: store.engine, dataDirectory: store.dir)
        let vm = PanelViewModel(dataSource: backend, appIcons: AppIconCache(dataDirectory: store.dir)) { id, _, _ in
            pasted.append(id)
            return .pasted
        }
        vm.openPanel()
        await vm.queryTask?.value
        if searching {
            vm.dispatch(.activateSearch(initialText: "sample"))
            await vm.queryTask?.value
        }
        let selected = try #require(vm.cards.last?.id)
        let previewed = try #require(vm.cards.first?.id)
        vm.dispatch(.selectCard(id: selected))
        vm.dispatch(.requestPreview(cardID: previewed))
        try capture(41)
        let latest = try #require(try store.engine.queryCards(filter: .init()).items.first)
        vm.engineDidUpdateItem(latest, cause: .capture)
        await vm.queryTask?.value
        #expect(vm.focusState.selectedCardID == previewed)
        #expect(vm.cards.contains { $0.id == selected })
        vm.dispatch(.escape(hasMarkedText: false))
        #expect(vm.focusState.selectedCardID == latest.id)
        #expect(vm.scrollTarget?.cardID == latest.id)
        vm.dispatch(.confirmPrimary(plainText: false, hasMarkedText: false))
        try await waitUntil { !pasted.isEmpty }
        #expect(pasted == [latest.id])
    }

    @Test(arguments: [ItemKind.text, .image], [false, true])
    func insertedCardBecomesSelectionAtLeadingEdge(kind: ItemKind, initiallyEmpty: Bool) async {
        let initial = initiallyEmpty ? [] : [head]
        let vm = await open(initial)
        #expect(vm.emptyState == (initiallyEmpty ? .noHistory : .none))
        let new = makeCard(id: "new", kind: kind, updatedAt: 11)
        await update(vm, event: new, page: [new] + initial)
        #expect(vm.arrivals.active[new.id]?.kind == .inserted)
        #expect(vm.arrivals.active.count == 1)
        #expect(vm.focusState == .browsing(selectedCardID: new.id))
        #expect(vm.emptyState == .none)
    }

    @Test func repeatedCopiesBumpFromMiddleAndReplayAtHead() async throws {
        let tail = makeCard(id: "tail", updatedAt: 8)
        let vm = await open([head, older, tail])
        var bumped = older
        bumped.updatedAt = 11
        await update(vm, event: bumped, page: [bumped, head, tail])
        let first = try #require(vm.arrivals.active[bumped.id])
        let scroll = try #require(vm.scrollTarget)
        #expect(first.kind == .bumped)
        #expect(vm.focusState.selectedCardID == bumped.id)
        bumped.updatedAt += 1
        await update(vm, event: bumped, page: [bumped, head, tail])
        let second = try #require(vm.arrivals.active[bumped.id])
        #expect(second.kind == .bumped)
        #expect(second.nonce > first.nonce)
        #expect(vm.scrollTarget?.cardID == bumped.id)
        #expect(vm.scrollTarget != scroll)
    }

    @Test func captureAndKeyboardNavigationEachRequestAScroll() async throws {
        let vm = await open([older])
        let original = try #require(vm.scrollTarget)
        await update(vm, event: head, page: [head, older])
        #expect(vm.focusState.selectedCardID == head.id)
        let captured = try #require(vm.scrollTarget)
        #expect(captured.cardID == head.id)
        #expect(captured.nonce > original.nonce)

        vm.dispatch(.moveSelection(delta: 1))
        vm.dispatch(.moveSelection(delta: -1))
        let manual = try #require(vm.scrollTarget)
        #expect(manual.cardID == head.id)
        #expect(manual.nonce > captured.nonce)
    }

    @Test func cancelledQueryKeepsBothCapturesForReplacementPage() async throws {
        let vm = await open([head])
        let first = makeCard(id: "shot-1", kind: .image, updatedAt: 11)
        let second = makeCard(id: "shot-2", kind: .image, updatedAt: 12)
        source.holdQueries.withLock { $0 = true }
        vm.engineDidUpdateItem(first, cause: .capture)
        let obsolete = vm.queryTask
        try await waitUntil { source.hasWaitingQuery }
        source.holdQueries.withLock { $0 = false }
        await update(vm, event: second, page: [second, first, head])
        source.releaseNext(with: CardPage(items: [first, head], nextCursor: nil))
        await obsolete?.value
        #expect(vm.arrivals.active.mapValues(\.kind) == [first.id: .inserted, second.id: .inserted])
        let firstArrival = try #require(vm.arrivals.active[first.id])
        let secondArrival = try #require(vm.arrivals.active[second.id])
        #expect(secondArrival.nonce > firstArrival.nonce)
        #expect(vm.focusState.selectedCardID == second.id)
    }

    @Test(arguments: [false, true])
    func captureReplacesAnOlderSelectionIncludingInSearch(searching: Bool) async {
        let vm = await open([head, older])
        if searching {
            enqueue([head, older])
            vm.dispatch(.activateSearch(initialText: "te"))
            await vm.queryTask?.value
        }
        vm.dispatch(.selectCard(id: older.id))
        if searching {
            vm.dispatch(.moveSuggestion(delta: 1))
            #expect(vm.focusState.searchState?.highlightedSuggestionID != nil)
        }
        let new = makeCard(id: "new", preview: "text", updatedAt: 11)
        await update(vm, event: new, page: [new, head, older])
        #expect(vm.focusState.selectedCardID == new.id)
        #expect(vm.focusState.searchState?.query == (searching ? "te" : nil))
        #expect(vm.focusState.searchState?.highlightedSuggestionID == nil)
        #expect(vm.scrollTarget?.cardID == new.id)
        #expect(vm.arrivals.active[new.id]?.kind == .inserted)
    }

    @Test(arguments: [false, true])
    func previewStartedBeforeOrDuringReloadStaysSilent(alreadyPreviewing: Bool) async throws {
        let vm = await open([older])
        await update(vm, event: head, page: [head, older])
        vm.dispatch(.selectCard(id: older.id))
        if alreadyPreviewing { vm.dispatch(.requestPreview(cardID: older.id)) }

        let new = makeCard(id: "new", updatedAt: 11)
        source.holdQueries.withLock { $0 = true }
        vm.engineDidUpdateItem(new, cause: .capture)
        try await waitUntil { source.hasWaitingQuery }
        if !alreadyPreviewing { vm.dispatch(.requestPreview(cardID: older.id)) }
        source.releaseNext(with: CardPage(items: [new, head, older], nextCursor: nil))
        await vm.queryTask?.value

        #expect(vm.cards.map(\.id) == [new.id, head.id, older.id])
        #expect(vm.focusState == .previewing(itemID: older.id, returnState: .browsing(selectedCardID: older.id)))
        #expect(vm.arrivals.active.isEmpty)
        vm.dispatch(.closePreview)
        #expect(vm.focusState.selectedCardID == new.id)
        #expect(vm.scrollTarget?.cardID == new.id)
    }

    @Test func captureBeforeRevealFollowsNewestSilently() async {
        let vm = await open([older])
        vm.prepareRevealAnimation()
        await update(vm, event: head, page: [head, older])
        #expect(vm.focusState.selectedCardID == head.id)
        #expect(vm.arrivals.active.isEmpty)
    }

    @Test func nonmatchingSearchAndOffPageMetadataStayImmediate() async {
        let vm = await open([head])
        enqueue([head])
        vm.dispatch(.activateSearch(initialText: "sample"))
        await vm.queryTask?.value
        let scroll = vm.scrollTarget
        let unrelated = [(makeCard(id: "unmatched", preview: "xyz"), ItemUpdateCause.capture),
                         (makeCard(id: "old-link", kind: .link), .linkMetadata)]
        for (card, cause) in unrelated {
            enqueue([head])
            vm.engineDidUpdateItem(card, cause: cause)
            await vm.queryTask?.value
            #expect(vm.arrivals.revision == 0)
            #expect(vm.arrivals.active.isEmpty)
            #expect(vm.focusState.selectedCardID == head.id)
            #expect(vm.scrollTarget == scroll)
        }
    }

    @Test func remountedCardUsesRemainingTimeOnly() {
        let start = ContinuousClock.now
        let arrival = LiveCardArrival(nonce: 1, kind: .inserted, start: start)
        #expect(arrival.progress(at: start) == 0)
        #expect(arrival.progress(at: start + LiveCardArrival.duration / 2) == 0.5)
        #expect(arrival.progress(at: start + .seconds(2)) == 1)
    }

    @Test(arguments: [false, true])
    func paginationResumesFromNewCursorWhenCaptureInterruptsIt(captureFirst: Bool) async throws {
        let original = (0..<40).map { makeCard(id: "item-\($0)", updatedAt: Int64(40 - $0)) }
        let tail = try #require(original.last)
        source.enqueue(CardPage(items: original, nextCursor: CardCursor.recent(updatedAt: tail.updatedAt, id: tail.id)))
        let vm = PanelViewModel(dataSource: source, appIcons: AppIconCache(dataDirectory: .temporaryDirectory)) { _, _, _ in .pasted }
        vm.openPanel()
        await vm.queryTask?.value
        let shot = makeCard(id: "shot", kind: .image, updatedAt: 41)
        source.holdQueries.withLock { $0 = true }
        if captureFirst {
            vm.engineDidUpdateItem(shot, cause: .capture)
        } else {
            vm.loadMoreIfNeeded(nearCardID: tail.id)
        }
        try await waitUntil { source.hasWaitingQuery }

        let previous = original[38]
        let cursor = CardCursor.recent(updatedAt: previous.updatedAt, id: previous.id)
        let refreshed = CardPage(items: [shot] + original, nextCursor: CardCursor.recent(updatedAt: tail.updatedAt, id: tail.id))
        let last = makeCard(id: "last", updatedAt: 0)
        source.holdQueries.withLock { $0 = false }
        if captureFirst {
            vm.loadMoreIfNeeded(nearCardID: tail.id)
            source.releaseNext(with: refreshed)
        } else {
            source.enqueue(refreshed)
            vm.engineDidUpdateItem(shot, cause: .capture)
            source.releaseNext(with: CardPage(items: [last], nextCursor: nil))
        }
        enqueue([tail, last])
        await vm.queryTask?.value
        try await waitUntil { vm.nextCursor == nil }
        #expect(source.requestedFilters.withLock { $0.last?.cursor } == cursor)
        #expect(vm.cards == [shot] + original + [last])
        #expect(vm.arrivals.revision == 1)
    }

    @Test func previewShortcutsUseTheVisibleOrderAndClearClosesTheBubble() async throws {
        var pasted: [String] = []
        let vm = PanelViewModel(dataSource: source, appIcons: AppIconCache(dataDirectory: .temporaryDirectory)) { id, _, _ in
            pasted.append(id)
            return .pasted
        }
        enqueue([head, older])
        vm.openPanel()
        await vm.queryTask?.value
        vm.dispatch(.requestPreview(cardID: older.id))
        let shot = makeCard(id: "shot", kind: .image, updatedAt: 11)
        await update(vm, event: shot, page: [shot, head, older])
        #expect(vm.deckCards == [head, older])
        vm.dispatch(.quickPaste(slot: 1, plainText: false))
        try await waitUntil { !pasted.isEmpty }
        #expect(pasted == [head.id])
        var closed = false
        vm.onClosePreview = { closed = true }
        enqueue([])
        vm.engineDidChangeHistory()
        await vm.queryTask?.value
        #expect(closed)
        #expect(vm.deckCards.isEmpty)
        #expect(vm.focusState == .browsing(selectedCardID: nil))
    }

    @Test func closingPreviewBeforeQueryCompletesFollowsTheArrivingCard() async throws {
        let vm = await open([older])
        vm.dispatch(.requestPreview(cardID: older.id))
        source.holdQueries.withLock { $0 = true }
        vm.engineDidUpdateItem(head, cause: .capture)
        try await waitUntil { source.hasWaitingQuery }
        vm.dispatch(.closePreview)
        source.releaseNext(with: CardPage(items: [head, older], nextCursor: nil))
        await vm.queryTask?.value
        #expect(vm.deckCards == [head, older])
        #expect(vm.focusState.selectedCardID == head.id)
        #expect(vm.scrollTarget?.cardID == head.id)
        #expect(vm.arrivals.revision == 1)
    }

    @Test(arguments: [false, true])
    func enterNeverFallsBackToADifferentCardWhenSelectionDisappears(searching: Bool) {
        var state: PanelFocusState = searching
            ? .searching(.init(query: "sample", selectedCardID: older.id))
            : .browsing(selectedCardID: older.id)
        let effects = PanelFocusMachine.reduce(state: &state,
                                              input: .confirmPrimary(plainText: false, hasMarkedText: false),
                                              cards: [head], sourceApps: [])
        #expect(effects.isEmpty)
    }

    @Test func nativeStripReturnsToTheHeadEvenWhenTheSelectedIDDoesNotChange() async throws {
        var page = (0..<12).map { makeCard(id: "row-\($0)", updatedAt: Int64(20 - $0)) }
        let vm = await open(page)
        let strip = try MountedStrip(vm)
        defer { strip.window.orderOut(nil) }
        strip.scroll(to: 590)
        try #require(abs(strip.offset - 590) < 1)

        page[0].updatedAt += 1
        await update(vm, event: page[0], page: page)
        try await strip.settle()
        #expect(vm.focusState.selectedCardID == "row-0")
        #expect(abs(strip.offset) < 1)

        strip.scroll(to: 590)
        var bumped = page.remove(at: 7)
        bumped.updatedAt = 22
        page.insert(bumped, at: 0)
        await update(vm, event: bumped, page: page)
        try await strip.settle()
        #expect(vm.focusState.selectedCardID == bumped.id)
        #expect(abs(strip.offset) < 1)

        strip.scroll(to: 10)
        let shot = makeCard(id: "shot", kind: .image, updatedAt: 24)
        await update(vm, event: shot, page: [shot] + page)
        try await strip.settle()
        #expect(vm.focusState.selectedCardID == shot.id)
        #expect(abs(strip.offset) < 1)
        vm.dispatch(.moveSelection(delta: 7))
        try await strip.settle()
        #expect(strip.offset > 800)
        vm.dispatch(.moveSelection(delta: -7))
        try await strip.settle()
        #expect(abs(strip.offset) < 1)
    }

    @Test func secondCaptureDuringReturnWinsBeforeTheScrollFinishes() async throws {
        let page = (0..<16).map { makeCard(id: "row-\($0)", updatedAt: Int64(20 - $0)) }
        let vm = await open(page)
        let strip = try MountedStrip(vm)
        defer { strip.window.orderOut(nil) }
        strip.scroll(to: 1_900)
        let first = makeCard(id: "first", kind: .image, updatedAt: 21)
        let latest = makeCard(id: "latest", kind: .image, updatedAt: 22)
        await update(vm, event: first, page: [first] + page)
        pumpMainRunLoop(seconds: 0.06, window: strip.window)
        await update(vm, event: latest, page: [latest, first] + page)
        #expect(vm.focusState.selectedCardID == latest.id)
        #expect(vm.scrollTarget?.cardID == latest.id)
        try await strip.settle()
        #expect(abs(strip.offset) < 1)
        #expect(abs(try strip.screenX(of: latest.id) - DeckCardStrip.inset) < 1)
    }

    @Test func aLinkTitleEnteringSearchDoesNotPullTheStripToTheFront() async throws {
        let page = (0..<12).map { makeCard(id: "row-\($0)", updatedAt: Int64(20 - $0)) }
        let vm = await open(page)
        enqueue(page)
        vm.dispatch(.activateSearch(initialText: "sample"))
        await vm.queryTask?.value
        let strip = try MountedStrip(vm)
        defer { strip.window.orderOut(nil) }
        strip.scroll(to: 590)
        let anchor = page[3].id
        vm.dispatch(.selectCard(id: anchor))
        let before = try strip.screenX(of: anchor)
        let scroll = vm.scrollTarget
        var link = makeCard(id: "link", kind: .link, preview: "https://example.org", updatedAt: 21)
        link.metadata = .link(domain: "example.org", path: "/", title: "Sample", faviconBlobHash: nil)
        enqueue([link] + page)
        vm.engineDidUpdateItem(link, cause: .linkMetadata)
        await vm.queryTask?.value
        try await strip.settle()
        #expect(vm.focusState.selectedCardID == anchor)
        #expect(vm.scrollTarget == scroll)
        #expect(abs(try strip.screenX(of: anchor) - before) < 1)
    }

    @Test func nativePreviewKeepsItsAnchorUntilDismissed() async throws {
        let vm = await open([head, older])
        let strip = try MountedStrip(vm)
        defer { strip.window.orderOut(nil) }
        vm.dispatch(.requestPreview(cardID: older.id))
        let before = try strip.screenX(of: older.id)
        let shot = makeCard(id: "shot", updatedAt: 11)
        await update(vm, event: shot, page: [shot, head, older])
        try await strip.settle()
        #expect(abs(try strip.screenX(of: older.id) - before) < 1)
        vm.dispatch(.closePreview)
        try await strip.settle()
        #expect(vm.focusState.selectedCardID == shot.id)
        #expect(try strip.screenX(of: shot.id) < strip.screenX(of: head.id))
        #expect(vm.arrivals.active.isEmpty)
    }

    @Test func displacedSelectionRemainsReachableOnTheNextPage() async throws {
        let store = try TestStore()
        defer { try? store.remove() }
        for number in 1...42 {
            _ = try store.engine.ingest(snapshot: .init(sourceAppId: "app", sourceAppName: "App", text: "old \(number)"))
        }
        let backend = PasteEngineBackend(engine: store.engine, dataDirectory: store.dir)
        let vm = PanelViewModel(dataSource: backend, appIcons: AppIconCache(dataDirectory: store.dir)) { _, _, _ in .pasted }
        vm.openPanel()
        await vm.queryTask?.value
        let selected = try #require(vm.cards.last?.id)
        vm.dispatch(.selectCard(id: selected))
        let captured = try store.engine.ingest(snapshot: .init(sourceAppId: "app", sourceAppName: "App", text: "capture"))
        guard case let .inserted(card) = captured else { Issue.record("Expected capture"); return }
        vm.engineDidUpdateItem(card, cause: .capture)
        await vm.queryTask?.value
        #expect(vm.focusState.selectedCardID == card.id)
        try #require(vm.cards.count == 40)
        vm.loadMoreIfNeeded(nearCardID: vm.cards[39].id)
        try await waitUntil { vm.cards.count == 43 }
        #expect(vm.cards[40].id == selected)
        #expect(vm.focusState.selectedCardID == card.id)
    }

    @Test func metadataDeletionAndClearDoNotReplayArrivals() async throws {
        let vm = await open([head])
        var link = makeCard(id: "link", kind: .link, updatedAt: 11)
        await update(vm, event: link, page: [link, head])
        let revision = vm.arrivals.revision
        let arrival = vm.arrivals.active[link.id]
        link.metadata = .link(domain: "example.com", path: "/", title: "New title", faviconBlobHash: nil)
        vm.engineDidUpdateItem(link, cause: .linkMetadata)
        #expect(vm.cards.first?.metadata == link.metadata)
        #expect(vm.arrivals.active[link.id] == arrival)
        #expect(vm.arrivals.revision == revision)
        vm.dispatch(.deleteCard(cardID: link.id))
        #expect(vm.arrivals.active.isEmpty)
        // This capture races the queued removal. Its refresh must wait for the write.
        enqueue([head, older])
        vm.engineDidUpdateItem(older, cause: .capture)
        try await waitUntil { vm.cards == [head, older] }
        #expect(vm.arrivals.active[older.id]?.kind == .inserted)
        enqueue([])
        vm.engineDidChangeHistory()
        await vm.queryTask?.value
        #expect(vm.emptyState == .noHistory)
        #expect(vm.arrivals.active.isEmpty)
    }

    @Test func arrivalsExpireAndSessionOrFilterChangesClearImmediately() async throws {
        let short = await open([head])
        await update(short, event: older, page: [head, older])
        let batch = short.arrivals.revision
        #expect(batch > 0)
        try await waitUntil { short.arrivals.active.isEmpty }
        #expect(short.arrivals.revision == batch)

        let vm = await open([older])
        await update(vm, event: head, page: [head, older])
        #expect(vm.arrivals.active[head.id]?.kind == .inserted)
        vm.closePanel()
        #expect(vm.arrivals.active.isEmpty)
        vm.engineDidUpdateItem(head, cause: .capture)
        enqueue([older])
        vm.openPanel()
        await vm.queryTask?.value
        #expect(vm.arrivals.active.isEmpty)
        await update(vm, event: head, page: [head, older])
        enqueue([older])
        vm.openPanel()
        #expect(vm.arrivals.active.isEmpty)
        await vm.queryTask?.value
        await update(vm, event: head, page: [head, older])
        enqueue([head])
        vm.dispatch(.activateSearch(initialText: "head"))
        #expect(vm.arrivals.active.isEmpty)
        await vm.queryTask?.value
        #expect(vm.arrivals.active.isEmpty)
    }

    @Test(arguments: [false, true])
    func movingOutOfSourceFilterNeverPastesTheNextHit(preview: Bool) async throws {
        let store = try TestStore()
        defer { try? store.remove() }
        func copy(_ text: String, from app: String) throws -> IngestResult {
            try store.engine.ingest(snapshot: .init(sourceAppId: app, sourceAppName: app, text: text))
        }
        _ = try copy("other result", from: "A")
        guard case let .inserted(selected) = try copy("selected", from: "A") else {
            Issue.record("Expected a new card")
            return
        }
        let backend = PasteEngineBackend(engine: store.engine, dataDirectory: store.dir)
        let vm = PanelViewModel(dataSource: backend, appIcons: AppIconCache(dataDirectory: store.dir)) { _, _, _ in
            Issue.record("Enter must not paste another search result")
            return .pasted
        }
        vm.openPanel()
        await vm.queryTask?.value
        vm.dispatch(.addToken(.sourceApp(id: "A", name: "A")))
        await vm.queryTask?.value
        #expect(vm.focusState.selectedCardID == selected.id)
        let original = vm.deckCards
        let scroll = vm.scrollTarget
        if preview { vm.dispatch(.requestPreview(cardID: selected.id)) }
        guard case let .bumped(moved) = try copy("selected", from: "B") else {
            Issue.record("Expected a repeat")
            return
        }
        vm.engineDidUpdateItem(moved, cause: .capture)
        await vm.queryTask?.value
        #expect(vm.cards.map(\.previewText) == ["other result"])
        if preview {
            #expect(vm.focusState.selectedCardID == selected.id)
            #expect(vm.deckCards == original)
            vm.dispatch(.closePreview)
        }
        #expect(vm.focusState.searchState?.selectedCardID == nil)
        #expect(vm.scrollTarget == scroll)
        #expect(vm.arrivals.revision == 0)
        vm.reloadCards()
        await vm.queryTask?.value
        #expect(vm.focusState.selectedCardID == nil)
        vm.dispatch(.confirmPrimary(plainText: false, hasMarkedText: false))
        guard case let .inserted(fresh) = try copy("new result", from: "A") else {
            Issue.record("Expected a new matching record")
            return
        }
        vm.engineDidUpdateItem(fresh, cause: .capture)
        await vm.queryTask?.value
        #expect(vm.focusState.searchState?.selectedCardID == fresh.id)
        #expect(vm.scrollTarget?.cardID == fresh.id)
        #expect(vm.currentQueryFilter.sourceAppIds == ["A"])
    }

    @Test func filteredPreviewStaysUntilItsRecordReallyDisappears() async throws {
        let store = try TestStore()
        defer { try? store.remove() }
        let entry = RawClipboardSnapshot(sourceAppId: "A", sourceAppName: "A", text: "preview")
        guard case let .inserted(selected) = try store.engine.ingest(snapshot: entry) else {
            Issue.record("Expected a new record")
            return
        }
        let backend = PasteEngineBackend(engine: store.engine, dataDirectory: store.dir)
        let vm = PanelViewModel(dataSource: backend, appIcons: AppIconCache(dataDirectory: store.dir)) { _, _, _ in .pasted }
        vm.openPanel()
        await vm.queryTask?.value
        vm.dispatch(.addToken(.sourceApp(id: "A", name: "A")))
        await vm.queryTask?.value
        vm.dispatch(.requestPreview(cardID: selected.id))
        var closed = false
        vm.onClosePreview = { closed = true }
        var moved = entry
        moved.sourceAppId = "B"
        guard case let .bumped(card) = try store.engine.ingest(snapshot: moved) else {
            Issue.record("Expected a repeated copy")
            return
        }
        vm.engineDidUpdateItem(card, cause: .capture)
        await vm.queryTask?.value
        #expect(vm.cards.isEmpty)
        #expect(vm.emptyState == .none)
        vm.engineDidChangeHistory()
        await vm.queryTask?.value
        #expect(!closed)
        #expect(vm.deckCards.map(\.id) == [selected.id])
        try store.engine.deleteItem(id: selected.id)
        vm.engineDidChangeHistory()
        await vm.queryTask?.value
        #expect(closed)
        #expect(vm.deckCards.isEmpty)
        #expect(vm.emptyState == .noSearchResults)
    }

    @Test(arguments: [0, 600, 33 * 1024])
    func interleavedTitleOnlyAnimatesWhenOriginalLinkMatched(prefixLength: Int) async throws {
        let store = try TestStore()
        defer { try? store.remove() }
        _ = try store.engine.updateSettings(patch: .init(linkPreviews: false))
        let backend = GateableBackendDataSource(underlying: .init(engine: store.engine, dataDirectory: store.dir))
        let vm = PanelViewModel(dataSource: backend, appIcons: AppIconCache(dataDirectory: store.dir)) { _, _, _ in .pasted }
        vm.openPanel()
        await vm.queryTask?.value
        vm.dispatch(.activateSearch(initialText: "Orchard"))
        await vm.queryTask?.value
        let path = prefixLength == 0 ? "garden" : String(repeating: "a", count: prefixLength) + "/orchard"
        let raw = RawClipboardSnapshot(sourceAppId: "web", sourceAppName: "Web", text: "https://example.org/\(path)")
        guard case let .inserted(link) = try store.engine.ingest(snapshot: raw) else {
            Issue.record("Expected link")
            return
        }
        let originallyMatched = try !store.engine.queryCards(filter: vm.currentQueryFilter).items.isEmpty
        backend.holdNextFirstPage()
        vm.engineDidUpdateItem(link, cause: .capture)
        let stale = vm.queryTask
        try await waitUntil { backend.isHoldingFirstPage }
        try store.engine.updateLinkMetadata(id: link.id, title: "The Orchard", faviconBlobHash: nil)
        let enriched = try #require(try store.engine.queryCards(filter: .init()).items.first)
        vm.engineDidUpdateItem(enriched, cause: .linkMetadata)
        backend.releaseHeldFirstPage()
        await stale?.value
        await vm.queryTask?.value
        #expect(vm.cards == [enriched])
        #expect(vm.arrivals.revision == (originallyMatched ? 1 : 0))
    }

    @Test func cancellingUnstartedQueriesAvoidsStaleReads() async {
        let vm = await open([older])
        let shot = makeCard(id: "shot", updatedAt: 11)
        enqueue([shot, head, older])
        vm.engineDidUpdateItem(head, cause: .capture)
        vm.engineDidUpdateItem(shot, cause: .capture)
        await vm.queryTask?.value
        #expect(source.requestedFilters.withLock { $0.count } == 2)
        #expect(vm.cards == [shot, head, older])
        #expect(vm.arrivals.revision == 2)
    }

    @Test func failedRefreshKeepsLookaheadButDoesNotReplay() async throws {
        let original = (0..<40).map { makeCard(id: "item-\($0)", updatedAt: Int64(40 - $0)) }
        let first = makeCard(id: "shot-1", updatedAt: 41)
        let second = makeCard(id: "shot-2", updatedAt: 42)
        let vm = await open(original)
        let selected = try #require(original.last?.id)
        vm.dispatch(.selectCard(id: selected))
        source.failNextQuery.withLock { $0 = true }
        vm.engineDidUpdateItem(first, cause: .capture)
        await vm.queryTask?.value
        #expect(vm.lastQueryError != nil)
        await update(vm, event: second, page: [second, first] + original)
        #expect(source.requestedFilters.withLock { $0.last?.limit } == 42)
        #expect(vm.focusState.selectedCardID == second.id)
        #expect(vm.arrivals.revision == 1)
    }

    @Test func multipleBumpsWhilePreviewingFollowTheLatestOnlyOnDismissal() async throws {
        let items = (0..<6).map { makeCard(id: "row-\($0)", updatedAt: Int64(6 - $0)) }
        let vm = await open(items)
        let strip = try MountedStrip(vm)
        defer { strip.window.orderOut(nil) }
        strip.scroll(to: 100)
        let anchor = items[3].id
        let before = try strip.screenX(of: anchor)
        vm.dispatch(.requestPreview(cardID: anchor))
        var page = items
        for time in 7...8 {
            var moved = page.remove(at: 2)
            moved.updatedAt = Int64(time)
            page.insert(moved, at: 0)
            await update(vm, event: moved, page: page)
        }
        #expect(page.map(\.id).prefix(3) == ["row-1", "row-2", "row-0"])
        #expect(abs(strip.offset - 100) < 1)
        #expect(abs(try strip.screenX(of: anchor) - before) < 1)
        vm.dispatch(.closePreview)
        try await strip.settle()
        #expect(vm.focusState.selectedCardID == page[0].id)
        #expect(abs(strip.offset) < 1)
    }
}

@MainActor
@Test func removingVisibleCardsClosesTheGapOncePerAction() async throws {
    let source = ControlledDataSource()
    var cards = ["a", "b", "c"].map { makeTestCard(id: $0) }
    source.queryHandler = { _ in CardPage(items: cards, nextCursor: nil) }
    source.onRemoval = { id, _, _ in cards.removeAll { $0.id == id } }
    source.onBatch = { ids, _ in cards.removeAll { ids.contains($0.id) }; return true }
    let model = PanelViewModel(dataSource: source, appIcons: AppIconCache(dataDirectory: .temporaryDirectory)) { _, _, _ in .pasted }
    model.openPanel()
    defer { model.closePanel() }
    await model.queryTask?.value
    model.completeRevealImmediately()
    let strip = try MountedStrip(model)
    defer { strip.window.orderOut(nil) }
    let slot = try strip.screenX(of: "b")
    #expect(try strip.screenX(of: "c") > slot)
    model.selectCard("b")
    model.dispatch(.deleteCard(cardID: nil))
    #expect(model.cardRemovalRevision == 1)
    #expect(model.selectedCardIDs == ["c"])
    try await strip.settle()
    #expect(try strip.screenX(of: "c") == slot)
    #expect(model.dragCoordinator.cardFrames["b"] == nil)
    #expect(model.cardRemovalRevision == 1)
    model.selectAllCards()
    model.dispatch(.deleteCard(cardID: nil))
    #expect(model.cardRemovalRevision == 2)
    try await strip.settle()
    #expect(model.emptyState == .noHistory)
    #expect(model.cardRemovalRevision == 2)
}

@MainActor
struct MountedStrip {
    let window: NSWindow
    let scrollView: NSScrollView

    init(_ model: PanelViewModel) throws {
        _ = NSApplication.shared
        let host = NSHostingView(rootView: GlassDeckView(viewModel: model))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: PanelLayoutGeometry.panelHeight),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = host
        window.orderBack(nil)
        pumpMainRunLoop(seconds: 0.04, window: window)
        self.window = window
        self.scrollView = try #require(Self.find(in: host, type: NSScrollView.self) { $0.bounds.height > 150 })
    }

    var offset: CGFloat { scrollView.contentView.bounds.minX }

    func settle() async throws {
        try await Task.sleep(for: .milliseconds(400))
        pumpMainRunLoop(seconds: 0.03, window: window)
    }

    func scroll(to x: CGFloat) {
        let clip = scrollView.contentView
        clip.scroll(to: NSPoint(x: x, y: clip.bounds.minY))
        scrollView.reflectScrolledClipView(clip)
        pumpMainRunLoop(seconds: 0.04, window: window)
    }

    func screenX(of id: String) throws -> CGFloat {
        let view = try #require(Self.find(in: scrollView, type: CardDragSource.SourceView.self) { $0.card?.card.id == id })
        return view.convert(view.bounds, to: nil).minX
    }

    private static func find<V: NSView>(in view: NSView, type: V.Type, matching test: (V) -> Bool) -> V? {
        if let match = view as? V, test(match) { return match }
        for child in view.subviews {
            if let match = find(in: child, type: type, matching: test) { return match }
        }
        return nil
    }
}
