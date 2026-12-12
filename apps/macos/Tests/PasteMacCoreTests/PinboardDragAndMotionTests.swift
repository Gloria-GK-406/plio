import AppKit
import PasteCoreBridge
import SwiftUI
import Testing
@testable import PasteMacCore

// MARK: - Test Doubles

@MainActor
private final class MockDraggingInfo: NSObject, NSDraggingInfo {
    var draggingDestinationWindow: NSWindow?
    var draggingSourceOperationMask: NSDragOperation = [.copy, .move]
    var draggingLocation: NSPoint
    var draggedImageLocation: NSPoint = .zero
    nonisolated var draggedImage: NSImage? { nil }
    var draggingPasteboard: NSPasteboard
    var draggingSource: Any?
    var draggingSequenceNumber: Int = 1
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination: Bool = false
    var numberOfValidItemsForDrop: Int = 1
    var springLoadingHighlight: NSSpringLoadingHighlight = .none

    init(window: NSWindow?, location: NSPoint, pasteboard: NSPasteboard, source: Any? = nil) {
        self.draggingDestinationWindow = window
        self.draggingLocation = location
        self.draggingPasteboard = pasteboard
        self.draggingSource = source
        super.init()
    }

    func slideDraggedImage(to screenPoint: NSPoint) {}

    func enumerateDraggingItems(
        options enumOpts: NSDraggingItemEnumerationOptions = [],
        for view: NSView?,
        classes classArray: [AnyClass],
        searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:],
        using block: @escaping (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
    ) {}

    func resetSpringLoading() {}
}

private func makeMockPasteboard(cardID: String?, extraText: String? = nil) -> NSPasteboard {
    let pb = NSPasteboard(name: .init("com.paste.test.drag.\(UUID().uuidString)"))
    pb.clearContents()
    let item = NSPasteboardItem()
    if let cardID {
        item.setString(cardID, forType: .pasteCardID)
    }
    if let extraText {
        item.setString(extraText, forType: .string)
    }
    if cardID != nil || extraText != nil {
        pb.writeObjects([item])
    }
    return pb
}

// MARK: - 1. DeckDragCoordinator Geometry, Viewport Clipping (P1-02) & Owner Tokens (P1-07)

@MainActor
@Test func deckDragGeometryClipsToPinboardViewportRejectsOffscreenAndSearchExpanded() {
    let viewport = CGRect(x: 52, y: 10, width: 300, height: 32) // x: 52...352
    let pinboardFrames: [String: CGRect] = [
        "b-work": CGRect(x: 160, y: 12, width: 72, height: 27),
        "b-edge": CGRect(x: 324, y: 12, width: 70, height: 27),   // visible slice: 324...352
        "b-hidden": CGRect(x: 398, y: 12, width: 80, height: 27)  // completely scrolled off under '+' button
    ]
    let cardViewport = CGRect(x: 0, y: 48, width: 960, height: 250)
    let cardSlots: [String: CardSlotGeometry] = [
        "c0": CardSlotGeometry(slotIndex: 0, frame: CGRect(x: 16, y: 56, width: 222, height: 222)),
        "c1": CardSlotGeometry(slotIndex: 1, frame: CGRect(x: 252, y: 56, width: 222, height: 222)),
        "c2": CardSlotGeometry(slotIndex: 2, frame: CGRect(x: 488, y: 56, width: 222, height: 222))
    ]
    let committed = ["c0", "c1", "c2"]

    // Direct hit on visible custom tab within viewport
    #expect(
        DeckDragGeometry.hitTest(
            point: CGPoint(x: 196, y: 25),
            draggingCardID: "c0",
            allowsPinboardDrop: true,
            allowsReorder: false,
            pinboardFrames: pinboardFrames,
            pinboardViewport: viewport,
            cardSlots: cardSlots,
            cardStripViewport: cardViewport,
            committedCardIDs: committed
        ) == .pinToBoard(id: "b-work")
    )

    // P1-02: Vertical out-of-viewport points (above y=10 or below y=42) and nil viewport MUST return .none
    #expect(
        DeckDragGeometry.hitTest(
            point: CGPoint(x: 196, y: 8),
            draggingCardID: "c0",
            allowsPinboardDrop: true,
            allowsReorder: false,
            pinboardFrames: pinboardFrames,
            pinboardViewport: viewport,
            cardSlots: cardSlots,
            cardStripViewport: cardViewport,
            committedCardIDs: committed
        ) == .none
    )
    #expect(
        DeckDragGeometry.hitTest(
            point: CGPoint(x: 196, y: 44),
            draggingCardID: "c0",
            allowsPinboardDrop: true,
            allowsReorder: false,
            pinboardFrames: pinboardFrames,
            pinboardViewport: viewport,
            cardSlots: cardSlots,
            cardStripViewport: cardViewport,
            committedCardIDs: committed
        ) == .none
    )
    #expect(
        DeckDragGeometry.hitTest(
            point: CGPoint(x: 196, y: 25),
            draggingCardID: "c0",
            allowsPinboardDrop: true,
            allowsReorder: false,
            pinboardFrames: pinboardFrames,
            pinboardViewport: nil,
            cardSlots: cardSlots,
            cardStripViewport: cardViewport,
            committedCardIDs: committed
        ) == .none
    )

    // Partially visible edge tab hits inside its visible slice (x = 340), NOT outside viewport (x = 360 over '+')
    #expect(
        DeckDragGeometry.hitTest(
            point: CGPoint(x: 340, y: 25),
            draggingCardID: "c0",
            allowsPinboardDrop: true,
            allowsReorder: false,
            pinboardFrames: pinboardFrames,
            pinboardViewport: viewport,
            cardSlots: cardSlots,
            cardStripViewport: cardViewport,
            committedCardIDs: committed
        ) == .pinToBoard(id: "b-edge")
    )
    #expect(
        DeckDragGeometry.hitTest(
            point: CGPoint(x: 360, y: 25),
            draggingCardID: "c0",
            allowsPinboardDrop: true,
            allowsReorder: false,
            pinboardFrames: pinboardFrames,
            pinboardViewport: viewport,
            cardSlots: cardSlots,
            cardStripViewport: cardViewport,
            committedCardIDs: committed
        ) == .none
    )

    // Hidden tab scrolled off underneath '+' button NEVER accepts drops
    #expect(
        DeckDragGeometry.hitTest(
            point: CGPoint(x: 420, y: 25),
            draggingCardID: "c0",
            allowsPinboardDrop: true,
            allowsReorder: false,
            pinboardFrames: pinboardFrames,
            pinboardViewport: viewport,
            cardSlots: cardSlots,
            cardStripViewport: cardViewport,
            committedCardIDs: committed
        ) == .none
    )

    // Expanded search state (allowsPinboardDrop: false) refuses hits on transitioning-out tabs
    #expect(
        DeckDragGeometry.hitTest(
            point: CGPoint(x: 196, y: 25),
            draggingCardID: "c0",
            allowsPinboardDrop: false,
            allowsReorder: false,
            pinboardFrames: pinboardFrames,
            pinboardViewport: viewport,
            cardSlots: cardSlots,
            cardStripViewport: cardViewport,
            committedCardIDs: committed
        ) == .none
    )

    // History tab area (x: 52...152) is unregistered and returns .none
    #expect(
        DeckDragGeometry.hitTest(
            point: CGPoint(x: 96, y: 25),
            draggingCardID: "c0",
            allowsPinboardDrop: true,
            allowsReorder: true,
            pinboardFrames: pinboardFrames,
            pinboardViewport: viewport,
            cardSlots: cardSlots,
            cardStripViewport: cardViewport,
            committedCardIDs: committed
        ) == .none
    )
}

