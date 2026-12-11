import AppKit
import Observation
import OSLog
import PasteCoreBridge

public struct HUDNotice: Equatable, Sendable {
    public let message: String
    public let actionTitle: String?
    public let actionURL: URL?

    public init(message: String, actionTitle: String? = nil, actionURL: URL? = nil) {
        self.message = message
        self.actionTitle = actionTitle
        self.actionURL = actionURL
    }

    public static let accessibilitySettingsURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
    )!

    public static let accessibilityFallback = HUDNotice(
        message: "已复制，按 ⌘V 粘贴",
        actionTitle: "开启自动粘贴",
        actionURL: accessibilitySettingsURL
    )

    public static let missingFiles = HUDNotice(message: "文件已失效，无法粘贴")
    public static let noPlainText = HUDNotice(message: "当前项目不支持纯文本粘贴")
    public static let alreadyInPinboard = HUDNotice(message: "已在此分组中")
}

public enum PanelEmptyState: Equatable, Sendable {
    case none
    case noHistory
    case noSearchResults
}

public struct ScrollTarget: Equatable, Sendable {
    public let cardID: String
    public let nonce: UInt64
}

@MainActor
@Observable
public final class PanelViewModel: EngineEventReceiver {
    public typealias PasteHandler = @MainActor (_ id: String, _ plainText: Bool, _ dismiss: @escaping () -> Void) async throws -> PasteOutcome

    private let fileStatuses: NSCache<NSString, FileAvailability> = {
        let cache = NSCache<NSString, FileAvailability>()
        cache.countLimit = 256
        return cache
    }()

    func fileStatus(for id: String) -> FileAvailability {
        if let status = fileStatuses.object(forKey: id as NSString) { return status }
        let status = FileAvailability(id: id, source: dataSource)
        fileStatuses.setObject(status, forKey: id as NSString)
        return status
    }

    public let dataSource: any PanelDataSource
    public let appIcons: AppIconCache
    public let imageCache: ImageMemoryCache
    public let dragCoordinator = DeckDragCoordinator()

    public private(set) var focusState: PanelFocusState = .hidden
    public private(set) var activeDeck: DeckSelection = .history
    public private(set) var deckTransitionDirection = 0
    public private(set) var pinboards: [Pinboard] = []
    private var pinboardRefresh: Task<Void, Never>?
    private var pinboardsGeneration: UInt64 = 0
    private var mutationTail: Task<Void, Never>?
    private var mutationSequence: UInt64 = 0
    public private(set) var cards: [CardSummary] = []
    public private(set) var sourceApps: [SourceAppSummary] = []
    public private(set) var nextCursor: CardCursor?
    public private(set) var isPaused: Bool = false
    public private(set) var shortcutDisplay: String = "⇧⌘V"
    public private(set) var quickPasteModifier: QuickPasteModifier = .command
    private(set) var plainTextKey: PlainTextModifier = .shift
    public private(set) var showDuringScreenSharing: Bool = false
    public private(set) var hasLoadedOnce: Bool = false
    public private(set) var scrollTarget: ScrollTarget?
    public private(set) var iconRevision: UInt64 = 0
    public private(set) var lastHUDNotice: HUDNotice?
    public private(set) var lastQueryError: String?
    public private(set) var isDeckRevealed: Bool = true
    public private(set) var revealGeneration: UInt64 = 0
    public private(set) var isCommandPressed: Bool = false
    public private(set) var isPlainTextModifierPressed = false

    public var onDismissPanel: () -> Void = {}
    var onDragOutside: () -> Void = {}
    public var onShowHUD: (HUDNotice) -> Void = { _ in }
    public var onRequestPreview: (CardSummary) -> Void = { _ in }
    public var onClosePreview: () -> Void = {}
    public var onResumeCapture: () -> Void = {}
    public var onPauseCapture: () -> Void = {}
    public var onOpenSettings: () -> Void = {}
    public var onClearHistory: () -> Void = {}
    var onCopyText: (String) -> Void = { _ in }
    public var onOpenURL: (URL) -> Void = { NSWorkspace.shared.open($0) }
    public var onRevealFiles: ([URL]) -> Void = { NSWorkspace.shared.activateFileViewerSelecting($0) }
    var onSettingsUpdated: (Settings) -> Void = { _ in }

