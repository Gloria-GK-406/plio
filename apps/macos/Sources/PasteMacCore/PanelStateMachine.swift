import Foundation
import PasteCoreBridge

public enum SearchToken: Hashable, Identifiable, Sendable {
    case kind(ItemKind)
    case sourceApp(id: String, name: String)

    public var id: String {
        switch self {
        case let .kind(kind): "kind:\(kind.tokenKey)"
        case let .sourceApp(id, _): "app:\(id)"
        }
    }

    public var displayTitle: String {
        switch self {
        case let .kind(kind): kind.englishLabel
        case let .sourceApp(_, name): name
        }
    }
}

public struct SearchSuggestion: Hashable, Identifiable, Sendable {
    public let token: SearchToken
    public let title: String
    public let subtitle: String
    public let matchedPrefixLength: Int

    public var id: String { token.id }

    public init(token: SearchToken, title: String, subtitle: String, matchedPrefixLength: Int) {
        self.token = token
        self.title = title
        self.subtitle = subtitle
        self.matchedPrefixLength = matchedPrefixLength
    }
}

public struct SearchState: Equatable, Sendable {
    public var tokens: [SearchToken]
    public var query: String
    public var highlightedSuggestionIndex: Int?
    public var selectedCardID: String?

    public init(
        tokens: [SearchToken] = [],
        query: String = "",
        highlightedSuggestionIndex: Int? = nil,
        selectedCardID: String? = nil
    ) {
        self.tokens = tokens
        self.query = query
        self.highlightedSuggestionIndex = highlightedSuggestionIndex
        self.selectedCardID = selectedCardID
    }

    public var hasActiveFilters: Bool {
        !tokens.isEmpty || !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public func queryFilter(cursor: CardCursor? = nil, limit: UInt32 = 40) -> QueryFilter {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let kinds: [ItemKind] = tokens.compactMap {
            if case let .kind(kind) = $0 { return kind }
            return nil
        }
        let appIDs: [String] = tokens.compactMap {
            if case let .sourceApp(id, _) = $0 { return id }
            return nil
        }
        return QueryFilter(
            query: trimmed.isEmpty ? nil : trimmed,
            kinds: kinds,
            sourceAppIds: appIDs,
            cursor: cursor,
            limit: limit
        )
    }
}

public enum PanelReturnState: Equatable, Sendable {
    case browsing(selectedCardID: String?)
    case searching(SearchState)
}

public enum PanelFocusState: Equatable, Sendable {
    case hidden
    case browsing(selectedCardID: String?)
    case searching(SearchState)
    case previewing(itemID: String, returnState: PanelReturnState)

    public var isVisible: Bool { self != .hidden }

    public var selectedCardID: String? {
        switch self {
        case .hidden: nil
        case let .browsing(id): id
        case let .searching(search): search.selectedCardID
        case let .previewing(itemID, _): itemID
        }
    }

    public var searchState: SearchState? {
        switch self {
        case let .searching(search): search
        case let .previewing(_, .searching(search)): search
        default: nil
        }
    }
}

public extension ItemKind {
    static let allKinds: [ItemKind] = [.text, .image, .link, .files, .color]

    var tokenKey: String {
        switch self {
        case .text: "text"
        case .image: "image"
        case .link: "link"
        case .files: "files"
        case .color: "color"
        }
    }

    var englishLabel: String {
        switch self {
        case .text: "Text"
        case .image: "Image"
        case .link: "Link"
        case .files: "File"
        case .color: "Color"
        }
    }

    var chineseLabel: String {
        switch self {
        case .text: "文本"
        case .image: "图片"
        case .link: "链接"
        case .files: "文件"
        case .color: "颜色"
        }
    }

    var symbolName: String {
        switch self {
        case .text: "doc.text"
        case .image: "photo"
        case .link: "link"
        case .files: "folder"
        case .color: "paintpalette"
        }
    }

