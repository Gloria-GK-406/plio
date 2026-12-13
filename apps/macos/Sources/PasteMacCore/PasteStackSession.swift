import Foundation
import Observation
import PasteCoreBridge

/// Position identity belongs to a copy, independent of the deduplicated history card.
@MainActor @Observable
final class PasteStackSession {
    enum Phase { case closed, running, paused, completed }

    struct Entry: Identifiable {
        enum Content { case preparing, ready(CardSummary), unavailable }
        let id: UInt64
        var content: Content
        var card: CardSummary? {
            if case let .ready(card) = content { card } else { nil }
        }
        var isUnavailable: Bool {
            if case .unavailable = content { true } else { false }
        }
    }

    struct Delivery: Equatable {
        enum Intent { case send, copy }
        let intent: Intent
        let entryIDs: [Entry.ID]
        let cardIDs: [String]
        let plain: Bool
        var entryID: Entry.ID { entryIDs[0] }
        fileprivate let request: UInt64
    }

    private struct Removal {
        var entries: [Entry]
        let index: Int
        let successor: Entry.ID?
    }

    private(set) var phase: Phase = .closed {
        didSet {
            if phase != .running {
                outstandingCaptures.removeAll()
                earlyUpdates.removeAll()
            }
        }
    }
    private(set) var entries: [Entry] = []
    private(set) var delivery: Delivery?
    var copied: Entry.ID? { copiedIDs.first }
    private var undo: Removal?
    private(set) var plain = false
    private(set) var reversal: UInt64 = 0
    private var copiedIDs: [Entry.ID] = []
    var canSendAll: Bool {
        phase == .running && delivery == nil && !entries.isEmpty && entries.allSatisfy { $0.card != nil }
    }

    func togglePlain() {
        guard delivery == nil else { return }
        plain.toggle()
        copiedIDs = []
        didEditQueue()
    }

    func reverse() {
        guard delivery == nil, entries.count > 1 else { return }
        reversal &+= 1
        entries.reverse()
        didEditQueue()
    }

    private struct Feedback {
        let text: String
        let retry: Delivery?
    }

    private var feedback: Feedback?
    var notice: String? {
        get { feedback?.text }
        set { feedback = newValue.map { Feedback(text: $0, retry: nil) } }
    }

    var retryableDelivery: Delivery? {
        guard let retry = feedback?.retry, phase == .running, delivery == nil,
              entries.prefix(retry.entryIDs.count).map(\.id) == retry.entryIDs, retry.plain == plain else { return nil }
        return retry
    }
    @ObservationIgnored var onChange: () -> Void = {}
    @ObservationIgnored private var serial: UInt64 = 0
    @ObservationIgnored private var outstandingCaptures = Set<Entry.ID>()

    // Metadata and edits can both reach the main actor before ingest returns its card ID.
    @ObservationIgnored private var earlyUpdates: [String: CardSummary] = [:]

    private enum Change {
        case edit, linkMetadata

        func merging(_ card: CardSummary, into current: CardSummary?) -> CardSummary {
            guard var current, current.freshness >= card.freshness else { return card }
            if current.freshness > card.freshness { return current }
            // A link fetch for this very edit can finish before the editor receives its receipt.
            if case .edit = self { return card.kind == .link ? current : card }
            current.metadata = card.metadata
            current.thumbnailPath = card.thumbnailPath
            return current
        }
    }

    func updateLink(_ card: CardSummary) {
        guard case .link = card.metadata else { return }
        refresh(card, for: .linkMetadata)
    }

    func applyEdit(_ card: CardSummary) {
        refresh(card, for: .edit)
    }

