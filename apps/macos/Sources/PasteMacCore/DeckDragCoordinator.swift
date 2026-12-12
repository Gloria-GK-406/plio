import AppKit
import Observation
import PasteCoreBridge
import SwiftUI

extension NSPasteboard.PasteboardType {
    static let pasteCardID = NSPasteboard.PasteboardType("com.paste.card-id")
}

public enum DeckDragTarget: Equatable, Sendable {
    case none
    case pinToBoard(id: String)
    case reorder(toIndex: Int)
}

public struct CardSlotGeometry: Equatable, Sendable {
    public let slotIndex: Int
    public let frame: CGRect

    public init(slotIndex: Int, frame: CGRect) {
        self.slotIndex = slotIndex
        self.frame = frame
    }
}

public enum DeckDragGeometry {
    private static let tabHitSlopX: CGFloat = 2
    private static let tabHitSlopY: CGFloat = 6
    private static let stripVerticalPadding: CGFloat = 12

    public static func hitTest(
        point: CGPoint,
        draggingCardID: String,
        allowsPinboardDrop: Bool,
        allowsReorder: Bool,
        pinboardFrames: [String: CGRect],
        pinboardViewport: CGRect?,
        cardSlots: [String: CardSlotGeometry],
        cardStripViewport: CGRect?,
        committedCardIDs: [String]
    ) -> DeckDragTarget {
        if let boardID = hitPinboard(
            at: point,
            in: pinboardFrames,
            viewport: pinboardViewport,
            allowsPinboardDrop: allowsPinboardDrop
        ) {
            return .pinToBoard(id: boardID)
        }
        guard allowsReorder else { return .none }
        if let index = hitReorderIndex(
            at: point,
            draggingCardID: draggingCardID,
            cardSlots: cardSlots,
            viewport: cardStripViewport,
            committedCardIDs: committedCardIDs
        ) {
            return .reorder(toIndex: index)
        }
        return .none
    }

    static func hitPinboard(
        at point: CGPoint,
        in pinboardFrames: [String: CGRect],
        viewport: CGRect?,
        allowsPinboardDrop: Bool
    ) -> String? {
        guard allowsPinboardDrop,
              let viewport,
              !viewport.isEmpty,
              viewport.contains(point) else {
            return nil
        }
        let visibleFrames = clippedFrames(pinboardFrames, to: viewport)
        if let exact = closestBoard(at: point, candidates: visibleFrames.filter { $0.value.contains(point) }) {
            return exact
        }
        let expanded = visibleFrames.filter { _, rect in
            let hit = rect.insetBy(dx: -tabHitSlopX, dy: -tabHitSlopY).intersection(viewport)
            return !hit.isNull && !hit.isEmpty && hit.contains(point)
        }
        return closestBoard(at: point, candidates: expanded)
    }

    private static func clippedFrames(_ frames: [String: CGRect], to viewport: CGRect) -> [String: CGRect] {
        var result: [String: CGRect] = [:]
        for (id, rect) in frames {
            let clipped = rect.intersection(viewport)
            if !clipped.isNull, clipped.width > 0.5, clipped.height > 0.5 {
                result[id] = clipped
            }
        }
        return result
    }

    private static func closestBoard(at point: CGPoint, candidates: [String: CGRect]) -> String? {
        candidates.min { lhs, rhs in
            let leftDist = abs(point.x - lhs.value.midX)
            let rightDist = abs(point.x - rhs.value.midX)
            return leftDist != rightDist ? leftDist < rightDist : lhs.key < rhs.key
        }?.key
    }

    static func hitReorderIndex(
        at point: CGPoint,
        draggingCardID: String,
        cardSlots: [String: CardSlotGeometry],
        viewport: CGRect?,
        committedCardIDs: [String]
    ) -> Int? {
        guard committedCardIDs.count > 1,
              committedCardIDs.contains(draggingCardID),
              let viewport,
              !viewport.isEmpty,
              viewport.contains(point) else {
            return nil
        }
        let visibleSlots = visibleCardSlots(
            committedCardIDs: committedCardIDs,
            cardSlots: cardSlots,
            viewport: viewport
        )
        guard isWithinVerticalBand(point.y, of: visibleSlots) else { return nil }
        return visibleSlots.min { lhs, rhs in
            let leftDist = abs(point.x - lhs.frame.midX)
            let rightDist = abs(point.x - rhs.frame.midX)
            return leftDist != rightDist ? leftDist < rightDist : lhs.slotIndex < rhs.slotIndex
        }?.slotIndex
    }