@MainActor
@Test func geometryOwnerCleanupFromExitingViewNeverErasesActiveViewFrames() {
    let coordinator = DeckDragCoordinator()
    let source = NSObject()
    let oldTabOwner = UUID()
    let newTabOwner = UUID()
    let oldCardOwner = UUID()
    let newCardOwner = UUID()

    // Old views mount and register geometry
    coordinator.activatePinboardOwner(oldTabOwner)
    coordinator.updatePinboardViewport(CGRect(x: 40, y: 10, width: 320, height: 32), owner: oldTabOwner)
    coordinator.updatePinboardFrame(CGRect(x: 160, y: 12, width: 72, height: 27), for: "b1", owner: oldTabOwner)

    coordinator.activateCardOwner(oldCardOwner)
    coordinator.updateCardStripViewport(CGRect(x: 0, y: 48, width: 800, height: 250), owner: oldCardOwner)
    coordinator.updateCardSlot(CardSlotGeometry(slotIndex: 0, frame: CGRect(x: 16, y: 56, width: 222, height: 222)), for: "c0", owner: oldCardOwner)
    coordinator.updateCardSlot(CardSlotGeometry(slotIndex: 1, frame: CGRect(x: 252, y: 56, width: 222, height: 222)), for: "c1", owner: oldCardOwner)

    // New views mount during transition and register SAME IDs
    coordinator.activatePinboardOwner(newTabOwner)
    coordinator.updatePinboardViewport(CGRect(x: 40, y: 10, width: 320, height: 32), owner: newTabOwner)
    coordinator.updatePinboardFrame(CGRect(x: 164, y: 12, width: 76, height: 27), for: "b1", owner: newTabOwner)

    coordinator.activateCardOwner(newCardOwner)
    coordinator.updateCardStripViewport(CGRect(x: 0, y: 48, width: 800, height: 250), owner: newCardOwner)
    coordinator.updateCardSlot(CardSlotGeometry(slotIndex: 0, frame: CGRect(x: 16, y: 56, width: 222, height: 222)), for: "c0", owner: newCardOwner)
    coordinator.updateCardSlot(CardSlotGeometry(slotIndex: 1, frame: CGRect(x: 252, y: 56, width: 222, height: 222)), for: "c1", owner: newCardOwner)

    // Old views finish exiting and trigger onDisappear cleanups
    coordinator.updatePinboardFrame(nil, for: "b1", owner: oldTabOwner)
    coordinator.clearPinboardOwner(oldTabOwner)
    coordinator.updateCardSlot(nil, for: "c0", owner: oldCardOwner)
    coordinator.updateCardSlot(nil, for: "c1", owner: oldCardOwner)
    coordinator.clearCardOwner(oldCardOwner)

    // New owners' drop targets MUST remain completely intact and hittable
    #expect(coordinator.pinboardFrames["b1"] == CGRect(x: 164, y: 12, width: 76, height: 27))
    #expect(coordinator.cardFrames.count == 2)

    coordinator.beginDrag(cardID: "c0", source: source)
    #expect(
        coordinator.updateDrag(
            cardID: "c0",
            source: source,
            at: CGPoint(x: 200, y: 25),
            allowsPinboardDrop: true,
            allowsReorder: true,
            committedCardIDs: ["c0", "c1"]
        ) == .pinToBoard(id: "b1")
    )
    #expect(
        coordinator.updateDrag(
            cardID: "c0",
            source: source,
            at: CGPoint(x: 360, y: 160),
            allowsPinboardDrop: true,
            allowsReorder: true,
            committedCardIDs: ["c0", "c1"]
        ) == .reorder(toIndex: 1)
    )
}

// MARK: - 2. Top Bar Tab Reorder Math (P1-01) & External Reorder Guard (P1-04)

