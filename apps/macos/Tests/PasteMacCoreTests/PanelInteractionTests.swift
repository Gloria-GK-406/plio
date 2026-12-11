import AppKit
import Carbon.HIToolbox
import PasteCoreBridge
@testable import PasteMacCore
import class SwiftUI.NSHostingView
import Synchronization
import Testing

private func makeCard(
    id: String,
    kind: ItemKind = .text,
    preview: String = "sample",
    appID: String = "com.apple.Safari",
    appName: String = "Safari",
    updatedAt: Int64 = 1_700_000_000_000
) -> CardSummary {
    let metadata: CardMetadata = switch kind {
    case .text: .text(characters: UInt64(preview.count), lines: 1, richFormat: nil)
    case .image: .image(width: 800, height: 600, format: "png")
    case .link: .link(domain: "example.com", path: "/docs", title: "Example Docs", faviconBlobHash: nil)
    case .files: .files(count: 2, firstName: "report.pdf")
    case .color: .color(color: ColorMetadata(hex: "#3B82F6", rgba: Data([59, 130, 246, 255]), hsl: [217, 0.91, 0.60]))
    }
    return CardSummary(
        id: id,
        kind: kind,
        previewText: preview,
        metadata: metadata,
        thumbnailPath: nil,
        sourceAppId: appID,
        sourceAppName: appName,
        byteSize: 64,
        createdAt: updatedAt,
        updatedAt: updatedAt
    )
}

private let sampleApps: [SourceAppSummary] = [
    SourceAppSummary(id: "com.apple.Safari", name: "Safari", count: 14),
    SourceAppSummary(id: "com.apple.mail", name: "Mail", count: 8),
    SourceAppSummary(id: "com.microsoft.VSCode", name: "Visual Studio Code", count: 22),
    SourceAppSummary(id: "com.apple.Terminal", name: "Terminal", count: 5)
]

// MARK: - 1. Focus State Machine & IME Protection

@Test func focusStateMachineTransitionsAndGradedEscape() {
    let cards = [makeCard(id: "c1"), makeCard(id: "c2"), makeCard(id: "c3")]
    var state: PanelFocusState = .hidden

    // Open -> browsing first card
    let openEffects = PanelFocusMachine.reduce(state: &state, input: .open(firstCardID: nil), cards: cards, sourceApps: sampleApps)
    #expect(state == .browsing(selectedCardID: "c1"))
    #expect(openEffects == [.reloadCards(.resetToFirst)])

    // Arrow navigation clamped at boundaries
    #expect(PanelFocusMachine.reduce(state: &state, input: .moveSelection(delta: -1), cards: cards, sourceApps: sampleApps) == [.scrollToCard(id: "c1")])
    #expect(PanelFocusMachine.reduce(state: &state, input: .moveSelection(delta: 1), cards: cards, sourceApps: sampleApps) == [.scrollToCard(id: "c2")])
    #expect(state == .browsing(selectedCardID: "c2"))

    // Direct printable typing from browsing enters searching with highlighted suggestion
    let typeEffects = PanelFocusMachine.reduce(state: &state, input: .activateSearch(initialText: "l"), cards: cards, sourceApps: sampleApps)
    #expect(typeEffects == [.reloadCards(.resetToFirst)])
    guard case let .searching(search) = state else { Issue.record("Expected searching state"); return }
    #expect(search.query == "l")
    #expect(search.highlightedSuggestionID == SearchToken.kind(.link).id)
    #expect(search.selectedCardID == "c2")

    // Commit highlighted Link suggestion via Tab -> inline token, clears query
    let commitEffects = PanelFocusMachine.reduce(state: &state, input: .commitHighlightedSuggestion(hasMarkedText: false), cards: cards, sourceApps: sampleApps)
    #expect(commitEffects == [.reloadCards(.resetToFirst)])
    #expect(state.searchState?.tokens == [.kind(.link)])
    #expect(state.searchState?.query == "")

    // Preview from searching preserves tokens and query upon Esc
    let previewEffects = PanelFocusMachine.reduce(state: &state, input: .requestPreview(cardID: "c2"), cards: cards, sourceApps: sampleApps)
    #expect(previewEffects == [.openPreview(id: "c2")])
    guard case .previewing(let previewID, .searching) = state else { Issue.record("Expected previewing from searching"); return }
    #expect(previewID == "c2")

    let closePreviewEffects = PanelFocusMachine.reduce(state: &state, input: .escape(hasMarkedText: false), cards: cards, sourceApps: sampleApps)
    #expect(closePreviewEffects == [.closePreview])
    #expect(state.searchState?.tokens == [.kind(.link)])

    // 1st Esc in searching clears tokens & query, collapses to browsing, reloads unfiltered cards
    let firstEsc = PanelFocusMachine.reduce(state: &state, input: .escape(hasMarkedText: false), cards: cards, sourceApps: sampleApps)
    #expect(state == .browsing(selectedCardID: "c2"))
    #expect(firstEsc == [.reloadCards(.resetToFirst)])

    // Preview from browsing and close with Space
    let spacePreview = PanelFocusMachine.reduce(state: &state, input: .requestPreview(cardID: nil), cards: cards, sourceApps: sampleApps)
    #expect(spacePreview == [.openPreview(id: "c2")])
    let spaceClose = PanelFocusMachine.reduce(state: &state, input: .closePreview, cards: cards, sourceApps: sampleApps)
    #expect(spaceClose == [.closePreview])
    #expect(state == .browsing(selectedCardID: "c2"))

    // 2nd Esc in browsing hides panel
    let secondEsc = PanelFocusMachine.reduce(state: &state, input: .escape(hasMarkedText: false), cards: cards, sourceApps: sampleApps)
    #expect(state == .hidden)
    #expect(secondEsc == [.dismissPanel])
}

@Test func imeMarkedTextBlocksEnterTabBackspaceAndEscape() {
    let cards = [makeCard(id: "c1")]
    var state: PanelFocusState = .searching(
        SearchState(tokens: [.kind(.link)], query: "图", highlightedSuggestionID: SearchToken.kind(.image).id, selectedCardID: "c1")
    )
    let snapshot = state

    #expect(PanelFocusMachine.reduce(state: &state, input: .confirmPrimary(plainText: false, hasMarkedText: true), cards: cards, sourceApps: sampleApps).isEmpty)
    #expect(PanelFocusMachine.reduce(state: &state, input: .confirmPrimary(plainText: true, hasMarkedText: true), cards: cards, sourceApps: sampleApps).isEmpty)
    #expect(PanelFocusMachine.reduce(state: &state, input: .commitHighlightedSuggestion(hasMarkedText: true), cards: cards, sourceApps: sampleApps).isEmpty)
    #expect(PanelFocusMachine.reduce(state: &state, input: .escape(hasMarkedText: true), cards: cards, sourceApps: sampleApps).isEmpty)
    #expect(PanelFocusMachine.reduce(state: &state, input: .backspaceInSearch(hasMarkedText: true), cards: cards, sourceApps: sampleApps).isEmpty)
    #expect(state == snapshot)

    // Backspace when query is empty and not composing removes last token
    _ = PanelFocusMachine.reduce(state: &state, input: .updateSearchQuery(""), cards: cards, sourceApps: sampleApps)
    let backspaceEffects = PanelFocusMachine.reduce(state: &state, input: .backspaceInSearch(hasMarkedText: false), cards: cards, sourceApps: sampleApps)
    #expect(backspaceEffects == [.reloadCards(.resetToFirst)])
    #expect(state.searchState?.tokens.isEmpty == true)
}

// MARK: - 2. Token Suggestions & QueryFilter Construction

@Test(arguments: [
    ("text", ItemKind.text),
    ("文本", ItemKind.text),
    ("img", ItemKind.image),
    ("图片", ItemKind.image),
    ("link", ItemKind.link),
    ("链接", ItemKind.link),
    ("file", ItemKind.files),
    ("文件", ItemKind.files),
    ("color", ItemKind.color),
    ("颜色", ItemKind.color)
])
func suggestionMatcherSupportsBilingualKinds(query: String, expectedKind: ItemKind) {
    let hits = SuggestionMatcher.match(query: query, excluding: [], sourceApps: sampleApps)
    #expect(hits.contains { $0.token == .kind(expectedKind) })
}