    private static func isWithinVerticalBand(_ y: CGFloat, of slots: [CardSlotGeometry]) -> Bool {
        guard let minY = slots.map(\.frame.minY).min(),
              let maxY = slots.map(\.frame.maxY).max() else {
            return false
        }
        return y >= minY - stripVerticalPadding && y <= maxY + stripVerticalPadding
    }

    private static func visibleCardSlots(
        committedCardIDs: [String],
        cardSlots: [String: CardSlotGeometry],
        viewport: CGRect
    ) -> [CardSlotGeometry] {
        let validIDs = Set(committedCardIDs)
        return cardSlots.compactMap { id, slot in
            guard validIDs.contains(id), committedCardIDs.indices.contains(slot.slotIndex) else {
                return nil
            }
            let intersection = slot.frame.intersection(viewport)
            guard !intersection.isNull, intersection.width > 0.5, intersection.height > 0.5 else {
                return nil
            }
            return slot
        }
    }

    public static func reordered<T>(
        _ items: [T],
        movingID: String,
        to targetIndex: Int,
        id: (T) -> String
    ) -> [T] {
        guard let from = items.firstIndex(where: { id($0) == movingID }) else { return items }
        let clamped = min(max(0, targetIndex), max(0, items.count - 1))
        guard from != clamped else { return items }
        var copy = items
        let moved = copy.remove(at: from)
        copy.insert(moved, at: clamped)
        return copy
    }
}

public enum PinboardTabReorderMath {
    public static func clampedTranslation(
        rawTranslation: CGFloat,
        fromIndex: Int,
        frames: [CGRect]
    ) -> CGFloat {
        guard frames.indices.contains(fromIndex),
              let first = frames.first,
              let last = frames.last else {
            return 0
        }
        let origin = frames[fromIndex]
        let minTranslation = first.minX - origin.minX
        let maxTranslation = max(0, last.maxX - origin.maxX)
        return min(max(rawTranslation, minTranslation), maxTranslation)
    }

    public static func targetIndex(
        fromIndex: Int,
        translation: CGFloat,
        frames: [CGRect]
    ) -> Int {
        guard frames.indices.contains(fromIndex) else { return fromIndex }
        let origin = frames[fromIndex]
        var target = fromIndex
        if translation > 0 {
            let trailingEdge = origin.maxX + translation
            for idx in (fromIndex + 1)..<frames.count where trailingEdge > frames[idx].midX {
                target = idx
            }
        } else if translation < 0 {
            let leadingEdge = origin.minX + translation
            for idx in stride(from: fromIndex - 1, through: 0, by: -1) where leadingEdge < frames[idx].midX {
                target = idx
            }
        }
        return target
    }

    public static func neighborOffset(
        for index: Int,
        fromIndex: Int,
        targetIndex: Int,
        draggedWidth: CGFloat,
        spacing: CGFloat
    ) -> CGFloat {
        if fromIndex < targetIndex, index > fromIndex, index <= targetIndex {
            return -(draggedWidth + spacing)
        }
        if fromIndex > targetIndex, index >= targetIndex, index < fromIndex {
            return draggedWidth + spacing
        }
        return 0
    }

    public static func reorderedIDs(
        _ ids: [String],
        fromIndex: Int,
        toIndex: Int
    ) -> [String] {
        guard ids.indices.contains(fromIndex),
              ids.indices.contains(toIndex),
              fromIndex != toIndex else {
            return ids
        }
        var copy = ids
        let moved = copy.remove(at: fromIndex)
        copy.insert(moved, at: toIndex)
        return copy
    }

    public static func commitReorder(
        boardID: String,
        initialIDs: [String],
        currentIDs: [String],
        targetIndex: Int
    ) -> [String]? {
        guard currentIDs == initialIDs,
              let fromIndex = currentIDs.firstIndex(of: boardID),
              currentIDs.indices.contains(targetIndex),
              fromIndex != targetIndex else {
            return nil
        }
        return reorderedIDs(currentIDs, fromIndex: fromIndex, toIndex: targetIndex)
    }
}