@MainActor
@Test func pinboardTabReorderSwapsEqualAndAsymmetricWidthTabsAndCancelsOnExternalChange() async throws {
    // 1) Two equal-width 64pt tabs (spacing 4pt): chained clamp + targetIndex MUST swap in both directions
    let equalFrames = [
        CGRect(x: 108, y: 0, width: 64, height: 27), // A: 108...172 (mid 140)
        CGRect(x: 176, y: 0, width: 64, height: 27)  // B: 176...240 (mid 208)
    ]
    let rightClamped = PinboardTabReorderMath.clampedTranslation(rawTranslation: 120, fromIndex: 0, frames: equalFrames)
    #expect(rightClamped == 68)
    #expect(PinboardTabReorderMath.targetIndex(fromIndex: 0, translation: rightClamped, frames: equalFrames) == 1)

    let leftClamped = PinboardTabReorderMath.clampedTranslation(rawTranslation: -120, fromIndex: 1, frames: equalFrames)
    #expect(leftClamped == -68)
    #expect(PinboardTabReorderMath.targetIndex(fromIndex: 1, translation: leftClamped, frames: equalFrames) == 0)

    // 2) Wide tab (96pt) dragged to narrow first slot (64pt) and narrow last slot (64pt) MUST reach both ends
    let asymmetricFrames = [
        CGRect(x: 108, y: 0, width: 64, height: 27),  // narrow first: 108...172 (mid 140)
        CGRect(x: 176, y: 0, width: 96, height: 27),  // wide middle:  176...272 (mid 224)
        CGRect(x: 276, y: 0, width: 64, height: 27)   // narrow last:  276...340 (mid 308)
    ]
    let wideToFirst = PinboardTabReorderMath.clampedTranslation(rawTranslation: -200, fromIndex: 1, frames: asymmetricFrames)
    #expect(wideToFirst == -68) // minX stops flush at 108, never overlapping History
    #expect(PinboardTabReorderMath.targetIndex(fromIndex: 1, translation: wideToFirst, frames: asymmetricFrames) == 0)

    let wideToLast = PinboardTabReorderMath.clampedTranslation(rawTranslation: 200, fromIndex: 1, frames: asymmetricFrames)
    #expect(wideToLast == 68)   // maxX stops flush at 340
    #expect(PinboardTabReorderMath.targetIndex(fromIndex: 1, translation: wideToLast, frames: asymmetricFrames) == 2)

    // 3) First custom tab dragged far left clamps to 0 and never crosses History
    let firstLeft = PinboardTabReorderMath.clampedTranslation(rawTranslation: -200, fromIndex: 0, frames: asymmetricFrames)
    #expect(firstLeft == 0)
    #expect(PinboardTabReorderMath.targetIndex(fromIndex: 0, translation: firstLeft, frames: asymmetricFrames) == 0)

    // 4) Neighbor displacement and external-reorder cancellation guard (P1-04)
    #expect(PinboardTabReorderMath.neighborOffset(for: 0, fromIndex: 1, targetIndex: 0, draggedWidth: 96, spacing: 4) == 100)
    #expect(PinboardTabReorderMath.neighborOffset(for: 2, fromIndex: 1, targetIndex: 2, draggedWidth: 96, spacing: 4) == -100)
    #expect(
        PinboardTabReorderMath.commitReorder(
            boardID: "a",
            initialIDs: ["a", "b", "c"],
            currentIDs: ["a", "b", "c"],
            targetIndex: 2
        ) == ["b", "c", "a"]
    )
    // External refresh reordered boards mid-drag -> MUST cancel and return nil instead of moving wrong board
    #expect(
        PinboardTabReorderMath.commitReorder(
            boardID: "a",
            initialIDs: ["a", "b", "c"],
            currentIDs: ["c", "a", "b"],
            targetIndex: 2
        ) == nil
    )

    // P1-04: TabDragPhase stays .cancelledUntilEnd across subsequent onChanged events until onEnded resets to .idle
    let framesByID: [String: CGRect] = [
        "a": asymmetricFrames[0],
        "b": asymmetricFrames[1],
        "c": asymmetricFrames[2]
    ]
    var phase: TabDragPhase = .idle
    phase.handleDragChanged(boardID: "a", currentIDs: ["a", "b", "c"], framesByID: framesByID, rawTranslation: 90)
    #expect(phase.activeDrag?.boardID == "a")
    #expect(phase.activeDrag?.targetIndex == 1)

    // External refresh changes order mid-drag -> enters cancelledUntilEnd(boardID: "a")
    phase.handleBoardIDsChanged(["c", "a", "b"])
    #expect(phase == .cancelledUntilEnd(boardID: "a"))
    #expect(phase.activeDrag == nil)

    // Continued onChanged on same board "a" before mouse-up MUST NOT rebuild snapshot under new order
    let refreshedFrames: [String: CGRect] = [
        "c": asymmetricFrames[0],
        "a": asymmetricFrames[1],
        "b": asymmetricFrames[2]
    ]
    phase.handleDragChanged(boardID: "a", currentIDs: ["c", "a", "b"], framesByID: refreshedFrames, rawTranslation: 180)
    #expect(phase == .cancelledUntilEnd(boardID: "a"))
    #expect(phase.activeDrag == nil)

    // onEnded commits NOTHING and resets to .idle for subsequent fresh drags
    #expect(phase.handleDragEnded(currentIDs: ["c", "a", "b"]) == nil)
    #expect(phase == .idle)

    // Case 1: Dragging "b" when external refresh REMOVES "b" (no onEnded ever fires) -> resets directly to .idle
    // and immediately allows dragging another tab "a"
    phase.handleDragChanged(boardID: "b", currentIDs: ["a", "b", "c"], framesByID: framesByID, rawTranslation: -80)
    #expect(phase.activeDrag?.boardID == "b")
    phase.handleBoardIDsChanged(["a", "c"])
    #expect(phase == .idle)
    let twoFrames: [String: CGRect] = ["a": equalFrames[0], "c": equalFrames[1]]
    phase.handleDragChanged(boardID: "a", currentIDs: ["a", "c"], framesByID: twoFrames, rawTranslation: 120)
    #expect(phase.activeDrag?.boardID == "a")
    #expect(phase.handleDragEnded(currentIDs: ["a", "c"]) == ["c", "a"])
    #expect(phase == .idle)

    // Case 2: External reorder enters .cancelledUntilEnd(boardID: "b"); system cancellation (handleGestureInactive
    // without onEnded) OR dragging another board "c" both recover cleanly without swallowing next drag
    phase.handleDragChanged(boardID: "b", currentIDs: ["a", "b", "c"], framesByID: framesByID, rawTranslation: 80)
    phase.handleBoardIDsChanged(["c", "a", "b"])
    #expect(phase == .cancelledUntilEnd(boardID: "b"))
    phase.handleGestureInactive()
    #expect(phase == .idle)

    // Also verify dragging another board directly overrides stale .cancelledUntilEnd(boardID: "b")
    phase.handleDragChanged(boardID: "b", currentIDs: ["a", "b", "c"], framesByID: framesByID, rawTranslation: 80)
    phase.handleBoardIDsChanged(["c", "a", "b"])
    #expect(phase == .cancelledUntilEnd(boardID: "b"))
    phase.handleDragChanged(boardID: "c", currentIDs: ["c", "a", "b"], framesByID: refreshedFrames, rawTranslation: 120)
    #expect(phase.activeDrag?.boardID == "c")
    #expect(phase.handleDragEnded(currentIDs: ["c", "a", "b"]) == ["a", "c", "b"])
    #expect(phase == .idle)

    // 5) Persist through PanelViewModel optimistically and into SQLite
    let store = try TestStore()
    defer { try? store.remove() }
    let a = try store.engine.createPinboard(name: "甲", color: .blue)
    let b = try store.engine.createPinboard(name: "乙", color: .green)
    let c = try store.engine.createPinboard(name: "丙", color: .purple)
    let model = PanelViewModel(
        dataSource: PasteEngineBackend(engine: store.engine, dataDirectory: store.dir),
        appIcons: AppIconCache(dataDirectory: store.dir)
    ) { _, _, _ in .pasted }
    model.openPanel()
    try await waitUntil { model.pinboards.count == 3 }

    let nextOrder = try #require(
        PinboardTabReorderMath.commitReorder(
            boardID: c.id,
            initialIDs: model.pinboards.map(\.id),
            currentIDs: model.pinboards.map(\.id),
            targetIndex: 0
        )
    )
    model.reorderPinboards(ids: nextOrder)
    #expect(model.pinboards.map(\.id) == [c.id, a.id, b.id])
    try await waitUntil { (try? store.engine.listPinboards().map(\.id)) == [c.id, a.id, b.id] }
}

// MARK: - 3. Stale Page Reorder Guard (P1-03) & Optimistic Reorder Race Protection (P1-04)

