import AppKit
import PasteCoreBridge
import SwiftUI

extension PanelDataSource {
    @MainActor func dragPayload(id: String, plain: Bool = false) async throws -> PasteboardPayload {
        try await dragPayload(ids: [id], plain: plain)
    }

    @MainActor func dragPayload(ids: [String], plain: Bool = false) async throws -> PasteboardPayload {
        var details = [ItemDetail]()
        for id in ids {
            try Task.checkCancellation()
            details.append(try await loadItemDetail(id: id))
        }
        return try await PasteExecutor.representations(of: details, plain: plain, forDrag: true)
    }
}

/// A drag can produce one merged string or many native pasteboard items.
/// Render one small stack regardless of how many representations it needs.
struct CardDragStack: View {
    let card: CardSummary
    let depth: Int

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        let colors = CardAccentPalette.gradient(sourceAppID: card.sourceAppId, kind: card.kind)
        ZStack {
            ForEach((0..<min(depth, 3)).reversed(), id: \.self) { index in
                shape.fill(Color(nsColor: .windowBackgroundColor))
                    .overlay {
                        if index == 0 {
                            VStack(spacing: 0) {
                                Text(card.customTitle ?? card.kind.localizedLabel)
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                                    .padding(.horizontal, 7)
                                    .frame(maxWidth: .infinity, minHeight: 22, alignment: .leading)
                                    .background(LinearGradient(colors: colors, startPoint: .top, endPoint: .bottom))
                                if card.kind == .text || card.kind == .link {
                                    Text(verbatim: String(card.previewText.prefix(80)))
                                        .font(.system(size: 10))
                                        .lineLimit(3)
                                        .padding(7)
                                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                                } else {
                                    Image(systemName: card.kind.symbolName)
                                        .font(.system(size: 22))
                                        .foregroundStyle(.secondary)
                                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                                }
                            }
                            .clipShape(shape)
                        }
                    }
                    .overlay(shape.strokeBorder(index == 0 ? Color.accentColor : Color.primary.opacity(0.18),
                                                lineWidth: index == 0 ? 1.5 : 0.6))
                    .frame(width: 82, height: 78)
                    .shadow(color: .black.opacity(0.19), radius: 3, y: 2)
                    .offset(x: CGFloat(index) * 5, y: CGFloat(index) * 5)
            }
        }
        .padding(18)
    }
}

struct CardDragSource: NSViewRepresentable {
    let card: CardSummary
    let model: PanelViewModel
    let pageVersion: UInt64
    let menu: () -> NSMenu
    var titleFrame: CGRect = .zero

    private func interactionCheck() -> @MainActor () -> Bool {
        model.cardInteractionCheck(id: card.id, version: pageVersion)
    }

    static func pasteboardItems(
        from items: [NSPasteboardItem],
        card: CardSummary,
        plain: Bool,
        allowsInternalOnly: Bool,
        isBatch: Bool = false
    ) -> (items: [NSPasteboardItem], isInternalOnly: Bool) {
        if let first = items.first {
            first.setString(card.id, forType: .pasteCardID)
            return (items, false)
        }
        guard allowsInternalOnly, !plain, isBatch || card.kind == .files else { return ([], false) }
        let internalItem = NSPasteboardItem()
        internalItem.setString(card.id, forType: .pasteCardID)
        return ([internalItem], true)
    }

    func makeNSView(context: Context) -> SourceView { SourceView() }
    func updateNSView(_ view: SourceView, context: Context) { view.card = self }