    private struct PaginationToken: Sendable {
        let sequence: UInt64
        let filterVersion: UInt64
        let cursor: CardCursor
    }

    typealias SessionPasteHandler = @MainActor (String, Bool, pid_t?, @escaping () -> Bool, @escaping () -> Void) async throws -> PasteOutcome
    private let pasteHandler: SessionPasteHandler
    private var targetPID: pid_t?
    private var pasting = false
    private var sessionGeneration: UInt64 = 0
    private var currentFilterVersion: UInt64 = 0
    private var loadedItemCount = 0
    private var loadedFilterVersion: UInt64 = 0
    private var loadedScope: QueryScope = .history
    private var reloadSequence: UInt64 = 0
    private var loadedReloadSequence: UInt64 = 0
    private var pendingResetToFirst: Bool = false
    private var userOverrodeSelectionInCurrentGeneration: Bool = false
    private var sourceAppsGeneration: UInt64 = 0
    private var scrollNonce: UInt64 = 0
    private(set) var queryTask: Task<Void, Never>?
    private var loadMoreTask: Task<Void, Never>?
    private var sourceAppsTask: Task<Void, Never>?
    private var metadataTask: Task<Void, Never>?

    public convenience init(
        dataSource: any PanelDataSource,
        appIcons: AppIconCache,
        imageCache: ImageMemoryCache = ImageMemoryCache(),
        pasteHandler: @escaping PasteHandler
    ) {
        self.init(dataSource: dataSource, appIcons: appIcons, imageCache: imageCache) { id, plain, _, _, dismiss in
            try await pasteHandler(id, plain, dismiss)
        }
    }

    init(dataSource: any PanelDataSource, appIcons: AppIconCache, imageCache: ImageMemoryCache = ImageMemoryCache(),
         pasteHandler: @escaping SessionPasteHandler) {
        self.dataSource = dataSource
        self.appIcons = appIcons
        self.imageCache = imageCache
        self.pasteHandler = pasteHandler
    }

    public var isCurrentPageReady: Bool {
        loadedFilterVersion == currentFilterVersion
    }

    public var canReorderActivePinboard: Bool {
        guard case let .pinboard(boardID) = activeDeck,
              !focusState.hasModalFocus,
              focusState.searchState?.hasActiveFilters != true,
              isCurrentPageReady,
              loadedScope == .pinboard(id: boardID) else {
            return false
        }
        return true
    }

    public var currentQueryFilter: QueryFilter {
        (focusState.searchState ?? SearchState()).queryFilter(activeDeck: activeDeck)
    }

    var showsPinboardDots: Bool {
        if case .pinboard = (focusState.searchState?.scope ?? .activeDeck).resolve(activeDeck) { return false }
        return true
    }

    var activeDeckScopeTitle: String {
        switch activeDeck {
        case .history: "剪贴板历史"
        case let .pinboard(id): pinboards.first { $0.id == id }?.name ?? "当前分组"
        }
    }

    public var currentSuggestions: [SearchSuggestion] {
        guard case let .searching(search) = focusState else { return [] }
        return SuggestionMatcher.match(query: search.query, excluding: search.tokens, sourceApps: sourceApps, pinboards: pinboards)
    }

    public var emptyState: PanelEmptyState {
        guard hasLoadedOnce, isCurrentPageReady, cards.isEmpty else { return .none }
        if focusState.searchState?.hasActiveFilters == true {
            return .noSearchResults
        }
        return .noHistory
    }

    public func openPanel(targetPID: pid_t? = nil) {
        self.targetPID = targetPID
        sessionGeneration &+= 1
        dragCoordinator.endCardDrag()
        dragCoordinator.cancelDropPulse()
        if activeDeck != .history { cards = [] }
        activeDeck = .history
        deckTransitionDirection = 0
        refreshPinboards()
        dispatch(.open(firstCardID: nil))
        refreshSourceApps()
        refreshMetadata()
    }

    public func closePanel() {
        sessionGeneration &+= 1
        dragCoordinator.endCardDrag()
        dragCoordinator.cancelDropPulse()
        queryTask?.cancel()
        loadMoreTask?.cancel()
        pendingResetToFirst = false
        userOverrodeSelectionInCurrentGeneration = false
        isCommandPressed = false
        isPlainTextModifierPressed = false
        focusState = .hidden
    }

