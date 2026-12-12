import PasteCoreBridge

/// The identity, order and cursor of the cards on screen always come from one read.
struct DeckPage {
    let deck: DeckSelection
    let scope: QueryScope
    let version: UInt64
    let filtered: Bool
    var cards: [CardSummary]
    var cursor: CardCursor?
    private(set) var loadedCount: Int

    var emptyState: PanelEmptyState {
        guard cards.isEmpty else { return .none }
        return filtered ? .noSearchResults : .noHistory
    }

    init(deck: DeckSelection, scope: QueryScope, version: UInt64, filtered: Bool, result: CardPage) {
        self.deck = deck
        self.scope = scope
        self.version = version
        self.filtered = filtered
        cards = result.items
        cursor = result.nextCursor
        loadedCount = result.items.count
    }

    mutating func append(_ result: CardPage) {
        let existing = Set(cards.map(\.id))
        cards.append(contentsOf: result.items.filter { !existing.contains($0.id) })
        loadedCount = cards.count
        cursor = result.nextCursor
    }
}

/// One command describes both the immediate UI change and the durable operation.
/// Only a successful receipt may create or delete a board.
enum PanelEdit: Sendable {
    case create(name: String, color: PinboardColor, pinCardIDs: [String])
    case batch(ids: [String], action: CardBatchAction)
    case update(id: String, name: String?, color: PinboardColor?)
    case deleteBoard(id: String, confirmed: Bool)
    case orderBoards([String])
    case pin(boardID: String, cardID: String)
    case move(boardID: String, cardID: String, toIndex: UInt32)
    case rename(id: String, title: String?)
    case removeReference(id: String, boardID: String?, requireRetained: Bool)
    case deletePermanently(id: String)

    var addsReference: Bool {
        switch self {
        case .pin: true
        case let .create(_, _, ids): !ids.isEmpty
        case let .batch(_, .setPinboards(add, _, _)): !add.isEmpty
        default: false
        }
    }

    enum Receipt: Sendable {
        case applied
        case board(Pinboard)
        case needsConfirmation(Pinboard)
        case pinned(added: Bool)
        case renamed(String?)
    }

    func save(using source: any PanelDataSource) async throws -> Receipt {
        switch self {
        case let .create(name, color, ids):
            return .board(try await source.createPinboard(name: name, color: color, pinCardIDs: ids))
        case let .batch(ids, action):
            let changed = try await source.applyCardBatch(ids: ids, action: action)
            if case .setPinboards = action { return .pinned(added: changed) }
        case let .update(id, name, color):
            return .board(try await source.updatePinboard(id: id, name: name, color: color))
        case let .deleteBoard(id, confirmed):
            if confirmed {
                try await source.deletePinboard(id: id)
            } else if case let .notEmpty(board) = try await source.deletePinboardIfEmpty(id: id) {
                return .needsConfirmation(board)
            }
        case let .orderBoards(ids):
            try await source.reorderPinboards(ids: ids)
        case let .pin(boardID, cardID):
            return .pinned(added: try await source.pinItem(pinboardId: boardID, itemId: cardID))
        case let .move(boardID, cardID, index):
            try await source.movePinboardItem(pinboardId: boardID, itemId: cardID, toIndex: index)
        case let .rename(id, title):
            return .renamed(try await source.renameItem(id: id, title: title).customTitle)
        case let .removeReference(id, boardID, requireRetained):
            try await source.removeItemReference(itemId: id, pinboardId: boardID, requireRetained: requireRetained)
        case let .deletePermanently(id):
            try await source.deleteItemPermanently(id: id)
        }
        return .applied
    }
}

struct PanelContent {
    var pinboards: [Pinboard] = []
    var page: DeckPage?

