import Foundation
import PasteCoreBridge

public enum DeckSelection: Hashable, Sendable {
    case history
    case pinboard(id: String)

    var queryScope: QueryScope {
        switch self {
        case .history: .history
        case let .pinboard(id): .pinboard(id: id)
        }
    }
}

public enum SearchScope: Equatable, Sendable {
    case activeDeck
    case all
    case pinboard(id: String)

    func resolve(_ deck: DeckSelection) -> QueryScope {
        switch self {
        case .activeDeck: deck.queryScope
        case .all: .all
        case let .pinboard(id): .pinboard(id: id)
        }
    }
}

public enum PanelModal: Equatable, Sendable {
    case createPinboard(pinCardID: String?)
    case editPinboard(Pinboard)
    case confirmDeletePinboard(Pinboard)
    case renameCard(cardID: String, currentTitle: String?)
}

public enum SearchToken: Hashable, Identifiable, Sendable {
    case pinboard(id: String, name: String)
    case kind(ItemKind)
    case sourceApp(id: String, name: String)

    public var id: String {
        switch self {
        case let .pinboard(id, _): "board:\(id)"
        case let .kind(kind): "kind:\(kind.tokenKey)"
        case let .sourceApp(id, _): "app:\(id)"
        }
    }

    public var displayTitle: String {
        switch self {
        case let .pinboard(_, name): name
        case let .kind(kind): kind.localizedLabel
        case let .sourceApp(_, name): name
        }
    }
}

public struct SearchSuggestion: Hashable, Identifiable, Sendable {
    public let token: SearchToken
    public let title: String
    public let subtitle: String
    public let matchedPrefixLength: Int
    public let matchedOffset: Int
    public let matchedLength: Int

    public var id: String { token.id }

    public init(
        token: SearchToken,
        title: String,
        subtitle: String,
        matchedPrefixLength: Int,
        matchedOffset: Int = 0,
        matchedLength: Int? = nil
    ) {
        self.token = token
        self.title = title
        self.subtitle = subtitle
        self.matchedPrefixLength = matchedPrefixLength
        self.matchedOffset = matchedOffset
        self.matchedLength = matchedLength ?? matchedPrefixLength
    }
}

public struct SearchState: Equatable, Sendable {
    public var scope: SearchScope
    public var tokens: [SearchToken]
    public var query: String
    public var highlightedSuggestionID: String?
    public var selectedCardID: String?

    public init(
        tokens: [SearchToken] = [],
        query: String = "",
        scope: SearchScope = .activeDeck,
        highlightedSuggestionID: String? = nil,
        selectedCardID: String? = nil
    ) {
        self.scope = scope
        self.tokens = tokens
        self.query = query
        self.highlightedSuggestionID = highlightedSuggestionID
        self.selectedCardID = selectedCardID
    }

    public var hasActiveFilters: Bool {
        scope != .activeDeck || !tokens.isEmpty || !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public func queryFilter(activeDeck: DeckSelection = .history, cursor: CardCursor? = nil, limit: UInt32 = 40) -> QueryFilter {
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
            scope: scope.resolve(activeDeck),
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
    case modal(PanelModal, returnState: PanelReturnState)
    case previewing(itemID: String, returnState: PanelReturnState)

    public var isVisible: Bool { self != .hidden }

    var hasModalFocus: Bool {
        switch self {
        case .modal, .previewing: true
        case .hidden, .browsing, .searching: false
        }
    }

    var acceptsDeckSwitch: Bool {
        switch self {
        case .browsing, .searching: true
        default: false
        }
    }

    public var selectedCardID: String? {
        switch self {
        case .hidden: nil
        case let .browsing(id): id
        case let .searching(search): search.selectedCardID
        case let .modal(_, .browsing(id)): id
        case let .modal(_, .searching(search)): search.selectedCardID
        case let .previewing(itemID, _): itemID
        }
    }

    public var searchState: SearchState? {
        switch self {
        case let .searching(search): search
        case let .previewing(_, .searching(search)), let .modal(_, .searching(search)): search
        default: nil
        }
    }
}

public extension ItemKind {
    static let allKinds: [ItemKind] = [.text, .image, .link, .files, .color]

    /// Cached once per process so search suggestion matching never re-queries locale settings.
    static let usesChineseLocale: Bool = {
        if let preferred = Locale.preferredLanguages.first?.lowercased() {
            return preferred.hasPrefix("zh")
        }
        return Locale.current.language.languageCode?.identifier.lowercased() == "zh"
    }()

    var localizedLabel: String {
        Self.usesChineseLocale ? chineseLabel : englishLabel
    }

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
        case .text: ["text", "txt", "文本", "文字"]
        case .image: ["image", "img", "photo", "picture", "图片", "图像", "截图"]
        case .link: ["link", "url", "链接", "网址"]
        case .files: ["file", "files", "文件"]
        case .color: ["color", "colour", "颜色"]
        }
    }
}