@MainActor
@Test func clearingSearchBlocksReorderUntilFullBoardPageIsReady() async throws {
    _ = NSApplication.shared
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }

    let board = Pinboard(id: "b1", name: "工作", color: .blue, position: 0, itemCount: 4)
    let allCards = [
        makeTestCard(id: "c0", text: "alpha"),
        makeTestCard(id: "c1", text: "beta"),
        makeTestCard(id: "c2", text: "match-1"),
        makeTestCard(id: "c3", text: "match-2")
    ]
    let filteredCards = [allCards[2], allCards[3]]

    let ds = ControlledDataSource()
    ds.boards = [board]
    var releaseUnfilteredReload: CheckedContinuation<CardPage, Never>?
    var blockNextUnfiltered = false

    ds.queryHandler = { filter in
        if filter.query == "match" {
            return CardPage(items: filteredCards, nextCursor: nil)
        }
        if blockNextUnfiltered {
            blockNextUnfiltered = false
            return await withCheckedContinuation { cont in
                releaseUnfilteredReload = cont
            }
        }
        return CardPage(items: allCards, nextCursor: nil)
    }

    let model = PanelViewModel(dataSource: ds, appIcons: AppIconCache(dataDirectory: dir)) { _, _, _ in .pasted }
    let controller = PastePanelController(viewModel: model, frontmostPID: { 1 }, reduceMotion: { true })
    controller.show()
    defer { controller.hide(animated: false) }
    try await waitUntil { model.isCurrentPageReady && model.pinboards.count == 1 }

    // Switch to pinboard b1 and filter to subset [c2, c3]
    model.dispatch(.selectDeck(.pinboard(id: board.id)))
    try await waitUntil { model.canReorderActivePinboard && model.cards.map(\.id) == ["c0", "c1", "c2", "c3"] }

    model.dispatch(.activateSearch(initialText: "match"))
    try await waitUntil { model.isCurrentPageReady && model.cards.map(\.id) == ["c2", "c3"] }
    #expect(!model.canReorderActivePinboard)

    // Exit global search while blocking the full-board reload: cards still holds subset [c2, c3]
    blockNextUnfiltered = true
    model.dispatch(.escape(hasMarkedText: false))
    try await waitUntil { releaseUnfilteredReload != nil }
    #expect(!model.isCurrentPageReady)
    #expect(!model.canReorderActivePinboard)
    #expect(model.cards.map(\.id) == ["c2", "c3"])

    // Attempt drag hover and drop while stale subset is visible -> MUST reject (.none / false) and NEVER write to DB
    let dropContainer = try #require(controller.dropContainerForTesting)
    let window = try #require(dropContainer.window)
    let height = dropContainer.bounds.height
    let cardOwner = UUID()
    model.dragCoordinator.activateCardOwner(cardOwner)
    model.dragCoordinator.updateCardStripViewport(CGRect(x: 0, y: 48, width: 900, height: 250), owner: cardOwner)
    model.dragCoordinator.updateCardSlot(CardSlotGeometry(slotIndex: 0, frame: CGRect(x: 16, y: 56, width: 222, height: 222)), for: "c2", owner: cardOwner)
    model.dragCoordinator.updateCardSlot(CardSlotGeometry(slotIndex: 1, frame: CGRect(x: 252, y: 56, width: 222, height: 222)), for: "c3", owner: cardOwner)

    let source = NSObject()
    model.dragCoordinator.beginDrag(cardID: "c2", source: source)
    let dragInfo = MockDraggingInfo(
        window: window,
        location: NSPoint(x: 363, y: height - 167),
        pasteboard: makeMockPasteboard(cardID: "c2"),
        source: source
    )
    #expect(dropContainer.draggingUpdated(dragInfo) == [])
    #expect(model.dragCoordinator.reorderTargetIndex == nil)
    #expect(!dropContainer.performDragOperation(dragInfo))
    #expect(ds.moveCalls.isEmpty)
    model.dragCoordinator.endCardDrag()

    // Release full-board reload -> page becomes ready and reorder is allowed again
    releaseUnfilteredReload?.resume(returning: CardPage(items: allCards, nextCursor: nil))
    try await waitUntil { model.canReorderActivePinboard && model.cards.count == 4 }
}

@MainActor
@Test func optimisticCardAndPinboardReordersRejectStaleQueriesAndInvalidateOldCursors() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }

    let boardA = Pinboard(id: "a", name: "甲", color: .blue, position: 0, itemCount: 3)
    let boardB = Pinboard(id: "b", name: "乙", color: .green, position: 1, itemCount: 0)
    let initialCards = [makeTestCard(id: "c0"), makeTestCard(id: "c1"), makeTestCard(id: "c2")]
    let staleCursor = CardCursor.pinboard(position: 2, addedAt: 100, id: "c2")

    let ds = ControlledDataSource()
    ds.boards = [boardA, boardB]

    var releaseStaleQuery: CheckedContinuation<CardPage, Never>?
    var releaseStalePagination: CheckedContinuation<CardPage, Never>?
    var releaseStaleBoardRefresh: CheckedContinuation<[Pinboard], Never>?
    var blockNextQuery = false
    var blockNextCursorQuery = false
    var blockNextBoardRefresh = false

    ds.queryHandler = { filter in
        if filter.cursor != nil, blockNextCursorQuery {
            blockNextCursorQuery = false
            return await withCheckedContinuation { cont in releaseStalePagination = cont }
        }
        if filter.cursor == nil, blockNextQuery {
            blockNextQuery = false
            return await withCheckedContinuation { cont in releaseStaleQuery = cont }
        }
        return CardPage(items: initialCards, nextCursor: staleCursor)
    }
    ds.listPinboardsHandler = {
        if blockNextBoardRefresh {
            blockNextBoardRefresh = false
            return await withCheckedContinuation { cont in releaseStaleBoardRefresh = cont }
        }
        return ds.boards
    }

    let model = PanelViewModel(dataSource: ds, appIcons: AppIconCache(dataDirectory: dir)) { _, _, _ in .pasted }
    model.openPanel()
    try await waitUntil { model.isCurrentPageReady && model.pinboards.count == 2 }

    model.dispatch(.selectDeck(.pinboard(id: boardA.id)))
    try await waitUntil { model.canReorderActivePinboard && model.cards.map(\.id) == ["c0", "c1", "c2"] }
    #expect(model.nextCursor == staleCursor)

    // Start an in-flight pagination request using the old cursor
    blockNextCursorQuery = true
    model.loadMoreIfNeeded(nearCardID: "c2")
    try await waitUntil { releaseStalePagination != nil }

    // Also start a stale refresh query before optimistic card reorder
    blockNextQuery = true
    model.reloadCards(reason: .preserveSelection)
    try await waitUntil { releaseStaleQuery != nil }

    // Optimistically move c0 -> index 2: must synchronously update cards AND clear stale nextCursor
    model.moveCardInActivePinboard(cardID: "c0", to: 2)
    #expect(model.cards.map(\.id) == ["c1", "c2", "c0"])
    #expect(model.nextCursor == nil)

    // Resolving both stale in-flight query and stale pagination cursor MUST NOT overwrite optimistic order
    releaseStalePagination?.resume(returning: CardPage(items: [makeTestCard(id: "c-stale-page")], nextCursor: nil))
    releaseStaleQuery?.resume(returning: CardPage(items: initialCards, nextCursor: staleCursor))
    await Task.yield()
    #expect(model.cards.map(\.id) == ["c1", "c2", "c0"])

    // Wait for mutation to complete, then test stale listPinboards cannot overwrite reorderPinboards
    try await waitUntil { !ds.moveCalls.isEmpty }
    #expect(ds.moveCalls.last?.cardID == "c0" && ds.moveCalls.last?.toIndex == 2)

    blockNextBoardRefresh = true
    model.engineDidChangeHistory()
    try await waitUntil { releaseStaleBoardRefresh != nil }

    model.reorderPinboards(ids: [boardB.id, boardA.id])
    #expect(model.pinboards.map(\.id) == [boardB.id, boardA.id])

    // Late stale listPinboards returns old order [a, b] -> MUST be discarded
    releaseStaleBoardRefresh?.resume(returning: [boardA, boardB])
    await Task.yield()
    #expect(model.pinboards.map(\.id) == [boardB.id, boardA.id])
    try await waitUntil { ds.reorderCalls.last == [boardB.id, boardA.id] }
}