public struct TabDragSnapshot: Equatable, Sendable {
    public let boardID: String
    public let initialBoardIDs: [String]
    public let fromIndex: Int
    public var targetIndex: Int
    public var translation: CGFloat
    public let initialFrames: [CGRect]
    public let draggedWidth: CGFloat
}

public enum TabDragPhase: Equatable, Sendable {
    case idle
    case dragging(TabDragSnapshot)
    case cancelledUntilEnd(boardID: String)

    public var activeDrag: TabDragSnapshot? {
        if case let .dragging(snapshot) = self { return snapshot }
        return nil
    }

    public mutating func handleBoardIDsChanged(_ newIDs: [String]) {
        switch self {
        case .idle:
            return
        case let .dragging(snapshot):
            guard snapshot.initialBoardIDs != newIDs else { return }
            self = newIDs.contains(snapshot.boardID) ? .cancelledUntilEnd(boardID: snapshot.boardID) : .idle
        case let .cancelledUntilEnd(cancelledID):
            if !newIDs.contains(cancelledID) {
                self = .idle
            }
        }
    }

    public mutating func handleGestureInactive() {
        if self != .idle {
            self = .idle
        }
    }

    public mutating func handleDragChanged(
        boardID: String,
        currentIDs: [String],
        framesByID: [String: CGRect],
        rawTranslation: CGFloat
    ) {
        switch self {
        case let .cancelledUntilEnd(cancelledID):
            guard cancelledID != boardID else { return }
            startDragging(boardID: boardID, currentIDs: currentIDs, framesByID: framesByID, rawTranslation: rawTranslation)
        case var .dragging(snapshot):
            guard snapshot.boardID == boardID, snapshot.initialBoardIDs == currentIDs else {
                self = currentIDs.contains(snapshot.boardID) ? .cancelledUntilEnd(boardID: snapshot.boardID) : .idle
                return
            }
            applyTranslation(rawTranslation, to: &snapshot)
            self = .dragging(snapshot)
        case .idle:
            startDragging(boardID: boardID, currentIDs: currentIDs, framesByID: framesByID, rawTranslation: rawTranslation)
        }
    }

    public mutating func handleDragEnded(currentIDs: [String]) -> [String]? {
        defer { self = .idle }
        guard case let .dragging(snapshot) = self else { return nil }
        return PinboardTabReorderMath.commitReorder(
            boardID: snapshot.boardID,
            initialIDs: snapshot.initialBoardIDs,
            currentIDs: currentIDs,
            targetIndex: snapshot.targetIndex
        )
    }

    private mutating func startDragging(
        boardID: String,
        currentIDs: [String],
        framesByID: [String: CGRect],
        rawTranslation: CGFloat
    ) {
        guard var snapshot = beginSnapshot(boardID: boardID, currentIDs: currentIDs, framesByID: framesByID) else {
            return
        }
        applyTranslation(rawTranslation, to: &snapshot)
        self = .dragging(snapshot)
    }

    private func beginSnapshot(
        boardID: String,
        currentIDs: [String],
        framesByID: [String: CGRect]
    ) -> TabDragSnapshot? {
        guard currentIDs.count > 1, let fromIndex = currentIDs.firstIndex(of: boardID) else { return nil }
        let frames = currentIDs.compactMap { framesByID[$0] }
        guard frames.count == currentIDs.count, frames.indices.contains(fromIndex) else { return nil }
        return TabDragSnapshot(
            boardID: boardID,
            initialBoardIDs: currentIDs,
            fromIndex: fromIndex,
            targetIndex: fromIndex,
            translation: 0,
            initialFrames: frames,
            draggedWidth: frames[fromIndex].width
        )
    }

    private func applyTranslation(_ rawTranslation: CGFloat, to snapshot: inout TabDragSnapshot) {
        let clamped = PinboardTabReorderMath.clampedTranslation(
            rawTranslation: rawTranslation,
            fromIndex: snapshot.fromIndex,
            frames: snapshot.initialFrames
        )
        snapshot.translation = clamped
        snapshot.targetIndex = PinboardTabReorderMath.targetIndex(
            fromIndex: snapshot.fromIndex,
            translation: clamped,
            frames: snapshot.initialFrames
        )
    }
}