public enum SuggestionMatcher {
    public static func match(
        query: String,
        excluding tokens: [SearchToken],
        sourceApps: [SourceAppSummary],
        pinboards: [Pinboard] = [],
        limit: Int = 8
    ) -> [SearchSuggestion] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else { return [] }
        let selected = Set(tokens)
        let kindHits = ItemKind.allKinds.compactMap { matchKind($0, needle: needle, selected: selected) }
        let appHits = sourceApps.compactMap { matchApp($0, needle: needle, selected: selected) }
        let groupHits = pinboards.compactMap { board -> SearchSuggestion? in
            guard let range = board.name.range(of: needle, options: .caseInsensitive) else { return nil }
            return SearchSuggestion(token: .pinboard(id: board.id, name: board.name), title: board.name,
                                    subtitle: "分组", matchedPrefixLength: 0,
                                    matchedOffset: board.name.distance(from: board.name.startIndex, to: range.lowerBound),
                                    matchedLength: board.name[range].count)
        }
        return Array((groupHits + kindHits + appHits).prefix(limit))
    }

    private static func matchKind(
        _ kind: ItemKind,
        needle: String,
        selected: Set<SearchToken>
    ) -> SearchSuggestion? {
        let token = SearchToken.kind(kind)
        guard !selected.contains(token) else { return nil }
        let label = kind.localizedLabel
        if label.lowercased().hasPrefix(needle) {
            return SearchSuggestion(token: token, title: label, subtitle: "", matchedPrefixLength: needle.count)
        }
        guard kind.searchAliases.contains(where: { $0.hasPrefix(needle) }) else { return nil }
        return SearchSuggestion(token: token, title: label, subtitle: "", matchedPrefixLength: 0)
    }

    private static func matchApp(
        _ app: SourceAppSummary,
        needle: String,
        selected: Set<SearchToken>
    ) -> SearchSuggestion? {
        guard !app.id.isEmpty, !app.name.isEmpty else { return nil }
        let token = SearchToken.sourceApp(id: app.id, name: app.name)
        guard !selected.contains(token) else { return nil }
        let lowered = app.name.lowercased()
        if lowered.hasPrefix(needle) {
            return SearchSuggestion(token: token, title: app.name, subtitle: "", matchedPrefixLength: needle.count)
        }
        if let wordOffset = wordPrefixMatchOffset(in: lowered, needle: needle) {
            return SearchSuggestion(
                token: token,
                title: app.name,
                subtitle: "",
                matchedPrefixLength: 0,
                matchedOffset: wordOffset,
                matchedLength: needle.count
            )
        }
        let bundleTail = app.id.split(separator: ".").last?.lowercased() ?? ""
        guard bundleTail.hasPrefix(needle) else { return nil }
        return SearchSuggestion(token: token, title: app.name, subtitle: "", matchedPrefixLength: 0)
    }

    private static func wordPrefixMatchOffset(in text: String, needle: String) -> Int? {
        let chars = Array(text)
        let needleChars = Array(needle)
        guard !needleChars.isEmpty, chars.count > needleChars.count else { return nil }
        for index in 1...(chars.count - needleChars.count) {
            let prev = chars[index - 1]
            let isBoundary = prev.isWhitespace || "-_(.".contains(prev)
            guard isBoundary else { continue }
            if Array(chars[index..<(index + needleChars.count)]) == needleChars {
                return index
            }
        }
        return nil
    }
}

