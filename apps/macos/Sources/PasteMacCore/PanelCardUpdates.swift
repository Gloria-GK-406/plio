import PasteCoreBridge

extension CardSummary {
    // Capture/paste order and payload changes advance independently.
    var freshness: (Int64, Int64) { (updatedAt, contentRevision) }
}

extension Array where Element == CardSummary {
    mutating func applyEditedCard(_ saved: CardSummary) {
        guard let index = firstIndex(where: { $0.id == saved.id }),
              self[index].freshness < saved.freshness else { return }
        self[index] = saved
    }
}

/// Events waiting for a snapshot of the current filter. A newer reload can cancel
/// its predecessor, but only a committed page consumes the accumulated events.
struct PanelCardUpdates {
    private enum Change {
        case capture(Int64, titleMatched: Bool)
        case silent
    }

    enum HistoryChange { case refresh, invalidatedDraft }
    var historyChange: HistoryChange?
    var historyChanged: Bool { historyChange != nil }
    private var changes: [String: Change] = [:]

    mutating func record(_ card: CardSummary, cause: ItemUpdateCause, query: String?) {
        switch cause {
        case .capture:
            if case let .capture(time, _) = changes[card.id], time > card.updatedAt { return }
            changes[card.id] = .capture(card.updatedAt, titleMatched: card.linkTitleMatches(query))
        case .linkMetadata:
            // An enrichment delivered before the capture query finishes must not
            // discard the copy that initiated it.
            if changes[card.id] == nil { changes[card.id] = .silent }
        }
    }

    mutating func silenceCaptures() {
        changes = changes.mapValues { _ in .silent }
    }

    mutating func remove(id: String) {
        changes[id] = nil
    }

    func queryLimit(loaded: Int, minimum: UInt32) -> UInt32 {
        // One snapshot covers even a burst displacing the very last loaded row.
        max(minimum, UInt32(clamping: loaded + changes.count))
    }

    struct Snapshot {
        let page: CardPage
        var verifiedPreviewID: String?
    }

    static func fetch(_ filter: QueryFilter, from source: any PanelDataSource, previewID: String?) async -> Result<Snapshot, Error> {
        do {
            try Task.checkCancellation()
            var snapshot = Snapshot(page: try await source.queryCards(filter: filter))
            try Task.checkCancellation()
            if let previewID, !snapshot.page.items.contains(where: { $0.id == previewID }) {
                if await isInScope(previewID, scope: filter.scope, source: source) {
                    snapshot.verifiedPreviewID = previewID
                }
            }
            return .success(snapshot)
        } catch {
            return .failure(error)
        }
    }

    // A global detail can survive removal from a pinboard. For a filtered
    // board verify membership in its own unfiltered, manually ordered pages.
    private static func isInScope(_ id: String, scope: QueryScope, source: any PanelDataSource) async -> Bool {
        if case .all = scope { return (try? await source.loadItemDetail(id: id)) != nil }
        var filter = QueryFilter(scope: scope)
        repeat {
            guard !Task.isCancelled, let page = try? await source.queryCards(filter: filter) else { return false }
            if page.items.contains(where: { $0.id == id }) { return true }
            filter.cursor = page.nextCursor
        } while filter.cursor != nil
        return false
    }

    func captures(in page: CardPage, previous: [CardSummary], limit: Int) -> [MatchedCapture] {
        guard !changes.isEmpty else { return [] }
        let previousDates = Dictionary(uniqueKeysWithValues: previous.map { ($0.id, $0.updatedAt) })
        let titleOnly = Set(page.titleOnlyHitIds)
        // Query order determines the latest matching copy. Lookahead rows
        // beyond the displayed page must not receive an arrival effect.
        return page.items.prefix(limit).compactMap { card in
            guard case let .capture(time, titleMatched) = changes[card.id], time == card.updatedAt else { return nil }
            // A worker may have completed between the copy and this query.
            if !titleMatched && titleOnly.contains(card.id) { return nil }
            guard let previous = previousDates[card.id] else { return (card.id, .inserted) }
            return time > previous ? (card.id, .bumped) : nil
        }
    }
}

private extension CardSummary {
    func linkTitleMatches(_ query: String?) -> Bool {
        guard let query, case let .link(_, _, title?, _) = metadata else { return false }
        return title.lowercased().contains(query.lowercased())
    }
}

extension CardPage {
    /// Discard unused lookahead so non-matching events don't cause implicit
    /// pagination. A row that's still being read can extend the window.
    func keepingWindow(scope: QueryScope, limit: Int, retaining ids: @autoclosure () -> Set<String>) -> CardPage {
        // A summary has no manual position. Keep SQLite’s pinboard cursor intact.
        if case .pinboard = scope { return self }
        guard items.count > limit else { return self }
        let retained = ids()
        let last = items[limit...].lastIndex { retained.contains($0.id) } ?? (limit - 1)
        guard last < items.count - 1 else { return self }
        let tail = items[last]
        let prefix = Array(items[...last])
        let titleOnly = Set(titleOnlyHitIds)
        return CardPage(items: prefix, nextCursor: .recent(updatedAt: tail.updatedAt, id: tail.id),
                        titleOnlyHitIds: prefix.compactMap { titleOnly.contains($0.id) ? $0.id : nil })
    }
}

extension CardCursor {
    func mayPrecede(_ card: CardSummary) -> Bool {
        switch self {
        case let .recent(updatedAt, id):
            (card.updatedAt, card.id) < (updatedAt, id)
        case .pinboard:
            // Only SQLite knows the manual position. A newly matching image
            // can displace a selected row regardless of its timestamp.
            true
        }
    }
}