    var searchAliases: [String] {
        switch self {
        case .text: ["text", "txt", "rtf", "html", "文本", "文字", "纯文本", "富文本"]
        case .image: ["image", "img", "photo", "picture", "screenshot", "图片", "图像", "截图"]
        case .link: ["link", "url", "web", "http", "链接", "网址", "网页"]
        case .files: ["file", "files", "path", "folder", "文件", "路径", "目录"]
        case .color: ["color", "colour", "hex", "rgb", "hsl", "颜色", "色值", "色彩"]
        }
    }
}

public enum SuggestionMatcher {
    public static func match(
        query: String,
        excluding tokens: [SearchToken],
        sourceApps: [SourceAppSummary],
        limit: Int = 8
    ) -> [SearchSuggestion] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return [] }
        let selected = Set(tokens)
        let kindHits = ItemKind.allKinds.compactMap { matchKind($0, needle: needle, selected: selected) }
        let appHits = sourceApps
            .sorted { ($0.count, $1.name.lowercased()) > ($1.count, $0.name.lowercased()) }
            .compactMap { matchApp($0, needle: needle, selected: selected) }
        return Array((kindHits + appHits).prefix(limit))
    }

    private static func matchKind(
        _ kind: ItemKind,
        needle: String,
        selected: Set<SearchToken>
    ) -> SearchSuggestion? {
        let token = SearchToken.kind(kind)
        guard !selected.contains(token) else { return nil }
        if kind.chineseLabel.lowercased().hasPrefix(needle) {
            return SearchSuggestion(token: token, title: kind.chineseLabel, subtitle: kind.englishLabel, matchedPrefixLength: needle.count)
        }
        if kind.englishLabel.lowercased().hasPrefix(needle) {
            return SearchSuggestion(token: token, title: kind.englishLabel, subtitle: kind.chineseLabel, matchedPrefixLength: needle.count)
        }
        guard kind.searchAliases.contains(where: { $0.hasPrefix(needle) }) else { return nil }
        return SearchSuggestion(token: token, title: kind.englishLabel, subtitle: kind.chineseLabel, matchedPrefixLength: 0)
    }

    private static func matchApp(
        _ app: SourceAppSummary,
        needle: String,
        selected: Set<SearchToken>
    ) -> SearchSuggestion? {
        guard !app.id.isEmpty, !app.name.isEmpty else { return nil }
        let token = SearchToken.sourceApp(id: app.id, name: app.name)
        guard !selected.contains(token) else { return nil }
        if app.name.lowercased().hasPrefix(needle) {
            return SearchSuggestion(token: token, title: app.name, subtitle: "\(app.count) 条", matchedPrefixLength: needle.count)
        }
        let bundleTail = app.id.split(separator: ".").last?.lowercased() ?? ""
        guard bundleTail.hasPrefix(needle) else { return nil }
        return SearchSuggestion(token: token, title: app.name, subtitle: "\(app.count) 条", matchedPrefixLength: 0)
    }
}

public enum CardReloadReason: Equatable, Sendable {
    case resetToFirst
    case preserveSelection
}

public enum PanelInput: Equatable, Sendable {
    case open(firstCardID: String?)
    case close
    case moveSelection(delta: Int)
    case selectCard(id: String)
    case activateSearch(initialText: String?)
    case updateSearchQuery(String)
    case moveSuggestion(delta: Int)
    case commitHighlightedSuggestion(hasMarkedText: Bool)
    case addToken(SearchToken)
    case removeToken(SearchToken)
    case backspaceInSearch(hasMarkedText: Bool)
    case clearSearch
    case confirmPrimary(plainText: Bool, hasMarkedText: Bool)
    case quickPaste(slot: Int, plainText: Bool)
    case requestPreview(cardID: String?)
    case closePreview
    case deleteCard(cardID: String?)
    case escape(hasMarkedText: Bool)
    case reconcileCards(resetToFirst: Bool)
}

public enum PanelEffect: Equatable, Sendable {
    case reloadCards(CardReloadReason)
    case dismissPanel
    case scrollToCard(id: String)
    case paste(id: String, plainText: Bool)
    case openPreview(id: String)
    case closePreview
    case deleteItem(id: String)
}