public enum CardReloadReason: Equatable, Sendable {
    case resetToFirst
    case preserveSelection
}

public enum PanelInput: Equatable, Sendable {
    case selectDeck(DeckSelection)
    case setSearchScope(SearchScope)
    case openModal(PanelModal)
    case closeModal
    case deletePermanently(id: String)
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
    case switchDeck(DeckSelection)
    case unpinItem(boardID: String, id: String)
    case deletePermanently(id: String)
    case deleteItem(id: String)
}

public enum PanelFocusMachine {
    public static func reduce(
        state: inout PanelFocusState,
        input: PanelInput,
        cards: [CardSummary],
        sourceApps: [SourceAppSummary],
        activeDeck: DeckSelection = .history,
        pinboards: [Pinboard] = []
    ) -> [PanelEffect] {
        if let effects = reduceModal(state: &state, input: input) { return effects }
        if let effects = reduceDeck(state: &state, input: input) { return effects }
        let search = state.searchState
        let suggestions = {
            guard let search else { return [SearchSuggestion]() }
            return SuggestionMatcher.match(query: search.query, excluding: search.tokens,
                                           sourceApps: sourceApps, pinboards: pinboards)
        }
        if let effects = reduceLifecycleAndNavigation(state: &state, input: input, cards: cards) {
            return effects
        }
        if let effects = reduceSearch(state: &state, input: input, suggestions: suggestions) {
            return effects
        }
        if let effects = reduceRemoval(state: &state, input: input, cards: cards,
                                       scope: (search?.scope ?? .activeDeck).resolve(activeDeck)) { return effects }
        return reduceActions(state: &state, input: input, cards: cards, suggestions: suggestions)
    }

    private static func reduceModal(state: inout PanelFocusState, input: PanelInput) -> [PanelEffect]? {
        guard case let .modal(_, previous) = state else { return nil }
        switch input {
        case .closeModal, .escape(hasMarkedText: false):
            state = restore(previous)
            return []
        case .open, .close, .reconcileCards: return nil
        default: return []
        }
    }

    private static func reduceDeck(state: inout PanelFocusState, input: PanelInput) -> [PanelEffect]? {
        switch input {
        case let .selectDeck(deck):
            guard state.acceptsDeckSwitch else { return [] }
            state = .browsing(selectedCardID: nil)
            return [.switchDeck(deck)]
        case let .openModal(modal):
            switch state {
            case let .browsing(id): state = .modal(modal, returnState: .browsing(selectedCardID: id))
            case let .searching(search): state = .modal(modal, returnState: .searching(search))
            default: break
            }
            return []
        case let .setSearchScope(scope):
            guard case var .searching(search) = state else { return [] }
            search.scope = scope
            search.highlightedSuggestionID = nil
            state = .searching(search)
            return [.reloadCards(.resetToFirst)]
        default: return nil
        }
    }

    private static func reduceSuggestion(state: inout PanelFocusState, input: PanelInput,
                                         suggestions: () -> [SearchSuggestion]) -> [PanelEffect]? {
        switch input {
        case let .moveSuggestion(delta):
            return moveSuggestion(state: &state, delta: delta, suggestions: suggestions)
        case let .commitHighlightedSuggestion(hasMarkedText):
            return commitSuggestion(state: &state, hasMarkedText: hasMarkedText, suggestions: suggestions)
        default: return nil
        }
    }

