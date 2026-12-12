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
    static let missingDragFiles = HUDNotice(message: "文件已失效")
    public static let readFailed = HUDNotice(message: "无法读取该条记录")
    public static let noPlainText = HUDNotice(message: "当前项目不支持纯文本粘贴")
    public static let alreadyInPinboard = HUDNotice(message: "已在此分组中")
    static let lastReferenceProtected = HUDNotice(message: "卡片没有其他保留位置，已取消移出")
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
    public let dragCoordinator: DeckDragCoordinator

    public private(set) var focusState: PanelFocusState = .hidden
    public private(set) var activeDeck: DeckSelection = .history
    public private(set) var deckTransitionDirection = 0
    private struct PendingWrite {
        let edit: PanelEdit
        let panelSession: UInt64
        let interaction: UInt64
        let filterVersion: UInt64
        let dropID: UUID?
    }

    // The last confirmed snapshot never contains speculative edits. After a
    // failure we replay only later writes, even if the next database read fails.
    private var committed = PanelContent()
    private var projected: PanelContent?
    @ObservationIgnored private var writes: [PendingWrite] = []
    @ObservationIgnored private var writeTask: Task<Bool, Never>?
    @ObservationIgnored private var clearingHistory = false
    @ObservationIgnored private var latestDrop: UUID?
    private var content: PanelContent { projected ?? committed }
    private var pinboardRefresh: Task<Void, Never>?
    public var pinboards: [Pinboard] { content.pinboards }
    var displayedPage: DeckPage? { content.page }
    public var cards: [CardSummary] {
        guard let page = displayedPage, page.deck == activeDeck else { return [] }
        return page.cards
    }
    public private(set) var sourceApps: [SourceAppSummary] = []
    public var nextCursor: CardCursor? { isCurrentPageReady ? displayedPage?.cursor : nil }
    public private(set) var isPaused: Bool = false
    public private(set) var shortcutDisplay: String = "⇧⌘V"
    public private(set) var quickPasteModifier: QuickPasteModifier = .command
    private(set) var plainTextKey: PlainTextModifier = .shift
    public private(set) var showDuringScreenSharing: Bool = false
    public var hasLoadedOnce: Bool { displayedPage != nil }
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

    typealias SessionPasteHandler = @MainActor (String, Bool, pid_t?, @escaping () -> Bool, @escaping () -> Void) async throws -> PasteOutcome
    private let pasteHandler: SessionPasteHandler
    private var targetPID: pid_t?
    private var pasting = false
    private var panelSession: UInt64 = 0
    private var interactionGeneration: UInt64 = 0
    private var currentFilterVersion: UInt64 = 0
    private var userOverrodeSelectionInCurrentGeneration: Bool = false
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
         dragCoordinator: DeckDragCoordinator = DeckDragCoordinator(),
         pasteHandler: @escaping SessionPasteHandler) {
        self.dataSource = dataSource
        self.appIcons = appIcons
        self.imageCache = imageCache
        self.dragCoordinator = dragCoordinator
        self.pasteHandler = pasteHandler
    }

    public var isCurrentPageReady: Bool {
        displayedPage?.version == currentFilterVersion
    }

    public var canReorderActivePinboard: Bool {
        guard case let .pinboard(boardID) = activeDeck,
              !focusState.hasModalFocus,
              focusState.searchState?.hasActiveFilters != true,
              isCurrentPageReady,
              displayedPage?.scope == .pinboard(id: boardID) else {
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
        isCurrentPageReady ? displayedPage?.emptyState ?? .none : .none
    }

    public func openPanel(targetPID: pid_t? = nil) {
        self.targetPID = targetPID
        panelSession &+= 1
        interactionGeneration &+= 1
        dragCoordinator.endCardDrag()
        dragCoordinator.cancelDropPulse()
        latestDrop = nil
        committed.page = nil
        projectWrites()
        activeDeck = .history
        deckTransitionDirection = 0
        refreshPinboards()
        dispatch(.open(firstCardID: nil))
        refreshSourceApps()
        refreshMetadata()
    }

    public func closePanel() {
        panelSession &+= 1
        interactionGeneration &+= 1
        dragCoordinator.endCardDrag()
        dragCoordinator.cancelDropPulse()
        latestDrop = nil
        cancelPageReads()
        pinboardRefresh?.cancel()
        sourceAppsTask?.cancel()
        metadataTask?.cancel()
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
        if hadModalFocus != focusState.hasModalFocus {
            interactionGeneration &+= 1
            dragCoordinator.endCardDrag()
        }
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

    private func cancelPageReads() {
        queryTask?.cancel()
        queryTask = nil
        loadMoreTask?.cancel()
        loadMoreTask = nil
    }

    public func reloadCards(reason: CardReloadReason = .preserveSelection) {
        cancelPageReads()
        if reason == .resetToFirst {
            currentFilterVersion &+= 1
            userOverrodeSelectionInCurrentGeneration = false
            dragCoordinator.endCardDrag()
            lastQueryError = nil
        }
        // Draining the queue always requests the latest filter once. Reads
        // started before a write are cancelled when that write is enqueued.
        guard writeTask == nil else { return }
        var filter = currentQueryFilter
        if isCurrentPageReady, let page = displayedPage {
            // A successful reorder invalidates the old cursor. If its refresh
            // failed, the last visible row will not necessarily appear again.
            let extra = lastQueryError == nil ? 0 : Int(filter.limit)
            filter.limit = max(filter.limit, UInt32(clamping: page.loadedCount + extra))
        }
        let version = currentFilterVersion
        let deck = activeDeck
        let filtered = focusState.searchState?.hasActiveFilters == true
        queryTask = Task { [weak self, dataSource, filter] in
            do {
                let result = try await dataSource.queryCards(filter: filter)
                guard !Task.isCancelled, let self else { return }
                self.queryTask = nil
                self.applyLoadedPage(DeckPage(deck: deck, scope: filter.scope, version: version,
                                              filtered: filtered, result: result))
            } catch {
                guard !Task.isCancelled, let self else { return }
                self.queryTask = nil
                self.lastQueryError = error.localizedDescription
                Logger.paste.error("Card query failed: \(error.localizedDescription)")
            }
        }
    }

    private func applyLoadedPage(_ page: DeckPage) {
        let shouldReset = !isCurrentPageReady && !userOverrodeSelectionInCurrentGeneration
        if let previous = displayedPage?.deck, previous != page.deck {
            let choices = decks
            if let old = choices.firstIndex(of: previous), let new = choices.firstIndex(of: page.deck) {
                deckTransitionDirection = (new - old).signum()
            }
        }
        lastQueryError = nil
        committed.page = page
        dragCoordinator.pruneCardFrames(keeping: Set(page.cards.map(\.id)))
        dispatch(.reconcileCards(resetToFirst: shouldReset))
    }

    public func loadMoreIfNeeded(nearCardID id: String) {
        guard writeTask == nil, queryTask == nil, loadMoreTask == nil,
              let cursor = nextCursor,
              let index = cards.firstIndex(where: { $0.id == id }),
              index >= max(0, cards.count - 6) else { return }
        var filter = currentQueryFilter
        filter.cursor = cursor
        loadMoreTask = Task { [weak self, dataSource, filter] in
            defer { if !Task.isCancelled { self?.loadMoreTask = nil } }
            do {
                let result = try await dataSource.queryCards(filter: filter)
                guard !Task.isCancelled, let self, self.nextCursor == cursor else { return }
                self.committed.page?.append(result)
                self.lastQueryError = nil
            } catch {
                guard !Task.isCancelled, let self, self.nextCursor == cursor else { return }
                self.lastQueryError = error.localizedDescription
                Logger.paste.error("Pagination query failed: \(error.localizedDescription)")
            }
        }
    }

    public func refreshSourceApps() {
        sourceAppsTask?.cancel()
        sourceAppsTask = Task { [weak self] in
            guard let self else { return }
            do {
                let apps = try await self.dataSource.listSourceApps()
                guard !Task.isCancelled else { return }
                self.sourceApps = apps
            } catch {
                guard !Task.isCancelled else { return }
                Logger.paste.error("Source app query failed: \(error.localizedDescription)")
            }
        }
    }

    public func pasteCard(id: String, plainText: Bool = false) {
        guard canAct(on: id) else { return }
        let generation = interactionGeneration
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
        var generation = interactionGeneration
        let filter = currentFilterVersion
        do {
            let outcome = try await pasteHandler(id, plainText, targetPID, {
                self.interactionGeneration == generation && self.currentFilterVersion == filter
                    && (!self.focusState.isVisible || self.canAct(on: id))
            }, {
                self.focusState = .hidden
                self.onDismissPanel()
                generation = self.interactionGeneration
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

    // An AppKit menu or a drag preparation can outlive the view that created it.
    func cardInteractionCheck(id: String, version: UInt64) -> @MainActor () -> Bool {
        let session = interactionGeneration
        return { [weak self] in
            guard let self, self.focusState.acceptsDeckSwitch else { return false }
            return self.isContextActionStillValid(cardID: id, session: session, filterVersion: version)
        }
    }

    private func canAct(on cardID: String) -> Bool {
        guard focusState.isVisible else { return false }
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
        let capturedSession = interactionGeneration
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
                guard self.isContextActionStillValid(cardID: cardID, session: capturedSession,
                                                     filterVersion: capturedFilter) else { return }
                Logger.paste.error("\(label) failed: \(error.localizedDescription)")
                self.presentHUD(.readFailed)
            }
        }
    }

    private func isContextActionStillValid(cardID: String, session: UInt64, filterVersion: UInt64) -> Bool {
        focusState.isVisible
            && interactionGeneration == session
            && currentFilterVersion == filterVersion
            && canAct(on: cardID)
    }

    public func engineDidUpdateItem(_ card: CardSummary) {
        guard focusState.isVisible, writeTask == nil else { return }
        if isCurrentPageReady, let index = cards.firstIndex(where: { $0.id == card.id }) {
            let previous = cards[index]
            guard card.updatedAt >= previous.updatedAt else { return }
            // Link fetches have no ordering authority over title or membership.
            if card.updatedAt == previous.updatedAt, card.kind == .link,
               displayedPage?.filtered == false, queryTask == nil {
                committed.page?.cards[index].metadata = card.metadata
                return
            }
        }
        reloadCards()
        refreshSourceApps()
    }

    public func engineDidChangeHistory() {
        guard focusState.isVisible, writeTask == nil, !clearingHistory else { return }
        refreshPinboards()
        reloadCards()
        refreshSourceApps()
    }

    private func perform(_ effect: PanelEffect) {
        switch effect {
        case let .reloadCards(reason):
            reloadCards(reason: reason)
        case .dismissPanel:
            closePanel()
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
        case let .switchDeck(deck):
            switchDeck(deck)
        case let .unpinItem(boardID, id):
            setPinned(false, boardID: boardID, cardID: id)
        case let .deletePermanently(id):
            enqueue(.deletePermanently(id: id))
        case let .deleteItem(id):
            removeReference(id: id, boardID: nil)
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
        activeDeck = deck
        reloadCards(reason: .resetToFirst)
    }

    private func refreshPinboards() {
        pinboardRefresh?.cancel()
        guard writeTask == nil else { return }
        pinboardRefresh = Task { [weak self, dataSource] in
            do {
                let fresh = try await dataSource.listPinboards()
                guard !Task.isCancelled, let self, self.focusState.isVisible else { return }
                let previous = self.pinboards
                self.committed.pinboards = fresh
                self.reconcilePinboards(previous: previous)
            } catch {
                guard !Task.isCancelled, let self, self.focusState.isVisible else { return }
                self.presentHUD(.init(message: "读取分组失败：\(error.localizedDescription)"))
            }
        }
    }

    private func reconcilePinboards(previous: [Pinboard]) {
        let fresh = pinboards
        dragCoordinator.prunePinboardFrames(keeping: Set(fresh.map(\.id)))
        if case let .pinboard(id) = activeDeck, !fresh.contains(where: { $0.id == id }) {
            let oldIndex = previous.firstIndex { $0.id == id } ?? 0
            let neighbor = fresh.isEmpty ? nil : fresh[min(oldIndex, fresh.count - 1)]
            deckTransitionDirection = oldIndex < fresh.count ? 1 : -1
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

    // Take the barrier synchronously with the user's confirmation. Captures stay
    // independent, while no new panel edit may slip between the drain and clear.
    func beginHistoryClear() -> Task<Bool, Never>? {
        clearingHistory = true
        return writeTask
    }

    func endHistoryClear() {
        clearingHistory = false
        engineDidChangeHistory()
    }

    private func enqueue(_ edit: PanelEdit, dropID: UUID? = nil) {
        guard !clearingHistory else {
            if dropID != nil { dragCoordinator.cancelDropPulse() }
            presentHUD(.init(message: "正在清空历史记录，请稍后再试"))
            return
        }
        cancelPageReads()
        pinboardRefresh?.cancel()
        writes.append(PendingWrite(edit: edit, panelSession: panelSession, interaction: interactionGeneration,
                                   filterVersion: currentFilterVersion, dropID: dropID))
        if writeTask == nil {
            // A single FIFO drain survives panel dismissal. UI feedback does not.
            writeTask = Task { await drainWrites() }
        }
        projectWrites()
    }

    private func projectWrites() {
        if writes.isEmpty {
            projected = nil
        } else {
            var result = committed
            for write in writes { result.apply(write.edit) }
            projected = result
        }
        if isCurrentPageReady {
            dispatch(.reconcileCards(resetToFirst: false))
        }
    }

    private func drainWrites() async -> Bool {
        var pinsSaved = true
        while let write = writes.first {
            let result: Result<PanelEdit.Receipt, Error>
            do { result = .success(try await write.edit.save(using: dataSource)) }
            catch {
                if write.edit.addsReference { pinsSaved = false }
                Logger.paste.error("Panel edit failed: \(error.localizedDescription)")
                result = .failure(error)
            }
            let previous = pinboards
            writes.removeFirst()
            if case let .success(receipt) = result {
                committed.apply(write.edit, receipt: receipt)
            }
            projectWrites()
            guard focusState.isVisible else { continue }
            if previous.map(\.id) != pinboards.map(\.id) { reconcilePinboards(previous: previous) }
            guard write.panelSession == panelSession else { continue }
            // A preview invalidates navigation side effects, but an edit that
            // failed during that preview still needs an explanation.
            if case .success = result, write.interaction != interactionGeneration { continue }
            handleReceipt(result, for: write)
        }
        writeTask = nil
        if !clearingHistory { engineDidChangeHistory() }
        return pinsSaved
    }

    private func handleReceipt(_ result: Result<PanelEdit.Receipt, Error>, for write: PendingWrite) {
        let currentDrop = write.dropID != nil && write.dropID == latestDrop
        switch result {
        case let .success(.board(board)) where write.filterVersion == currentFilterVersion:
            if case .create = write.edit { dispatch(.selectDeck(.pinboard(id: board.id))) }
        case let .success(.needsConfirmation(board)) where write.filterVersion == currentFilterVersion:
            dispatch(.openModal(.confirmDeletePinboard(board)))
        case .success(.pinned(added: false)) where currentDrop:
            dragCoordinator.cancelDropPulse()
            presentHUD(.alreadyInPinboard)
        case let .failure(error):
            if currentDrop { dragCoordinator.cancelDropPulse() }
            if case .removeReference(_, _, true) = write.edit, case PasteError.InvalidInput = error {
                presentHUD(.lastReferenceProtected)
            } else {
                presentHUD(.init(message: "操作失败：\(error.localizedDescription)"))
            }
        default: break
        }
    }

    func createPinboard(name: String, color: PinboardColor, pinCardID: String?) {
        enqueue(.create(name: name, color: color, pinCardID: pinCardID))
    }

    func updatePinboard(_ board: Pinboard, name: String?, color: PinboardColor?) {
        enqueue(.update(id: board.id, name: name, color: color))
    }

    func requestDeletePinboard(id: String) {
        enqueue(.deleteBoard(id: id, confirmed: false))
    }

    func deletePinboard(_ board: Pinboard) {
        enqueue(.deleteBoard(id: board.id, confirmed: true))
    }

    func reorderPinboards(ids: [String]) {
        guard ids.count == pinboards.count, Set(ids) == Set(pinboards.map(\.id)) else { return }
        enqueue(.orderBoards(ids))
    }

    public func pinCardFromDrag(cardID: String, to boardID: String) {
        guard canAct(on: cardID), pinboards.contains(where: { $0.id == boardID }) else { return }
        let dropID = UUID()
        latestDrop = dropID
        if cards.first(where: { $0.id == cardID })?.pinboardIds.contains(boardID) != true {
            dragCoordinator.triggerDropPulse(pinboardID: boardID)
        }
        enqueue(.pin(boardID: boardID, cardID: cardID), dropID: dropID)
    }

    public func moveCardInActivePinboard(cardID: String, to index: Int) {
        guard canReorderActivePinboard,
              case let .pinboard(boardID) = activeDeck,
              let from = cards.firstIndex(where: { $0.id == cardID }) else { return }
        let target = min(max(0, index), cards.count - 1)
        guard target != from else { return }
        enqueue(.move(boardID: boardID, cardID: cardID, toIndex: UInt32(target)))
    }

    func setPinned(_ pinned: Bool, boardID: String, cardID: String) {
        guard canAct(on: cardID) else { return }
        if pinned { enqueue(.pin(boardID: boardID, cardID: cardID)) }
        else { removeReference(id: cardID, boardID: boardID) }
    }

    private func removeReference(id: String, boardID: String?) {
        guard let card = cards.first(where: { $0.id == id }) else { return }
        let retained = (boardID != nil && card.inHistory) || card.pinboardIds.contains { $0 != boardID }
        enqueue(.removeReference(id: id, boardID: boardID, requireRetained: retained))
    }

    func renameCard(id: String, title: String?) {
        guard canAct(on: id) else { return }
        enqueue(.rename(id: id, title: title))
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
