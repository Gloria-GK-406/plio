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

    @Test func membershipHoverDoesNotRetargetPasteAndKeyboardTakesOver() async throws {
        var cards = [makeTestCard(id: "one"), makeTestCard(id: "two")]
        cards[0].pinboardIds = [first.id]
        cards[1].pinboardIds = [second.id]
        source.queryHandler = { _ in CardPage(items: cards, nextCursor: nil) }
        var pasted: [String] = []
        let model = panel { pasted.append($0) }
        model.openPanel()
        defer { model.closePanel() }
        try await waitUntil { model.isCurrentPageReady && model.pinboards.count == 2 }
        #expect(model.highlightedBoardIDs == [first.id])
        model.trackMembership(.card("two"), inside: true)
        #expect(model.highlightedBoardIDs == [second.id])
        #expect(model.focusState.selectedCardID == "one")
        model.trackMembership(.board(first.id), inside: true)
        model.trackMembership(.card("two"), inside: false)
        #expect(model.membershipFocus == .board(first.id))
        #expect(model.highlightedBoardIDs.isEmpty)
        model.trackMembership(.board(first.id), inside: false)
        #expect(model.highlightedBoardIDs == [first.id])
        model.trackMembership(.card("one"), inside: true)
        model.dispatch(.moveSelection(delta: 1))
        #expect(model.membershipFocus == .card("two"))
        model.trackMembership(.card("one"), inside: true)
        model.dispatch(.confirmPrimary(plainText: false, hasMarkedText: false))
        try await waitUntil { !pasted.isEmpty }
        #expect(pasted == ["two"])
    }

    @Test func membershipsFollowTabOrderAndHideOnlyTheScopedBoard() async throws {
        let third = Pinboard(id: "c", name: "同色", color: first.color, position: 2, itemCount: 1)
        var card = makeTestCard(id: "multi")
        card.pinboardIds = [third.id, second.id, "missing", first.id]
        source.queryHandler = { _ in CardPage(items: [card], nextCursor: nil) }
        let model = panel()
        source.boards.append(third)
        model.openPanel()
        try await waitUntil { model.isCurrentPageReady && model.pinboards.count == 3 }
        #expect(model.memberships(for: card).map(\.id) == ["a", "b", "c"])
        model.dispatch(.selectDeck(.pinboard(id: first.id)))
        try await waitUntil { model.canReorderActivePinboard }
        #expect(model.memberships(for: card).map(\.id) == ["b", "c"])
        model.dispatch(.activateSearch(initialText: "sample"))
        await model.queryTask?.value
        #expect(model.highlightedBoardIDs == ["a", "b", "c"])
        model.dispatch(.toggleFilter(.pinboard(id: third.id, name: third.name)))
        await model.queryTask?.value
        #expect(model.highlightedBoardIDs == ["a", "b"])
        model.trackMembership(.board(first.id), inside: true)
        model.closePanel()
        #expect(model.membershipFocus == nil)
        #expect(model.membershipHover == nil)
    }

    @Test func menuPinShowsMembershipAndFailureRollsBackPulseAndDot() async throws {
        let card = makeTestCard(id: "menu")
        source.queryHandler = { _ in CardPage(items: [card], nextCursor: nil) }
        source.onPin = { _, _ in throw SimulatedFailure.write }
        let model = panel()
        model.openPanel()
        defer { model.closePanel() }
        try await waitUntil { model.isCurrentPageReady && model.pinboards.count == 2 }
        model.setPinned(true, boardID: second.id, cardID: card.id)
        #expect(model.highlightedBoardIDs == [second.id])
        #expect(model.dragCoordinator.recentlyDroppedPinboardID == second.id)
        try await waitUntil { model.lastHUDNotice != nil }
        #expect(model.highlightedBoardIDs.isEmpty)
        #expect(model.dragCoordinator.recentlyDroppedPinboardID == nil)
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

    @Test func membershipHaloKeepsTheOriginalDotLayout() {
        let dot = NSHostingView(rootView: PinboardDot(color: .red))
        let normal = dot.fittingSize
        #expect(normal == CGSize(width: 12, height: 12))
        dot.rootView = PinboardDot(color: .red, highlighted: true)
        #expect(dot.fittingSize == normal)
    }

    @Test(arguments: [false, true])
    func panelCentersSearchAndTabsIndependentlyOfTrailingActions(paused: Bool) async throws {
        _ = NSApplication.shared
        let model = panel()
        source.paused = paused
        model.openPanel()
        try await waitUntil { model.isCurrentPageReady && model.pinboards.count == 2 && model.isPaused == paused }

        let bridge = SearchFieldBridge()
        let rect = CGRect(x: 0, y: 0, width: 1000, height: PanelLayoutGeometry.panelHeight)
        let window = NSPanel(contentRect: rect, styleMask: [.nonactivatingPanel, .borderless],
                             backing: .buffered, defer: false)
        let view = NSHostingView(rootView: GlassDeckView(viewModel: model, fieldBridge: bridge)
            .transaction {
                $0.disablesAnimations = true
                $0.animation = nil
            })
        window.contentView = view
        window.setFrame(rect, display: true)
        defer {
            model.closePanel()
            window.contentView = nil
        }
        try await waitUntil {
            view.layoutSubtreeIfNeeded()
            return model.dragCoordinator.pinboardViewport.map { $0.width < 500 } == true
        }
        let tabs = try #require(model.dragCoordinator.pinboardViewport)
        // Both outer controls occupy 28 points plus an 18-point gap.
        #expect(abs(tabs.midX - view.bounds.midX) < 1)

        model.dispatch(.activateSearch(initialText: nil))
        try await waitUntil {
            view.layoutSubtreeIfNeeded()
            return bridge.field.frame.width > 300 && model.dragCoordinator.pinboardViewport == nil
        }
        // Resizing a wide window translates the expanded field by half the width change.
        let x = bridge.field.convert(bridge.field.bounds, to: view).midX
        window.setContentSize(CGSize(width: 1200, height: rect.height))
        view.layoutSubtreeIfNeeded()
        let moved = bridge.field.convert(bridge.field.bounds, to: view).midX
        #expect(abs(moved - x - 100) < 1)

        model.dispatch(.addToken(.kind(.text)))
        model.dispatch(.addToken(.sourceApp(id: "target", name: "PasteTarget")))
        window.setContentSize(CGSize(width: 620, height: rect.height))
        try await waitUntil {
            view.layoutSubtreeIfNeeded()
            return view.bounds.width == 620 && bridge.field.frame.width < 300
        }
        #expect(model.isPaused == paused)
        let field = bridge.field.convert(bridge.field.bounds, to: view)
        #expect(bridge.field.placeholderString == nil)
        #expect(field.width >= 120)
        #expect(view.bounds.contains(field))
        let fittingWidth = view.fittingSize.width
        #expect(fittingWidth <= 620)
    }

    @Test(arguments: [false, true])
    func filterWindowInheritsDeckSharingPolicy(sharingEnabled: Bool) {
        _ = NSApplication.shared
        let deck = NSPanel(contentRect: CGRect(x: 0, y: 0, width: 900, height: 280),
                           styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        deck.setFrameOrigin(CGPoint(x: -5000, y: -5000))
        deck.sharingType = sharingEnabled ? .readOnly : .none
        let anchor = FilterPanelAnchor.Anchor(frame: CGRect(x: 440, y: 220, width: 20, height: 24))
        deck.contentView?.addSubview(anchor)
        anchor.show(model: panel()) {}
        defer { anchor.dismiss() }
        #expect(anchor.panel?.sharingType == deck.sharingType)
        #expect(anchor.panel?.styleMask.contains(.nonactivatingPanel) == true)
        #expect(anchor.panel?.parent === deck)
        #expect((anchor.panel?.frame.minY ?? 0) > deck.frame.minY + 244)
        anchor.removeFromSuperview()
        #expect(anchor.panel == nil)
    }

    @Test(arguments: [0, 8, 9, 100])
    func filterPickerFitsAvailableSpaceWithAndWithoutOverflow(count: Int) async throws {
        _ = NSApplication.shared
        let model = panel()
        source.apps = (0..<count).map { .init(id: "app.\($0)", name: "Example \($0)", count: 1) }
        model.openPanel()
        defer { model.closePanel() }
        try await waitUntil { model.sourceApps.count == count && model.pinboards.count == 2 }
        model.dispatch(.activateSearch(initialText: "doc"))
        model.dispatch(.toggleFilter(.pinboard(id: second.id, name: second.name)))
        let view = NSHostingView(rootView: SearchFilterPicker(model: model))
        let size = view.fittingSize
        #expect(size.width == 440)
        #expect(size.height >= (count == 0 ? 160 : 300))
        #expect(size.height <= 404)
        view.setFrameSize(size)
        view.layoutSubtreeIfNeeded()
        #expect(model.focusState.searchState?.boardToken?.board(in: model)?.color == second.color)
    }

    @Test func removingFilteredBoardPreservesOtherFiltersAndText() async throws {
        let model = panel()
        model.openPanel()
        defer { model.closePanel() }
        try await waitUntil { model.pinboards.count == 2 }
        model.dispatch(.activateSearch(initialText: "doc"))
        model.dispatch(.toggleFilter(.kind(.link)))
        model.dispatch(.toggleFilter(.pinboard(id: first.id, name: first.name)))
        source.boards = [second]
        model.engineDidChangeHistory()
        try await waitUntil { model.pinboards == [second] }
        #expect(model.currentQueryFilter == QueryFilter(scope: .all, query: "doc", kinds: [.link], limit: 40))
    }

    @Test(arguments: [nil, "a", "b"] as [String?])
    func losingOriginBoardDuringGlobalSearchPreservesUnrelatedFilters(boardID: String?) async throws {
        let model = panel()
        model.openPanel()
        defer { model.closePanel() }
        try await waitUntil { model.pinboards.count == 2 }
        model.dispatch(.selectDeck(.pinboard(id: first.id)))
        model.dispatch(.activateSearch(initialText: "doc"))
        model.dispatch(.toggleFilter(.kind(.link)))
        if let boardID { model.dispatch(.toggleFilter(.pinboard(id: boardID, name: "group"))) }
        await model.queryTask?.value
        var release: CheckedContinuation<[Pinboard], Never>?
        source.listPinboardsHandler = { await withCheckedContinuation { release = $0 } }
        model.engineDidChangeHistory()
        await model.queryTask?.value
        try await waitUntil { release != nil }
        release?.resume(returning: [second])
        try await waitUntil { model.pinboards == [second] && model.isCurrentPageReady }
        await model.queryTask?.value
        #expect(model.deckTransitionDirection == 1)
        #expect(model.displayedPage?.deck == .pinboard(id: second.id))
        let expected: QueryScope = boardID == second.id ? .pinboard(id: second.id) : .all
        #expect(model.currentQueryFilter == QueryFilter(scope: expected, query: "doc", kinds: [.link], limit: 40))
        #expect(model.displayedPage?.scope == expected)
        model.dispatch(.escape(hasMarkedText: false))
        #expect(model.activeDeck == .pinboard(id: second.id))
        #expect(model.focusState.isVisible)
    }

    @Test func removingLastBoardReturnsToPreviousNeighbor() async throws {
        let model = panel()
        let third = Pinboard(id: "c", name: "Third", color: .blue, position: 2, itemCount: 0)
        source.boards = [first, second, third]
        model.openPanel()
        defer { model.closePanel() }
        try await waitUntil { model.pinboards.count == 3 }
        model.dispatch(.selectDeck(.pinboard(id: third.id)))
        await model.queryTask?.value
        source.boards = [first, second]
        model.engineDidChangeHistory()
        try await waitUntil { model.pinboards.count == 2 && model.isCurrentPageReady }
        #expect(model.activeDeck == .pinboard(id: second.id))
        #expect(model.deckTransitionDirection == -1)
    }

    enum DropTabPosition: CaseIterable, Sendable {
        case only, wide, last, middle
        var scrolls: Bool { self == .last || self == .middle }
    }

    @Test(.serialized, arguments: DropTabPosition.allCases)
    func rightmostPinboardDropLayout(position: DropTabPosition) async throws {
        try await checkDropTab(position, verifyPixels: !position.scrolls)
    }

    // Capturing a scrolled SwiftUI surface needs a composited desktop. The
    // layout checks and both short and full-width outline samples run in CI.
    @Test(.serialized, arguments: [DropTabPosition.last, .middle])
    func scrolledPinboardKeepsItsDropOutline(position: DropTabPosition) async throws {
        try await checkDropTab(position, verifyPixels: true)
    }

    private func checkDropTab(_ position: DropTabPosition, verifyPixels: Bool) async throws {
        _ = NSApplication.shared
        let model = panel()
        let target = Pinboard(id: "target", name: position == .only ? "测试" : "较长的分组名称用于横向滚动",
                              color: .red, position: 2, itemCount: 0)
        if !position.scrolls { source.boards = [] }
        source.boards.append(target)
        if position == .middle {
            source.boards.append(Pinboard(id: "next", name: "下一个", color: .blue, position: 3, itemCount: 0))
        }
        model.openPanel()
        defer { model.closePanel() }
        try await waitUntil { model.isCurrentPageReady && model.pinboards.count == source.boards.count }
        if position != .only {
            model.dispatch(.selectDeck(.pinboard(id: target.id)))
            await model.queryTask?.value
        }
        let drag = model.dragCoordinator
        drag.triggerDropPulse(pinboardID: target.id)
        let rect = CGRect(x: 0, y: 0, width: position == .wide ? 480 : 360, height: 48)
        let window = NSPanel(contentRect: rect, styleMask: [.nonactivatingPanel, .borderless],
                             backing: .buffered, defer: false)
        let view = NSHostingView(rootView: PinboardTabBarView(model: model)
            .frame(height: 32)
            .frame(width: rect.width, height: rect.height)
            .background(Color.white)
            .environment(\.colorScheme, .light)
            .coordinateSpace(name: "deck")
            .transaction {
                $0.disablesAnimations = true
                $0.animation = nil
            })
        window.contentView = view
        window.orderBack(nil)
        defer { window.orderOut(nil); window.contentView = nil }
        try await waitUntil {
            view.layoutSubtreeIfNeeded()
            guard let viewport = drag.pinboardViewport, let frame = drag.pinboardFrames[target.id] else { return false }
            return abs(viewport.maxX - frame.maxX) < 1
        }
        let viewport = try #require(drag.pinboardViewport)
        let frame = try #require(drag.pinboardFrames[target.id])
        #expect(viewport.insetBy(dx: -1, dy: -1).contains(frame))
        #expect(drag.recentlyDroppedPinboardID == target.id)
        if position.scrolls {
            let leading = try #require(drag.pinboardFrames[first.id])
            #expect(leading.minX < viewport.minX)
        }
        guard verifyPixels else { return }

        // Draw the model layers at the final scroll offset. The window's cached
        // bitmap can still contain the unscrolled strip on a virtual display.
        let layer = try #require(view.layer)
        let scale: CGFloat = 2
        let pixels = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(view.bounds.width * scale),
            pixelsHigh: Int(view.bounds.height * scale), bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ))
        let context = try #require(NSGraphicsContext(bitmapImageRep: pixels)).cgContext
        context.scaleBy(x: scale, y: scale)
        func peakRed(from start: CGFloat, to end: CGFloat) -> CGFloat {
            let range = Int(start * scale)..<Int(end * scale)
            return range.compactMap { x in
                pixels.colorAt(x: x, y: pixels.pixelsHigh / 2)?.usingColorSpace(.sRGB)
            }.map { $0.redComponent - $0.greenComponent }.max() ?? 0
        }
        // Wait for the reference edge to be painted, then compare both edges
        // from that same frame. A clipped right edge must still fail the test.
        var left: CGFloat = 0
        var right: CGFloat = 0
        try await waitUntil {
            view.layoutSubtreeIfNeeded()
            window.displayIfNeeded()
            CATransaction.flush()
            context.clear(view.bounds)
            layer.render(in: context)
            left = peakRed(from: frame.minX - 12, to: frame.minX + 2)
            right = peakRed(from: frame.maxX - 2, to: frame.maxX + 12)
            return left > 0.1
        }
        #expect(right >= left * 0.8, "outline red contrast left=\(left) right=\(right)")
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

    @Test func copyingBoardMemberKeepsManualPositionSelectionAndBoardCursor() async throws {
        let model = panel()
        let head = makeTestCard(id: "manual-first")
        let member = makeTestCard(id: "copied")
        let updated = makeTestCard(id: "copied", updatedAt: 200)
        let cursor = CardCursor.pinboard(position: 1, addedAt: 20, id: member.id)
        source.queryHandler = { _ in CardPage(items: [head, member], nextCursor: cursor) }
        model.openPanel()
        defer { model.closePanel() }
        try await waitUntil { model.isCurrentPageReady && model.pinboards.count == 2 }
        model.dispatch(.selectDeck(.pinboard(id: first.id)))
        await model.queryTask?.value
        source.queryHandler = { _ in CardPage(items: [head, updated], nextCursor: cursor) }
        model.engineDidUpdateItem(updated, cause: .capture)
        await model.queryTask?.value
        #expect(model.cards == [head, updated])
        #expect(model.focusState.selectedCardID == head.id)
        #expect(model.nextCursor == cursor)
        #expect(model.arrivals.active.isEmpty)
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
        #expect(model.currentQueryFilter.scope == .all)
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

    @Test func failedRefreshCannotBeMaskedByLoadingTheOldTail() async throws {
        let model = panel()
        let card = makeTestCard(id: "first")
        let cursor = CardCursor.recent(updatedAt: 100, id: card.id)
        source.queryHandler = { _ in CardPage(items: [card], nextCursor: cursor) }
        model.openPanel()
        defer { model.closePanel() }
        await model.queryTask?.value
        var paged = false
        source.queryHandler = { filter in
            guard filter.cursor != nil else { throw SimulatedFailure.read }
            paged = true
            return CardPage(items: [], nextCursor: nil)
        }
        model.reloadCards()
        model.loadMoreIfNeeded(nearCardID: card.id)
        await model.queryTask?.value
        await model.loadMoreTask?.value
        #expect(!paged)
        #expect(model.lastQueryError != nil)
        #expect(model.nextCursor == cursor)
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