@Test func suggestionMatcherMatchesSourceAppsAndBuildsCombinedQueryFilter() {
    let appHits = SuggestionMatcher.match(query: "saf", excluding: [], sourceApps: sampleApps)
    #expect(appHits.first?.token == .sourceApp(id: "com.apple.Safari", name: "Safari"))
    #expect(appHits.first?.matchedPrefixLength == 3)

    // Already selected tokens are excluded
    let excluded = SuggestionMatcher.match(
        query: "saf",
        excluding: [.sourceApp(id: "com.apple.Safari", name: "Safari")],
        sourceApps: sampleApps
    )
    #expect(excluded.isEmpty)

    // Bundle ID tail match (e.g. "vscode" matches Visual Studio Code)
    let tailHits = SuggestionMatcher.match(query: "vscode", excluding: [], sourceApps: sampleApps)
    #expect(tailHits.first?.token == .sourceApp(id: "com.microsoft.VSCode", name: "Visual Studio Code"))

    // Multi-token + keyword builds exact QueryFilter
    let cards = [makeCard(id: "c1")]
    var state: PanelFocusState = .browsing(selectedCardID: "c1")
    _ = PanelFocusMachine.reduce(state: &state, input: .activateSearch(initialText: "link"), cards: cards, sourceApps: sampleApps)
    // Enter with highlighted suggestion turns it into a token rather than pasting
    let enterCommit = PanelFocusMachine.reduce(state: &state, input: .confirmPrimary(plainText: false, hasMarkedText: false), cards: cards, sourceApps: sampleApps)
    #expect(enterCommit == [.reloadCards(.resetToFirst)])
    #expect(state.searchState?.tokens == [.kind(.link)])

    // Add Safari token and free keyword
    _ = PanelFocusMachine.reduce(state: &state, input: .updateSearchQuery("saf"), cards: cards, sourceApps: sampleApps)
    _ = PanelFocusMachine.reduce(state: &state, input: .commitHighlightedSuggestion(hasMarkedText: false), cards: cards, sourceApps: sampleApps)
    _ = PanelFocusMachine.reduce(state: &state, input: .updateSearchQuery("  swift docs  "), cards: cards, sourceApps: sampleApps)

    let filter = state.searchState?.queryFilter(limit: 25)
    #expect(filter == QueryFilter(
        query: "swift docs",
        kinds: [.link],
        sourceAppIds: ["com.apple.Safari"],
        cursor: nil,
        limit: 25
    ))

    // No matching suggestion for "swift docs" -> Enter directly pastes selected card
    let pasteEffect = PanelFocusMachine.reduce(state: &state, input: .confirmPrimary(plainText: false, hasMarkedText: false), cards: cards, sourceApps: sampleApps)
    #expect(pasteEffect == [.paste(id: "c1", plainText: false)])
}

@Test func suggestionUpArrowClearsHighlightToAllowDirectPaste() {
    let cards = [makeCard(id: "c1")]
    var state: PanelFocusState = .browsing(selectedCardID: "c1")
    _ = PanelFocusMachine.reduce(state: &state, input: .activateSearch(initialText: "link"), cards: cards, sourceApps: sampleApps)
    #expect(state.searchState?.highlightedSuggestionID == SearchToken.kind(.link).id)

    _ = PanelFocusMachine.reduce(state: &state, input: .moveSuggestion(delta: -1), cards: cards, sourceApps: sampleApps)
    #expect(state.searchState?.highlightedSuggestionID == nil)

    let effects = PanelFocusMachine.reduce(state: &state, input: .confirmPrimary(plainText: false, hasMarkedText: false), cards: cards, sourceApps: sampleApps)
    #expect(effects == [.paste(id: "c1", plainText: false)])
}

// MARK: - 3. Quick Paste ⌘+1~9 / ⇧⌘+1~9

@Test func quickPasteMapsSlotsInBrowsingAndSearching() {
    let cards = (1...10).map { makeCard(id: "card-\($0)") }

    // Browsing state
    var browsing: PanelFocusState = .browsing(selectedCardID: "card-1")
    #expect(PanelFocusMachine.reduce(state: &browsing, input: .quickPaste(slot: 1, plainText: false), cards: cards, sourceApps: []) == [.paste(id: "card-1", plainText: false)])
    #expect(PanelFocusMachine.reduce(state: &browsing, input: .quickPaste(slot: 9, plainText: true), cards: cards, sourceApps: []) == [.paste(id: "card-9", plainText: true)])
    #expect(PanelFocusMachine.reduce(state: &browsing, input: .quickPaste(slot: 10, plainText: false), cards: cards, sourceApps: []).isEmpty)

    // Searching state (visible subset of 3 cards)
    let filteredCards = [makeCard(id: "hit-1"), makeCard(id: "hit-2"), makeCard(id: "hit-3")]
    var searching: PanelFocusState = .searching(SearchState(tokens: [.kind(.text)], query: "hi", selectedCardID: "hit-1"))
    #expect(PanelFocusMachine.reduce(state: &searching, input: .quickPaste(slot: 2, plainText: false), cards: filteredCards, sourceApps: []) == [.paste(id: "hit-2", plainText: false)])
    #expect(PanelFocusMachine.reduce(state: &searching, input: .quickPaste(slot: 3, plainText: true), cards: filteredCards, sourceApps: []) == [.paste(id: "hit-3", plainText: true)])
    #expect(PanelFocusMachine.reduce(state: &searching, input: .quickPaste(slot: 4, plainText: false), cards: filteredCards, sourceApps: []).isEmpty)

    // Hidden state ignores quick paste
    var hidden: PanelFocusState = .hidden
    #expect(PanelFocusMachine.reduce(state: &hidden, input: .quickPaste(slot: 1, plainText: false), cards: cards, sourceApps: []).isEmpty)
}

// MARK: - 4. Deletion Focus Shift

@Test func deletingCardShiftsFocusSmoothly() {
    let three = [makeCard(id: "a"), makeCard(id: "b"), makeCard(id: "c")]
    #expect(PanelFocusMachine.nextSelectionAfterDeleting(id: "a", in: three) == "b")
    #expect(PanelFocusMachine.nextSelectionAfterDeleting(id: "b", in: three) == "c")
    #expect(PanelFocusMachine.nextSelectionAfterDeleting(id: "c", in: three) == "b")
    #expect(PanelFocusMachine.nextSelectionAfterDeleting(id: "only", in: [makeCard(id: "only")]) == nil)

    var state: PanelFocusState = .browsing(selectedCardID: "b")
    let effects = PanelFocusMachine.reduce(state: &state, input: .deleteCard(cardID: nil), cards: three, sourceApps: [])
    #expect(effects == [.deleteItem(id: "b")])
    #expect(state == .browsing(selectedCardID: "c"))
}

// MARK: - 5. PanelViewModel Integration: Empty/NoResults/Paused/HUD/Async Generation Guard

@MainActor
private final class PasteOutcomeBox {
    var outcome: PasteOutcome = .copiedNeedsAccessibilityPermission
}

@MainActor @Test func viewModelEmptyNoResultsPausedDeleteAndHUDStates() async throws {
    let store = try TestStore()
    defer { try? store.remove() }
    let backend = PasteEngineBackend(engine: store.engine, dataDirectory: store.dir)
    let icons = AppIconCache(dataDirectory: store.dir)

    let outcomeBox = PasteOutcomeBox()
    var hudEvents: [HUDNotice] = []
    var dismissCount = 0
    var resumedCount = 0

    let vm = PanelViewModel(dataSource: backend, appIcons: icons) { _, _, dismiss in
        if outcomeBox.outcome != .missingFiles { dismiss() }
        return outcomeBox.outcome
    }
    vm.onShowHUD = { hudEvents.append($0) }
    vm.onDismissPanel = { dismissCount += 1 }
    vm.onResumeCapture = { resumedCount += 1 }

    // Empty history state
    vm.openPanel()
    try await waitUntil { vm.hasLoadedOnce }
    #expect(vm.cards.isEmpty)
    #expect(vm.emptyState == .noHistory)

    // Pause banner state & resume callback
    vm.setPaused(true)
    #expect(vm.isPaused)
    vm.resumeCapture()
    #expect(resumedCount == 1)
    vm.setPaused(false)
    #expect(!vm.isPaused)

    // Insert 2 cards and reload
    _ = try store.engine.ingest(snapshot: .init(sourceAppId: "com.apple.Safari", sourceAppName: "Safari", text: "https://apple.com/macos"))
    _ = try store.engine.ingest(snapshot: .init(sourceAppId: "com.apple.Notes", sourceAppName: "Notes", text: "meeting summary"))
    vm.reloadCards()
    vm.refreshSourceApps()
    try await waitUntil { vm.cards.count == 2 && vm.sourceApps.count == 2 }
    #expect(vm.emptyState == .none)
    let firstID = try #require(vm.cards.first?.id)
    let secondID = try #require(vm.cards.last?.id)

    // Unmatched search -> noSearchResults while search bar remains active
    vm.dispatch(.activateSearch(initialText: "nonexistent-keyword-xyz"))
    try await waitUntil { vm.cards.isEmpty }
    #expect(vm.emptyState == .noSearchResults)
    #expect(vm.focusState.searchState?.query == "nonexistent-keyword-xyz")

    // Clear search restores cards
    vm.dispatch(.clearSearch)
    try await waitUntil { vm.cards.count == 2 }
    #expect(vm.emptyState == .none)

    // Delete first card shifts focus to second card and persists deletion
    vm.dispatch(.escape(hasMarkedText: false))
    try await waitUntil { vm.isCurrentPageReady && vm.cards.count == 2 }
    vm.dispatch(.deleteCard(cardID: firstID))
    #expect(vm.cards.map(\.id) == [secondID])
    #expect(vm.focusState.selectedCardID == secondID)
    try await waitUntil { (try? store.engine.queryCards(filter: .init()).items.count) == 1 }

    #expect(try store.engine.queryCards(filter: .init()).items.map(\.id) == [secondID])

    // Accessibility permission fallback HUD
    outcomeBox.outcome = .copiedNeedsAccessibilityPermission
    let fallbackOutcome = await vm.executePaste(id: secondID, plainText: false)
    #expect(fallbackOutcome == .copiedNeedsAccessibilityPermission)
    #expect(dismissCount == 1)
    #expect(hudEvents.last == .accessibilityFallback)
    #expect(hudEvents.last?.actionURL?.absoluteString == "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")

    // Missing files HUD (does not dismiss)
    vm.openPanel()
    try await waitUntil { vm.isCurrentPageReady }
    outcomeBox.outcome = .missingFiles
    let missingOutcome = await vm.executePaste(id: secondID, plainText: false)
    #expect(missingOutcome == .missingFiles)
    #expect(dismissCount == 1)
    #expect(hudEvents.last == .missingFiles)
}