    func updateModifiers(command: Bool, plainText: Bool) {
        if isCommandPressed != command { isCommandPressed = command }
        if isPlainTextModifierPressed != plainText { isPlainTextModifierPressed = plainText }
    }

    func isPlainTextShortcut(_ rawFlags: NSEvent.ModifierFlags) -> Bool {
        rawFlags.shortcutFlags == plainTextKey.eventFlag
    }

    public func setPaused(_ paused: Bool) {
        isPaused = paused
    }

    public func applySettings(_ settings: Settings) {
        shortcutDisplay = HotkeyShortcut.displayString(for: settings.shortcut)
        quickPasteModifier = settings.quickPasteModifier
        plainTextKey = settings.plainTextKey
        showDuringScreenSharing = settings.showDuringScreenSharing
        onSettingsUpdated(settings)
    }

    public func prepareRevealAnimation() {
        revealGeneration &+= 1
        isDeckRevealed = false
    }

    public func commitRevealAnimation() {
        isDeckRevealed = true
    }

    public func completeRevealImmediately() {
        revealGeneration &+= 1
        isDeckRevealed = true
    }

    public func resumeCapture() {
        onResumeCapture()
    }

    public func notifyAppIconCached(bundleID: String) {
        imageCache.invalidateAppIcon(bundleID: bundleID)
        iconRevision &+= 1
    }

    public func dispatch(_ input: PanelInput) {
        trackManualSelectionOverride(for: input)
        let hadModalFocus = focusState.hasModalFocus
        let effects = PanelFocusMachine.reduce(
            state: &focusState,
            input: input,
            cards: cardsForInput(input),
            sourceApps: sourceApps, activeDeck: activeDeck, pinboards: pinboards
        )
        // Crossing a modal boundary revokes work already preparing a clipboard write.
        if hadModalFocus != focusState.hasModalFocus { sessionGeneration &+= 1 }
        for effect in effects {
            perform(effect)
        }
    }

    private func trackManualSelectionOverride(for input: PanelInput) {
        switch input {
        case .selectCard, .moveSelection:
            if !cards.isEmpty {
                userOverrodeSelectionInCurrentGeneration = true
            }
        default:
            break
        }
    }

    private func cardsForInput(_ input: PanelInput) -> [CardSummary] {
        switch input {
        case .reconcileCards, .moveSelection:
            return cards
        case .open:
            return []
        default:
            return isCurrentPageReady ? cards : []
        }
    }

    public func reloadCards(reason: CardReloadReason = .preserveSelection) {
        reloadSequence &+= 1
        if reason == .resetToFirst {
            currentFilterVersion &+= 1
            nextCursor = nil
            pendingResetToFirst = true
            userOverrodeSelectionInCurrentGeneration = false
            dragCoordinator.clearTarget()
        }
        let sequence = reloadSequence
        let targetFilterVersion = currentFilterVersion
        var filter = currentQueryFilter
        if reason == .preserveSelection && isCurrentPageReady {
            filter.limit = max(filter.limit, UInt32(clamping: loadedItemCount))
        }
        let scope = filter.scope
        queryTask?.cancel()
        loadMoreTask?.cancel()
        loadMoreTask = nil
        queryTask = Task { [weak self] in
            guard let self else { return }
            do {
                let page = try await self.dataSource.queryCards(filter: filter)
                self.applyLoadedPage(page, sequence: sequence, filterVersion: targetFilterVersion, scope: scope)
            } catch {
                guard !Task.isCancelled, self.reloadSequence == sequence else { return }
                if self.isCurrentPageReady { self.loadedReloadSequence = sequence }
                self.lastQueryError = error.localizedDescription
                Logger.paste.error("Card query failed: \(error.localizedDescription)")
            }
        }
    }

    private func applyLoadedPage(_ page: CardPage, sequence: UInt64, filterVersion: UInt64, scope: QueryScope) {
        guard !Task.isCancelled, reloadSequence == sequence else { return }
        lastQueryError = nil
        loadedReloadSequence = sequence
        loadedFilterVersion = filterVersion
        loadedScope = scope
        cards = page.items
        dragCoordinator.pruneCardFrames(keeping: Set(cards.map(\.id)))
        loadedItemCount = cards.count
        nextCursor = page.nextCursor
        hasLoadedOnce = true
        let shouldReset = pendingResetToFirst && !userOverrodeSelectionInCurrentGeneration
        pendingResetToFirst = false
        dispatch(.reconcileCards(resetToFirst: shouldReset))
    }