// MARK: - 4. Cross-Viewport Displaced Slot Accuracy (P1-06)

@MainActor
@Test func scrolledDisplacedCardStripComputesConsistentSlotForPreviewAndDrop() async throws {
    _ = NSApplication.shared
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }

    let board = Pinboard(id: "b-long", name: "长分组", color: .teal, position: 0, itemCount: 7)
    let cards = (0..<7).map { makeTestCard(id: "c\($0)", text: "item-\($0)") }

    let ds = ControlledDataSource()
    ds.boards = [board]
    ds.queryHandler = { _ in CardPage(items: cards, nextCursor: nil) }

    let model = PanelViewModel(dataSource: ds, appIcons: AppIconCache(dataDirectory: dir)) { _, _, _ in .pasted }
    let controller = PastePanelController(viewModel: model, frontmostPID: { 1 }, reduceMotion: { true })
    controller.show()
    defer { controller.hide(animated: false) }
    try await waitUntil { model.isCurrentPageReady && model.pinboards.count == 1 }

    model.dispatch(.selectDeck(.pinboard(id: board.id)))
    try await waitUntil { model.canReorderActivePinboard && model.cards.count == 7 }

    let dropContainer = try #require(controller.dropContainerForTesting)
    let window = try #require(dropContainer.window)
    let height = dropContainer.bounds.height

    // Simulate scrolled LazyHStack where c0 was already displaced to visual slot 3:
    // displayedCards = [c1, c2, c3, c0, c4, c5, c6], and only slots 4..6 (c4, c5, c6) are visible in viewport.
    let cardOwner = UUID()
    let viewport = CGRect(x: 0, y: 48, width: 960, height: 250)
    let slot4Frame = CGRect(x: 16, y: 56, width: 222, height: 222)   // c4 at displayed slot 4
    let slot5Frame = CGRect(x: 252, y: 56, width: 222, height: 222)  // c5 at displayed slot 5
    let slot6Frame = CGRect(x: 488, y: 56, width: 222, height: 222)  // c6 at displayed slot 6

    model.dragCoordinator.activateCardOwner(cardOwner)
    model.dragCoordinator.updateCardStripViewport(viewport, owner: cardOwner)

    let source = NSObject()
    let pb = makeMockPasteboard(cardID: "c0")
    model.dragCoordinator.beginDrag(cardID: "c0", source: source)

    // First displace c0 to slot 3 while slots 0..3 (c0..c3) are visible
    model.dragCoordinator.updateCardSlot(CardSlotGeometry(slotIndex: 0, frame: CGRect(x: 16, y: 56, width: 222, height: 222)), for: "c0", owner: cardOwner)
    model.dragCoordinator.updateCardSlot(CardSlotGeometry(slotIndex: 1, frame: CGRect(x: 252, y: 56, width: 222, height: 222)), for: "c1", owner: cardOwner)
    model.dragCoordinator.updateCardSlot(CardSlotGeometry(slotIndex: 2, frame: CGRect(x: 488, y: 56, width: 222, height: 222)), for: "c2", owner: cardOwner)
    model.dragCoordinator.updateCardSlot(CardSlotGeometry(slotIndex: 3, frame: CGRect(x: 724, y: 56, width: 222, height: 222)), for: "c3", owner: cardOwner)
    let toInitialSlot3 = MockDraggingInfo(
        window: window,
        location: NSPoint(x: 835, y: height - 167),
        pasteboard: pb,
        source: source
    )
    #expect(dropContainer.draggingUpdated(toInitialSlot3) == .move)
    #expect(model.dragCoordinator.reorderTargetIndex == 3)

    // Scrolled viewport now shows ONLY c4 (slot 4), c5 (slot 5), c6 (slot 6) from the slot-3 layout pass
    model.dragCoordinator.updateCardSlot(nil, for: "c0", owner: cardOwner)
    model.dragCoordinator.updateCardSlot(nil, for: "c1", owner: cardOwner)
    model.dragCoordinator.updateCardSlot(nil, for: "c2", owner: cardOwner)
    model.dragCoordinator.updateCardSlot(nil, for: "c3", owner: cardOwner)
    model.dragCoordinator.updateCardSlot(CardSlotGeometry(slotIndex: 4, frame: slot4Frame), for: "c4", owner: cardOwner)
    model.dragCoordinator.updateCardSlot(CardSlotGeometry(slotIndex: 5, frame: slot5Frame), for: "c5", owner: cardOwner)
    model.dragCoordinator.updateCardSlot(CardSlotGeometry(slotIndex: 6, frame: slot6Frame), for: "c6", owner: cardOwner)

    // Hover over c5 (slot 5) -> preview updates reorderTargetIndex to 5
    let overSlot5 = MockDraggingInfo(
        window: window,
        location: NSPoint(x: slot5Frame.midX, y: height - slot5Frame.midY),
        pasteboard: pb,
        source: source
    )
    #expect(dropContainer.draggingUpdated(overSlot5) == .move)
    #expect(model.dragCoordinator.reorderTargetIndex == 5)

    // P1-06 exact cross-frame race: release IN PLACE at slot 5 BEFORE SwiftUI re-reports new layout rects!
    // Must commit strictly toIndex == 5 (never drifting to 4).
    #expect(dropContainer.performDragOperation(overSlot5))
    #expect(model.cards.map(\.id) == ["c1", "c2", "c3", "c4", "c5", "c0", "c6"])
    try await waitUntil { ds.moveCalls.last?.cardID == "c0" && ds.moveCalls.last?.toIndex == 5 }
}

// MARK: - 5. Drag-to-Pin & In-Board Reorder Commits + Paste Stability

