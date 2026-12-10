import AppKit
import PasteCoreBridge
import SwiftUI

extension PanelDataSource {
    @MainActor func dragItems(id: String) async throws -> [NSPasteboardItem] {
        try await PasteExecutor.representations(of: loadItemDetail(id: id), plain: false, forDrag: true)
    }
}

struct CardDragSource: NSViewRepresentable {
    let card: CardSummary
    let source: any PanelDataSource
    let onSelect: () -> Void
    let onDoubleClick: () -> Void
    let onMissing: () -> Void
    let onExit: () -> Void
    let menu: () -> NSMenu

    func makeNSView(context: Context) -> SourceView { SourceView() }
    func updateNSView(_ view: SourceView, context: Context) { view.card = self }

    final class SourceView: NSView, NSDraggingSource {
        var card: CardDragSource?
        private var down: NSEvent?
        private var preparing: Task<Void, Never>?
        private var leftDeck = false

        override func menu(for event: NSEvent) -> NSMenu? { card?.menu() }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            down = event
            leftDeck = false
            card?.onSelect()
        }
        override func mouseUp(with event: NSEvent) {
            preparing?.cancel()
            preparing = nil
            down = nil
            if event.clickCount == 2 { card?.onDoubleClick() }
        }
        override func mouseDragged(with event: NSEvent) {
            guard let start = down, let card else { return }
            let a = start.locationInWindow
            let b = event.locationInWindow
            guard hypot(a.x - b.x, a.y - b.y) >= 4 else { return }
            down = nil
            preparing = Task { [weak self] in
                let items = try? await card.source.dragItems(id: card.card.id)
                guard !Task.isCancelled else { return }
                self?.startDrag(items ?? [], card: card, event: start)
            }
        }

        private func startDrag(_ items: [NSPasteboardItem], card: CardDragSource, event: NSEvent) {
            guard window?.isVisible == true, self.card?.card.id == card.card.id else { return }
            guard !items.isEmpty else {
                card.onMissing()
                return
            }
            beginDraggingSession(
                with: draggingItems(items, card: card.card, event: event), event: event, source: self)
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
        ) -> NSDragOperation { .copy }
        func draggingSession(_ session: NSDraggingSession, movedTo point: NSPoint) {
            if window?.frame.contains(point) == false { leaveDeck() }
        }
        private func leaveDeck() {
            guard !leftDeck else { return }
            leftDeck = true
            card?.onExit()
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