    public func loadMoreIfNeeded(nearCardID id: String) {
        guard let cursor = nextCursor, shouldLoadMore(nearCardID: id) else { return }
        let token = PaginationToken(
            sequence: loadedReloadSequence,
            filterVersion: currentFilterVersion,
            cursor: cursor
        )
        var filter = currentQueryFilter
        filter.cursor = cursor
        loadMoreTask = Task { [weak self] in
            guard let self else { return }
            defer { if self.reloadSequence == token.sequence { self.loadMoreTask = nil } }
            do {
                let page = try await self.dataSource.queryCards(filter: filter)
                self.appendNextPage(page, token: token)
            } catch {
                guard !Task.isCancelled else { return }
                Logger.paste.error("Pagination query failed: \(error.localizedDescription)")
            }
        }
    }

    private func shouldLoadMore(nearCardID id: String) -> Bool {
        guard isCurrentPageReady,
              loadedReloadSequence == reloadSequence,
              loadMoreTask == nil,
              let index = cards.firstIndex(where: { $0.id == id }) else { return false }
        return index >= max(0, cards.count - 6)
    }

    private func appendNextPage(_ page: CardPage, token: PaginationToken) {
        guard !Task.isCancelled,
              loadedReloadSequence == token.sequence,
              reloadSequence == token.sequence,
              currentFilterVersion == token.filterVersion,
              nextCursor == token.cursor else { return }
        let existing = Set(cards.map(\.id))
        cards.append(contentsOf: page.items.filter { !existing.contains($0.id) })
        loadedItemCount = cards.count
        nextCursor = page.nextCursor
    }

    public func refreshSourceApps() {
        sourceAppsGeneration &+= 1
        let generation = sourceAppsGeneration
        sourceAppsTask?.cancel()
        sourceAppsTask = Task { [weak self] in
            guard let self else { return }
            do {
                let apps = try await self.dataSource.listSourceApps()
                guard !Task.isCancelled, self.sourceAppsGeneration == generation else { return }
                self.sourceApps = apps
            } catch {
                guard !Task.isCancelled else { return }
                Logger.paste.error("Source app query failed: \(error.localizedDescription)")
            }
        }
    }

    public func pasteCard(id: String, plainText: Bool = false) {
        guard canAct(on: id) else { return }
        let generation = sessionGeneration
        let filter = currentFilterVersion
        Task { [weak self] in
            guard let self, isContextActionStillValid(cardID: id, session: generation, filterVersion: filter) else { return }
            _ = await executePaste(id: id, plainText: plainText)
        }
    }

    @discardableResult
    public func executePaste(id: String, plainText: Bool = false) async -> PasteOutcome? {
        guard !pasting, focusState.isVisible, canAct(on: id) else { return nil }
        pasting = true
        defer { pasting = false }
        var generation = sessionGeneration
        let filter = currentFilterVersion
        do {
            let outcome = try await pasteHandler(id, plainText, targetPID, {
                self.sessionGeneration == generation && self.currentFilterVersion == filter
            }, {
                self.focusState = .hidden
                self.onDismissPanel()
                generation = self.sessionGeneration
            })
            handlePasteOutcome(outcome)
            return outcome
        } catch is CancellationError {
            return nil
        } catch {
            Logger.paste.error("Paste failed: \(error.localizedDescription)")
            return nil
        }
    }

    public func openLink(cardID: String) {
        loadDetailForAction(cardID: cardID, label: "Open link") { detail in
            guard case let .link(urlString, _, _, _, _) = detail,
                  let url = URL(string: urlString) else { return }
            self.dismissAndRun { self.onOpenURL(url) }
        }
    }

    public func revealInFinder(cardID: String) {
        loadDetailForAction(cardID: cardID, label: "Reveal in Finder") { detail in
            guard case let .files(files) = detail else { return }
            let existing = files.filter(\.exists).map { URL(fileURLWithPath: $0.path) }
            guard !existing.isEmpty else {
                self.presentHUD(.missingFiles)
                return
            }
            self.dismissAndRun { self.onRevealFiles(existing) }
        }
    }

