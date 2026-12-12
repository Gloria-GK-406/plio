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

    public private(set) var focusState: PanelFocusState = .hidden
    public private(set) var cards: [CardSummary] = []
    // A preview bubble points at a specific on-screen card. Keep the strip and
    // its numbered shortcuts on that snapshot while the live page refreshes.
    private struct PreviewSnapshot {
        var cards: [CardSummary]
        var latestCaptureID: String?
    }
    private var preview: PreviewSnapshot?
    var deckCards: [CardSummary] { preview?.cards ?? cards }
    let arrivals = LiveCardArrivals()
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

    private struct PaginationToken: Sendable, Equatable {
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
    @ObservationIgnored private var mountedCardIDs: Set<String> = []
    private var loadedFilterVersion: UInt64 = 0
    private var reloadSequence: UInt64 = 0
    private var loadedReloadSequence: UInt64 = 0
    private var pendingResetToFirst: Bool = false
    private var sourceAppsGeneration: UInt64 = 0
    private var scrollNonce: UInt64 = 0
    @ObservationIgnored private var pendingUpdates = PanelCardUpdates()
    private(set) var queryTask: Task<Void, Never>?
    private(set) var loadMoreTask: Task<Void, Never>?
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

    private var paginationToken: PaginationToken? {
        guard isCurrentPageReady, loadedReloadSequence == reloadSequence, let cursor = nextCursor else { return nil }
        return PaginationToken(sequence: loadedReloadSequence, filterVersion: currentFilterVersion, cursor: cursor)
    }

    public var currentQueryFilter: QueryFilter {
        focusState.searchState?.queryFilter() ?? QueryFilter(limit: 40)
    }

    public var currentSuggestions: [SearchSuggestion] {
        guard case let .searching(search) = focusState else { return [] }
        return SuggestionMatcher.match(query: search.query, excluding: search.tokens, sourceApps: sourceApps)
    }

    public var emptyState: PanelEmptyState {
        guard hasLoadedOnce, isCurrentPageReady, deckCards.isEmpty else { return .none }
        if focusState.searchState?.hasActiveFilters == true {
            return .noSearchResults
        }
        return .noHistory
    }

    public func openPanel(targetPID: pid_t? = nil) {
        self.targetPID = targetPID
        preview = nil
        sessionGeneration &+= 1
        dispatch(.open(firstCardID: nil))
        refreshSourceApps()
        refreshMetadata()
    }

    public func closePanel() {
        preview = nil
        resetLiveArrivals()
        sessionGeneration &+= 1
        queryTask?.cancel()
        loadMoreTask?.cancel()
        pendingResetToFirst = false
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
        let effects = PanelFocusMachine.reduce(
            state: &focusState,
            input: input,
            cards: cardsForInput(input),
            sourceApps: sourceApps
        )
        for effect in effects {
            perform(effect)
        }
    }

    private func trackManualSelectionOverride(for input: PanelInput) {
        switch input {
        case .selectCard, .moveSelection:
            if !cards.isEmpty {
                pendingResetToFirst = false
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
            return isCurrentPageReady ? deckCards : []
        }
    }

    public func reloadCards(reason: CardReloadReason = .preserveSelection) {
        reloadSequence &+= 1
        if reason == .resetToFirst {
            resetLiveArrivals()
            currentFilterVersion &+= 1
            loadedItemCount = 0
            nextCursor = nil
            pendingResetToFirst = true
        }
        let sequence = reloadSequence
        var filter = currentQueryFilter
        let windowLimit = max(Int(filter.limit), loadedItemCount)
        filter.limit = pendingUpdates.queryLimit(loaded: loadedItemCount, minimum: filter.limit)
        queryTask?.cancel()
        loadMoreTask?.cancel()
        loadMoreTask = nil
        let previewID = previewToVerify
        queryTask = Task { [weak self, dataSource] in
            while !Task.isCancelled {
                let result = await PanelCardUpdates.fetch(filter, from: dataSource, previewID: previewID)
                guard !Task.isCancelled, let self, reloadSequence == sequence else { return }
                // OCR can displace the selection without an item event. Check it
                // again after each await, including changes made during a search.
                if case let .success(snapshot) = result, needsLargerWindow(snapshot.page) {
                    filter.limit = UInt32(clamping: snapshot.page.items.count * 2)
                    continue
                }
                finishReload(result, windowLimit: windowLimit)
                return
            }
        }
    }

    private func finishReload(_ result: Result<PanelCardUpdates.Snapshot, Error>, windowLimit: Int) {
        let resumeTail = isCurrentPageReady && hasMountedTail
        switch result {
        case let .success(snapshot):
            applyLoadedPage(snapshot, windowLimit: windowLimit)
        case let .failure(error):
            pendingUpdates.silenceCaptures()
            if isCurrentPageReady { loadedReloadSequence = reloadSequence }
            lastQueryError = error.localizedDescription
            Logger.paste.error("Card query failed: \(error.localizedDescription)")
        }
        loadMountedTailIfNeeded(resuming: resumeTail)
    }

    private func needsLargerWindow(_ page: CardPage) -> Bool {
        guard isCurrentPageReady, let cursor = page.nextCursor else { return false }
        let selected = focusState.selectedCardID
        let returnID: String? = switch focusState {
        case let .previewing(_, .browsing(id)): id
        case let .previewing(_, .searching(search)): search.selectedCardID
        default: nil
        }
        return cards.contains { card in
            guard card.id == selected || card.id == returnID else { return false }
            return (card.updatedAt, card.id) < (cursor.updatedAt, cursor.id)
                && !page.items.contains { $0.id == card.id }
        }
    }

    private var previewToVerify: String? {
        guard pendingUpdates.historyChanged, case let .previewing(id, .searching(search)) = focusState,
              search.hasActiveFilters else { return nil }
        return id
    }

    private func applyLoadedPage(_ snapshot: PanelCardUpdates.Snapshot, windowLimit: Int) {
        let captures = isCurrentPageReady
            ? pendingUpdates.captures(in: snapshot.page, previous: cards, limit: windowLimit) : []
        // A live capture directs the strip back to the front. Only a passive
        // refresh or an open preview needs to retain displaced rows.
        let preserveWindow = captures.isEmpty || preview != nil
        let page = snapshot.page.keepingWindow(
            limit: windowLimit, retaining: preserveWindow ? Set(cards.map(\.id)) : []
        )
        let selectFirst = pendingResetToFirst || cards.isEmpty
        let historyChanged = pendingUpdates.historyChanged
        pendingUpdates = PanelCardUpdates()
        showArrivals(captures, on: page)
        lastQueryError = nil
        loadedReloadSequence = reloadSequence
        loadedFilterVersion = currentFilterVersion
        cards = page.items
        loadedItemCount = cards.count
        nextCursor = page.nextCursor
        hasLoadedOnce = true
        if preview != nil {
            if let latest = captures.first { preview?.latestCaptureID = latest.id }
            if historyChanged { reconcilePreview(verifiedID: snapshot.verifiedPreviewID) }
        } else {
            dispatch(.reconcileCards(resetToFirst: selectFirst, capturedID: captures.first?.id))
        }
        pendingResetToFirst = false
    }

    private func showArrivals(_ captures: [MatchedCapture], on page: CardPage) {
        if isDeckRevealed && preview == nil {
            arrivals.present(captures, in: page.items.map(\.id))
        } else {
            arrivals.clear()
        }
    }

    private func reconcilePreview(verifiedID: String?) {
        guard case let .previewing(id, _) = focusState else { return }
        var liveIDs = Set(cards.map(\.id))
        if let verifiedID { liveIDs.insert(verifiedID) }
        guard liveIDs.contains(id) else {
            dispatch(.closePreview)
            return
        }
        // A deletion or retention pass must not leave stale cards visible.
        preview?.cards.removeAll { !liveIDs.contains($0.id) }
    }

    private func resetLiveArrivals() {
        pendingUpdates = PanelCardUpdates()
        arrivals.clear()
    }

    public func loadMoreIfNeeded(nearCardID id: String) {
        mountedCardIDs.insert(id)
        loadMountedTailIfNeeded()
    }

    func cardDisappeared(id: String) {
        mountedCardIDs.remove(id)
    }

    private var hasMountedTail: Bool {
        cards.suffix(6).contains { mountedCardIDs.contains($0.id) }
    }

    // A refresh can introduce a cursor or interrupt pagination without remounting the tail.
    private func loadMountedTailIfNeeded(resuming: Bool = false) {
        guard focusState.isVisible, loadMoreTask == nil, let token = paginationToken,
              resuming || hasMountedTail else { return }
        let filter = focusState.searchState?.queryFilter(cursor: token.cursor) ?? QueryFilter(cursor: token.cursor, limit: 40)
        loadMoreTask = Task { [weak self] in
            guard !Task.isCancelled, let self else { return }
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

    private func appendNextPage(_ page: CardPage, token: PaginationToken) {
        guard !Task.isCancelled, paginationToken == token else { return }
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
            guard !Task.isCancelled, let self else { return }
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
        isCurrentPageReady && deckCards.contains(where: { $0.id == cardID })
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

    // A title can add or remove a search hit. An in-flight query may also
    // contain the old title. Both cases need a fresh snapshot.
    private func applyMetadataIfPossible(_ card: CardSummary, at index: Int?) -> Bool {
        guard currentQueryFilter.query == nil,
              loadedReloadSequence == reloadSequence, loadMoreTask == nil else { return false }
        if let index, cards[index].updatedAt == card.updatedAt {
            cards[index] = card
        }
        return true
    }

    public func engineDidUpdateItem(_ card: CardSummary, cause: ItemUpdateCause) {
        guard focusState.isVisible else { return }
        let index = cards.firstIndex { $0.id == card.id }
        if let index, cards[index].updatedAt > card.updatedAt { return }
        if cause == .linkMetadata, applyMetadataIfPossible(card, at: index) { return }

        pendingUpdates.record(card, cause: cause, query: currentQueryFilter.query)
        reloadCards(reason: .preserveSelection)
        if cause == .capture { refreshSourceApps() }
    }

    func imageTextIndexChanged() {
        guard focusState.isVisible else { return }
        let filter = currentQueryFilter
        guard filter.query != nil, filter.kinds.isEmpty || filter.kinds.contains(.image) else { return }
        reloadCards(reason: .preserveSelection)
    }

    public func engineDidChangeHistory() {
        if focusState.isVisible {
            // History changes can invalidate a preview. A capture or title update
            // alone can merely move a card out of the current filter.
            pendingUpdates.historyChanged = true
            reloadCards(reason: .preserveSelection)
            refreshSourceApps()
        }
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
            arrivals.clear()
            if let card = cards.first(where: { $0.id == id }) {
                preview = PreviewSnapshot(cards: cards)
                onRequestPreview(card)
            }
        case .closePreview:
            let latest = preview?.latestCaptureID
            preview = nil
            dispatch(.reconcileCards(resetToFirst: false, capturedID: latest))
            onClosePreview()
        case let .deleteItem(id):
            deleteItemOptimistically(id: id)
        }
    }

    private func deleteItemOptimistically(id: String) {
        pendingUpdates.remove(id: id)
        arrivals.remove(id: id)
        cards.removeAll { $0.id == id }
        Task { [weak self] in
            guard let self else { return }
            do {
                try await self.dataSource.deleteItem(id: id)
                self.refreshSourceApps()
            } catch {
                Logger.paste.error("Delete item failed: \(error.localizedDescription)")
                self.reloadCards()
            }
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