@MainActor @Test func outOfOrderAsyncQueryResultsNeverOverwriteNewerQuery() async throws {
    let source = GatedQueryDataSource()
    let vm = PanelViewModel(dataSource: source, appIcons: AppIconCache(dataDirectory: .temporaryDirectory)) { _, _, _ in .pasted }
    vm.openPanel()
    try await waitUntil { vm.isCurrentPageReady }
    source.holdQueries.withLock { $0 = true }
    vm.dispatch(.activateSearch(initialText: "slow"))
    try await waitUntil { source.hasWaitingQuery }
    let slow = try #require(vm.queryTask)
    source.holdQueries.withLock { $0 = false }
    source.enqueue(.init(items: [makeCard(id: "fresh-fast")], nextCursor: nil))
    vm.dispatch(.updateSearchQuery("fast"))
    try await waitUntil { vm.cards.map(\.id) == ["fresh-fast"] }
    source.releaseNext(with: .init(items: [makeCard(id: "stale-slow")], nextCursor: nil))
    await slow.value
    #expect(vm.cards.map(\.id) == ["fresh-fast"])
}

// MARK: - 6. Weak Reference Event Forwarder (Zero Retain Cycle Assertion)

@MainActor
private final class TrackingReceiver: EngineEventReceiver {
    var updatedIDs: [String] = []
    var historyChanges = 0

    func engineDidUpdateItem(_ card: CardSummary) {
        updatedIDs.append(card.id)
    }

    func engineDidChangeHistory() {
        historyChanges += 1
    }
}

@MainActor @Test func weakEventForwarderDoesNotCreateRetainCycle() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }

    let forwarder = EngineEventForwarder()
    let engine = try PasteEngine.open(dataDir: dir.path, deviceId: UUID().uuidString, eventListener: forwarder)

    weak var weakReceiver: TrackingReceiver?
    do {
        let receiver = TrackingReceiver()
        weakReceiver = receiver
        forwarder.attach(receiver)
        _ = try engine.ingest(snapshot: .init(sourceAppId: "app", sourceAppName: "App", text: "first"))
        try await waitUntil { receiver.updatedIDs.count == 1 }
        #expect(try receiver.updatedIDs == engine.queryCards(filter: .init()).items.map(\.id))
        try engine.clearHistory()
        try await waitUntil { receiver.historyChanges == 1 }
        #expect(try engine.queryCards(filter: .init()).items.isEmpty)
    }
    // Engine still strongly retains `forwarder`, yet `receiver` MUST deallocate immediately.
    #expect(weakReceiver == nil)

    // Subsequent Rust callbacks after receiver deallocation must remain completely safe.
    _ = try engine.ingest(snapshot: .init(sourceAppId: "app", sourceAppName: "App", text: "second"))
    try engine.clearHistory()
    try await Task.sleep(for: .milliseconds(30))
}

@MainActor @Test func appCoordinatorDeallocatesCleanlyWithoutRetainCycle() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally(); try? FileManager.default.removeItem(at: dir) }

    weak var weakCoordinator: AppCoordinator?
    weak var weakViewModel: PanelViewModel?
    do {
        let coordinator = try AppCoordinator(dataDirectory: dir, board: board)
        weakCoordinator = coordinator
        weakViewModel = coordinator.panelViewModel
        #expect(weakCoordinator != nil)
        #expect(weakViewModel != nil)
    }
    #expect(weakCoordinator == nil)
    #expect(weakViewModel == nil)
}

// MARK: - 7. Layout Geometry & Color Contrast

@Test func panelLayoutGeometryAndColorSwatchContrast() {
    let standard = CGRect(x: 0, y: 25, width: 1440, height: 875)
    let frame = PanelLayoutGeometry.panelFrame(for: standard)
    #expect(frame.width == PanelLayoutGeometry.maxPanelWidth)
    #expect(frame.height == PanelLayoutGeometry.panelHeight)
    #expect(frame.midX == standard.midX)
    #expect(frame.minY == standard.minY + PanelLayoutGeometry.bottomMargin)

    let narrow = CGRect(x: 100, y: 0, width: 800, height: 600)
    let narrowFrame = PanelLayoutGeometry.panelFrame(for: narrow)
    #expect(narrowFrame.width == 800 - PanelLayoutGeometry.horizontalInset * 2)
    #expect(narrowFrame.midX == narrow.midX)

    let lightSwatch = ColorSwatchFormatter(color: ColorMetadata(hex: "#ffffff", rgba: Data([255, 255, 255, 255]), hsl: [0, 0, 1]))
    #expect(lightSwatch.hexLabel == "#FFFFFF")
    #expect(lightSwatch.rgbLabel == "RGB(255, 255, 255)")
    #expect(lightSwatch.hslLabel == "HSL(0°, 0%, 100%)")
    #expect(lightSwatch.foregroundColor != .white)

    let darkSwatch = ColorSwatchFormatter(color: ColorMetadata(hex: "#0f172a", rgba: Data([15, 23, 42, 255]), hsl: [222, 0.47, 0.11]))
    #expect(darkSwatch.foregroundColor == .white)

    #expect(PastePanelController.quickPasteSlot(for: UInt16(kVK_ANSI_1)) == 1)
    #expect(PastePanelController.quickPasteSlot(for: UInt16(kVK_ANSI_9)) == 9)
    #expect(PastePanelController.quickPasteSlot(for: UInt16(kVK_ANSI_0)) == nil)
}

@MainActor @Test func paginationLoadsNextPageAndLinkMetadataUpdatesInPlace() async throws {
    let store = try TestStore()
    defer { try? store.remove() }
    for index in 1...45 {
        _ = try store.engine.ingest(snapshot: .init(sourceAppId: "app", sourceAppName: "App", text: "item-\(index)"))
    }
    let linkInsert = try store.engine.ingest(snapshot: .init(sourceAppId: "com.apple.Safari", sourceAppName: "Safari", text: "https://swift.org"))
    guard case let .inserted(linkCard) = linkInsert else { Issue.record("Expected link"); return }

    let backend = PasteEngineBackend(engine: store.engine, dataDirectory: store.dir)
    let vm = PanelViewModel(dataSource: backend, appIcons: AppIconCache(dataDirectory: store.dir)) { _, _, _ in .pasted }

    vm.openPanel()
    try await waitUntil { vm.cards.count == 40 && vm.nextCursor != nil }
    let tailID = try #require(vm.cards.last?.id)
    vm.loadMoreIfNeeded(nearCardID: tailID)
    try await waitUntil { vm.cards.count == 46 && vm.nextCursor == nil }

    // Metadata-only update replaces card in place without changing order
    var updated = linkCard
    updated.metadata = .link(domain: "swift.org", path: "/", title: "Swift.org", faviconBlobHash: nil)
    vm.engineDidUpdateItem(updated)
    #expect(vm.cards.first?.id == linkCard.id)
    #expect(vm.cards.first?.metadata == updated.metadata)
    try #require(vm.cards.count == 46)
    let deleted = vm.cards[42].id
    let neighbor = vm.cards[43].id
    vm.dispatch(.selectCard(id: deleted))
    vm.dispatch(.deleteCard(cardID: nil))
    try await waitUntil { (try? store.engine.queryCards(filter: .init(limit: 80)).items.count) == 45 }
    // Insert a new first card so that observing it proves the async history reload completed.
    _ = try store.engine.ingest(snapshot: .init(sourceAppId: "app", sourceAppName: "App", text: "after deletion"))
    vm.engineDidChangeHistory()
    try await waitUntil { vm.cards.first?.previewText == "after deletion" }
    #expect(vm.cards.count == 46)
    #expect(vm.focusState.selectedCardID == neighbor)
    #expect(vm.cards.contains { $0.id == neighbor })
    #expect(!vm.cards.contains { $0.id == deleted })
}