    mutating func apply(_ edit: PanelEdit, receipt: PanelEdit.Receipt? = nil) {
        switch edit {
        case let .create(_, _, ids):
            guard case let .board(board) = receipt else { return }
            pinboards.append(board)
            if var page, !ids.isEmpty {
                let pinned = Set(ids)
                for index in page.cards.indices where pinned.contains(page.cards[index].id) {
                    page.cards[index].pinboardIds.append(board.id)
                }
                self.page = page
            }
        case let .batch(ids, action):
            applyBatch(ids, action)
        case let .update(id, name, color):
            guard let index = pinboards.firstIndex(where: { $0.id == id }) else { return }
            if case let .board(board) = receipt {
                pinboards[index] = board
            } else {
                if let name { pinboards[index].name = name }
                if let color { pinboards[index].color = color }
            }
        case let .deleteBoard(id, _):
            if case .applied = receipt {
                removeBoard(id)
            } else if case let .needsConfirmation(board) = receipt,
                      let index = pinboards.firstIndex(where: { $0.id == id }) {
                pinboards[index] = board
            }
        case let .orderBoards(ids):
            let byID = Dictionary(uniqueKeysWithValues: pinboards.map { ($0.id, $0) })
            guard ids.count == byID.count, Set(ids) == Set(byID.keys) else { return }
            pinboards = ids.compactMap { byID[$0] }
            for index in pinboards.indices { pinboards[index].position = Int64(index) }
        case let .pin(boardID, cardID):
            updateMembership(boardID: boardID, cardID: cardID, pinned: true)
        case let .move(boardID, cardID, toIndex):
            guard page?.scope == .pinboard(id: boardID), let from = cardIndex(cardID),
                  let card = page?.cards.remove(at: from) else { return }
            let target = min(Int(toIndex), page?.cards.count ?? 0)
            page?.cards.insert(card, at: target)
            page?.cursor = nil
        case let .rename(id, title):
            guard let index = cardIndex(id) else { return }
            if case let .renamed(saved) = receipt { page?.cards[index].customTitle = saved }
            else { page?.cards[index].customTitle = title }
        case let .removeReference(id, boardID, _):
            if let boardID {
                updateMembership(boardID: boardID, cardID: id, pinned: false)
            } else if let index = cardIndex(id) {
                page?.cards.remove(at: index)
            }
        case let .deletePermanently(id):
            guard let index = cardIndex(id), let removed = page?.cards.remove(at: index) else { return }
            for boardID in removed.pinboardIds { adjustCount(boardID, adding: false) }
        }
    }

    private mutating func applyBatch(_ ids: [String], _ action: CardBatchAction) {
        guard var page else { return }
        let selected = Set(ids)
        switch action {
        case let .setPinboards(add, remove, _):
            let removing = Set(remove)
            for index in page.cards.indices where selected.contains(page.cards[index].id) {
                var card = page.cards[index]
                for board in add where !card.pinboardIds.contains(board) {
                    adjustCount(board, adding: true)
                    card.pinboardIds.append(board)
                }
                for board in card.pinboardIds where removing.contains(board) {
                    adjustCount(board, adding: false)
                }
                card.pinboardIds.removeAll(where: removing.contains)
                page.cards[index] = card
            }
            page.cards.removeAll { card in
                guard selected.contains(card.id) else { return false }
                if case let .pinboard(id) = page.scope { return !card.pinboardIds.contains(id) }
                return !card.inHistory && card.pinboardIds.isEmpty
            }
        case .removeFromHistory:
            page.cards.removeAll { selected.contains($0.id) }
        case .deletePermanently:
            for card in page.cards where selected.contains(card.id) {
                for board in card.pinboardIds { adjustCount(board, adding: false) }
            }
            page.cards.removeAll { selected.contains($0.id) }
        case let .move(boardID, toIndex):
            guard page.scope == .pinboard(id: boardID) else { return }
            page.cards = CardSelection.reordered(page.cards, ids: ids, to: Int(toIndex), id: \.id)
            page.cursor = nil
        }
        self.page = page
    }

    private func cardIndex(_ id: String) -> Int? {
        page?.cards.firstIndex { $0.id == id }
    }

    private mutating func adjustCount(_ boardID: String, adding: Bool) {
        guard let index = pinboards.firstIndex(where: { $0.id == boardID }) else { return }
        if adding { pinboards[index].itemCount += 1 }
        else if pinboards[index].itemCount > 0 { pinboards[index].itemCount -= 1 }
    }

    private mutating func updateMembership(boardID: String, cardID: String, pinned: Bool) {
        guard let index = cardIndex(cardID), var card = page?.cards[index] else { return }
        let wasPinned = card.pinboardIds.contains(boardID)
        if wasPinned != pinned { adjustCount(boardID, adding: pinned) }
        if pinned {
            if !wasPinned { card.pinboardIds.append(boardID) }
        } else {
            card.pinboardIds.removeAll { $0 == boardID }
            if page?.scope == .pinboard(id: boardID) || (!card.inHistory && card.pinboardIds.isEmpty) {
                page?.cards.remove(at: index)
                return
            }
        }
        page?.cards[index] = card
    }

    private mutating func removeBoard(_ boardID: String) {
        pinboards.removeAll { $0.id == boardID }
        guard var page else { return }
        for index in page.cards.indices {
            page.cards[index].pinboardIds.removeAll { $0 == boardID }
        }
        page.cards.removeAll { !$0.inHistory && $0.pinboardIds.isEmpty }
        self.page = page
    }
}