    private func canAct(on cardID: String) -> Bool {
        if case .modal = focusState { return false }
        return isCurrentPageReady && cards.contains(where: { $0.id == cardID })
    }

    private func dismissAndRun(_ action: () -> Void) {
        focusState = .hidden
        onDismissPanel()
        action()
    }

    private func loadDetailForAction(cardID: String, label: String, handle: @escaping @MainActor (ItemDetail) -> Void) {
        guard canAct(on: cardID) else { return }
        let capturedSession = sessionGeneration
        let capturedFilter = currentFilterVersion
        Task { [weak self] in
            guard let self else { return }
            do {
                let detail = try await self.dataSource.loadItemDetail(id: cardID)
                guard self.isContextActionStillValid(cardID: cardID, session: capturedSession, filterVersion: capturedFilter) else {
                    return
                }
                handle(detail)
            } catch {
                Logger.paste.error("\(label) failed: \(error.localizedDescription)")
            }
        }
    }

    private func isContextActionStillValid(cardID: String, session: UInt64, filterVersion: UInt64) -> Bool {
        focusState.isVisible
            && sessionGeneration == session
            && currentFilterVersion == filterVersion
            && canAct(on: cardID)
    }

    public func engineDidUpdateItem(_ card: CardSummary) {
        if focusState.searchState?.hasActiveFilters != true, let index = cards.firstIndex(where: { $0.id == card.id }) {
            let previous = cards[index]
            if card.updatedAt <= previous.updatedAt {
                cards[index] = card
                return
            }
        }
        if focusState.isVisible, mutationTail == nil {
            reloadCards(reason: .preserveSelection)
            refreshSourceApps()
        }
    }

    public func engineDidChangeHistory() {
        if focusState.isVisible, mutationTail == nil {
            refreshPinboards()
            reloadCards(reason: .preserveSelection)
            refreshSourceApps()
        }
    }

    private func perform(_ effect: PanelEffect) {
        switch effect {
        case let .reloadCards(reason):
            reloadCards(reason: reason)
        case .dismissPanel:
            sessionGeneration &+= 1
            queryTask?.cancel()
            loadMoreTask?.cancel()
            pendingResetToFirst = false
            userOverrodeSelectionInCurrentGeneration = false
            onDismissPanel()
        case let .scrollToCard(id):
            scrollNonce &+= 1
            scrollTarget = ScrollTarget(cardID: id, nonce: scrollNonce)
        case let .paste(id, plainText):
            pasteCard(id: id, plainText: plainText)
        case let .openPreview(id):
            if let card = cards.first(where: { $0.id == id }) {
                onRequestPreview(card)
            }
        case .closePreview:
            onClosePreview()
        default: performDeckAction(effect)
        }
    }

    private func performDeckAction(_ effect: PanelEffect) {
        switch effect {
        case let .switchDeck(deck):
            switchDeck(deck)
        case let .unpinItem(boardID, id):
            setPinned(false, boardID: boardID, cardID: id)
        case let .deletePermanently(id):
            cards.removeAll { $0.id == id }
            mutate {
                try await self.dataSource.deleteItemPermanently(id: id)
            }
        case let .deleteItem(id):
            cards.removeAll { $0.id == id }
            mutate {
                try await self.dataSource.deleteItem(id: id)
            }
        default: break
        }
    }

    private var decks: [DeckSelection] { [.history] + pinboards.map { .pinboard(id: $0.id) } }

    func stepDeck(_ delta: Int, wraps: Bool) {
        let choices = decks
        guard focusState.acceptsDeckSwitch, let index = choices.firstIndex(of: activeDeck) else { return }
        let next = wraps ? (index + delta + choices.count) % choices.count : index + delta
        guard choices.indices.contains(next), next != index else { return }
        dispatch(.selectDeck(choices[next]))
    }

    private func switchDeck(_ deck: DeckSelection) {
        let choices = decks
        deckTransitionDirection = ((choices.firstIndex(of: deck) ?? 0) - (choices.firstIndex(of: activeDeck) ?? 0)).signum()
        dragCoordinator.endCardDrag()
        activeDeck = deck
        cards = []
        reloadCards(reason: .resetToFirst)
    }