enum ModalOverlayPlacement {
    static let edgeInset: CGFloat = 8
    static let topBarAnchorY: CGFloat = 44
    static let cardAnchorTopOffset: CGFloat = 10

    static func origin(
        for modal: PanelModal,
        anchor: CGRect?,
        panelSize: CGSize,
        overlaySize: CGSize
    ) -> CGPoint {
        let maxX = max(edgeInset, panelSize.width - overlaySize.width - edgeInset)
        let preferredX = (anchor?.midX ?? panelSize.width / 2) - overlaySize.width / 2
        let x = min(max(edgeInset, preferredX), maxX)

        let maxY = max(edgeInset, panelSize.height - overlaySize.height - edgeInset)
        let preferredY: CGFloat
        if case .card = modal.anchor, let anchor {
            preferredY = anchor.minY + cardAnchorTopOffset
        } else {
            preferredY = topBarAnchorY
        }
        let y = min(max(edgeInset, preferredY), maxY)
        return CGPoint(x: x.rounded(), y: y.rounded())
    }
}

@MainActor
@Observable
public final class DeckDragCoordinator {
    private struct ActiveDragSession: Equatable {
        let cardID: String
        let cardIDs: [String]
        let sourceID: ObjectIdentifier
        var target: DeckDragTarget = .none
    }

    private struct PinboardGeometryBucket {
        var viewport: CGRect?
        var frames: [String: CGRect] = [:]
    }

    private struct CardGeometryBucket {
        var viewport: CGRect?
        var slots: [String: CardSlotGeometry] = [:]
    }

    private var activeSession: ActiveDragSession?
    public var draggingCardID: String? { activeSession?.cardID }
    var draggingCardIDs: [String] { activeSession?.cardIDs ?? [] }
    public var hoveredPinboardID: String? {
        guard case let .pinToBoard(id) = activeSession?.target else { return nil }
        return id
    }
    public var reorderTargetIndex: Int? {
        guard case let .reorder(index) = activeSession?.target else { return nil }
        return index
    }
    public private(set) var recentlyDroppedPinboardID: String?

    @ObservationIgnored private var activePinboardOwner: UUID?
    @ObservationIgnored private var pinboardBuckets: [UUID: PinboardGeometryBucket] = [:]
    @ObservationIgnored private var activeCardOwner: UUID?
    @ObservationIgnored private var cardBuckets: [UUID: CardGeometryBucket] = [:]
    @ObservationIgnored private var pulseTask: Task<Void, Never>?
    private let pulseDuration: Duration

    public init(pulseDuration: Duration = .milliseconds(360)) {
        self.pulseDuration = pulseDuration
    }

    public var pinboardFrames: [String: CGRect] {
        activePinboardOwner.flatMap { pinboardBuckets[$0]?.frames } ?? [:]
    }

    public var pinboardViewport: CGRect? {
        activePinboardOwner.flatMap { pinboardBuckets[$0]?.viewport }
    }

    public var cardSlots: [String: CardSlotGeometry] {
        activeCardOwner.flatMap { cardBuckets[$0]?.slots } ?? [:]
    }

    public var cardFrames: [String: CGRect] {
        cardSlots.mapValues(\.frame)
    }

    public var cardStripViewport: CGRect? {
        activeCardOwner.flatMap { cardBuckets[$0]?.viewport }
    }

    public func activatePinboardOwner(_ owner: UUID) {
        activePinboardOwner = owner
        if pinboardBuckets[owner] == nil {
            pinboardBuckets[owner] = PinboardGeometryBucket()
        }
    }

    public func updatePinboardViewport(_ viewport: CGRect?, owner: UUID) {
        var bucket = pinboardBuckets[owner] ?? PinboardGeometryBucket()
        bucket.viewport = viewport
        pinboardBuckets[owner] = bucket
        if activePinboardOwner == nil { activePinboardOwner = owner }
    }

    public func updatePinboardFrame(_ frame: CGRect?, for id: String, owner: UUID) {
        guard frame != nil || pinboardBuckets[owner] != nil else { return }
        var bucket = pinboardBuckets[owner] ?? PinboardGeometryBucket()
        if let frame {
            bucket.frames[id] = frame
        } else {
            bucket.frames.removeValue(forKey: id)
        }
        pinboardBuckets[owner] = bucket
        if activePinboardOwner == nil { activePinboardOwner = owner }
    }