public enum PanelFocusMachine {
    public static func reduce(
        state: inout PanelFocusState,
        input: PanelInput,
        cards: [CardSummary],
        sourceApps: [SourceAppSummary]
    ) -> [PanelEffect] {
        if let effects = reduceLifecycleAndNavigation(state: &state, input: input, cards: cards) {
            return effects
        }
        if let effects = reduceSearch(state: &state, input: input, sourceApps: sourceApps) {
            return effects
        }
        return reduceActions(state: &state, input: input, cards: cards, sourceApps: sourceApps)
    }

    private static func reduceLifecycleAndNavigation(
        state: inout PanelFocusState,
        input: PanelInput,
        cards: [CardSummary]
    ) -> [PanelEffect]? {
        switch input {
        case let .open(firstID):
            state = .browsing(selectedCardID: firstID ?? cards.first?.id)
            return [.reloadCards(.resetToFirst)]
        case .close:
            state = .hidden
            return [.dismissPanel]
        case let .moveSelection(delta):
            return moveSelection(state: &state, delta: delta, cards: cards)
        case let .selectCard(id):
            setSelection(state: &state, id: id)
            return []
        case let .reconcileCards(resetToFirst):
            return reconcileSelection(state: &state, cards: cards, resetToFirst: resetToFirst)
        default:
            return nil
        }
    }

    private static func reduceSearch(
        state: inout PanelFocusState,
        input: PanelInput,
        sourceApps: [SourceAppSummary]
    ) -> [PanelEffect]? {
        switch input {
        case let .activateSearch(initialText):
            return activateSearch(state: &state, initialText: initialText, sourceApps: sourceApps)
        case let .updateSearchQuery(query):
            return updateSearchQuery(state: &state, query: query, sourceApps: sourceApps)
        case let .moveSuggestion(delta):
            return moveSuggestion(state: &state, delta: delta, sourceApps: sourceApps)
        case let .commitHighlightedSuggestion(hasMarkedText):
            return commitSuggestion(state: &state, hasMarkedText: hasMarkedText, sourceApps: sourceApps)
        case let .addToken(token):
            return addToken(state: &state, token: token)
        case let .removeToken(token):
            return removeToken(state: &state, token: token, sourceApps: sourceApps)
        case let .backspaceInSearch(hasMarkedText):
            return backspaceInSearch(state: &state, hasMarkedText: hasMarkedText)
        case .clearSearch:
            return clearSearch(state: &state)
        default:
            return nil
        }
    }

    private static func reduceActions(
        state: inout PanelFocusState,
        input: PanelInput,
        cards: [CardSummary],
        sourceApps: [SourceAppSummary]
    ) -> [PanelEffect] {
        switch input {
        case let .confirmPrimary(plainText, hasMarkedText):
            return confirmPrimary(state: &state, plainText: plainText, hasMarkedText: hasMarkedText, cards: cards, sourceApps: sourceApps)
        case let .quickPaste(slot, plainText):
            return quickPaste(state: &state, slot: slot, plainText: plainText, cards: cards)
        case let .requestPreview(cardID):
            return requestPreview(state: &state, cardID: cardID, cards: cards)
        case .closePreview:
            return closePreview(state: &state)
        case let .deleteCard(cardID):
            return deleteCard(state: &state, cardID: cardID, cards: cards)
        case let .escape(hasMarkedText):
            return escape(state: &state, hasMarkedText: hasMarkedText)
        default:
            return []
        }
    }

    public static func nextSelectionAfterDeleting(id: String, in cards: [CardSummary]) -> String? {
        guard let index = cards.firstIndex(where: { $0.id == id }) else { return cards.first?.id }
        if index + 1 < cards.count { return cards[index + 1].id }
        if index > 0 { return cards[index - 1].id }
        return nil
    }