@MainActor
func waitUntil(timeout: Duration = .seconds(3), sourceLocation: SourceLocation = #_sourceLocation,
                       _ condition: @MainActor () -> Bool) async throws {
    let deadline = ContinuousClock.now + timeout
    while !condition(), ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(15))
    }
    try #require(condition(), "等待异步状态超时", sourceLocation: sourceLocation)
}

// MARK: - 8. P1 Regression Tests (P1-01 through P1-06)

@MainActor @Test func p1_01ReopenAfterBackgroundCaptureAndFilterChangeResetToFirstCard() async throws {
    let store = try TestStore()
    defer { try? store.remove() }
    let firstInsert = try store.engine.ingest(snapshot: .init(sourceAppId: "com.apple.Notes", sourceAppName: "Notes", text: "alpha note"))
    guard case let .inserted(cardA) = firstInsert else { Issue.record("Expected card A"); return }

    let backend = PasteEngineBackend(engine: store.engine, dataDirectory: store.dir)
    var pastedIDs: [String] = []
    let vm = PanelViewModel(dataSource: backend, appIcons: AppIconCache(dataDirectory: store.dir)) { id, _, dismiss in
        pastedIDs.append(id)
        dismiss()
        return .pasted
    }

    // Open -> shows [A], select A, then hide
    vm.openPanel()
    try await waitUntil { vm.isCurrentPageReady && vm.cards.map(\.id) == [cardA.id] }
    #expect(vm.focusState.selectedCardID == cardA.id)
    vm.closePanel()

    // While hidden, new card B is captured
    let secondInsert = try store.engine.ingest(snapshot: .init(sourceAppId: "com.apple.Notes", sourceAppName: "Notes", text: "alpha newer"))
    guard case let .inserted(cardB) = secondInsert else { Issue.record("Expected card B"); return }

    // Reopen -> reloads [B, A], resets selection to newest B, scrolls to B, Enter pastes B
    vm.openPanel()
    try await waitUntil { vm.isCurrentPageReady && vm.cards.map(\.id) == [cardB.id, cardA.id] }
    #expect(vm.focusState.selectedCardID == cardB.id)
    #expect(vm.scrollTarget?.cardID == cardB.id)

    vm.dispatch(.confirmPrimary(plainText: false, hasMarkedText: false))
    try await waitUntil { pastedIDs == [cardB.id] }

    // Reopen with [B, A], move selection to A, then change filter that matches both [B, A] -> resets to B
    vm.openPanel()
    try await waitUntil { vm.isCurrentPageReady && vm.cards.map(\.id) == [cardB.id, cardA.id] }
    vm.dispatch(.moveSelection(delta: 1))
    #expect(vm.focusState.selectedCardID == cardA.id)

    // Same-filter refresh preserves A
    vm.reloadCards(reason: .preserveSelection)
    try await waitUntil { vm.isCurrentPageReady }
    #expect(vm.focusState.selectedCardID == cardA.id)

    // Changing filter resets selection to first match (B) and requests scroll to B
    vm.dispatch(.activateSearch(initialText: "alpha"))
    try await waitUntil { vm.isCurrentPageReady && vm.focusState.selectedCardID == cardB.id }
    #expect(vm.cards.map(\.id) == [cardB.id, cardA.id])
    #expect(vm.focusState.selectedCardID == cardB.id)
    #expect(vm.scrollTarget?.cardID == cardB.id)
}

private final class GatedQueryDataSource: PanelDataSource, @unchecked Sendable {
    enum Failure: Error { case simulatedFailure }

    private let state = Mutex<(
        pages: [CardPage],
        waiting: [CheckedContinuation<CardPage, Never>],
        detailWaiting: [CheckedContinuation<ItemDetail, Never>]
    )>(([], [], []))
    let holdQueries = Mutex(false)
    let holdDetails = Mutex(false)
    let failNextQuery = Mutex(false)
    let inFlightCount = Mutex(0)
    let detailInFlightCount = Mutex(0)

    var hasWaitingQuery: Bool { state.withLock { !$0.waiting.isEmpty } }

    func enqueue(_ page: CardPage) {
        state.withLock { $0.pages.append(page) }
    }

    func releaseNext(with page: CardPage) {
        let continuation: CheckedContinuation<CardPage, Never>? = state.withLock {
            guard !$0.waiting.isEmpty else { return nil }
            return $0.waiting.removeFirst()
        }
        continuation?.resume(returning: page)
    }

    func releaseNextDetail(with detail: ItemDetail) {
        let continuation: CheckedContinuation<ItemDetail, Never>? = state.withLock {
            guard !$0.detailWaiting.isEmpty else { return nil }
            return $0.detailWaiting.removeFirst()
        }
        continuation?.resume(returning: detail)
    }

    func queryCards(filter: QueryFilter) async throws -> CardPage {
        if failNextQuery.withLock({ let flag = $0; $0 = false; return flag }) {
            throw Failure.simulatedFailure
        }
        if holdQueries.withLock({ $0 }) {
            inFlightCount.withLock { $0 += 1 }
            return await withCheckedContinuation { continuation in
                state.withLock { $0.waiting.append(continuation) }
            }
        }
        return state.withLock {
            $0.pages.isEmpty ? CardPage(items: [], nextCursor: nil) : $0.pages.removeFirst()
        }
    }

    func listSourceApps() async throws -> [SourceAppSummary] { [] }
    func deleteItem(id: String) async throws {}
    func loadItemDetail(id: String) async throws -> ItemDetail {
        if holdDetails.withLock({ $0 }) {
            detailInFlightCount.withLock { $0 += 1 }
            return await withCheckedContinuation { continuation in
                state.withLock { $0.detailWaiting.append(continuation) }
            }
        }
        return .link(url: "https://example.com", domain: "example.com", path: "/", title: "Example", faviconBlobHash: nil)
    }
    func isCapturePaused() async throws -> Bool { false }
    func getSettings() async throws -> Settings {
        Settings(retentionPolicy: .days30, maxItemBytes: 50_000_000, ignoredApps: [], linkPreviews: true, soundEnabled: false, launchAtLogin: false, shortcut: nil)
    }
    func blobURL(for hash: String) -> URL? { nil }
}

@MainActor @Test func p1_02InFlightAndZeroMatchQueryBlocksEnterAndQuickPaste() async throws {
    let gated = GatedQueryDataSource()
    gated.enqueue(CardPage(items: [makeCard(id: "old-1", preview: "old")], nextCursor: nil))
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    var pastedIDs: [String] = []
    let vm = PanelViewModel(dataSource: gated, appIcons: AppIconCache(dataDirectory: dir)) { id, _, dismiss in
        pastedIDs.append(id)
        dismiss()
        return .pasted
    }

    vm.openPanel()
    try await waitUntil { vm.isCurrentPageReady && vm.cards.map(\.id) == ["old-1"] }

    // Hold the next query in-flight while user changes search filter to an unmatched term
    gated.holdQueries.withLock { $0 = true }
    vm.dispatch(.activateSearch(initialText: "zzz-no-hit"))
    try await waitUntil { gated.inFlightCount.withLock { $0 } == 1 }
    #expect(!vm.isCurrentPageReady)

    // While query is in-flight, Enter, ⌘1, and direct pasteCard must all be blocked (0 pastes)
    vm.dispatch(.confirmPrimary(plainText: false, hasMarkedText: false))
    vm.dispatch(.quickPaste(slot: 1, plainText: false))
    vm.pasteCard(id: "old-1", plainText: false)
    try await Task.sleep(for: .milliseconds(30))
    #expect(pastedIDs.isEmpty)

    // Release query with 0 results -> still 0 pastes on Enter and ⌘1
    gated.releaseNext(with: CardPage(items: [], nextCursor: nil))
    try await waitUntil { vm.isCurrentPageReady && vm.cards.isEmpty }
    vm.dispatch(.confirmPrimary(plainText: false, hasMarkedText: false))
    vm.dispatch(.quickPaste(slot: 1, plainText: false))
    try await Task.sleep(for: .milliseconds(30))
    #expect(pastedIDs.isEmpty)
}