    private static func reduceRemoval(state: inout PanelFocusState, input: PanelInput,
                                      cards: [CardSummary], scope: QueryScope) -> [PanelEffect]? {
        switch input {
        case let .deleteCard(cardID):
            guard scope != .all else { return [] }
            return deleteCard(state: &state, cardID: cardID, cards: cards) { id in
                if case let .pinboard(boardID) = scope { return .unpinItem(boardID: boardID, id: id) }
                return .deleteItem(id: id)
            }
        case let .deletePermanently(id):
            return deleteCard(state: &state, cardID: id, cards: cards) { .deletePermanently(id: $0) }
        default: return nil
        }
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
        suggestions: () -> [SearchSuggestion]
    ) -> [PanelEffect]? {
        switch input {
        case let .activateSearch(initialText):
            return activateSearch(state: &state, initialText: initialText)
        case let .updateSearchQuery(query):
            return updateSearchQuery(state: &state, query: query)
        case let .addToken(token):
            return addToken(state: &state, token: token)
        case let .removeToken(token):
            return removeToken(state: &state, token: token)
        case let .backspaceInSearch(hasMarkedText):
            return backspaceInSearch(state: &state, hasMarkedText: hasMarkedText)
        case .clearSearch:
            return clearSearch(state: &state)
        default: return reduceSuggestion(state: &state, input: input, suggestions: suggestions)
        }
    }