@MainActor
@Test func onlyAnExternalImageDropKeepsItsExport() async throws {
    _ = NSApplication.shared
    let store = try TestStore()
    defer { try? store.remove() }
    let engine = store.engine
    let group = try engine.createPinboard(name: "图片", color: .purple)
    guard case let .inserted(image) = try engine.ingest(
        snapshot: .init(sourceAppId: "fixture", sourceAppName: "Test", image: pixel)
    ), case let .image(original, _, _, _) = try engine.loadItemDetail(id: image.id) else {
        Issue.record("图片样例创建失败")
        return
    }
    let backend = PasteEngineBackend(engine: engine, dataDirectory: store.dir)
    let model = PanelViewModel(dataSource: backend, appIcons: AppIconCache(dataDirectory: store.dir)) { _, _, _ in .pasted }
    model.openPanel()
    defer { model.closePanel() }
    try await waitUntil { model.isCurrentPageReady && model.pinboards.count == 1 }
    let container = DeckDropContainerView(viewModel: model)
    let panel = NSPanel(contentRect: CGRect(x: 0, y: 0, width: 800, height: 298), styleMask: .borderless,
                        backing: .buffered, defer: false)
    panel.contentView = container
    let owner = UUID()
    let tab = CGRect(x: 160, y: 12, width: 76, height: 27)
    model.dragCoordinator.activatePinboardOwner(owner)
    model.dragCoordinator.updatePinboardViewport(CGRect(x: 45, y: 8, width: 350, height: 36), owner: owner)
    model.dragCoordinator.updatePinboardFrame(tab, for: group.id, owner: owner)
    let version = try #require(model.displayedPage?.version)
    let card = CardDragSource(card: image, model: model, pageVersion: version, menu: { NSMenu() })
    let source = CardDragSource.SourceView()
    source.card = card
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    func prepare() async throws -> URL {
        let items = source.prepareDrag(try await backend.dragPayload(id: image.id), card: card, plain: false)
        board.clearContents()
        try #require(board.writeObjects(items))
        let file = try #require(board.string(forType: .fileURL).flatMap(URL.init(string:)))
        try #require(file.path != original)
        try #require(try Data(contentsOf: file) == pixel)
        return file
    }

    let cancelled = try await prepare()
    source.finishDrag(operation: [])
    try await waitUntil { !FileManager.default.fileExists(atPath: cancelled.path) }

    let pinned = try await prepare()
    let info = MockDraggingInfo(window: panel, location: CGPoint(x: tab.midX, y: container.bounds.height - tab.midY),
                                pasteboard: board, source: source)
    try #require(container.draggingEntered(info) == .copy)
    try #require(container.performDragOperation(info))
    source.finishDrag(operation: .copy)
    try await waitUntil { !FileManager.default.fileExists(atPath: pinned.path) }
    try await waitUntil { (try? engine.listPinboards().first?.itemCount) == 1 }
    #expect(try Data(contentsOf: URL(fileURLWithPath: original)) == pixel)

    let external = try await prepare()
    defer { try? FileManager.default.removeItem(at: external) }
    source.finishDrag(operation: .copy)
    // A reference to an existing file, even one in the export directory, must
    // never become a disposable export just because it has a file URL.
    guard case let .inserted(reference) = try engine.ingest(snapshot: .init(
        sourceAppId: "fixture", sourceAppName: "Test", files: [external.path]
    )) else { Issue.record("文件样例创建失败"); return }
    let fileCard = CardDragSource(card: reference, model: model, pageVersion: version, menu: { NSMenu() })
    source.card = fileCard
    let fileItems = source.prepareDrag(try await backend.dragPayload(id: reference.id), card: fileCard, plain: false)
    #expect(fileItems.first?.string(forType: .fileURL) == external.absoluteString)
    source.finishDrag(operation: [])
    try await Task.sleep(for: .milliseconds(60))
    #expect(try Data(contentsOf: external) == pixel)
}

@MainActor
@Test func dragPinTriggersPulseOnNewAddAndShowsHUDOnDuplicateWithoutClosingPanel() async throws {
    let store = try TestStore()
    defer { try? store.remove() }
    let engine = store.engine
    let board = try engine.createPinboard(name: "工作", color: .orange)
    guard case let .inserted(card) = try engine.ingest(
        snapshot: .init(sourceAppId: "app", sourceAppName: "App", text: "季度计划")
    ) else {
        Issue.record("缺少测试卡片")
        return
    }

    let model = PanelViewModel(
        dataSource: PasteEngineBackend(engine: engine, dataDirectory: store.dir),
        appIcons: AppIconCache(dataDirectory: store.dir)
    ) { _, _, _ in .pasted }
    model.openPanel()
    try await waitUntil { model.isCurrentPageReady && model.cards.count == 1 && model.pinboards.count == 1 }

    model.pinCardFromDrag(cardID: card.id, to: board.id)
    #expect(model.dragCoordinator.recentlyDroppedPinboardID == board.id)
    #expect(model.focusState.isVisible)
    #expect(model.lastHUDNotice == nil)
    try await waitUntil { (try? engine.queryCards(filter: .init(scope: .pinboard(id: board.id))).items.count) == 1 }
    #expect(model.focusState.isVisible)

    model.dragCoordinator.cancelDropPulse()
    model.pinCardFromDrag(cardID: card.id, to: board.id)
    try await waitUntil { model.lastHUDNotice == .alreadyInPinboard }
    #expect(model.lastHUDNotice?.message == "已在此分组中")
    #expect(model.dragCoordinator.recentlyDroppedPinboardID == nil)
    #expect(model.focusState.isVisible)
    #expect(try engine.queryCards(filter: .init(scope: .pinboard(id: board.id))).items.count == 1)
}

@MainActor
@Test func inBoardDragReorderPersistsAndSurvivesPastingWithoutShufflingOrder() async throws {
    let store = try TestStore()
    defer { try? store.remove() }
    let engine = store.engine
    let board = try engine.createPinboard(name: "常用", color: .teal)
    for text in ["第一条", "第二条", "第三条"] {
        guard case let .inserted(card) = try engine.ingest(
            snapshot: .init(sourceAppId: "app", sourceAppName: "App", text: text)
        ) else {
            Issue.record("缺少测试卡片")
            return
        }
        _ = try engine.pinItem(pinboardId: board.id, itemId: card.id)
    }

    let model = PanelViewModel(
        dataSource: PasteEngineBackend(engine: engine, dataDirectory: store.dir),
        appIcons: AppIconCache(dataDirectory: store.dir)
    ) { id, _, _ in
        try engine.recordItemPasted(id: id)
        return .pasted
    }
    model.openPanel()
    try await waitUntil { model.pinboards.count == 1 && model.isCurrentPageReady }

    model.dispatch(.selectDeck(.pinboard(id: board.id)))
    try await waitUntil { model.canReorderActivePinboard && model.cards.count == 3 }
    let initialOrder = model.cards.map(\.id)
    let firstID = initialOrder[0]
    let expectedOrder = [initialOrder[1], initialOrder[2], firstID]

    model.moveCardInActivePinboard(cardID: firstID, to: 2)
    #expect(model.cards.map(\.id) == expectedOrder)
    let boardFilter = QueryFilter(scope: .pinboard(id: board.id))
    try await waitUntil { (try? engine.queryCards(filter: boardFilter).items.map(\.id)) == expectedOrder }

    let outcome = await model.executePaste(id: firstID)
    #expect(outcome == .pasted)
    #expect(try engine.queryCards(filter: boardFilter).items.map(\.id) == expectedOrder)
}

// MARK: - 6. DeckDropContainerView Authenticated Session Routing (P1-05) & Coordinate Conversion

