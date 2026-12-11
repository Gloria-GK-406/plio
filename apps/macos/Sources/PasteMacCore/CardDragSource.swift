import AppKit
import PasteCoreBridge
import SwiftUI

extension PanelDataSource {
    @MainActor func dragItems(id: String, plain: Bool = false) async throws -> [NSPasteboardItem] {
        try await PasteExecutor.representations(of: loadItemDetail(id: id), plain: plain, forDrag: true)
    }
}

struct CardDragSource: NSViewRepresentable {
    let card: CardSummary
    let source: any PanelDataSource
    let dragCoordinator: DeckDragCoordinator
    let canStartDrag: () -> Bool
    let allowsInternalOnlyDrag: () -> Bool
    let isPlainTextShortcut: (NSEvent.ModifierFlags) -> Bool
    let onSelect: () -> Void
    let onDoubleClick: (_ plainText: Bool) -> Void
    let onMissing: () -> Void
    let onNoPlainText: () -> Void
    let onExit: () -> Void
    let menu: () -> NSMenu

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
        var card: CardDragSource?
        private var down: NSEvent?
        private var preparing: Task<Void, Never>?
        private var leftDeck = false
        private var isInternalOnlySession = false

        override func menu(for event: NSEvent) -> NSMenu? {
            guard let card, card.canStartDrag() else { return nil }
            // AppKit asks for a context menu before delivering a Control-click.
            if event.type == .leftMouseDown, card.isPlainTextShortcut(event.modifierFlags) { return nil }
            return card.menu()
        }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            guard let card, card.canStartDrag() else {
                down = nil
                return
            }
            down = event
            leftDeck = false
            card.onSelect()
        }
        override func mouseUp(with event: NSEvent) {
            preparing?.cancel()
            preparing = nil
            down = nil
            if event.clickCount == 2, let card, card.canStartDrag() {
                card.onDoubleClick(card.isPlainTextShortcut(event.modifierFlags))
            }
        }
        override func mouseDragged(with event: NSEvent) {
            guard let start = down, let card, card.canStartDrag() else { return }
            let a = start.locationInWindow
            let b = event.locationInWindow
            guard hypot(a.x - b.x, a.y - b.y) >= 4 else { return }
            let plain = card.isPlainTextShortcut(start.modifierFlags) || card.isPlainTextShortcut(event.modifierFlags)
            down = nil
            preparing = Task { [weak self] in
                let items = try? await card.source.dragItems(id: card.card.id, plain: plain)
                guard !Task.isCancelled else { return }
                self?.startDrag(items ?? [], card: card, event: start, plain: plain)
            }
        }

        private func startDrag(_ items: [NSPasteboardItem], card: CardDragSource, event: NSEvent, plain: Bool) {
            guard window?.isVisible == true, self.card?.card.id == card.card.id, card.canStartDrag() else { return }
            let prepared = CardDragSource.pasteboardItems(
                from: items,
                card: card.card,
                plain: plain,
                allowsInternalOnly: card.allowsInternalOnlyDrag()
            )
            guard !prepared.items.isEmpty else {
                if plain, card.card.kind == .image {
                    card.onNoPlainText()
                } else {
                    card.onMissing()
                }
                return
            }
            isInternalOnlySession = prepared.isInternalOnly
            card.dragCoordinator.beginDrag(cardID: card.card.id, source: self)
            beginDraggingSession(
                with: draggingItems(prepared.items, card: card.card, event: event), event: event, source: self)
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
        func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
            isInternalOnlySession = false
            leftDeck = false
            card?.dragCoordinator.endCardDrag()
        }
        private func leaveDeck() {
            guard !leftDeck else { return }
            leftDeck = true
            if isInternalOnlySession {
                card?.dragCoordinator.clearTarget()
                card?.onMissing()
            } else {
                card?.dragCoordinator.endCardDrag()
                card?.onExit()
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