    private static func reduceActions(
        state: inout PanelFocusState,
        input: PanelInput,
        cards: [CardSummary],
        suggestions: () -> [SearchSuggestion]
    ) -> [PanelEffect] {
        switch input {
        case let .confirmPrimary(plainText, hasMarkedText):
            return confirmPrimary(state: &state, plainText: plainText, hasMarkedText: hasMarkedText, cards: cards, suggestions: suggestions)
        case let .quickPaste(slot, plainText):
            return quickPaste(state: &state, slot: slot, plainText: plainText, cards: cards)
        case let .requestPreview(cardID):
            return requestPreview(state: &state, cardID: cardID, cards: cards)
        case .closePreview:
            return closePreview(state: &state)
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
        case .hidden, .previewing, .modal:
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

    private static func setSelection(state: inout PanelFocusState, id: String?) {
        switch state {
        case .browsing:
            state = .browsing(selectedCardID: id)
        case var .searching(search):
            search.selectedCardID = id
            state = .searching(search)
        case .hidden, .previewing, .modal:
            break
        }
    }

    private static func activateSearch(
        state: inout PanelFocusState,
        initialText: String?
    ) -> [PanelEffect] {
        guard case let .browsing(selected) = state else { return [] }
        let query = initialText ?? ""
        let search = SearchState(
            tokens: [],
            query: query,
            highlightedSuggestionID: nil,
            selectedCardID: selected
        )
        state = .searching(search)
        return query.isEmpty ? [] : [.reloadCards(.resetToFirst)]
    }

    private static func updateSearchQuery(
        state: inout PanelFocusState,
        query: String
    ) -> [PanelEffect] {
        guard case var .searching(search) = state, search.query != query else { return [] }
        search.query = query
        search.highlightedSuggestionID = nil
        state = .searching(search)
        return [.reloadCards(.resetToFirst)]
    }

    private static func moveSuggestion(
        state: inout PanelFocusState,
        delta: Int,
        suggestions: () -> [SearchSuggestion]
    ) -> [PanelEffect] {
        guard case var .searching(search) = state else { return [] }
        let hits = suggestions()
        guard !hits.isEmpty else {
            search.highlightedSuggestionID = nil
            state = .searching(search)
            return []
        }
        let current = hits.firstIndex { $0.id == search.highlightedSuggestionID }
        if delta > 0 {
            let next = current.map { min($0 + delta, hits.count - 1) } ?? 0
            search.highlightedSuggestionID = hits[next].id
        } else if delta < 0, let current {
            search.highlightedSuggestionID = current == 0 ? nil : hits[max(0, current + delta)].id
        }
        state = .searching(search)
        return []
    }

    private static func commitSuggestion(
        state: inout PanelFocusState,
        hasMarkedText: Bool,
        suggestions: () -> [SearchSuggestion]
    ) -> [PanelEffect] {
        guard !hasMarkedText else { return [] }
        return commitHighlightedIfActive(state: &state, suggestions: suggestions) ?? []
    }

    private static func addToken(state: inout PanelFocusState, token: SearchToken) -> [PanelEffect] {
        var search: SearchState
        switch state {
        case let .searching(existing): search = existing
        case let .browsing(id): search = SearchState(selectedCardID: id)
        default: return []
        }
        if case let .pinboard(id, _) = token { search.scope = .pinboard(id: id) }
        else if !search.tokens.contains(token) { search.tokens.append(token) }
        search.query = ""
        search.highlightedSuggestionID = nil
        state = .searching(search)
        return [.reloadCards(.resetToFirst)]
    }

    private static func removeToken(
        state: inout PanelFocusState,
        token: SearchToken
    ) -> [PanelEffect] {
        guard case var .searching(search) = state else { return [] }
        search.tokens.removeAll { $0 == token }
        search.highlightedSuggestionID = nil
        state = .searching(search)
        return [.reloadCards(.resetToFirst)]
    }

    private static func backspaceInSearch(state: inout PanelFocusState, hasMarkedText: Bool) -> [PanelEffect] {
        guard !hasMarkedText, case var .searching(search) = state,
              search.query.isEmpty, !search.tokens.isEmpty else { return [] }
        search.tokens.removeLast()
        search.highlightedSuggestionID = nil
        state = .searching(search)
        return [.reloadCards(.resetToFirst)]
    }

    private static func clearSearch(state: inout PanelFocusState) -> [PanelEffect] {
        guard case var .searching(search) = state, search.hasActiveFilters else { return [] }
        search.scope = .activeDeck
        search.tokens = []
        search.query = ""
        search.highlightedSuggestionID = nil
        state = .searching(search)
        return [.reloadCards(.resetToFirst)]
    }

    private static func confirmPrimary(
        state: inout PanelFocusState,
        plainText: Bool,
        hasMarkedText: Bool,
        cards: [CardSummary],
        suggestions: () -> [SearchSuggestion]
    ) -> [PanelEffect] {
        guard !hasMarkedText else { return [] }
        if !plainText, let effects = commitHighlightedIfActive(state: &state, suggestions: suggestions) {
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
        suggestions: () -> [SearchSuggestion]
    ) -> [PanelEffect]? {
        guard case let .searching(search) = state,
              let id = search.highlightedSuggestionID else { return nil }
        let hits = suggestions()
        guard let hit = hits.first(where: { $0.id == id }) else { return nil }
        return addToken(state: &state, token: hit.token)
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
            state = .previewing(itemID: id, returnState: .browsing(selectedCardID: selected))
            return [.openPreview(id: id)]
        case let .searching(search):
            guard let id = exactTargetID(explicit: cardID, selected: search.selectedCardID, cards: cards) else { return [] }
            state = .previewing(itemID: id, returnState: .searching(search))
            return [.openPreview(id: id)]
        case .hidden, .previewing, .modal:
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
        cards: [CardSummary],
        effect: (String) -> PanelEffect
    ) -> [PanelEffect] {
        guard state.acceptsDeckSwitch,
              let target = exactTargetID(explicit: cardID, selected: state.selectedCardID, cards: cards) else { return [] }
        if state.selectedCardID == target {
            setSelection(state: &state, id: nextSelectionAfterDeleting(id: target, in: cards))
        }
        return [effect(target)]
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
        case .hidden, .modal:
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
        case let .modal(modal, previous):
            let selected = state.selectedCardID
            let next = resetToFirst ? cards.first?.id : resolvedSelection(selected, cards: cards)
            switch previous {
            case .browsing:
                state = .modal(modal, returnState: .browsing(selectedCardID: next))
            case var .searching(search):
                search.selectedCardID = next
                state = .modal(modal, returnState: .searching(search))
            }
            return scrollEffectsForReconcile(next: next, previous: selected, resetToFirst: resetToFirst)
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