@MainActor
@Test func deckDropContainerAuthenticatesSourceSessionAndRoutesPinAndReorder() async throws {
    _ = NSApplication.shared
    let store = try TestStore()
    defer { try? store.remove() }
    let engine = store.engine
    let boardA = try engine.createPinboard(name: "甲组", color: .blue)
    let boardB = try engine.createPinboard(name: "乙组", color: .pink)
    for text in ["卡片一", "卡片二"] {
        guard case let .inserted(card) = try engine.ingest(
            snapshot: .init(sourceAppId: "app", sourceAppName: "App", text: text)
        ) else {
            Issue.record("缺少测试卡片")
            return
        }
        _ = try engine.pinItem(pinboardId: boardA.id, itemId: card.id)
    }

    let model = PanelViewModel(
        dataSource: PasteEngineBackend(engine: engine, dataDirectory: store.dir),
        appIcons: AppIconCache(dataDirectory: store.dir)
    ) { _, _, _ in .pasted }
    let controller = PastePanelController(viewModel: model, frontmostPID: { 1 }, reduceMotion: { true })
    controller.show()
    defer { controller.hide(animated: false) }
    try await waitUntil { model.isCurrentPageReady && model.pinboards.count == 2 && model.cards.count == 2 }

    let dropContainer = try #require(controller.dropContainerForTesting)
    #expect(dropContainer.registeredDraggedTypes.contains(.pasteCardID))

    let window = try #require(dropContainer.window)
    let height = dropContainer.bounds.height
    let convertedTop = dropContainer.deckPoint(fromWindowPoint: NSPoint(x: 200, y: height - 24))
    #expect(abs(convertedTop.x - 200) < 0.5 && abs(convertedTop.y - 24) < 0.5)

    let tabOwner = UUID()
    let boardBFrame = CGRect(x: 260, y: 12, width: 76, height: 27)
    model.dragCoordinator.activatePinboardOwner(tabOwner)
    model.dragCoordinator.updatePinboardViewport(CGRect(x: 48, y: 10, width: 400, height: 32), owner: tabOwner)
    model.dragCoordinator.updatePinboardFrame(boardBFrame, for: boardB.id, owner: tabOwner)

    let firstCardID = model.cards[0].id
    let secondCardID = model.cards[1].id
    let validPB = makeMockPasteboard(cardID: firstCardID, extraText: "卡片二")
    let boardBLocation = NSPoint(x: boardBFrame.midX, y: height - boardBFrame.midY)

    // P1-05: Unauthenticated drops (missing source / foreign source / mismatched cardID) MUST be rejected
    // and NEVER synthesize draggingCardID.
    let missingSourceDrag = MockDraggingInfo(window: window, location: boardBLocation, pasteboard: validPB, source: nil)
    #expect(dropContainer.draggingEntered(missingSourceDrag) == [])
    #expect(!dropContainer.prepareForDragOperation(missingSourceDrag))
    #expect(!dropContainer.performDragOperation(missingSourceDrag))
    #expect(model.dragCoordinator.draggingCardID == nil)

    let foreignSource = NSObject()
    let foreignDrag = MockDraggingInfo(window: window, location: boardBLocation, pasteboard: validPB, source: foreignSource)
    #expect(dropContainer.draggingEntered(foreignDrag) == [])
    #expect(!dropContainer.performDragOperation(foreignDrag))
    #expect(model.dragCoordinator.draggingCardID == nil)

    // Begin authenticated local session
    let localSource = NSObject()
    model.dragCoordinator.beginDrag(cardID: firstCardID, source: localSource)

    // Wrong source or wrong cardID while local session is active MUST be rejected without cancelling active session
    #expect(dropContainer.draggingUpdated(foreignDrag) == [])
    let wrongIDDrag = MockDraggingInfo(
        window: window,
        location: boardBLocation,
        pasteboard: makeMockPasteboard(cardID: secondCardID),
        source: localSource
    )
    #expect(dropContainer.draggingUpdated(wrongIDDrag) == [])
    #expect(!dropContainer.performDragOperation(wrongIDDrag))
    #expect(model.dragCoordinator.draggingCardID == firstCardID)

    // Authenticated drag over boardB -> .copy; draggingExited clears target while keeping session alive for re-entry
    let overBoardB = MockDraggingInfo(window: window, location: boardBLocation, pasteboard: validPB, source: localSource)
    #expect(dropContainer.draggingEntered(overBoardB) == .copy)
    #expect(model.dragCoordinator.hoveredPinboardID == boardB.id)
    dropContainer.draggingExited(overBoardB)
    #expect(model.dragCoordinator.hoveredPinboardID == nil)
    #expect(model.dragCoordinator.draggingCardID == firstCardID) // session survives exit for internal-only re-entry

    // Re-enter and drop on boardB -> pins card, triggers pulse, keeps panel open
    #expect(dropContainer.draggingEntered(overBoardB) == .copy)
    #expect(dropContainer.prepareForDragOperation(overBoardB))
    #expect(dropContainer.performDragOperation(overBoardB))
    #expect(model.dragCoordinator.draggingCardID == nil)
    #expect(model.dragCoordinator.recentlyDroppedPinboardID == boardB.id)
    #expect(controller.isVisible)
    try await waitUntil { (try? engine.queryCards(filter: .init(scope: .pinboard(id: boardB.id))).items.count) == 1 }

    // Switch to custom pinboard A and verify authenticated reorder drop
    model.dispatch(.selectDeck(.pinboard(id: boardA.id)))
    try await waitUntil { model.canReorderActivePinboard && model.cards.count == 2 }
    let orderedBefore = model.cards.map(\.id)
    let cardOwner = UUID()
    let card0Frame = CGRect(x: 16, y: 56, width: 222, height: 222)
    let card1Frame = CGRect(x: 252, y: 56, width: 222, height: 222)
    model.dragCoordinator.activateCardOwner(cardOwner)
    model.dragCoordinator.updateCardStripViewport(CGRect(x: 0, y: 48, width: 800, height: 250), owner: cardOwner)
    model.dragCoordinator.updateCardSlot(CardSlotGeometry(slotIndex: 0, frame: card0Frame), for: orderedBefore[0], owner: cardOwner)
    model.dragCoordinator.updateCardSlot(CardSlotGeometry(slotIndex: 1, frame: card1Frame), for: orderedBefore[1], owner: cardOwner)

    model.dragCoordinator.beginDrag(cardID: orderedBefore[0], source: localSource)
    let overSlot1 = MockDraggingInfo(
        window: window,
        location: NSPoint(x: card1Frame.midX, y: height - card1Frame.midY),
        pasteboard: makeMockPasteboard(cardID: orderedBefore[0]),
        source: localSource
    )
    #expect(dropContainer.draggingUpdated(overSlot1) == .move)
    #expect(model.dragCoordinator.reorderTargetIndex == 1)
    #expect(dropContainer.performDragOperation(overSlot1))
    #expect(model.cards.map(\.id) == [orderedBefore[1], orderedBefore[0]])
    try await waitUntil {
        (try? engine.queryCards(filter: .init(scope: .pinboard(id: boardA.id))).items.map(\.id))
            == [orderedBefore[1], orderedBefore[0]]
    }

    // Modal open blocks even authenticated drag routing
    model.dragCoordinator.beginDrag(cardID: orderedBefore[0], source: localSource)
    model.dispatch(.openModal(.createPinboard(pinCardID: nil)))
    #expect(dropContainer.draggingEntered(overSlot1) == [])
    #expect(!dropContainer.prepareForDragOperation(overSlot1))
    #expect(!dropContainer.performDragOperation(overSlot1))
    model.dragCoordinator.endCardDrag()
    model.dispatch(.closeModal)
}

// MARK: - 7. CardDragSource Payload, Overlay Placement, Search Scope & Real Window Hierarchy

