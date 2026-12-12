import AppKit
import PasteCoreBridge
import SwiftUI

extension PanelDataSource {
    @MainActor func dragPayload(id: String, plain: Bool = false) async throws -> PasteboardPayload {
        try await PasteExecutor.representations(of: loadItemDetail(id: id), plain: plain, forDrag: true)
    }
}

struct CardDragSource: NSViewRepresentable {
    let card: CardSummary
    let model: PanelViewModel
    let pageVersion: UInt64
    let menu: () -> NSMenu

    private func interactionCheck() -> @MainActor () -> Bool {
        model.cardInteractionCheck(id: card.id, version: pageVersion)
    }

    static func pasteboardItems(
        from items: [NSPasteboardItem],
        card: CardSummary,
        plain: Bool,
        allowsInternalOnly: Bool
    ) -> (items: [NSPasteboardItem], isInternalOnly: Bool) {
        if let first = items.first {
            first.setString(card.id, forType: .pasteCardID)
            return (items, false)
        }
        guard allowsInternalOnly, !plain, card.kind == .files else { return ([], false) }
        let internalItem = NSPasteboardItem()
        internalItem.setString(card.id, forType: .pasteCardID)
        return ([internalItem], true)
    }

    func makeNSView(context: Context) -> SourceView { SourceView() }
    func updateNSView(_ view: SourceView, context: Context) { view.card = self }

    final class SourceView: NSView, NSDraggingSource {
        private struct Press {
            let event: NSEvent
            let id: String
            let isCurrent: @MainActor () -> Bool
        }

        var card: CardDragSource?
        private var down: Press?
        private var preparing: Task<Void, Never>?
        private var dragPayload: PasteboardPayload?
        private var leftDeck = false
        private var isInternalOnlySession = false

        override func menu(for event: NSEvent) -> NSMenu? {
            guard let card else { return nil }
            let isCurrent = card.interactionCheck()
            guard isCurrent() else { return nil }
            // AppKit asks for a context menu before delivering a Control-click.
            if event.type == .leftMouseDown, card.model.isPlainTextShortcut(event.modifierFlags) { return nil }
            return card.menu()
        }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            down = nil
            guard let card else { return }
            // The same click can close a preview before being delivered here.
            // Bind the session to this press, not the previous SwiftUI render.
            let isCurrent = card.interactionCheck()
            guard isCurrent() else { return }
            down = Press(event: event, id: card.card.id, isCurrent: isCurrent)
            leftDeck = false
            card.model.dispatch(.selectCard(id: card.card.id))
        }
        override func mouseUp(with event: NSEvent) {
            preparing?.cancel()
            preparing = nil
            defer { down = nil }
            guard event.clickCount == 2, let press = down, let card = currentCard(for: press) else { return }
            card.model.pasteCard(id: press.id, plainText: card.model.isPlainTextShortcut(event.modifierFlags))
        }
        private func currentCard(for press: Press) -> CardDragSource? {
            guard window?.isVisible == true, card?.card.id == press.id, press.isCurrent() else { return nil }
            return card
        }
        override func mouseDragged(with event: NSEvent) {
            guard let press = down, let card = currentCard(for: press) else { return }
            let a = press.event.locationInWindow
            let b = event.locationInWindow
            guard hypot(a.x - b.x, a.y - b.y) >= 4 else { return }
            let plain = card.model.isPlainTextShortcut(press.event.modifierFlags) || card.model.isPlainTextShortcut(event.modifierFlags)
            down = nil
            preparing = Task { [weak self] in
                do {
                    let payload = try await card.model.dataSource.dragPayload(id: press.id, plain: plain)
                    guard !Task.isCancelled, let self, let current = currentCard(for: press) else { return }
                    let items = prepareDrag(payload, card: current, plain: plain)
                    guard !items.isEmpty else { return }
                    beginDraggingSession(
                        with: draggingItems(items, card: current.card, event: press.event), event: press.event, source: self)
                } catch {
                    guard !Task.isCancelled, let current = self?.currentCard(for: press) else { return }
                    current.model.presentHUD(.readFailed)
                }
            }
        }

        func prepareDrag(_ payload: PasteboardPayload, card: CardDragSource, plain: Bool) -> [NSPasteboardItem] {
            let prepared = CardDragSource.pasteboardItems(
                from: payload.items,
                card: card.card,
                plain: plain,
                allowsInternalOnly: !card.model.pinboards.isEmpty
            )
            guard !prepared.items.isEmpty else {
                card.model.presentHUD(plain && card.card.kind == .image ? .noPlainText : .missingDragFiles)
                return []
            }
            dragPayload = payload
            isInternalOnlySession = prepared.isInternalOnly
            card.model.dragCoordinator.beginDrag(cardID: card.card.id, source: self)
            return prepared.items
        }

        private func draggingItems(_ items: [NSPasteboardItem], card: CardSummary, event: NSEvent)
            -> [NSDraggingItem]
        {
            let icon = NSImage(systemSymbolName: card.kind.symbolName, accessibilityDescription: nil)
            let point = convert(event.locationInWindow, from: nil)
            return items.map {
                let item = NSDraggingItem(pasteboardWriter: $0)
                item.setDraggingFrame(
                    NSRect(origin: point, size: NSSize(width: 32, height: 32)), contents: icon)
                return item
            }
        }
        func draggingSession(
            _ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext
        ) -> NSDragOperation {
            switch context {
            case .withinApplication: [.copy, .move]
            case .outsideApplication: isInternalOnlySession ? [] : .copy
            @unknown default: .copy
            }
        }
        func draggingSession(_ session: NSDraggingSession, movedTo point: NSPoint) {
            if window?.frame.contains(point) == false {
                leaveDeck()
            } else if isInternalOnlySession, leftDeck {
                leftDeck = false
            }
        }
        func didDropInsideDeck() {
            dragPayload = nil
        }

        func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
            finishDrag(operation: operation)
        }

        func finishDrag(operation: NSDragOperation) {
            // Internal drops released their payload in performDragOperation.
            // Only successful external receivers may still need the file later.
            if !operation.isEmpty { dragPayload?.handedToReceiver() }
            dragPayload = nil
            isInternalOnlySession = false
            leftDeck = false
            card?.model.dragCoordinator.endCardDrag()
        }
        private func leaveDeck() {
            guard !leftDeck else { return }
            leftDeck = true
            if isInternalOnlySession {
                card?.model.dragCoordinator.clearTarget()
                card?.model.presentHUD(.missingDragFiles)
            } else {
                card?.model.dragCoordinator.endCardDrag()
                card?.model.onDragOutside()
            }
        }
    }
}

@MainActor final class CardMenuItem: NSMenuItem {
    private let performAction: () -> Void
    init(_ title: String, action: @escaping () -> Void) {
        performAction = action
        super.init(title: title, action: #selector(invoke), keyEquivalent: "")
        target = self
    }
    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("Card actions are created at runtime") }
    @objc private func invoke() { performAction() }
}