@MainActor @Test func p1_03ExplicitDeleteNeverFallsBackAndPreservesOtherSelection() async throws {
    let cards = [makeCard(id: "a"), makeCard(id: "b"), makeCard(id: "c")]
    var state: PanelFocusState = .browsing(selectedCardID: "a")

    // Stale context-menu target must emit NO delete effect and leave selection untouched
    let staleEffects = PanelFocusMachine.reduce(state: &state, input: .deleteCard(cardID: "stale-id"), cards: cards, sourceApps: [])
    #expect(staleEffects.isEmpty)
    #expect(state == .browsing(selectedCardID: "a"))

    // Deleting non-selected card "c" deletes "c" while keeping "a" selected
    let nonSelectedEffects = PanelFocusMachine.reduce(state: &state, input: .deleteCard(cardID: "c"), cards: cards, sourceApps: [])
    #expect(nonSelectedEffects == [.deleteItem(id: "c")])
    #expect(state == .browsing(selectedCardID: "a"))

    // Keyboard delete with invalid selection emits NO delete effect
    var invalidSel: PanelFocusState = .browsing(selectedCardID: "gone")
    #expect(PanelFocusMachine.reduce(state: &invalidSel, input: .deleteCard(cardID: nil), cards: cards, sourceApps: []).isEmpty)

    // End-to-end ViewModel check with real SQLite engine
    let store = try TestStore()
    defer { try? store.remove() }
    _ = try store.engine.ingest(snapshot: .init(sourceAppId: "app", sourceAppName: "App", text: "first"))
    _ = try store.engine.ingest(snapshot: .init(sourceAppId: "app", sourceAppName: "App", text: "second"))
    let backend = PasteEngineBackend(engine: store.engine, dataDirectory: store.dir)
    let vm = PanelViewModel(dataSource: backend, appIcons: AppIconCache(dataDirectory: store.dir)) { _, _, _ in .pasted }
    vm.openPanel()
    try await waitUntil { vm.isCurrentPageReady && vm.cards.count == 2 }
    let firstID = try #require(vm.cards.first?.id)
    let secondID = try #require(vm.cards.last?.id)

    vm.dispatch(.deleteCard(cardID: "does-not-exist"))
    #expect(vm.cards.count == 2)
    #expect(vm.focusState.selectedCardID == firstID)

    vm.dispatch(.deleteCard(cardID: secondID))
    #expect(vm.cards.map(\.id) == [firstID])
    #expect(vm.focusState.selectedCardID == firstID)
    try await waitUntil { (try? store.engine.queryCards(filter: .init()).items.map(\.id)) == [firstID] }
}

@MainActor @Test func p1_04FirstPrintableKeyRoutesThroughFieldEditorAndProtectsIME() async throws {
    _ = NSApplication.shared
    let store = try TestStore()
    defer { try? store.remove() }
    _ = try store.engine.ingest(snapshot: .init(sourceAppId: "app", sourceAppName: "App", text: "abracadabra"))
    let backend = PasteEngineBackend(engine: store.engine, dataDirectory: store.dir)

    var pasteCount = 0
    let vm = PanelViewModel(dataSource: backend, appIcons: AppIconCache(dataDirectory: store.dir)) { _, _, _ in
        pasteCount += 1
        return .pasted
    }
    let controller = PastePanelController(viewModel: vm)
    controller.show()
    defer { controller.hide(animated: false) }
    try await waitUntil { vm.isCurrentPageReady && vm.cards.count == 1 }

    // First printable key 'a' in browsing mode must activate search, focus editor, and flow through editor once
    let keyA = try #require(NSEvent.keyEvent(
        with: .keyDown,
        location: .zero,
        modifierFlags: [],
        timestamp: 0,
        windowNumber: controller.searchField.window?.windowNumber ?? 0,
        context: nil,
        characters: "a",
        charactersIgnoringModifiers: "a",
        isARepeat: false,
        keyCode: UInt16(kVK_ANSI_A)
    ))
    #expect(controller.handlePanelKeyDownForTesting(keyA))
    guard case .searching = vm.focusState else { Issue.record("Expected searching state"); return }
    let editor = try #require(controller.searchField.currentEditor() as? NSTextView)
    #expect(controller.searchField.stringValue == "a")
    #expect(vm.focusState.searchState?.query == "a")

    // Second key 'b' directly to editor appends without dropping or duplicating characters
    let keyB = try #require(NSEvent.keyEvent(
        with: .keyDown,
        location: .zero,
        modifierFlags: [],
        timestamp: 0,
        windowNumber: controller.searchField.window?.windowNumber ?? 0,
        context: nil,
        characters: "b",
        charactersIgnoringModifiers: "b",
        isARepeat: false,
        keyCode: UInt16(kVK_ANSI_B)
    ))
    editor.keyDown(with: keyB)
    #expect(controller.searchField.stringValue == "ab")
    #expect(vm.focusState.searchState?.query == "ab")

    // Simulate active Chinese IME marked text on the real field editor -> Enter must NOT trigger paste
    editor.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
    #expect(editor.hasMarkedText())
    let delegate = try #require(controller.searchField.delegate)
    let handledEnterDuringIME = delegate.control?(controller.searchField, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:))) ?? true
    #expect(handledEnterDuringIME == false)
    try await Task.sleep(for: .milliseconds(30))
    #expect(pasteCount == 0)
    editor.unmarkText()
}

