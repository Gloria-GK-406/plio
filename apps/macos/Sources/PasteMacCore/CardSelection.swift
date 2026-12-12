import PasteCoreBridge

/// The focused card remains the keyboard/preview target. The ordered IDs are
/// the payload order, independent of later changes to history or pagination.
struct CardSelection: Equatable {
    let ids: [String]
    let members: Set<String>
    let anchor: String
    let focus: String

    init(_ ids: [String], anchor: String, focus: String) {
        self.ids = ids
        self.members = Set(ids)
        self.anchor = anchor
        self.focus = focus
    }

    init(_ id: String) { self.init([id], anchor: id, focus: id) }

    func toggling(_ id: String) -> Self {
        if members.contains(id) {
            let remaining = ids.filter { $0 != id }
            guard let next = remaining.last else { return self }
            return Self(remaining, anchor: next, focus: next)
        }
        return Self(ids + [id], anchor: id, focus: id)
    }

    func extending(to id: String, in order: [String]) -> Self {
        guard let start = order.firstIndex(of: anchor), let end = order.firstIndex(of: id) else { return self }
        return Self(Array(order[min(start, end)...max(start, end)]), anchor: anchor, focus: id)
    }

    static func reordered<T>(_ cards: [T], ids: [String], to index: Int, id: (T) -> String) -> [T] {
        let moving = Set(ids)
        let selected = Dictionary(uniqueKeysWithValues: cards.filter { moving.contains(id($0)) }.map { (id($0), $0) })
        guard selected.count == ids.count else { return cards }
        var result = cards.filter { !moving.contains(id($0)) }
        result.insert(contentsOf: ids.compactMap { selected[$0] }, at: min(max(0, index), result.count))
        return result
    }

    func retaining(_ available: Set<String>) -> Self? {
        guard !members.isSubset(of: available) else { return self }
        let kept = ids.filter(available.contains)
        guard let last = kept.last else { return nil }
        let next = available.contains(focus) ? focus : last
        return Self(kept, anchor: available.contains(anchor) ? anchor : next, focus: next)
    }
}

extension PanelViewModel {
    var selectedCardIDs: [String] {
        multipleSelection?.ids ?? focusState.selectedCardID.map { [$0] } ?? []
    }

    func isSelected(_ id: String) -> Bool {
        multipleSelection?.members.contains(id) ?? (focusState.selectedCardID == id)
    }

    func selectCard(_ id: String, extending: Bool = false, toggling: Bool = false) {
        guard focusState.acceptsDeckSwitch, isCurrentPageReady, cards.contains(where: { $0.id == id }) else { return }
        let base = multipleSelection ?? CardSelection(focusState.selectedCardID ?? id)
        if extending {
            applySelection(base.extending(to: id, in: cards.map(\.id)))
        } else if toggling {
            applySelection(base.toggling(id))
        } else {
            applySelection(CardSelection(id))
        }
    }

    func selectAllCards() {
        guard focusState.acceptsDeckSwitch, isCurrentPageReady,
              let first = cards.first, let last = cards.last else { return }
        applySelection(CardSelection(cards.map(\.id), anchor: first.id, focus: last.id))
    }

    func extendSelection(delta: Int) {
        guard focusState.acceptsDeckSwitch, isCurrentPageReady, !cards.isEmpty else { return }
        let current = cards.firstIndex { $0.id == focusState.selectedCardID } ?? 0
        let index = min(max(0, current + delta), cards.count - 1)
        selectCard(cards[index].id, extending: true)
        scrollToSelection(cards[index].id)
    }

    private func applySelection(_ selection: CardSelection) {
        dispatch(.selectCard(id: selection.focus))
        if selection.ids.count > 1 { multipleSelection = selection }
    }

    func collapseSelection() {
        guard focusState.acceptsDeckSwitch, let multipleSelection else { return }
        dispatch(.selectCard(id: multipleSelection.focus))
        scrollToSelection(multipleSelection.focus)
    }

    func selectedCards(matching ids: [String]) -> [CardSummary]? {
        guard isCurrentPageReady, focusState.acceptsDeckSwitch, !ids.isEmpty, selectedCardIDs == ids else { return nil }
        let byID = Dictionary(uniqueKeysWithValues: cards.map { ($0.id, $0) })
        let result = ids.compactMap { byID[$0] }
        return result.count == ids.count ? result : nil
    }
}

extension PanelViewModel {
    func openBatchPinboardDraft() {
        guard let selection = multipleSelection else { return }
        var draft = PinboardDraft()
        draft.pinCardIDs = selection.ids
        dispatch(.openModal(.createPinboard(pinCardID: nil, draft: draft)))
    }

    func removeSelectedCards(permanently: Bool = false) {
        guard let ids = multipleSelection?.ids, let selected = selectedCards(matching: ids) else { return }
        if permanently {
            dispatch(.openModal(.batch(.confirm(ids: ids, action: .deletePermanently))))
            return
        }
        switch currentQueryFilter.scope {
        case .all: return
        case .history:
            let retained = selected.filter { !$0.pinboardIds.isEmpty }.map(\.id)
            submitBatch(ids: ids, action: .removeFromHistory(requireRetained: retained))
        case let .pinboard(id):
            updateMemberships(ids: ids, add: [], remove: [id])
        }
    }

    func updateMemberships(ids: [String], add: [String], remove: [String]) {
        guard let selected = selectedCards(matching: ids), !add.isEmpty || !remove.isEmpty else { return }
        let removing = Set(remove)
        let retained = selected.filter { card in
            card.inHistory || !add.isEmpty || card.pinboardIds.contains { !removing.contains($0) }
        }.map(\.id)
        let action = CardBatchAction.setPinboards(addTo: add, removeFrom: remove, requireRetained: retained)
        if retained.count != selected.count {
            dispatch(.openModal(.batch(.confirm(ids: ids, action: action))))
        } else {
            submitBatch(ids: ids, action: action)
        }
    }
}