    private static func moveSelection(state: inout PanelFocusState, delta: Int, cards: [CardSummary]) -> [PanelEffect] {
        guard !cards.isEmpty else { return [] }
        switch state {
        case let .browsing(selected):
            let next = steppedID(current: selected, delta: delta, cards: cards)
            state = .browsing(selectedCardID: next)
            return [.scrollToCard(id: next)]
        case var .searching(search):
            let next = steppedID(current: search.selectedCardID, delta: delta, cards: cards)
            search.selectedCardID = next
            state = .searching(search)
            return [.scrollToCard(id: next)]
        case .hidden, .previewing:
            return []
        }
    }

    private static func steppedID(current: String?, delta: Int, cards: [CardSummary]) -> String {
        guard let current, let index = cards.firstIndex(where: { $0.id == current }) else {
            return cards[0].id
        }
        let target = min(max(index + delta, 0), cards.count - 1)
        return cards[target].id
    }

    private static func setSelection(state: inout PanelFocusState, id: String) {
        switch state {
        case .browsing:
            state = .browsing(selectedCardID: id)
        case var .searching(search):
            search.selectedCardID = id
            state = .searching(search)
        case .hidden, .previewing:
            break
        }
    }

    private static func activateSearch(
        state: inout PanelFocusState,
        initialText: String?,
        sourceApps: [SourceAppSummary]
    ) -> [PanelEffect] {
        guard case let .browsing(selected) = state else { return [] }
        let query = initialText ?? ""
        let hits = SuggestionMatcher.match(query: query, excluding: [], sourceApps: sourceApps)
        let search = SearchState(
            tokens: [],
            query: query,
            highlightedSuggestionIndex: hits.isEmpty ? nil : 0,
            selectedCardID: selected
        )
        state = .searching(search)
        return query.isEmpty ? [] : [.reloadCards(.resetToFirst)]
    }

    private static func updateSearchQuery(
        state: inout PanelFocusState,
        query: String,
        sourceApps: [SourceAppSummary]
    ) -> [PanelEffect] {
        guard case var .searching(search) = state, search.query != query else { return [] }
        search.query = query
        let hits = SuggestionMatcher.match(query: query, excluding: search.tokens, sourceApps: sourceApps)
        search.highlightedSuggestionIndex = hits.isEmpty ? nil : 0
        state = .searching(search)
        return [.reloadCards(.resetToFirst)]
    }

    private static func moveSuggestion(
        state: inout PanelFocusState,
        delta: Int,
        sourceApps: [SourceAppSummary]
    ) -> [PanelEffect] {
        guard case var .searching(search) = state else { return [] }
        let hits = SuggestionMatcher.match(query: search.query, excluding: search.tokens, sourceApps: sourceApps)
        guard !hits.isEmpty else {
            search.highlightedSuggestionIndex = nil
            state = .searching(search)
            return []
        }
        if delta > 0 {
            let current = search.highlightedSuggestionIndex
            search.highlightedSuggestionIndex = current.map { min($0 + delta, hits.count - 1) } ?? 0
        } else if delta < 0, let current = search.highlightedSuggestionIndex {
            search.highlightedSuggestionIndex = current == 0 ? nil : max(0, current + delta)
        }
        state = .searching(search)
        return []
    }

    private static func commitSuggestion(
        state: inout PanelFocusState,
        hasMarkedText: Bool,
        sourceApps: [SourceAppSummary]
    ) -> [PanelEffect] {
        guard !hasMarkedText, case let .searching(search) = state else { return [] }
        let hits = SuggestionMatcher.match(query: search.query, excluding: search.tokens, sourceApps: sourceApps)
        guard let index = search.highlightedSuggestionIndex, hits.indices.contains(index) else { return [] }
        return addToken(state: &state, token: hits[index].token)
    }