@MainActor @Test func p1_05SearchArrowsSwitchCardsWhenNonEmptyAndNoSuggestionHighlight() throws {
    _ = NSApplication.shared
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 60), styleMask: [.titled], backing: .buffered, defer: false)
    let bridge = SearchFieldBridge()
    bridge.field.frame = NSRect(x: 0, y: 0, width: 240, height: 24)
    window.contentView?.addSubview(bridge.field)

    var selectionDeltas: [Int] = []
    func makeCoordinator(hasHighlight: Bool) -> SearchTokenField.Coordinator {
        let fieldView = SearchTokenField(
            bridge: bridge,
            text: "hello",
            isFocused: true,
            hasHighlightedSuggestion: hasHighlight,
            placeholder: "",
            onTextChange: { _ in },
            onMoveSuggestion: { _ in },
            onMoveSelection: { selectionDeltas.append($0) },
            onCommitSuggestion: { _ in },
            onConfirmPrimary: { _, _ in },
            onBackspaceWhenEmpty: { _ in },
            onEscape: { _ in }
        )
        return fieldView.makeCoordinator()
    }

    bridge.field.stringValue = "hello"
    let editor = try #require(bridge.focus(in: window))
    #expect(!editor.string.isEmpty)

    // Non-empty query with NO suggestion highlight -> plain Left/Right switches cards
    let noHighlightCoordinator = makeCoordinator(hasHighlight: false)
    #expect(noHighlightCoordinator.control(bridge.field, textView: editor, doCommandBy: #selector(NSResponder.moveRight(_:))) == true)
    #expect(noHighlightCoordinator.control(bridge.field, textView: editor, doCommandBy: #selector(NSResponder.moveLeft(_:))) == true)
    #expect(selectionDeltas == [1, -1])

    // Modifier-based text cursor/selection commands remain native (not hijacked)
    #expect(noHighlightCoordinator.control(bridge.field, textView: editor, doCommandBy: #selector(NSResponder.moveWordLeft(_:))) == false)
    #expect(noHighlightCoordinator.control(bridge.field, textView: editor, doCommandBy: #selector(NSResponder.moveLeftAndModifySelection(_:))) == false)
    #expect(selectionDeltas == [1, -1])

    // Active suggestion highlight does not hijack Left/Right for card switching
    let highlightedCoordinator = makeCoordinator(hasHighlight: true)
    #expect(highlightedCoordinator.control(bridge.field, textView: editor, doCommandBy: #selector(NSResponder.moveRight(_:))) == false)
    #expect(selectionDeltas == [1, -1])

    // Active IME marked text passes Left/Right through to IME
    editor.setMarkedText("ni", selectedRange: NSRange(location: 2, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
    #expect(editor.hasMarkedText())
    #expect(noHighlightCoordinator.control(bridge.field, textView: editor, doCommandBy: #selector(NSResponder.moveRight(_:))) == false)
    #expect(selectionDeltas == [1, -1])
    editor.unmarkText()
}

@MainActor @Test func p1_06HUDWindowLevelAbovePanelAndNonOverlappingGeometry() throws {
    _ = NSApplication.shared
    let visible = CGRect(x: 0, y: 25, width: 1440, height: 875)
    let panelFrame = PanelLayoutGeometry.panelFrame(for: visible)
    let hudSize = CGSize(width: 280, height: 40)

    // Panel visible -> HUD anchors strictly above panel top edge with zero overlap
    let hudAbovePanel = PanelLayoutGeometry.hudFrame(for: visible, size: hudSize, avoidingPanelFrame: panelFrame)
    #expect(hudAbovePanel.minY >= panelFrame.maxY + PanelLayoutGeometry.hudGapAbovePanel)
    #expect(!hudAbovePanel.intersects(panelFrame))

    // Panel hidden -> HUD anchors at bottom center
    let hudHidden = PanelLayoutGeometry.hudFrame(for: visible, size: hudSize, avoidingPanelFrame: nil)
    #expect(hudHidden.minY == visible.minY + 42)
    #expect(hudHidden.midX == visible.midX)

    // Verify real PastePanelController window levels & non-overlapping placement when panel is visible
    let store = try TestStore()
    defer { try? store.remove() }
    let backend = PasteEngineBackend(engine: store.engine, dataDirectory: store.dir)
    let vm = PanelViewModel(dataSource: backend, appIcons: AppIconCache(dataDirectory: store.dir)) { _, _, _ in .missingFiles }
    let controller = PastePanelController(viewModel: vm)
    #expect(controller.hudWindowLevel.rawValue > controller.panelWindowLevel.rawValue)

    controller.show()
    defer { controller.hide(animated: false) }
    controller.showHUD(.missingFiles)
    #expect(!controller.hudFrame.intersects(controller.panelFrame))
    #expect(controller.hudFrame.minY >= controller.panelFrame.maxY)
}

@MainActor
private func pumpMainRunLoop(seconds: TimeInterval = 0.12, window: NSWindow? = nil) {
    RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    window?.contentView?.layoutSubtreeIfNeeded()
    CATransaction.flush()
}

// MARK: - 9. Round-2 Root-Cause Regression Tests (Groups A, B, C)

@MainActor @Test func groupA_RealWindowRunLoopSearchPreservesDelegateKeyLoopArrowsAndEscape() async throws {
    _ = NSApplication.shared
    let store = try TestStore()
    defer { try? store.remove() }
    let firstInsert = try store.engine.ingest(snapshot: .init(sourceAppId: "app", sourceAppName: "App", text: "az-older"))
    let secondInsert = try store.engine.ingest(snapshot: .init(sourceAppId: "app", sourceAppName: "App", text: "az-newer"))
    guard case let .inserted(olderCard) = firstInsert,
          case let .inserted(newerCard) = secondInsert else {
        Issue.record("Expected two cards")
        return
    }

    let backend = PasteEngineBackend(engine: store.engine, dataDirectory: store.dir)
    let vm = PanelViewModel(dataSource: backend, appIcons: AppIconCache(dataDirectory: store.dir)) { _, _, _ in .pasted }
    let controller = PastePanelController(viewModel: vm)
    controller.show()
    defer { controller.hide(animated: false) }
    try await waitUntil { vm.isCurrentPageReady && vm.cards.map(\.id) == [newerCard.id, olderCard.id] }

    // Browsing mode: hidden search field MUST be out of key-view loop & refuse selectNextKeyView
    let panelWindow = try #require(controller.searchField.window)
    #expect(!controller.searchField.isSearchInteractive)
    #expect(!controller.searchField.canBecomeKeyView)
    #expect(!controller.searchField.acceptsFirstResponder)
    panelWindow.selectNextKeyView(nil)
    #expect(panelWindow.firstResponder !== controller.searchField)
    #expect(controller.searchField.currentEditor() == nil)

    // Send first printable key 'a' -> pump RunLoop so SwiftUI completes expanded search redraw
    let keyA = try #require(NSEvent.keyEvent(
        with: .keyDown,
        location: .zero,
        modifierFlags: [],
        timestamp: 0,
        windowNumber: panelWindow.windowNumber,
        context: nil,
        characters: "a",
        charactersIgnoringModifiers: "a",
        isARepeat: false,
        keyCode: UInt16(kVK_ANSI_A)
    ))
    #expect(controller.handlePanelKeyDownForTesting(keyA))
    pumpMainRunLoop(seconds: 0.15, window: panelWindow)
    try await Task.sleep(for: .milliseconds(30))
    pumpMainRunLoop(seconds: 0.08, window: panelWindow)

    // Delegate MUST survive SwiftUI expansion re-render (single stable SearchTokenField identity)
    #expect(controller.searchField.delegate != nil)
    #expect(controller.searchField.isSearchInteractive)
    let editor = try #require(controller.searchField.currentEditor() as? NSTextView)

    // Typing 'z' after SwiftUI re-render updates both field and ViewModel query to "az"
    let keyZ = try #require(NSEvent.keyEvent(
        with: .keyDown,
        location: .zero,
        modifierFlags: [],
        timestamp: 0,
        windowNumber: panelWindow.windowNumber,
        context: nil,
        characters: "z",
        charactersIgnoringModifiers: "z",
        isARepeat: false,
        keyCode: UInt16(kVK_ANSI_Z)
    ))
    editor.keyDown(with: keyZ)
    #expect(controller.searchField.stringValue == "az")
    #expect(vm.focusState.searchState?.query == "az")
    try await waitUntil { vm.isCurrentPageReady && vm.cards.map(\.id) == [newerCard.id, olderCard.id] }
    pumpMainRunLoop(seconds: 0.08, window: panelWindow)

    // Plain Right arrow with non-empty "az" and no highlighted suggestion switches to 2nd card
    let delegate = try #require(controller.searchField.delegate)
    #expect(vm.focusState.selectedCardID == newerCard.id)
    let movedRight = delegate.control?(controller.searchField, textView: editor, doCommandBy: #selector(NSResponder.moveRight(_:))) ?? false
    #expect(movedRight)
    #expect(vm.focusState.selectedCardID == olderCard.id)

    // Escape exits searching back to browsing and removes search field from key-view loop
    let handledEsc = delegate.control?(controller.searchField, textView: editor, doCommandBy: #selector(NSResponder.cancelOperation(_:))) ?? false
    #expect(handledEsc)
    guard case .browsing = vm.focusState else { Issue.record("Expected browsing state after Esc"); return }
    #expect(!controller.searchField.isSearchInteractive)
    #expect(controller.searchField.currentEditor() == nil)
}

@MainActor @Test func groupB_PendingFilterArrowPreservesSelectionAndStaleContextActionsDropped() async throws {
    let gated = GatedQueryDataSource()
    let linkCard = makeCard(id: "link-1", kind: .link, preview: "https://example.com")
    let textCard = makeCard(id: "text-2", kind: .text, preview: "second card")
    gated.enqueue(CardPage(items: [linkCard, textCard], nextCursor: nil))
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    var pastedIDs: [String] = []
    var openedURLs: [URL] = []
    var dismissCount = 0
    let vm = PanelViewModel(dataSource: gated, appIcons: AppIconCache(dataDirectory: dir)) { id, _, dismiss in
        pastedIDs.append(id)
        dismiss()
        return .pasted
    }
    vm.onOpenURL = { openedURLs.append($0) }
    vm.onDismissPanel = { dismissCount += 1 }

    vm.openPanel()
    try await waitUntil { vm.isCurrentPageReady && vm.cards.count == 2 }
    #expect(vm.focusState.selectedCardID == linkCard.id)

    // Start in-flight filter change, press Right arrow to move to textCard before first page returns
    gated.holdQueries.withLock { $0 = true }
    vm.dispatch(.activateSearch(initialText: "card"))
    try await waitUntil { gated.inFlightCount.withLock { $0 } == 1 }
    #expect(!vm.isCurrentPageReady)

    vm.dispatch(.moveSelection(delta: 1))
    #expect(vm.focusState.selectedCardID == textCard.id)
    // Enter while still in-flight remains blocked
    vm.dispatch(.confirmPrimary(plainText: false, hasMarkedText: false))
    try await Task.sleep(for: .milliseconds(25))
    #expect(pastedIDs.isEmpty)

    // Release page containing both cards -> manual arrow choice (textCard) is preserved!
    gated.releaseNext(with: CardPage(items: [linkCard, textCard], nextCursor: nil))
    try await waitUntil { vm.isCurrentPageReady }
    #expect(vm.focusState.selectedCardID == textCard.id)

    // In-flight context action (openLink): change filter before loadItemDetail returns -> must drop!
    gated.holdDetails.withLock { $0 = true }
    vm.openLink(cardID: linkCard.id)
    try await waitUntil { gated.detailInFlightCount.withLock { $0 } == 1 }

    vm.dispatch(.updateSearchQuery("other"))
    try await waitUntil { gated.inFlightCount.withLock { $0 } == 2 }
    gated.releaseNextDetail(with: .link(url: "https://example.com", domain: "example.com", path: "/", title: "Example", faviconBlobHash: nil))
    try await Task.sleep(for: .milliseconds(40))
    #expect(openedURLs.isEmpty)
    #expect(dismissCount == 0)

    // Clean up held query continuation
    gated.releaseNext(with: CardPage(items: [], nextCursor: nil))
}

@MainActor @Test func groupB_SameFilterRefreshFailureDoesNotLockOutPaste() async throws {
    let gated = GatedQueryDataSource()
    let card = makeCard(id: "live-1", preview: "keep working")
    gated.enqueue(CardPage(items: [card], nextCursor: nil))
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    var pastedIDs: [String] = []
    let vm = PanelViewModel(dataSource: gated, appIcons: AppIconCache(dataDirectory: dir)) { id, _, dismiss in
        pastedIDs.append(id)
        dismiss()
        return .pasted
    }

    vm.openPanel()
    try await waitUntil { vm.isCurrentPageReady && vm.cards.map(\.id) == ["live-1"] }

    // Inject failure into a same-filter background refresh -> paste MUST stay enabled!
    gated.failNextQuery.withLock { $0 = true }
    vm.reloadCards(reason: .preserveSelection)
    try await waitUntil { vm.lastQueryError != nil }
    #expect(vm.isCurrentPageReady)

    vm.dispatch(.confirmPrimary(plainText: false, hasMarkedText: false))
    try await waitUntil { pastedIDs == ["live-1"] }

    // Contrast: failure on a filter change (.resetToFirst) MUST keep stale paste blocked
    gated.enqueue(CardPage(items: [card], nextCursor: nil))
    vm.openPanel()
    try await waitUntil { vm.isCurrentPageReady }
    gated.failNextQuery.withLock { $0 = true }
    vm.dispatch(.activateSearch(initialText: "boom"))
    try await waitUntil { vm.lastQueryError != nil }
    #expect(!vm.isCurrentPageReady)
    vm.dispatch(.confirmPrimary(plainText: false, hasMarkedText: false))
    try await Task.sleep(for: .milliseconds(30))
    #expect(pastedIDs == ["live-1"])
}

@MainActor @Test func groupC_ReopenPanelRepositionsLiveHUDAbovePanelWithoutOverlap() throws {
    _ = NSApplication.shared
    let store = try TestStore()
    defer { try? store.remove() }
    let backend = PasteEngineBackend(engine: store.engine, dataDirectory: store.dir)
    let vm = PanelViewModel(dataSource: backend, appIcons: AppIconCache(dataDirectory: store.dir)) { _, _, _ in .copiedNeedsAccessibilityPermission }
    let controller = PastePanelController(viewModel: vm)
    defer { controller.hide(animated: false) }

    // Panel hidden -> show accessibility fallback HUD at bottom center
    #expect(!controller.isVisible)
    controller.showHUD(.accessibilityFallback)
    #expect(controller.isHUDVisible)

    // Reopen panel while HUD is still visible -> HUD MUST reposition above panel with zero overlap
    controller.show()
    #expect(controller.isVisible)
    #expect(controller.isHUDVisible)
    #expect(controller.hudWindowLevel.rawValue > controller.panelWindowLevel.rawValue)
    #expect(!controller.hudFrame.intersects(controller.panelFrame))
    #expect(controller.hudFrame.minY >= controller.panelFrame.maxY)
}

private final class GateableBackendDataSource: PanelDataSource, @unchecked Sendable {
    private let underlying: PasteEngineBackend
    private let state = Mutex<(
        holdNextFirstPage: Bool,
        waiting: [CheckedContinuation<Void, Never>],
        recordedFilters: [QueryFilter]
    )>((false, [], []))

    init(underlying: PasteEngineBackend) {
        self.underlying = underlying
    }

    func holdNextFirstPage() {
        state.withLock { $0.holdNextFirstPage = true }
    }

    var isHoldingFirstPage: Bool {
        state.withLock { !$0.waiting.isEmpty }
    }

    var recordedFilters: [QueryFilter] {
        state.withLock { $0.recordedFilters }
    }

    func releaseHeldFirstPage() {
        let continuations: [CheckedContinuation<Void, Never>] = state.withLock {
            let list = $0.waiting
            $0.waiting.removeAll()
            return list
        }
        for c in continuations { c.resume() }
    }

    func queryCards(filter: QueryFilter) async throws -> CardPage {
        let shouldHold: Bool = state.withLock {
            $0.recordedFilters.append(filter)
            if filter.cursor == nil, $0.holdNextFirstPage {
                $0.holdNextFirstPage = false
                return true
            }
            return false
        }
        if shouldHold {
            await withCheckedContinuation { continuation in
                state.withLock { $0.waiting.append(continuation) }
            }
        }
        return try await underlying.queryCards(filter: filter)
    }

    func listSourceApps() async throws -> [SourceAppSummary] { try await underlying.listSourceApps() }
    func deleteItem(id: String) async throws { try await underlying.deleteItem(id: id) }
    func loadItemDetail(id: String) async throws -> ItemDetail { try await underlying.loadItemDetail(id: id) }
    func isCapturePaused() async throws -> Bool { try await underlying.isCapturePaused() }
    func getSettings() async throws -> Settings { try await underlying.getSettings() }
    func blobURL(for hash: String) -> URL? { underlying.blobURL(for: hash) }
}

@MainActor @Test func p1_InFlightFirstPageBlocksStaleCursorPaginationAndReachesAll90Items() async throws {
    let store = try TestStore()
    defer { try? store.remove() }
    for index in 1...45 {
        _ = try store.engine.ingest(snapshot: .init(sourceAppId: "app", sourceAppName: "App", text: "narrow-item-\(index)"))
        _ = try store.engine.ingest(snapshot: .init(sourceAppId: "app", sourceAppName: "App", text: "other-item-\(index)"))
    }

    let gated = GateableBackendDataSource(underlying: PasteEngineBackend(engine: store.engine, dataDirectory: store.dir))
    let vm = PanelViewModel(dataSource: gated, appIcons: AppIconCache(dataDirectory: store.dir)) { _, _, _ in .pasted }

    // Open and load narrow filter first page (40 of 45 narrow items, nextCursor != nil)
    vm.openPanel()
    try await waitUntil { vm.isCurrentPageReady && vm.cards.count == 40 }
    vm.dispatch(.activateSearch(initialText: "narrow"))
    try await waitUntil { vm.isCurrentPageReady && vm.cards.count == 40 && vm.nextCursor != nil }
    let staleTailID = try #require(vm.cards.last?.id)
    let staleNarrowCursor = try #require(vm.nextCursor)

    // Hold the unfiltered first-page reload, then clear filter
    gated.holdNextFirstPage()
    vm.dispatch(.clearSearch)
    try await waitUntil { gated.isHoldingFirstPage }
    #expect(!vm.isCurrentPageReady)
    #expect(vm.nextCursor == nil)

    // Trigger loadMoreIfNeeded on the old tail card while unfiltered first page is still in-flight
    vm.loadMoreIfNeeded(nearCardID: staleTailID)
    try await Task.sleep(for: .milliseconds(30))

    // Assert NO query combined unfiltered query == nil with staleNarrowCursor
    let leakedCursor = gated.recordedFilters.contains { $0.query == nil && $0.cursor == staleNarrowCursor }
    #expect(!leakedCursor)

    // Release unfiltered first page and paginate through all 90 items cleanly
    gated.releaseHeldFirstPage()
    try await waitUntil { vm.isCurrentPageReady && vm.cards.count == 40 && vm.nextCursor != nil }
    vm.loadMoreIfNeeded(nearCardID: try #require(vm.cards.last?.id))
    try await waitUntil { vm.cards.count == 80 && vm.nextCursor != nil }
    vm.loadMoreIfNeeded(nearCardID: try #require(vm.cards.last?.id))
    try await waitUntil { vm.cards.count == 90 && vm.nextCursor == nil }
    #expect(vm.cards.count == 90)
}

@MainActor @Test func previewWindowLoadsColdTextRestoresSearchAndClosesWithDeck() async throws {
    _ = NSApplication.shared
    let store = try TestStore()
    defer { try? store.remove() }
    let text = String(repeating: "原文🙂", count: 6000)
    _ = try store.engine.ingest(snapshot: .init(sourceAppId: "test", sourceAppName: "Test", text: text))
    let vm = PanelViewModel(dataSource: PasteEngineBackend(engine: store.engine, dataDirectory: store.dir),
                            appIcons: AppIconCache(dataDirectory: store.dir)) { _, _, dismiss in dismiss(); return .pasted }
    let deck = PastePanelController(viewModel: vm)
    deck.show()
    defer { deck.hide(animated: false) }
    try await waitUntil { vm.cards.count == 1 }
    vm.dispatch(.activateSearch(initialText: "原"))
    try await waitUntil { vm.isCurrentPageReady }
    let previous = vm.focusState
    vm.dispatch(.requestPreview(cardID: nil))
    try await waitUntil { deck.preview.detail == .text(text: text, rich: nil) }
    #expect(deck.preview.detail == .text(text: text, rich: nil))
    #expect(deck.preview.isVisible)
    vm.dispatch(.escape(hasMarkedText: false))
    #expect(vm.focusState == previous)
    #expect(!deck.preview.isVisible)
    vm.dispatch(.requestPreview(cardID: nil))
    deck.toggle()
    #expect(!deck.preview.isVisible && vm.focusState == .hidden)
    #expect(deck.preview.detail == nil)
}

@MainActor @Test func previewDisplaysFiveKindsAndAcceptsWindowKeyEvents() async throws {
    _ = NSApplication.shared
    let store = try TestStore()
    defer { try? store.remove() }
    _ = try store.engine.updateSettings(patch: .init(linkPreviews: false))
    let samples: [RawClipboardSnapshot] = [
        .init(sourceAppId: "app", sourceAppName: "App", text: "hello", rich: .init(format: .html, data: Data("<b>hello</b>".utf8))),
        .init(sourceAppId: "app", sourceAppName: "App", text: "https://example.org"),
        .init(sourceAppId: "app", sourceAppName: "App", text: "#FE9000"),
        .init(sourceAppId: "app", sourceAppName: "App", files: [store.dir.path, store.dir.appendingPathComponent("removed").path]),
        .init(sourceAppId: "app", sourceAppName: "App", image: pixel)
    ]
    for sample in samples { _ = try store.engine.ingest(snapshot: sample) }
    let backend = PasteEngineBackend(engine: store.engine, dataDirectory: store.dir)
    let vm = PanelViewModel(dataSource: backend, appIcons: AppIconCache(dataDirectory: store.dir)) { _, _, dismiss in dismiss(); return .pasted }
    let deck = PastePanelController(viewModel: vm)
    deck.show()
    defer { deck.hide(animated: false) }
    try await waitUntil { vm.cards.count == 5 }
    for card in vm.cards {
        vm.dispatch(.requestPreview(cardID: card.id))
        let detail = try store.engine.loadItemDetail(id: card.id)
        try await waitUntil { deck.preview.detail == detail }
        #expect(deck.preview.detail == detail)
        let panel = try #require(deck.searchField.window?.childWindows?.first)
        panel.contentView?.layoutSubtreeIfNeeded()
        #expect(panel.level.rawValue > deck.panelWindowLevel.rawValue)
        let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                               timestamp: 0, windowNumber: panel.windowNumber, context: nil,
                               characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: UInt16(kVK_Space)))
        panel.sendEvent(event)
        #expect(!panel.isVisible)
    }
    vm.dispatch(.requestPreview(cardID: nil))
    _ = await vm.executePaste(id: vm.cards[0].id)
    #expect(!deck.preview.isVisible && !deck.isVisible)
}

@MainActor @Test func nativeCardDragFromMissingReferenceShowsNoticeAndKeepsDeckOpen() async throws {
    _ = NSApplication.shared
    let store = try TestStore()
    defer { try? store.remove() }
    _ = try store.engine.ingest(snapshot: .init(sourceAppId: "app", sourceAppName: "App", files: [store.dir.appendingPathComponent("removed").path]))
    let vm = PanelViewModel(dataSource: PasteEngineBackend(engine: store.engine, dataDirectory: store.dir),
                            appIcons: AppIconCache(dataDirectory: store.dir)) { _, _, _ in .missingFiles }
    let deck = PastePanelController(viewModel: vm)
    deck.show()
    defer { deck.hide(animated: false) }
    try await waitUntil { vm.isCurrentPageReady && vm.cards.count == 1 }
    let window = try #require(deck.searchField.window)
    let content = try #require(window.contentView)
    func source(in node: NSView) -> CardDragSource.SourceView? {
        (node as? CardDragSource.SourceView) ?? node.subviews.lazy.compactMap { source(in: $0) }.first
    }
    try await waitUntil { content.layoutSubtreeIfNeeded(); return source(in: content) != nil }
    let view = try #require(source(in: content))
    #expect(view.bounds.width >= 200 && view.bounds.height >= 180)
    let center = view.convert(CGPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
    func mouse(_ type: NSEvent.EventType, _ offset: CGFloat) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(with: type, location: CGPoint(x: center.x + offset, y: center.y),
                           modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                           windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
    }
    let menu = try #require(view.menu(for: try mouse(.rightMouseDown, 0)))
    #expect(menu.items.contains { $0.title == "在 Finder 中显示" })
    NSApp.sendEvent(try mouse(.leftMouseDown, 0))
    NSApp.sendEvent(try mouse(.leftMouseDragged, 1))
    #expect(vm.lastHUDNotice == nil)
    NSApp.sendEvent(try mouse(.leftMouseDragged, 12))
    try await waitUntil { vm.lastHUDNotice?.message == "文件已失效" }
    #expect(vm.lastHUDNotice?.message == "文件已失效")
    #expect(deck.isVisible)
    NSApp.sendEvent(try mouse(.leftMouseUp, 12))
    deck.hide()
    pumpMainRunLoop(seconds: 0.25, window: window)
    try await waitUntil { !deck.isVisible }
    #expect(!deck.isVisible)
}

@MainActor @Test func hotkeyReopensDuringFadeAndRespondsToSpace() async throws {
    _ = NSApplication.shared
    let store = try TestStore()
    defer { try? store.remove() }
    _ = try store.engine.ingest(snapshot: .init(sourceAppId: "app", sourceAppName: "App", text: "hotkey"))
    let vm = PanelViewModel(dataSource: PasteEngineBackend(engine: store.engine, dataDirectory: store.dir),
                            appIcons: AppIconCache(dataDirectory: store.dir)) { _, _, _ in .pasted }
    let deck = PastePanelController(viewModel: vm)
    deck.show()
    defer { deck.hide(animated: false) }
    deck.hide()
    deck.toggle()
    try await Task.sleep(for: .milliseconds(170))
    try #require(deck.isVisible && vm.focusState.isVisible)
    try await waitUntil { vm.isCurrentPageReady && vm.cards.count == 1 }
    let window = try #require(deck.searchField.window)
    let space = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                             windowNumber: window.windowNumber, context: nil, characters: " ",
                             charactersIgnoringModifiers: " ", isARepeat: false, keyCode: UInt16(kVK_Space)))
    #expect(deck.handlePanelKeyDownForTesting(space))
    #expect(deck.preview.isVisible)
    let glass = try #require(window.contentView as? NSGlassEffectView)
    let host = try #require(glass.contentView as? NSHostingView<GlassDeckView>)
    #expect(!host.rootView.canActivateSearch)
    host.rootView.activateSearch()
    #expect(deck.searchField.currentEditor() == nil)
    let previewWindow = try #require(window.childWindows?.first)
    previewWindow.sendEvent(space)
    #expect(!deck.preview.isVisible)
    #expect(vm.focusState == .browsing(selectedCardID: vm.cards.first?.id))
}