    private func refreshPinboards() {
        pinboardsGeneration &+= 1
        let generation = pinboardsGeneration
        pinboardRefresh?.cancel()
        pinboardRefresh = Task { [weak self] in
            guard let self else { return }
            do {
                let fresh = try await self.dataSource.listPinboards()
                guard !Task.isCancelled, self.pinboardsGeneration == generation, self.focusState.isVisible else { return }
                self.applyPinboards(fresh)
            } catch {
                if !Task.isCancelled, self.pinboardsGeneration == generation {
                    self.presentHUD(.init(message: "读取分组失败：\(error.localizedDescription)"))
                }
            }
        }
    }

    private func applyPinboards(_ fresh: [Pinboard]) {
        let previous = pinboards
        pinboards = fresh
        dragCoordinator.prunePinboardFrames(keeping: Set(fresh.map(\.id)))
        if case let .pinboard(id) = activeDeck, !fresh.contains(where: { $0.id == id }) {
            let oldIndex = previous.firstIndex { $0.id == id } ?? 0
            let neighbor = fresh.isEmpty ? nil : fresh[min(oldIndex, fresh.count - 1)]
            dismissSecondaryFocus()
            dispatch(.selectDeck(neighbor.map { .pinboard(id: $0.id) } ?? .history))
        } else if case let .pinboard(id) = focusState.searchState?.scope, !fresh.contains(where: { $0.id == id }) {
            dismissSecondaryFocus()
            dispatch(.setSearchScope(.activeDeck))
        }
    }

    private func dismissSecondaryFocus() {
        switch focusState {
        case .previewing: dispatch(.closePreview)
        case .modal: dispatch(.closeModal)
        default: break
        }
    }

    // A failed optimistic edit is reconciled from the committed engine state.
    private func mutate(_ action: @escaping @MainActor () async throws -> Void) {
        let previous = mutationTail
        mutationSequence &+= 1
        let sequence = mutationSequence
        mutationTail = Task {
            await previous?.value
            do { try await action() }
            catch { presentHUD(.init(message: "操作失败：\(error.localizedDescription)")) }
            guard mutationSequence == sequence else { return }
            mutationTail = nil
            engineDidChangeHistory()
        }
    }

    func createPinboard(name: String, color: PinboardColor, pinCardID: String?) {
        let session = sessionGeneration
        mutate {
            let board = try await self.dataSource.createPinboard(name: name, color: color, pinCardID: pinCardID)
            guard session == self.sessionGeneration, self.focusState.isVisible else { return }
            self.pinboardRefresh?.cancel()
            if !self.pinboards.contains(where: { $0.id == board.id }) { self.pinboards.append(board) }
            self.dispatch(.selectDeck(.pinboard(id: board.id)))
        }
    }

    func updatePinboard(_ board: Pinboard, name: String?, color: PinboardColor?) {
        mutate {
            if let index = self.pinboards.firstIndex(where: { $0.id == board.id }) {
                if let name { self.pinboards[index].name = name }
                if let color { self.pinboards[index].color = color }
            }
            _ = try await self.dataSource.updatePinboard(id: board.id, name: name, color: color)
        }
    }

    func requestDeletePinboard(id: String) {
        let session = sessionGeneration
        mutate {
            let result = try await self.dataSource.deletePinboardIfEmpty(id: id)
            guard case let .notEmpty(board) = result,
                  self.sessionGeneration == session, self.focusState.acceptsDeckSwitch else { return }
            self.pinboardRefresh?.cancel()
            if let index = self.pinboards.firstIndex(where: { $0.id == id }) {
                self.pinboards[index] = board
            }
            self.dispatch(.openModal(.confirmDeletePinboard(board)))
        }
    }

    func deletePinboard(_ board: Pinboard) {
        mutate { try await self.dataSource.deletePinboard(id: board.id) }
    }

    func reorderPinboards(ids: [String]) {
        pinboardsGeneration &+= 1
        pinboardRefresh?.cancel()
        pinboardRefresh = nil
        let order = ids.compactMap { id in pinboards.first { $0.id == id } }
        if Set(order.map(\.id)).count == pinboards.count, order.count == pinboards.count {
            pinboards = order
        }
        mutate {
            try await self.dataSource.reorderPinboards(ids: ids)
        }
    }