    private func refresh(_ card: CardSummary, for change: Change) {
        if !outstandingCaptures.isEmpty {
            earlyUpdates[card.id] = change.merging(card, into: earlyUpdates[card.id])
        }
        let positions = Set(references.compactMap { $0.value == card.id ? $0.key : nil })
        guard !positions.isEmpty else { return }
        for i in entries.indices where positions.contains(entries[i].id) {
            let merged = change.merging(card, into: entries[i].card)
            entries[i].content = .ready(merged)
        }
        if var removed = undo {
            for i in removed.entries.indices where positions.contains(removed.entries[i].id) {
                let merged = change.merging(card, into: removed.entries[i].card)
                removed.entries[i].content = .ready(merged)
            }
            undo = removed
        }
        if case .edit = change { invalidateDelivery(of: card.id, positions: positions) }
        onChange()
    }

    var emptyMessage: String? {
        guard entries.isEmpty else { return nil }
        switch phase {
        case .closed: return nil
        case .running: return notice ?? "按 ⌘C 开始收集"
        case .paused: return notice ?? "已暂停收集和粘贴"
        case .completed: return "已发送"
        }
    }

    var isOpen: Bool { phase == .running || phase == .paused }
    var readyCount: Int { entries.count { $0.card != nil } }
    var hasUndo: Bool { undo != nil }
    var canRestore: Bool { hasUndo && delivery == nil }
    var references: [Entry.ID: String] {
        var ids = Dictionary(uniqueKeysWithValues: entries.compactMap { entry in
            entry.card.map { (entry.id, $0.id) }
        })
        for entry in undo?.entries ?? [] { ids[entry.id] = entry.card?.id }
        return ids
    }

    private func nextID() -> UInt64 {
        serial &+= 1
        return serial
    }

    func start() {
        if !isOpen {
            undo = nil
            plain = false
        }
        phase = .running
        notice = nil
        onChange()
    }

    func pause(_ message: String? = nil) {
        guard phase == .running else { return }
        phase = .paused
        entries.removeAll { if case .preparing = $0.content { true } else { false } }
        delivery = nil
        copiedIDs = []
        notice = message
        onChange()
    }

    func end() {
        phase = .closed
        plain = false
        entries = []
        undo = nil
        delivery = nil
        copiedIDs = []
        notice = nil
        onChange()
    }

    func add(_ cards: [CardSummary]) {
        guard !cards.isEmpty else { return }
        if !isOpen {
            phase = .running
            plain = false
            undo = nil
        }
        let added = cards.map { Entry(id: nextID(), content: .ready($0)) }
        entries.append(contentsOf: added)
        notice = nil
        onChange()
    }

    // Even a history-only insertion can replace a deleted ID while paused.
    // Record its order without collecting the item or retaining any content.
    func trackCapture(collecting: Bool) -> Entry.ID? {
        if collecting { return reserve() }
        return phase == .closed ? nil : nextID()
    }

    /// Reserve before decoding so manual additions cannot pass a slow capture.
    func reserve() -> Entry.ID? {
        guard phase == .running else { return nil }
        let id = nextID()
        outstandingCaptures.insert(id)
        entries.append(Entry(id: id, content: .preparing))
        onChange()
        return id
    }

    func resolve(_ id: Entry.ID, result: IngestResult?) {
        if case .inserted(let card) = result {
            retireEarlierCopies(of: card.id, before: id)
        }
        // Removing a placeholder must not suppress a privacy refusal in this run.
        guard outstandingCaptures.remove(id) != nil else { return }
        defer { if outstandingCaptures.isEmpty { earlyUpdates.removeAll() } }
        switch result {
        case .ignored(.sensitive), .ignored(.ignoredApp), .ignored(.paused):
            pause("已暂停收集，请确认后继续")
        default:
            updatePlaceholder(id, result: result)
        }
    }

    private func updatePlaceholder(_ id: Entry.ID, result: IngestResult?) {
        guard let index = entries.firstIndex(where: { $0.id == id }),
              case .preparing = entries[index].content else { return }
        switch result {
        case .inserted(var card), .bumped(var card):
            if let update = earlyUpdates[card.id], update.freshness >= card.freshness { card = update }
            entries[index].content = .ready(card)
            notice = nil
        case .ignored, nil:
            entries.remove(at: index)
            notice = "未能加入此项，请检查队列"
        }
        onChange()
    }