@Test func highlightedSuggestionSurvivesSourceAppReordering() {
    let apps = [SourceAppSummary(id: "one", name: "My Editor", count: 2),
                SourceAppSummary(id: "two", name: "My Browser", count: 1)]
    var state: PanelFocusState = .browsing(selectedCardID: nil)
    _ = PanelFocusMachine.reduce(state: &state, input: .activateSearch(initialText: "My"), cards: [], sourceApps: apps)
    _ = PanelFocusMachine.reduce(state: &state, input: .moveSuggestion(delta: 1), cards: [], sourceApps: apps)
    var refreshed = apps
    refreshed[1].count = 5
    _ = PanelFocusMachine.reduce(state: &state, input: .confirmPrimary(plainText: false, hasMarkedText: false),
                                 cards: [], sourceApps: refreshed)
    #expect(state.searchState?.tokens == [.sourceApp(id: "two", name: "My Browser")])
}

@Test func removingTokenMakesItAvailableForKeyboardCommitAgain() {
    var state: PanelFocusState = .searching(.init(tokens: [.kind(.link)], query: "li"))
    let effects = PanelFocusMachine.reduce(state: &state, input: .removeToken(.kind(.link)), cards: [], sourceApps: [])
    #expect(effects == [.reloadCards(.resetToFirst)])
    #expect(state.searchState?.tokens == [])
    #expect(state.searchState?.highlightedSuggestionID == SearchToken.kind(.link).id)
    _ = PanelFocusMachine.reduce(state: &state, input: .commitHighlightedSuggestion(hasMarkedText: false), cards: [], sourceApps: [])
    #expect(state.searchState?.tokens == [.kind(.link)])
    #expect(state.searchState?.query == "")
}

@MainActor @Test func expiredFadeQueuedBeforeReopenCannotOrderOutPanel() async throws {
    _ = NSApplication.shared
    let store = try TestStore()
    defer { try? store.remove() }
    let model = PanelViewModel(dataSource: PasteEngineBackend(engine: store.engine, dataDirectory: store.dir),
                               appIcons: AppIconCache(dataDirectory: store.dir)) { _, _, _ in .pasted }
    var timer: CheckedContinuation<Void, Never>?
    let deck = PastePanelController(viewModel: model, frontmostPID: { 1 }, reduceMotion: { false }, waitForFade: {
        await withCheckedContinuation { timer = $0 }
    })
    defer { deck.hide(animated: false) }
    deck.show()
    deck.hide()
    let completion = try #require(deck.finishHiding)
    try await waitUntil { timer != nil }
    // The deadline has fired, but its continuation cannot run until this main-actor turn yields.
    timer?.resume()
    deck.toggle()
    await completion.value
    #expect(model.focusState.isVisible && deck.isVisible)
}