    public func clearPinboardOwner(_ owner: UUID) {
        pinboardBuckets.removeValue(forKey: owner)
        if activePinboardOwner == owner {
            activePinboardOwner = nil
        }
    }

    public func prunePinboardFrames(keeping validIDs: Set<String>) {
        guard let owner = activePinboardOwner, var bucket = pinboardBuckets[owner] else { return }
        bucket.frames = bucket.frames.filter { validIDs.contains($0.key) }
        pinboardBuckets[owner] = bucket
    }

    public func activateCardOwner(_ owner: UUID) {
        activeCardOwner = owner
        if cardBuckets[owner] == nil {
            cardBuckets[owner] = CardGeometryBucket()
        }
    }

    public func updateCardStripViewport(_ viewport: CGRect?, owner: UUID) {
        var bucket = cardBuckets[owner] ?? CardGeometryBucket()
        bucket.viewport = viewport
        cardBuckets[owner] = bucket
        if activeCardOwner == nil { activeCardOwner = owner }
    }

    public func updateCardSlot(_ slot: CardSlotGeometry?, for id: String, owner: UUID) {
        guard slot != nil || cardBuckets[owner] != nil else { return }
        var bucket = cardBuckets[owner] ?? CardGeometryBucket()
        if let slot {
            bucket.slots[id] = slot
        } else {
            bucket.slots.removeValue(forKey: id)
        }
        cardBuckets[owner] = bucket
        if activeCardOwner == nil { activeCardOwner = owner }
    }

    public func clearCardOwner(_ owner: UUID) {
        cardBuckets.removeValue(forKey: owner)
        if activeCardOwner == owner {
            activeCardOwner = nil
        }
    }

    public func pruneCardFrames(keeping validIDs: Set<String>) {
        guard let owner = activeCardOwner, var bucket = cardBuckets[owner] else { return }
        bucket.slots = bucket.slots.filter { validIDs.contains($0.key) }
        cardBuckets[owner] = bucket
    }

    public func beginDrag(cardID: String, source: AnyObject, cardIDs: [String]? = nil) {
        activeSession = ActiveDragSession(cardID: cardID, cardIDs: cardIDs ?? [cardID], sourceID: ObjectIdentifier(source))
    }

    public func matchesActiveSession(cardID: String, source: Any?) -> Bool {
        guard let session = activeSession, let source else { return false }
        let object = source as AnyObject
        return session.cardID == cardID && session.sourceID == ObjectIdentifier(object)
    }

    @discardableResult
    public func updateDrag(
        cardID: String,
        source: Any?,
        at point: CGPoint,
        allowsPinboardDrop: Bool,
        allowsReorder: Bool,
        committedCardIDs: [String]
    ) -> DeckDragTarget {
        guard matchesActiveSession(cardID: cardID, source: source) else {
            return .none
        }
        var target = DeckDragGeometry.hitTest(
            point: point,
            draggingCardID: cardID,
            allowsPinboardDrop: allowsPinboardDrop,
            allowsReorder: allowsReorder,
            pinboardFrames: pinboardFrames,
            pinboardViewport: pinboardViewport,
            cardSlots: cardSlots,
            cardStripViewport: cardStripViewport,
            committedCardIDs: committedCardIDs
        )
        if case let .reorder(index) = target, draggingCardIDs.count > 1,
           let grabOffset = draggingCardIDs.firstIndex(of: cardID) {
            // Keep the grabbed card under the pointer when placing a block.
            let last = committedCardIDs.count - draggingCardIDs.count
            target = .reorder(toIndex: max(0, min(last, index - grabOffset)))
        }
        if activeSession?.target != target { activeSession?.target = target }
        return target
    }

    public func clearTarget() {
        activeSession?.target = .none
    }

    public func endCardDrag() {
        activeSession = nil
    }

    public func triggerDropPulse(pinboardID: String) {
        pulseTask?.cancel()
        recentlyDroppedPinboardID = pinboardID
        let duration = pulseDuration
        pulseTask = Task { [weak self] in
            do { try await Task.sleep(for: duration) } catch { return }
            guard let self, !Task.isCancelled, self.recentlyDroppedPinboardID == pinboardID else { return }
            self.recentlyDroppedPinboardID = nil
            self.pulseTask = nil
        }
    }