    final class SourceView: NSView, NSDraggingSource {
        private struct Press {
            let event: NSEvent
            let editsTitle: Bool
            let id: String
            let ids: [String]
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
            if !card.model.isSelected(card.card.id) { card.model.selectCard(card.card.id) }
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
            let model = card.model
            let id = card.card.id
            // Only a title press on an already selected card can start editing.
            let point = convert(event.locationInWindow, from: nil)
            let editsTitle = model.multipleSelection == nil && model.isSelected(id)
                && event.modifierFlags.shortcutFlags.isEmpty
                && card.titleFrame.contains(CGPoint(x: point.x, y: bounds.height - point.y))
            // Defer modified clicks until release. Both Shift and Command
            // can also be configured as the plain-text drag/double-click key.
            if event.modifierFlags.isDisjoint(with: [.command, .shift]), !model.isSelected(id) {
                model.selectCard(id)
            }
            down = Press(event: event, editsTitle: editsTitle, id: id, ids: model.selectedCardIDs, isCurrent: isCurrent)
            leftDeck = false
        }
        override func mouseUp(with event: NSEvent) {
            preparing?.cancel()
            preparing = nil
            defer { down = nil }
            guard let press = down, let card = currentCard(for: press) else { return }
            let flags = press.event.modifierFlags
            let plain = card.model.isPlainTextShortcut(flags)
            if event.clickCount == 2 && (plain || flags.isDisjoint(with: [.command, .shift])) {
                card.model.selectCard(press.id)
                card.model.pasteCard(id: press.id, plainText: plain)
            } else {
                card.model.selectCard(press.id, extending: flags.contains(.shift), toggling: flags.contains(.command))
                if press.editsTitle, event.clickCount == 1 {
                    card.model.beginCardRename(id: press.id)
                }
            }
        }
        private func currentCard(for press: Press) -> CardDragSource? {
            guard window?.isVisible == true, card?.card.id == press.id,
                  card?.model.selectedCardIDs == press.ids, press.isCurrent() else { return nil }
            return card
        }
        override func mouseDragged(with event: NSEvent) {
            guard let press = down, let card = currentCard(for: press) else { return }
            let a = press.event.locationInWindow
            let b = event.locationInWindow
            guard hypot(a.x - b.x, a.y - b.y) >= 4 else { return }
            let plain = card.model.isPlainTextShortcut(press.event.modifierFlags) || card.model.isPlainTextShortcut(event.modifierFlags)
            down = nil
            if !press.ids.contains(press.id) {
                card.model.selectCard(press.id, toggling: !plain && press.event.modifierFlags.contains(.command))
            }
            let drag = Press(event: press.event, editsTitle: false, id: press.id, ids: card.model.selectedCardIDs,
                             isCurrent: press.isCurrent)
            preparing = Task { [weak self] in
                do {
                    let payload = try await card.model.dataSource.dragPayload(ids: drag.ids, plain: plain)
                    guard !Task.isCancelled, let self, let current = currentCard(for: drag) else { return }
                    let items = prepareDrag(payload, card: current, plain: plain, ids: drag.ids)
                    guard !items.isEmpty else { return }
                    beginDraggingSession(
                        with: draggingItems(items, card: current.card, event: press.event), event: press.event, source: self)
                } catch {
                    guard !Task.isCancelled, let current = self?.currentCard(for: drag) else { return }
                    current.model.presentHUD(.readFailed)
                }
            }
        }

        func prepareDrag(_ payload: PasteboardPayload, card: CardDragSource, plain: Bool,
                         ids: [String]? = nil) -> [NSPasteboardItem] {
            let prepared = CardDragSource.pasteboardItems(
                from: payload.items,
                card: card.card,
                plain: plain,
                allowsInternalOnly: !card.model.pinboards.isEmpty, isBatch: (ids?.count ?? 0) > 1
            )
            guard !prepared.items.isEmpty else {
                card.model.presentHUD(plain && card.card.kind == .image ? .noPlainText : .missingDragFiles)
                return []
            }
            dragPayload = payload
            isInternalOnlySession = prepared.isInternalOnly
            card.model.dragCoordinator.beginDrag(cardID: card.card.id, source: self, cardIDs: ids)
            return prepared.items
        }

        private func draggingItems(_ items: [NSPasteboardItem], card: CardSummary, event: NSEvent)
            -> [NSDraggingItem]
        {
            let count = self.card?.model.dragCoordinator.draggingCardIDs.count ?? 1
            let point = convert(event.locationInWindow, from: nil)
            var frame = NSRect(origin: point, size: NSSize(width: 32, height: 32))
            var icon = NSImage(systemSymbolName: card.kind.symbolName, accessibilityDescription: nil)
            if count > 1 {
                let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                let renderer = ImageRenderer(content: CardDragStack(card: card, depth: count)
                    .environment(\.colorScheme, dark ? .dark : .light))
                renderer.scale = window?.backingScaleFactor ?? 2
                if let stack = renderer.nsImage {
                    icon = stack
                    frame = NSRect(origin: CGPoint(x: point.x - 27, y: point.y - stack.size.height + 27), size: stack.size)
                }
            }
            return items.enumerated().map { index, writer in
                let item = NSDraggingItem(pasteboardWriter: writer)
                item.setDraggingFrame(frame, contents: index == 0 || count == 1 ? icon : nil)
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