    private static func addToken(state: inout PanelFocusState, token: SearchToken) -> [PanelEffect] {
        switch state {
        case var .searching(search):
            if !search.tokens.contains(token) { search.tokens.append(token) }
            search.query = ""
            search.highlightedSuggestionIndex = nil
            state = .searching(search)
            return [.reloadCards(.resetToFirst)]
        case let .browsing(selected):
            state = .searching(SearchState(tokens: [token], query: "", highlightedSuggestionIndex: nil, selectedCardID: selected))
            return [.reloadCards(.resetToFirst)]
        case .hidden, .previewing:
            return []
        }
    }

    private static func removeToken(
        state: inout PanelFocusState,
        token: SearchToken,
        sourceApps: [SourceAppSummary]
    ) -> [PanelEffect] {
        guard case var .searching(search) = state else { return [] }
        search.tokens.removeAll { $0 == token }
        let hits = SuggestionMatcher.match(query: search.query, excluding: search.tokens, sourceApps: sourceApps)
        search.highlightedSuggestionIndex = hits.isEmpty ? nil : 0
        state = .searching(search)
        return [.reloadCards(.resetToFirst)]
    }

    private static func backspaceInSearch(state: inout PanelFocusState, hasMarkedText: Bool) -> [PanelEffect] {
        guard !hasMarkedText, case var .searching(search) = state,
              search.query.isEmpty, !search.tokens.isEmpty else { return [] }
        search.tokens.removeLast()
        search.highlightedSuggestionIndex = nil
        state = .searching(search)
        return [.reloadCards(.resetToFirst)]
    }

    private static func clearSearch(state: inout PanelFocusState) -> [PanelEffect] {
        guard case var .searching(search) = state, search.hasActiveFilters else { return [] }
        search.tokens = []
        search.query = ""
        search.highlightedSuggestionIndex = nil
        state = .searching(search)
        return [.reloadCards(.resetToFirst)]
    }

    private static func confirmPrimary(
        state: inout PanelFocusState,
        plainText: Bool,
        hasMarkedText: Bool,
        cards: [CardSummary],
        sourceApps: [SourceAppSummary]
    ) -> [PanelEffect] {
        guard !hasMarkedText else { return [] }
        if !plainText, let effects = commitHighlightedIfActive(state: &state, sourceApps: sourceApps) {
            return effects
        }
        guard case .browsing = state else {
            return pasteFromSearchIfPresent(state: state, plainText: plainText, cards: cards)
        }
        guard let id = resolvedSelection(state.selectedCardID, cards: cards) else { return [] }
        return [.paste(id: id, plainText: plainText)]
    }

    private static func commitHighlightedIfActive(
        state: inout PanelFocusState,
        sourceApps: [SourceAppSummary]
    ) -> [PanelEffect]? {
        guard case let .searching(search) = state,
              let index = search.highlightedSuggestionIndex else { return nil }
        let hits = SuggestionMatcher.match(query: search.query, excluding: search.tokens, sourceApps: sourceApps)
        guard hits.indices.contains(index) else { return nil }
        return addToken(state: &state, token: hits[index].token)
    }

    private static func pasteFromSearchIfPresent(
        state: PanelFocusState,
        plainText: Bool,
        cards: [CardSummary]
    ) -> [PanelEffect] {
        guard case let .searching(search) = state,
              let id = resolvedSelection(search.selectedCardID, cards: cards) else { return [] }
        return [.paste(id: id, plainText: plainText)]
    }

    private static func quickPaste(
        state: inout PanelFocusState,
        slot: Int,
        plainText: Bool,
        cards: [CardSummary]
    ) -> [PanelEffect] {
        guard state.isVisible, (1...9).contains(slot) else { return [] }
        let index = slot - 1
        guard cards.indices.contains(index) else { return [] }
        let id = cards[index].id
        if case .previewing = state {
            return [.closePreview, .paste(id: id, plainText: plainText)]
        }
        return [.paste(id: id, plainText: plainText)]
    }