@MainActor
@Test func cardDragPayloadPreservesExternalTypesAndSupportsInternalOnlyMissingFiles() {
    let textCard = makeTestCard(id: "text-1", text: "hello")
    let baseItem = NSPasteboardItem()
    baseItem.setString("hello", forType: .string)
    let preparedText = CardDragSource.pasteboardItems(
        from: [baseItem],
        card: textCard,
        plain: false,
        allowsInternalOnly: true
    )
    #expect(!preparedText.isInternalOnly)
    #expect(preparedText.items.count == 1)
    #expect(preparedText.items[0].string(forType: .string) == "hello")
    #expect(preparedText.items[0].string(forType: .pasteCardID) == "text-1")

    let fileCard = CardSummary(
        id: "file-missing",
        kind: .files,
        previewText: "gone.pdf",
        metadata: .files(count: 1, firstName: "gone.pdf"),
        thumbnailPath: nil,
        sourceAppId: "app",
        sourceAppName: "App",
        byteSize: 10,
        createdAt: 1,
        updatedAt: 1
    )
    let internalMissing = CardDragSource.pasteboardItems(
        from: [],
        card: fileCard,
        plain: false,
        allowsInternalOnly: true
    )
    #expect(internalMissing.isInternalOnly)
    #expect(internalMissing.items.count == 1)
    #expect(internalMissing.items[0].types == [.pasteCardID])
    #expect(internalMissing.items[0].string(forType: .pasteCardID) == "file-missing")

    #expect(CardDragSource.pasteboardItems(from: [], card: fileCard, plain: true, allowsInternalOnly: true).items.isEmpty)
    #expect(CardDragSource.pasteboardItems(from: [], card: fileCard, plain: false, allowsInternalOnly: false).items.isEmpty)
}

@MainActor
@Test func modalOverlayPlacementClampsInsidePanelAndSearchScopeTitleMatchesActiveDeck() async throws {
    let panelSize = CGSize(width: 1200, height: 298)
    let overlaySize = CGSize(width: 290, height: 132)

    let rightCardAnchor = CGRect(x: 1020, y: 56, width: 222, height: 222)
    let rightOrigin = ModalOverlayPlacement.origin(
        for: .renameCard(cardID: "c1", currentTitle: nil),
        anchor: rightCardAnchor,
        panelSize: panelSize,
        overlaySize: overlaySize
    )
    #expect(rightOrigin.x >= 8 && rightOrigin.x + overlaySize.width <= panelSize.width - 8)
    #expect(rightOrigin.y >= rightCardAnchor.minY && rightOrigin.y + overlaySize.height <= panelSize.height - 8)

    let lowAnchor = CGRect(x: -40, y: 240, width: 222, height: 222)
    let clampedOrigin = ModalOverlayPlacement.origin(
        for: .renameCard(cardID: "c2", currentTitle: nil),
        anchor: lowAnchor,
        panelSize: panelSize,
        overlaySize: overlaySize
    )
    #expect(clampedOrigin.x == 8)
    #expect(clampedOrigin.y + overlaySize.height <= panelSize.height - 8)

    let topOrigin = ModalOverlayPlacement.origin(
        for: .createPinboard(pinCardID: nil),
        anchor: CGRect(x: 300, y: 12, width: 26, height: 26),
        panelSize: panelSize,
        overlaySize: overlaySize
    )
    #expect(topOrigin.y == ModalOverlayPlacement.topBarAnchorY)

    let store = try TestStore()
    defer { try? store.remove() }
    let longBoard = try store.engine.createPinboard(name: "超长分组名称测试一二三四五六", color: .blue)
    let model = PanelViewModel(
        dataSource: PasteEngineBackend(engine: store.engine, dataDirectory: store.dir),
        appIcons: AppIconCache(dataDirectory: store.dir)
    ) { _, _, _ in .pasted }
    model.openPanel()
    try await waitUntil { model.pinboards.count == 1 }
    #expect(model.activeDeckScopeTitle == "剪贴板历史")
    model.dispatch(.selectDeck(.pinboard(id: longBoard.id)))
    #expect(model.activeDeckScopeTitle == "超长分组名称测试一二三四五六")
}

@MainActor
@Test func panelHierarchyRoutesPasteCardIDWithoutChildInterceptionAndBlocksDragDuringModal() async throws {
    _ = NSApplication.shared
    let store = try TestStore()
    defer { try? store.remove() }
    let board = try store.engine.createPinboard(name: "收藏", color: .green)
    _ = try store.engine.ingest(snapshot: .init(sourceAppId: "app", sourceAppName: "App", text: "测试拖拽路由"))

    let model = PanelViewModel(
        dataSource: PasteEngineBackend(engine: store.engine, dataDirectory: store.dir),
        appIcons: AppIconCache(dataDirectory: store.dir)
    ) { _, _, _ in .pasted }
    let controller = PastePanelController(viewModel: model, frontmostPID: { 1 }, reduceMotion: { true })
    controller.show()
    defer { controller.hide(animated: false) }
    try await waitUntil { model.isCurrentPageReady && model.pinboards.count == 1 && model.cards.count == 1 }

    let dropContainer = try #require(controller.dropContainerForTesting)
    let window = try #require(dropContainer.window)
    dropContainer.layoutSubtreeIfNeeded()

    func descendants(of view: NSView) -> [NSView] {
        view.subviews.flatMap { [$0] + descendants(of: $0) }
    }
    let children = descendants(of: dropContainer)
    #expect(!children.isEmpty)
    #expect(children.allSatisfy { !$0.registeredDraggedTypes.contains(.pasteCardID) })

    try await waitUntil {
        dropContainer.layoutSubtreeIfNeeded()
        return model.dragCoordinator.pinboardFrames[board.id]?.width ?? 0 > 20
            && model.dragCoordinator.pinboardViewport?.width ?? 0 > 40
            && model.dragCoordinator.cardFrames[model.cards[0].id]?.width ?? 0 > 180
            && model.dragCoordinator.cardStripViewport?.width ?? 0 > 200
    }
    #expect(model.dragCoordinator.pinboardFrames.count == 1)

    func findSource(in view: NSView) -> CardDragSource.SourceView? {
        (view as? CardDragSource.SourceView) ?? view.subviews.lazy.compactMap { findSource(in: $0) }.first
    }
    let sourceView = try #require(findSource(in: dropContainer))
    let center = sourceView.convert(CGPoint(x: sourceView.bounds.midX, y: sourceView.bounds.midY), to: nil)
    func mouseEvent(_ type: NSEvent.EventType, dx: CGFloat = 0) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(
            with: type,
            location: CGPoint(x: center.x + dx, y: center.y),
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1
        ))
    }
    model.dispatch(.openModal(.createPinboard(pinCardID: nil)))
    #expect(sourceView.menu(for: try mouseEvent(.rightMouseDown)) == nil)
    sourceView.mouseDown(with: try mouseEvent(.leftMouseDown))
    sourceView.mouseDragged(with: try mouseEvent(.leftMouseDragged, dx: 20))
    #expect(model.dragCoordinator.draggingCardID == nil)
    model.dispatch(.closeModal)
}
