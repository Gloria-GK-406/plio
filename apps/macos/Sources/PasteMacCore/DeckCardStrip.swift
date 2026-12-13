import PasteCoreBridge
import SwiftUI

private struct StripPosition: Equatable {
    struct Row: Hashable {
        let id: String
        let updatedAt: Int64
    }

    let rows: [Row]
    let target: ScrollTarget?
    let stride: CGFloat

    // Preserve a stable card's screen position, even when multiple copies
    // reorder a block between renders. A copied card keeps its ID but changes date.
    func restoringOffset(from previous: Self, x: CGFloat) -> CGFloat? {
        guard x > DeckCardStrip.inset, !rows.isEmpty else { return nil }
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
    let page: DeckPage
    let layout: DeckCardLayout
    @State private var geometryOwner = UUID()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var scrollPosition = ScrollPosition()
    @State private var contentX: CGFloat = 0

    var body: some View {
        let current = page.deck == viewModel.activeDeck
        let snapshot = current ? viewModel.deckCards : page.cards
        let reordering = current && viewModel.canReorderActivePinboard
        let cards = reordering ? viewModel.dragCoordinator.displayedCards(snapshot, id: \.id) : snapshot
        let position = StripPosition(
            rows: cards.map { .init(id: $0.id, updatedAt: $0.updatedAt) },
            target: viewModel.scrollTarget,
            stride: layout.side + Self.spacing
        )
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: Self.spacing) {
                    ForEach(cards.enumerated(), id: \.element.id) { index, card in
                        cardRow(card: card, index: index)
                            .transition(transition(for: card.id))
                            .zIndex(viewModel.arrivals.active[card.id].map { Double($0.nonce) } ?? 0)
                    }
                }
                .animation(reduceMotion ? nil : .spring(duration: 0.34, bounce: 0.14), value: viewModel.arrivals.revision)
                .animation(
                    reduceMotion ? nil : .spring(duration: 0.26, bounce: 0.10),
                    value: viewModel.dragCoordinator.reorderTargetIndex
                )
                .scrollTargetLayout()
                .padding(.horizontal, Self.inset)
                .padding(.top, 8)
                .padding(.bottom, 10)
            }
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("deck")) } action: { rect in
                viewModel.dragCoordinator.updateCardStripViewport(rect, owner: geometryOwner)
            }
            .scrollPosition($scrollPosition)
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                geometry.contentOffset.x - geometry.contentInsets.leading
            } action: { _, x in
                contentX = x
            }
            .onChange(of: position) { previous, next in
                restoreScroll(from: previous, to: next, proxy: proxy, reordering: reordering)
            }
        }
        .onAppear {
            viewModel.dragCoordinator.activateCardOwner(geometryOwner)
        }
        .onDisappear {
            viewModel.dragCoordinator.clearCardOwner(geometryOwner)
        }
    }

    private func restoreScroll(from previous: StripPosition, to next: StripPosition,
                               proxy: ScrollViewProxy, reordering: Bool) {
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
        } else {
            preservePosition(from: previous, to: next, reordering: reordering)
        }
    }

    // Wheel scrolling can leave the selection well outside the visible cards.
    // Anchor by ID because lazy stacks estimate the widths of unmounted rows.
    private func restoreViewport() {
        let drag = viewModel.dragCoordinator
        guard let viewport = drag.cardStripViewport else { return }
        let visible = drag.cardFrames.filter { viewport.intersects($0.value) }
        if let selected = viewModel.focusState.selectedCardID, visible[selected] != nil {
            scrollPosition.scrollTo(id: selected, anchor: .center)
        } else if let nearest = visible.min(by: { abs($0.value.midX - viewport.midX) < abs($1.value.midX - viewport.midX) }) {
            scrollPosition.scrollTo(id: nearest.key, anchor: .center)
        }
    }

    private func preservePosition(from previous: StripPosition, to next: StripPosition, reordering: Bool) {
        if previous.stride != next.stride {
            restoreViewport()
        } else if !reordering, let x = next.restoringOffset(from: previous, x: contentX) {
            scrollPosition.scrollTo(x: x)
        }
    }

    private func transition(for cardID: String) -> AnyTransition {
        guard !reduceMotion else { return .identity }
        let insertion: AnyTransition = viewModel.arrivals.active[cardID] == nil
            ? .identity
            : .scale(scale: 0.90).combined(with: .opacity).combined(with: .offset(y: 10))
        return .asymmetric(insertion: insertion, removal: .scale(scale: 0.94).combined(with: .opacity))
    }

    private func cardRow(card: CardSummary, index: Int) -> some View {
        let staggerDelay = Double(min(index, 10)) * 0.018
        return GlassCardView(
            layout: layout,
            card: card,
            pageVersion: page.version,
            model: viewModel,
            arrival: viewModel.arrivals.active[card.id],
            shortcutNumber: index < 9 ? index + 1 : nil,
            revealDelay: staggerDelay,
            fileStatus: card.kind == .files ? viewModel.fileStatus(for: card.id) : nil
        )
        .modalAnchor(.card(card.id))
        .onGeometryChange(for: CardSlotGeometry.self) { [index] proxy in
            CardSlotGeometry(slotIndex: index, frame: proxy.frame(in: .named("deck")))
        } action: { slot in
            viewModel.dragCoordinator.updateCardSlot(slot, for: card.id, owner: geometryOwner)
        }
        .id(card.id)
        .onAppear {
            if page.version == viewModel.displayedPage?.version {
                viewModel.loadMoreIfNeeded(nearCardID: card.id)
            }
        }
        .onDisappear {
            viewModel.cardDisappeared(id: card.id)
            viewModel.dragCoordinator.updateCardSlot(nil, for: card.id, owner: geometryOwner)
        }
    }
}