    private static func requestPreview(
        state: inout PanelFocusState,
        cardID: String?,
        cards: [CardSummary]
    ) -> [PanelEffect] {
        switch state {
        case let .browsing(selected):
            guard let id = exactTargetID(explicit: cardID, selected: selected, cards: cards) else { return [] }
            state = .previewing(itemID: id, returnState: .browsing(selectedCardID: id))
            return [.openPreview(id: id)]
        case var .searching(search):
            guard let id = exactTargetID(explicit: cardID, selected: search.selectedCardID, cards: cards) else { return [] }
            search.selectedCardID = id
            state = .previewing(itemID: id, returnState: .searching(search))
            return [.openPreview(id: id)]
        case .hidden, .previewing:
            return []
        }
    }

    private static func closePreview(state: inout PanelFocusState) -> [PanelEffect] {
        guard case let .previewing(_, returnState) = state else { return [] }
        state = restore(returnState)
        return [.closePreview]
    }

    private static func deleteCard(
        state: inout PanelFocusState,
        cardID: String?,
        cards: [CardSummary]
    ) -> [PanelEffect] {
        switch state {
        case let .browsing(selected):
            guard let target = exactTargetID(explicit: cardID, selected: selected, cards: cards) else { return [] }
            let nextSelected = selected == target ? nextSelectionAfterDeleting(id: target, in: cards) : selected
            state = .browsing(selectedCardID: nextSelected)
            return [.deleteItem(id: target)]
        case var .searching(search):
            guard let target = exactTargetID(explicit: cardID, selected: search.selectedCardID, cards: cards) else { return [] }
            if search.selectedCardID == target {
                search.selectedCardID = nextSelectionAfterDeleting(id: target, in: cards)
            }
            state = .searching(search)
            return [.deleteItem(id: target)]
        case .hidden, .previewing:
            return []
        }
    }

    private static func exactTargetID(explicit: String?, selected: String?, cards: [CardSummary]) -> String? {
        guard let target = explicit ?? selected,
              cards.contains(where: { $0.id == target }) else { return nil }
        return target
    }

    private static func escape(state: inout PanelFocusState, hasMarkedText: Bool) -> [PanelEffect] {
        guard !hasMarkedText else { return [] }
        switch state {
        case let .previewing(_, returnState):
            state = restore(returnState)
            return [.closePreview]
        case let .searching(search):
            let hadFilters = search.hasActiveFilters
            state = .browsing(selectedCardID: search.selectedCardID)
            return hadFilters ? [.reloadCards(.resetToFirst)] : []
        case .browsing:
            state = .hidden
            return [.dismissPanel]
        case .hidden:
            return []
        }
    }

    private static func reconcileSelection(
        state: inout PanelFocusState,
        cards: [CardSummary],
        resetToFirst: Bool
    ) -> [PanelEffect] {
        switch state {
        case let .browsing(selected):
            let next = resetToFirst ? cards.first?.id : resolvedSelection(selected, cards: cards)
            state = .browsing(selectedCardID: next)
            return scrollEffectsForReconcile(next: next, previous: selected, resetToFirst: resetToFirst)
        case var .searching(search):
            let previous = search.selectedCardID
            let next = resetToFirst ? cards.first?.id : resolvedSelection(previous, cards: cards)
            search.selectedCardID = next
            state = .searching(search)
            return scrollEffectsForReconcile(next: next, previous: previous, resetToFirst: resetToFirst)
        case .hidden, .previewing:
            return []
        }
    }

    private static func scrollEffectsForReconcile(
        next: String?,
        previous: String?,
        resetToFirst: Bool
    ) -> [PanelEffect] {
        guard let next, resetToFirst || next != previous else { return [] }
        return [.scrollToCard(id: next)]
    }

    private static func resolvedSelection(_ candidate: String?, cards: [CardSummary]) -> String? {
        if let candidate, cards.contains(where: { $0.id == candidate }) { return candidate }
        return cards.first?.id
    }

    private static func restore(_ returnState: PanelReturnState) -> PanelFocusState {
        switch returnState {
        case let .browsing(id): .browsing(selectedCardID: id)
        case let .searching(search): .searching(search)
        }
    }
}