    public func cancelDropPulse() {
        pulseTask?.cancel()
        pulseTask = nil
        if recentlyDroppedPinboardID != nil { recentlyDroppedPinboardID = nil }
    }

    public func displayedCards<T>(_ cards: [T], id: (T) -> String) -> [T] {
        guard let draggingCardID, let reorderTargetIndex else { return cards }
        if draggingCardIDs.count == 1 {
            return DeckDragGeometry.reordered(cards, movingID: draggingCardID, to: reorderTargetIndex, id: id)
        }
        return CardSelection.reordered(cards, ids: draggingCardIDs, to: reorderTargetIndex, id: id)
    }

    isolated deinit {
        pulseTask?.cancel()
    }
}

@MainActor
final class DeckDropContainerView: NSView {
    private let viewModel: PanelViewModel
    private var coordinator: DeckDragCoordinator { viewModel.dragCoordinator }

    init(viewModel: PanelViewModel) {
        self.viewModel = viewModel
        super.init(frame: .zero)
        registerForDraggedTypes([.pasteCardID])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("DeckDropContainerView is constructed programmatically")
    }

    override func wantsPeriodicDraggingUpdates() -> Bool { false }

    func deckPoint(fromWindowPoint windowPoint: NSPoint) -> CGPoint {
        let local = convert(windowPoint, from: nil)
        let y = isFlipped ? local.y : bounds.height - local.y
        return CGPoint(x: local.x, y: y)
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        evaluateDrag(sender)
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        evaluateDrag(sender)
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        guard let sender, validatedCardID(from: sender) != nil else { return }
        coordinator.clearTarget()
    }

    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        !viewModel.focusState.hasModalFocus && validatedCardID(from: sender) != nil
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        guard !viewModel.focusState.hasModalFocus, let cardID = validatedCardID(from: sender) else {
            return false
        }
        let target = updateTarget(cardID: cardID, sender: sender)
        switch target {
        case let .pinToBoard(boardID):
            viewModel.pinCardFromDrag(cardID: cardID, to: boardID)
        case let .reorder(toIndex):
            viewModel.moveCardInActivePinboard(cardID: cardID, to: toIndex)
        case .none:
            coordinator.clearTarget()
            return false
        }
        (sender.draggingSource as? CardDragSource.SourceView)?.didDropInsideDeck()
        coordinator.endCardDrag()
        return true
    }

    override func concludeDragOperation(_ sender: (any NSDraggingInfo)?) {
        guard let sender, validatedCardID(from: sender) != nil else { return }
        coordinator.clearTarget()
    }

    private func evaluateDrag(_ sender: any NSDraggingInfo) -> NSDragOperation {
        guard let cardID = validatedCardID(from: sender) else { return [] }
        guard !viewModel.focusState.hasModalFocus else {
            coordinator.clearTarget()
            return []
        }
        switch updateTarget(cardID: cardID, sender: sender) {
        case .pinToBoard: return .copy
        case .reorder: return .move
        case .none: return []
        }
    }

    private func updateTarget(cardID: String, sender: any NSDraggingInfo) -> DeckDragTarget {
        let point = deckPoint(fromWindowPoint: sender.draggingLocation)
        return coordinator.updateDrag(
            cardID: cardID,
            source: sender.draggingSource,
            at: point,
            allowsPinboardDrop: viewModel.focusState.searchState == nil,
            allowsReorder: viewModel.canReorderActivePinboard,
            committedCardIDs: viewModel.cards.map(\.id)
        )
    }

    private func validatedCardID(from sender: any NSDraggingInfo) -> String? {
        guard viewModel.isCurrentPageReady, viewModel.focusState.acceptsDeckSwitch,
              let cardID = sender.draggingPasteboard.string(forType: .pasteCardID),
              viewModel.cards.contains(where: { $0.id == cardID }),
              coordinator.matchesActiveSession(cardID: cardID, source: sender.draggingSource),
              coordinator.draggingCardIDs.count == 1
                ? viewModel.multipleSelection == nil
                : viewModel.selectedCards(matching: coordinator.draggingCardIDs) != nil else {
            return nil
        }
        return cardID
    }
}