    public func pinCardFromDrag(cardID: String, to boardID: String) {
        let alreadyKnown = cards.first(where: { $0.id == cardID })?.pinboardIds.contains(boardID) == true
        if !alreadyKnown {
            if let index = cards.firstIndex(where: { $0.id == cardID }) {
                cards[index].pinboardIds.append(boardID)
            }
            dragCoordinator.triggerDropPulse(pinboardID: boardID)
        }
        mutate {
            do {
                let added = try await self.dataSource.pinItem(pinboardId: boardID, itemId: cardID)
                if !added {
                    self.dragCoordinator.cancelDropPulse()
                    self.presentHUD(.alreadyInPinboard)
                } else if alreadyKnown {
                    self.dragCoordinator.triggerDropPulse(pinboardID: boardID)
                }
            } catch {
                self.dragCoordinator.cancelDropPulse()
                throw error
            }
        }
    }

    public func moveCardInActivePinboard(cardID: String, to index: Int) {
        guard canReorderActivePinboard,
              case let .pinboard(boardID) = activeDeck,
              let from = cards.firstIndex(where: { $0.id == cardID }) else { return }
        let clamped = min(max(0, index), max(0, cards.count - 1))
        guard clamped != from else { return }
        movePinboardItem(boardID: boardID, cardID: cardID, toIndex: UInt32(clamped))
    }

    func setPinned(_ pinned: Bool, boardID: String, cardID: String) {
        mutate {
            if let index = self.cards.firstIndex(where: { $0.id == cardID }) {
                if pinned {
                    if !self.cards[index].pinboardIds.contains(boardID) { self.cards[index].pinboardIds.append(boardID) }
                } else if self.currentQueryFilter.scope == .pinboard(id: boardID) {
                    self.cards.remove(at: index)
                } else {
                    self.cards[index].pinboardIds.removeAll { $0 == boardID }
                }
            }
            if pinned { _ = try await self.dataSource.pinItem(pinboardId: boardID, itemId: cardID) }
            else { try await self.dataSource.unpinItem(pinboardId: boardID, itemId: cardID) }
        }
    }

    func movePinboardItem(boardID: String, cardID: String, toIndex: UInt32) {
        if currentQueryFilter.scope == .pinboard(id: boardID),
           let from = cards.firstIndex(where: { $0.id == cardID }) {
            let card = cards.remove(at: from)
            cards.insert(card, at: min(Int(toIndex), cards.count))
            reloadSequence &+= 1
            queryTask?.cancel()
            queryTask = nil
            loadMoreTask?.cancel()
            loadMoreTask = nil
            nextCursor = nil
        }
        mutate {
            try await self.dataSource.movePinboardItem(pinboardId: boardID, itemId: cardID, toIndex: toIndex)
        }
    }

    func renameCard(id: String, title: String?) {
        mutate {
            if let index = self.cards.firstIndex(where: { $0.id == id }) { self.cards[index].customTitle = title }
            _ = try await self.dataSource.renameItem(id: id, title: title)
        }
    }

    private func refreshMetadata() {
        metadataTask?.cancel()
        metadataTask = Task { [weak self] in
            guard let self else { return }
            do {
                async let paused = self.dataSource.isCapturePaused()
                async let settings = self.dataSource.getSettings()
                let (isPausedNow, currentSettings) = try await (paused, settings)
                guard !Task.isCancelled else { return }
                self.isPaused = isPausedNow
                self.applySettings(currentSettings)
            } catch {
                guard !Task.isCancelled else { return }
                Logger.paste.error("Refresh panel metadata failed: \(error.localizedDescription)")
            }
        }
    }

    private func handlePasteOutcome(_ outcome: PasteOutcome) {
        switch outcome {
        case .pasted, .copied:
            break
        case .copiedTargetChanged:
            presentHUD(.init(message: "已复制，按 ⌘V 粘贴"))
        case .copiedNeedsAccessibilityPermission:
            presentHUD(.accessibilityFallback)
        case .missingFiles:
            presentHUD(.missingFiles)
        case .noPlainText:
            presentHUD(.noPlainText)
        }
    }

    func presentHUD(_ notice: HUDNotice) {
        lastHUDNotice = notice
        onShowHUD(notice)
    }
}