    private func retireEarlierCopies(of cardID: String, before id: Entry.ID) {
        invalidate { $0.id < id && $0.card?.id == cardID }
    }

    func move(_ id: Entry.ID, to destination: Int) {
        guard delivery == nil, let index = entries.firstIndex(where: { $0.id == id }),
              entries.indices.contains(destination), index != destination else { return }
        let entry = entries.remove(at: index)
        entries.insert(entry, at: destination)
        didEditQueue()
    }

    func remove(_ id: Entry.ID) {
        guard delivery == nil, let index = entries.firstIndex(where: { $0.id == id }) else { return }
        take(at: index, sent: false)
    }

    private func take(at index: Int, count: Int = 1, sent: Bool) {
        let range = index..<(index + count)
        let removed = Array(entries[range])
        entries.removeSubrange(range)
        let successor = entries.indices.contains(index) ? entries[index].id : nil
        undo = removed.first?.card == nil ? nil : Removal(entries: removed, index: index, successor: successor)
        if sent && entries.isEmpty { phase = .completed }
        didEditQueue()
    }

    func restore() {
        guard delivery == nil, let undo else { return }
        let next = undo.successor.flatMap { id in entries.firstIndex { $0.id == id } }
        entries.insert(contentsOf: undo.entries, at: next ?? min(undo.index, entries.count))
        self.undo = nil
        if phase == .completed { phase = .running }
        didEditQueue()
    }

    private func didEditQueue() {
        if copied != nil, entries.prefix(copiedIDs.count).map(\.id) != copiedIDs { copiedIDs = [] }
        notice = nil
        onChange()
    }

    func beginDelivery(_ intent: Delivery.Intent = .send, count size: Int = 1) -> Delivery? {
        guard phase == .running, delivery == nil else { return nil }
        guard size > 0, size <= entries.count else { return nil }
        let batch = entries.prefix(size)
        let ids = batch.compactMap { $0.card?.id }
        guard ids.count == size else { return nil }
        let request = Delivery(intent: intent, entryIDs: batch.map(\.id), cardIDs: ids,
                               plain: plain, request: nextID())
        delivery = request
        notice = nil
        return request
    }

    func sent(_ request: Delivery) {
        guard request == delivery else { return }
        delivery = nil
        take(at: 0, count: request.entryIDs.count, sent: true)
    }

    func finish(_ request: Delivery, message: String, copiedForManualPaste: Bool = false) {
        guard request == delivery else { return }
        delivery = nil
        copiedIDs = copiedForManualPaste ? request.entryIDs : []
        let retry = request.intent == .send && !copiedForManualPaste ? request : nil
        feedback = Feedback(text: message, retry: retry)
        onChange()
    }

    func advanceManually() {
        guard let copied, entries.first?.id == copied, phase == .running, delivery == nil else { return }
        take(at: 0, count: copiedIDs.count, sent: true)
    }

    private func invalidateDelivery(of cardID: String, positions: Set<Entry.ID>) {
        if delivery?.cardIDs.contains(cardID) == true { delivery = nil }
        if !positions.isDisjoint(with: copiedIDs) {
            copiedIDs = []
            notice = nil
        }
    }

    /// A delayed liveness response must not affect entries added after its snapshot.
    func reconcile(_ checked: [Entry.ID: String], live: Set<String>) {
        let missing = checked.filter { !live.contains($0.value) }
        guard !missing.isEmpty else { return }
        invalidate { missing[$0.id] != nil }
    }

    private func invalidate(_ matches: (Entry) -> Bool) {
        var changed = false
        for i in entries.indices where matches(entries[i]) {
            if delivery?.entryIDs.contains(entries[i].id) == true { delivery = nil }
            if copiedIDs.contains(entries[i].id) { copiedIDs = [] }
            if feedback?.retry?.entryIDs.contains(entries[i].id) == true { feedback = nil }
            entries[i].content = .unavailable
            changed = true
        }
        if let undo, undo.entries.contains(where: matches) {
            self.undo = nil
            changed = true
        }
        if !changed { return }
        if phase == .completed { end() }
        else { onChange() }
    }
}
