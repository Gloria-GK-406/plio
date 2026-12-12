import PasteCoreBridge
import SwiftUI

private struct StripPosition: Equatable {
    struct Row: Hashable {
        let id: String
        let updatedAt: Int64
    }

    let rows: [Row]
    let target: ScrollTarget?

    // Preserve a stable card's screen position, even when multiple copies
    // reorder a block between renders. A copied card keeps its ID but changes date.
    func restoringOffset(from previous: Self, x: CGFloat) -> CGFloat? {
        guard x > DeckCardStrip.inset, !rows.isEmpty else { return nil }
        let stride = GlassCardView.size + DeckCardStrip.spacing
        let first = Int(((x - DeckCardStrip.inset) / stride).rounded(.up))
        let indices = Dictionary(uniqueKeysWithValues: rows.enumerated().map { ($1, $0) })
        let candidates = previous.rows.indices
        let unchanged = { (index: Int) in indices[previous.rows[index]] != nil }
        let anchor = candidates.dropFirst(first).first(where: unchanged)
            ?? candidates.prefix(first).reversed().first(where: unchanged)
        guard let old = anchor, let new = indices[previous.rows[old]], new != old else { return nil }
        return x + CGFloat(new - old) * stride
    }
}

struct DeckCardStrip: View {
    nonisolated static let spacing: CGFloat = 14
    nonisolated static let inset: CGFloat = 16

    let viewModel: PanelViewModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var scrollPosition = ScrollPosition()
    @State private var contentX: CGFloat = 0

    var body: some View {
        let cards = viewModel.deckCards
        let position = StripPosition(
            rows: cards.map { .init(id: $0.id, updatedAt: $0.updatedAt) },
            target: viewModel.scrollTarget
        )
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: Self.spacing) {
                    ForEach(cards.enumerated(), id: \.element.id) { index, card in
                        cardView(card, at: index)
                            .id(card.id)
                            .transition(transition(for: card.id))
                            .zIndex(viewModel.arrivals.active[card.id].map { Double($0.nonce) } ?? 0)
                            .onAppear { viewModel.loadMoreIfNeeded(nearCardID: card.id) }
                            .onDisappear { viewModel.cardDisappeared(id: card.id) }
                    }
                }
                .animation(reduceMotion ? nil : .spring(duration: 0.34, bounce: 0.14), value: viewModel.arrivals.revision)
                .padding(.horizontal, Self.inset)
                .padding(.top, 8)
                .padding(.bottom, 10)
            }
            .scrollPosition($scrollPosition)
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                geometry.contentOffset.x - geometry.contentInsets.leading
            } action: { _, x in
                contentX = x
            }
            .onChange(of: position) { previous, next in
                if previous.target != next.target, let target = next.target {
                    if target.cardID == next.rows.first?.id {
                        // The first card may still be outside the lazy stack's
                        // mounted range. Its leading offset is always known.
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.30)) {
                            scrollPosition.scrollTo(x: 0)
                        }
                    } else {
                        withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) {
                            proxy.scrollTo(target.cardID, anchor: .center)
                        }
                    }
                } else if let x = next.restoringOffset(from: previous, x: contentX) {
                    scrollPosition.scrollTo(x: x)
                }
            }
        }
    }

    private func transition(for cardID: String) -> AnyTransition {
        guard !reduceMotion, viewModel.arrivals.active[cardID] != nil else { return .identity }
        return .asymmetric(insertion: .scale(scale: 0.90).combined(with: .opacity).combined(with: .offset(y: 10)),
                           removal: .identity)
    }

    private func cardView(_ card: CardSummary, at index: Int) -> some View {
        let staggerDelay = Double(min(index, 10)) * 0.018
        return GlassCardView(
            card: card,
            arrival: viewModel.arrivals.active[card.id],
            shortcutNumber: index < 9 ? index + 1 : nil,
            showShortcutNumber: viewModel.isCommandPressed,
            isPlainTextMode: viewModel.isPlainTextModifierPressed,
            isPlainTextShortcut: viewModel.isPlainTextShortcut,
            isSelected: viewModel.focusState.selectedCardID == card.id,
            dataSource: viewModel.dataSource,
            appIcons: viewModel.appIcons,
            imageCache: viewModel.imageCache,
            iconRevision: viewModel.iconRevision,
            onSelect: { viewModel.dispatch(.selectCard(id: card.id)) },
            onPaste: { plain in viewModel.pasteCard(id: card.id, plainText: plain) },
            onPreview: { viewModel.dispatch(.requestPreview(cardID: card.id)) },
            onOpenLink: { viewModel.openLink(cardID: card.id) },
            onRevealInFinder: { viewModel.revealInFinder(cardID: card.id) },
            onDelete: { viewModel.dispatch(.deleteCard(cardID: card.id)) },
            visible: viewModel.focusState.isVisible,
            isRevealed: viewModel.isDeckRevealed,
            revealDelay: staggerDelay,
            onDragOutside: viewModel.onDragOutside,
            onMissing: { viewModel.presentHUD(HUDNotice(message: card.kind == .files ? "文件已失效" : "无法读取该条记录")) },
            onNoPlainText: { viewModel.presentHUD(.noPlainText) },
            fileStatus: card.kind == .files ? viewModel.fileStatus(for: card.id) : nil
        )
    }
}
