import AppKit
import Carbon.HIToolbox
import PasteCoreBridge
@testable import PasteMacCore
import class SwiftUI.NSHostingView
import Synchronization
import Testing

func makeCard(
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

    // Direct printable typing from browsing enters searching WITHOUT auto-highlighting suggestions
    let typeEffects = PanelFocusMachine.reduce(state: &state, input: .activateSearch(initialText: "l"), cards: cards, sourceApps: sampleApps)
    #expect(typeEffects == [.reloadCards(.resetToFirst)])
    guard case let .searching(search) = state else { Issue.record("Expected searching state"); return }
    #expect(search.query == "l")
    #expect(search.highlightedSuggestionID == nil)
    #expect(search.selectedCardID == "c2")

    // Pressing Down highlights the first suggestion, then Tab commits it as an inline token
    _ = PanelFocusMachine.reduce(state: &state, input: .moveSuggestion(delta: 1), cards: cards, sourceApps: sampleApps)
    #expect(state.searchState?.highlightedSuggestionID == SearchToken.kind(.link).id)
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
    // Typing "纯" must NOT falsely suggest Text
    #expect(SuggestionMatcher.match(query: "纯", excluding: [], sourceApps: sampleApps).isEmpty)

    let appHits = SuggestionMatcher.match(query: "saf", excluding: [], sourceApps: sampleApps)
    #expect(appHits.first?.token == .sourceApp(id: "com.apple.Safari", name: "Safari"))
    #expect(appHits.first?.matchedPrefixLength == 3)
    #expect(appHits.first?.subtitle.isEmpty == true)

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
    // Without explicitly highlighting a suggestion, Enter pastes the selected card instead of hijacking into a token
    let directPaste = PanelFocusMachine.reduce(state: &state, input: .confirmPrimary(plainText: false, hasMarkedText: false), cards: cards, sourceApps: sampleApps)
    #expect(directPaste == [.paste(id: "c1", plainText: false)])
    // Explicitly highlighting via Down then pressing Enter commits the Link token
    _ = PanelFocusMachine.reduce(state: &state, input: .moveSuggestion(delta: 1), cards: cards, sourceApps: sampleApps)
    let enterCommit = PanelFocusMachine.reduce(state: &state, input: .confirmPrimary(plainText: false, hasMarkedText: false), cards: cards, sourceApps: sampleApps)
    #expect(enterCommit == [.reloadCards(.resetToFirst)])
    #expect(state.searchState?.tokens == [.kind(.link)])

    // Add Safari token and free keyword
    _ = PanelFocusMachine.reduce(state: &state, input: .updateSearchQuery("saf"), cards: cards, sourceApps: sampleApps)
    _ = PanelFocusMachine.reduce(state: &state, input: .moveSuggestion(delta: 1), cards: cards, sourceApps: sampleApps)
    _ = PanelFocusMachine.reduce(state: &state, input: .commitHighlightedSuggestion(hasMarkedText: false), cards: cards, sourceApps: sampleApps)
    _ = PanelFocusMachine.reduce(state: &state, input: .updateSearchQuery("  swift docs  "), cards: cards, sourceApps: sampleApps)

    let filter = state.searchState?.queryFilter(limit: 25)
    #expect(filter == QueryFilter(
        scope: .all, query: "swift docs",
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
    #expect(state.searchState?.highlightedSuggestionID == nil)

    _ = PanelFocusMachine.reduce(state: &state, input: .moveSuggestion(delta: 1), cards: cards, sourceApps: sampleApps)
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

    func engineDidUpdateItem(_ card: CardSummary, cause: ItemUpdateCause) {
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
    let standard = CGRect(x: 0, y: 0, width: 1440, height: 900)
    let frame = PanelLayoutGeometry.panelFrame(for: standard)
    #expect(frame.width == standard.width - PanelLayoutGeometry.horizontalInset * 2)
    #expect(frame.height == PanelLayoutGeometry.panelHeight)
    #expect(frame.midX == standard.midX)
    #expect(frame.minY == standard.minY + PanelLayoutGeometry.bottomMargin)

    let wide = CGRect(x: 1920, y: 0, width: 2560, height: 1440)
    let wideFrame = PanelLayoutGeometry.panelFrame(for: wide)
    #expect(wideFrame.width == 2560 - PanelLayoutGeometry.horizontalInset * 2)
    #expect(wideFrame.midX == wide.midX)
    #expect(wideFrame.minY == PanelLayoutGeometry.bottomMargin)
    #expect(wideFrame.height == PanelLayoutGeometry.panelHeight)

    let ultraNarrow = CGRect(x: 0, y: 0, width: 240, height: 600)
    let clampedFrame = PanelLayoutGeometry.panelFrame(for: ultraNarrow)
    #expect(clampedFrame.width == 320)

    let sideBySide = [CGRect(x: 0, y: 0, width: 1728, height: 1117), CGRect(x: 1728, y: 0, width: 2560, height: 1440)]
    #expect(!PanelLayoutGeometry.hasScreenBelow(sideBySide[0], among: sideBySide))
    #expect(PanelLayoutGeometry.slideOffset(for: frame, hasScreenBelow: false) > 100)

    let topScreen = CGRect(x: 0, y: 1080, width: 1920, height: 1080)
    let bottomScreen = CGRect(x: 0, y: 0, width: 1920, height: 1080)
    #expect(PanelLayoutGeometry.hasScreenBelow(topScreen, among: [topScreen, bottomScreen]))
    #expect(!PanelLayoutGeometry.hasScreenBelow(bottomScreen, among: [topScreen, bottomScreen]))
    #expect(PanelLayoutGeometry.slideOffset(for: frame, hasScreenBelow: true) == 28)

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
    vm.engineDidUpdateItem(updated, cause: .linkMetadata)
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

final class GatedQueryDataSource: PanelDataSource, @unchecked Sendable {
    enum Failure: Error { case simulatedFailure }

    private let state = Mutex<(
        pages: [CardPage],
        waiting: [CheckedContinuation<CardPage, Never>],
        detailWaiting: [CheckedContinuation<ItemDetail, Never>]
    )>(([], [], []))
    let requestedFilters = Mutex<[QueryFilter]>([])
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
        requestedFilters.withLock { $0.append(filter) }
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

    func applyCardBatch(ids: [String], action: CardBatchAction) async throws -> Bool { throw Failure.simulatedFailure }
    func listPinboards() async throws -> [Pinboard] { [] }
    func createPinboard(name: String, color: PinboardColor, pinCardIDs: [String]) async throws -> Pinboard { throw Failure.simulatedFailure }
    func updatePinboard(id: String, name: String?, color: PinboardColor?) async throws -> Pinboard { throw Failure.simulatedFailure }
    func deletePinboardIfEmpty(id: String) async throws -> DeletePinboardResult { throw Failure.simulatedFailure }
    func deletePinboard(id: String) async throws { throw Failure.simulatedFailure }
    func reorderPinboards(ids: [String]) async throws { throw Failure.simulatedFailure }
    func pinItem(pinboardId: String, itemId: String) async throws -> Bool { throw Failure.simulatedFailure }
    func removeItemReference(itemId: String, pinboardId: String?, requireRetained: Bool) async throws {
        if pinboardId != nil { throw Failure.simulatedFailure }
    }
    func movePinboardItem(pinboardId: String, itemId: String, toIndex: UInt32) async throws { throw Failure.simulatedFailure }
    func renameItem(id: String, title: String?) async throws -> CardSummary { throw Failure.simulatedFailure }
    func deleteItemPermanently(id: String) async throws { throw Failure.simulatedFailure }
    func listSourceApps() async throws -> [SourceAppSummary] { [] }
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
        Settings(
            retentionPolicy: .days30,
            maxItemBytes: 50_000_000,
            ignoredApps: [],
            linkPreviews: true,
            soundEnabled: false,
            launchAtLogin: false,
            shortcut: nil,
            pasteMode: .pasteToActiveApp,
            alwaysPastePlainText: false,
            quickPasteModifier: .command,
            plainTextKey: .shift,
            ignoreConcealed: true,
            ignoreTransient: true,
            showDuringScreenSharing: false,
            ignoredAppsInitialized: false
        )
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
            currentText: { "hello" },
            isFocused: true,
            hasHighlightedSuggestion: hasHighlight,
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

@MainActor @Test(.serialized, arguments: [false, true])
func externalOverlayClickKeepsPanelSession(showsInCapture: Bool) async throws {
    _ = NSApplication.shared
    let store = try TestStore()
    defer { try? store.remove() }
    let backend = PasteEngineBackend(engine: store.engine, dataDirectory: store.dir)
    let model = PanelViewModel(dataSource: backend, appIcons: AppIconCache(dataDirectory: store.dir)) { _, _, _ in .pasted }
    model.applySettings(try store.engine.updateSettings(patch: .init(showDuringScreenSharing: showsInCapture)))
    let controller = PastePanelController(viewModel: model, frontmostPID: { nil }, reduceMotion: { true })
    defer { controller.hide(animated: false) }
    controller.show()
    model.dispatch(.activateSearch(initialText: "sample"))
    let openSession = model.focusState

    let target = NSWindow(contentRect: .init(x: 100, y: 100, width: 220, height: 120),
                          styleMask: .borderless, backing: .buffered, defer: false)
    target.level = .popUpMenu
    target.orderFrontRegardless()
    defer { target.orderOut(nil) }
    func windowServerLevel() -> Int? {
        let info = CGWindowListCopyWindowInfo(.optionIncludingWindow, CGWindowID(target.windowNumber)) as? [[String: Any]]
        return info?.first?[kCGWindowLayer as String] as? Int
    }

    try await waitUntil { windowServerLevel() == NSWindow.Level.popUpMenu.rawValue }
    controller.handleOutsideClick(windowNumber: target.windowNumber)
    #expect(model.focusState == openSession)
    #expect(controller.isVisible)

    target.level = .normal
    try await waitUntil { windowServerLevel() == NSWindow.Level.normal.rawValue }
    controller.handleOutsideClick(windowNumber: target.windowNumber)
    #expect(!controller.isVisible)
}

@MainActor
func pumpMainRunLoop(seconds: TimeInterval = 0.12, window: NSWindow? = nil) {
    RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    window?.contentView?.layoutSubtreeIfNeeded()
    CATransaction.flush()
}

// MARK: - 9. Round-2 Root-Cause Regression Tests (Groups A, B, C)

@MainActor @Test func delayedSearchRenderCannotOverwriteNewerKeystrokes() async throws {
    _ = NSApplication.shared
    let model = PanelViewModel(dataSource: ControlledDataSource(), appIcons: AppIconCache(dataDirectory: .temporaryDirectory)) {
        _, _, _ in .pasted
    }
    model.openPanel()
    defer { model.closePanel() }
    model.dispatch(.activateSearch(initialText: "pa"))
    let bridge = SearchFieldBridge()
    let deck = GlassDeckView(viewModel: model, fieldBridge: bridge)
    let delayed = deck.searchFieldView(isExpanded: true, hasHighlightedSuggestion: false)
    // The editor and model have moved on before SwiftUI applies the previous render.
    bridge.field.stringValue = "pas"
    model.dispatch(.updateSearchQuery("pas"))
    let host = NSHostingView(rootView: delayed)
    let window = NSPanel(contentRect: CGRect(x: 0, y: 0, width: 400, height: 32),
                         styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
    window.contentView = host
    defer { window.contentView = nil }
    host.layoutSubtreeIfNeeded()
    let editor = try #require(bridge.focus(in: window))
    #expect(editor.string == "pas")
    editor.insertText("t", replacementRange: editor.selectedRange())
    #expect(model.focusState.searchState?.query == "past")

    // SwiftUI can also re-enter before the next edit notification reaches the model.
    editor.string = "paste"
    host.rootView = deck.searchFieldView(isExpanded: true, hasHighlightedSuggestion: true)
    host.layoutSubtreeIfNeeded()
    #expect(editor.string == "paste")
}

@MainActor @Test(arguments: [#selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertTab(_:))])
func immediateTypingAfterSearchTokenStartsWithAnEmptyEditor(command: Selector) async throws {
    _ = NSApplication.shared
    let model = PanelViewModel(dataSource: ControlledDataSource(), appIcons: AppIconCache(dataDirectory: .temporaryDirectory)) {
        _, _, _ in .pasted
    }
    let controller = PastePanelController(viewModel: model)
    controller.show()
    defer { controller.hide(animated: false) }
    model.dispatch(.activateSearch(initialText: "text"))
    try await waitUntil { controller.searchField.currentEditor() != nil && controller.searchField.stringValue == "text" }
    let editor = try #require(controller.searchField.currentEditor() as? NSTextView)
    let delegate = try #require(controller.searchField.delegate)
    model.dispatch(.moveSuggestion(delta: 1))
    #expect(delegate.control?(controller.searchField, textView: editor, doCommandBy: command) == true)
    #expect(model.focusState.searchState?.tokens == [.kind(.text)])
    // The next input may already be queued before the SwiftUI update.
    editor.insertText("p", replacementRange: editor.selectedRange())
    #expect(editor.string == "p")
    #expect(model.focusState.searchState?.query == "p")
}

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

@MainActor @Test func clickingSearchResultsRoutesSpaceToPreviewUntilSearchIsFocusedAgain() async throws {
    _ = NSApplication.shared
    let store = try TestStore()
    defer { try? store.remove() }
    for text in ["sample one", "sample two", "unrelated"] {
        _ = try store.engine.ingest(snapshot: .init(sourceAppId: "app", sourceAppName: "Sample", text: text))
    }
    let model = PanelViewModel(dataSource: PasteEngineBackend(engine: store.engine, dataDirectory: store.dir),
                               appIcons: AppIconCache(dataDirectory: store.dir)) { _, _, _ in .pasted }
    let deck = PastePanelController(viewModel: model, frontmostPID: { 1 }, reduceMotion: { true })
    deck.show()
    defer { deck.hide(animated: false) }
    let window = try #require(deck.searchField.window)
    let content = try #require(window.contentView)
    model.dispatch(.addToken(.kind(.text)))
    model.dispatch(.updateSearchQuery("sample"))
    try await waitUntil {
        content.layoutSubtreeIfNeeded()
        return model.isCurrentPageReady && model.cards.count == 2 && deck.searchField.currentEditor() != nil &&
            !model.currentSuggestions.isEmpty && findCardSource(model.cards[1].id, in: content) != nil
    }
    model.dispatch(.moveSuggestion(delta: 1))
    try #require(model.focusState.searchState?.highlightedSuggestionID != nil)
    let id = model.cards[1].id
    let card = try #require(findCardSource(id, in: content))
    func click(_ point: CGPoint) throws {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            window.sendEvent(try #require(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1)))
        }
    }
    try click(card.convert(CGPoint(x: card.bounds.midX, y: card.bounds.midY), to: nil))
    try #require(model.focusState.selectedCardID == id)
    #expect(deck.searchField.currentEditor() == nil)
    #expect(model.focusState.searchState?.highlightedSuggestionID == nil)
    #expect(model.currentSuggestions.isEmpty)
    let space = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
        windowNumber: window.windowNumber, context: nil, characters: " ", charactersIgnoringModifiers: " ",
        isARepeat: false, keyCode: UInt16(kVK_Space)))
    window.sendEvent(space)
    try #require(deck.preview.isVisible)
    #expect(model.focusState.selectedCardID == id)
    deck.preview.panelForTesting.sendEvent(space)
    content.layoutSubtreeIfNeeded()
    #expect(!deck.preview.isVisible)
    #expect(deck.searchField.currentEditor() == nil)
    #expect(model.focusState.searchState?.query == "sample")
    #expect(model.focusState.searchState?.tokens == [.kind(.text)])
    #expect(model.focusState.selectedCardID == id)

    let find = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
        windowNumber: window.windowNumber, context: nil, characters: "f", charactersIgnoringModifiers: "f",
        isARepeat: false, keyCode: UInt16(kVK_ANSI_F)))
    #expect(window.performKeyEquivalent(with: find))
    try #require(deck.searchField.currentEditor() != nil)
    window.sendEvent(space)
    #expect(model.focusState.searchState?.query == "sample ")
    #expect(!deck.preview.isVisible)
    try click(CGPoint(x: 20, y: window.frame.height - 24))
    #expect(deck.searchField.currentEditor() == nil)
    #expect(model.focusState.searchState?.query == "sample ")

    // The padding inside the capsule is also a focus target.
    let field = deck.searchField.convert(deck.searchField.bounds, to: nil)
    try click(CGPoint(x: field.midX, y: field.maxY + 3))
    #expect(deck.searchField.currentEditor() != nil)
    #expect(deck.searchField.stringValue == "sample ")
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

final class GateableBackendDataSource: PanelDataSource, ContentEditing, @unchecked Sendable {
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

    func loadEditable(id: String) async throws -> EditableContent {
        try await underlying.loadEditable(id: id)
    }
    func editItem(version: ContentVersion, change: ContentEdit) async throws -> CardSummary {
        try await underlying.editItem(version: version, change: change)
    }
    func applyCardBatch(ids: [String], action: CardBatchAction) async throws -> Bool {
        try await underlying.applyCardBatch(ids: ids, action: action)
    }
    func listPinboards() async throws -> [Pinboard] { try await underlying.listPinboards() }
    func createPinboard(name: String, color: PinboardColor, pinCardIDs: [String]) async throws -> Pinboard { try await underlying.createPinboard(name: name, color: color, pinCardIDs: pinCardIDs) }
    func updatePinboard(id: String, name: String?, color: PinboardColor?) async throws -> Pinboard { try await underlying.updatePinboard(id: id, name: name, color: color) }
    func deletePinboardIfEmpty(id: String) async throws -> DeletePinboardResult { try await underlying.deletePinboardIfEmpty(id: id) }
    func deletePinboard(id: String) async throws { try await underlying.deletePinboard(id: id) }
    func reorderPinboards(ids: [String]) async throws { try await underlying.reorderPinboards(ids: ids) }
    func pinItem(pinboardId: String, itemId: String) async throws -> Bool { try await underlying.pinItem(pinboardId: pinboardId, itemId: itemId) }
    func removeItemReference(itemId: String, pinboardId: String?, requireRetained: Bool) async throws {
        try await underlying.removeItemReference(itemId: itemId, pinboardId: pinboardId, requireRetained: requireRetained)
    }
    func movePinboardItem(pinboardId: String, itemId: String, toIndex: UInt32) async throws { try await underlying.movePinboardItem(pinboardId: pinboardId, itemId: itemId, toIndex: toIndex) }
    func renameItem(id: String, title: String?) async throws -> CardSummary { try await underlying.renameItem(id: id, title: title) }
    func deleteItemPermanently(id: String) async throws { try await underlying.deleteItemPermanently(id: id) }
    func listSourceApps() async throws -> [SourceAppSummary] { try await underlying.listSourceApps() }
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

@MainActor
func findCardSource(_ id: String, in view: NSView) -> CardDragSource.SourceView? {
    if let source = view as? CardDragSource.SourceView, source.card?.card.id == id { return source }
    return view.subviews.lazy.compactMap { findCardSource(id, in: $0) }.first
}

@MainActor @Test func previewWebViewIncludesSafariVersionInUserAgent() async throws {
    let web = PreviewClickWebView(previewFrame: .zero)
    let userAgent: String? = await withCheckedContinuation { continuation in
        web.evaluateJavaScript("navigator.userAgent") { value, _ in
            continuation.resume(returning: value as? String)
        }
    }
    let agent = try #require(userAgent)
    #expect(agent.contains("AppleWebKit/") && agent.contains("Version/") && agent.contains(" Safari/"))
}

@MainActor @Test func previewLinkActionUsesTheOpeningApplicationName() {
    #expect(PreviewPanelController.openTitle(for: URL(fileURLWithPath: "/Applications/Google Chrome.app")) == "在 Chrome 中打开")
    #expect(PreviewPanelController.openTitle(for: URL(fileURLWithPath: "/Applications/Safari.app")) == "在 Safari 中打开")
    #expect(PreviewPanelController.openTitle(for: nil) == "在浏览器打开")
}

@MainActor @Test(arguments: [false, true])
func previewFollowsScrolledCardWithoutRecreatingContent(afterEditing: Bool) async throws {
    _ = NSApplication.shared
    let store = try TestStore()
    defer { try? store.remove() }
    for index in 1...24 {
        _ = try store.engine.ingest(snapshot: .init(sourceAppId: "test", sourceAppName: "Test", text: "Scroll \(index)"))
    }
    let vm = PanelViewModel(dataSource: PasteEngineBackend(engine: store.engine, dataDirectory: store.dir),
                            appIcons: AppIconCache(dataDirectory: store.dir)) { _, _, _ in .pasted }
    let deck = PastePanelController(viewModel: vm, frontmostPID: { 1 }, reduceMotion: { false })
    deck.show()
    defer { deck.hide(animated: false) }
    let panel = try #require(deck.searchField.window)
    let content = try #require(panel.contentView)
    try await waitUntil {
        content.layoutSubtreeIfNeeded()
        return vm.cards.count >= 3 && findCardSource(vm.cards[2].id, in: content) != nil
    }
    let id = vm.cards[2].id
    let source = try #require(findCardSource(id, in: content))
    let scroll = try #require(source.enclosingScrollView)
    let clip = scroll.contentView
    let previousFocus = vm.focusState
    vm.dispatch(.requestPreview(cardID: id))
    try await waitUntil { deck.preview.detail != nil && deck.preview.bubbleScale == 1 }
    let host = try #require(deck.preview.panelForTesting.contentView)
    let original = deck.preview.windowFrame
    let start = clip.bounds.origin
    func scrollBy(_ distance: CGFloat) {
        clip.scroll(to: CGPoint(x: start.x + distance, y: start.y))
        scroll.reflectScrolledClipView(clip)
    }
    scrollBy(64)
    #expect(clip.bounds.minX == start.x + 64)
    #expect(abs(deck.preview.windowFrame.minX - (original.minX - 64)) <= 1)
    scrollBy(0)
    #expect(deck.preview.windowFrame == original)
    #expect(deck.preview.panelForTesting.contentView === host)
    let rightEdge = source.convert(source.bounds, to: clip).maxX - start.x
    scrollBy(rightEdge - source.bounds.width)
    let pinned = deck.preview.windowFrame
    let arrow = deck.preview.arrowX
    scrollBy(rightEdge - 12)
    #expect(deck.preview.windowFrame == pinned)
    #expect(deck.preview.arrowX < arrow)
    #expect(deck.preview.isVisible)
    if afterEditing {
        vm.requestEdit()
        let editor = try #require(deck.editor)
        #expect(!deck.preview.isVisible)
        #expect(editor.window.frame.minX == pinned.minX + PreviewPopoverGeometry.shadowInsetHorizontal)
        #expect(editor.window.frame.minY == pinned.minY + PreviewPopoverGeometry.shadowInsetBottom + PreviewPopoverGeometry.arrowHeight)
        #expect(editor.window.frame.maxY == pinned.maxY - PreviewPopoverGeometry.shadowInsetTop)
        // Compare at handoff, before the parent panel can advance its entrance animation.
        try await waitUntil { editor.textView.isEditable }
        editor.window.sendEvent(try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: editor.window.windowNumber,
            context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false,
            keyCode: UInt16(kVK_Escape))))
        #expect(!deck.preview.isVisible)
        #expect(vm.focusState == previousFocus)
        #expect(clip.bounds.origin.x == start.x + rightEdge - 12)
        return
    }
    scrollBy(rightEdge)
    try await waitUntil { !deck.preview.isVisible }
    if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
        #expect(deck.preview.panelForTesting.isVisible && deck.preview.bubbleScale < 1)
    }
    try await waitUntil { !deck.preview.panelForTesting.isVisible }
    #expect(deck.isVisible)
    #expect(vm.focusState == previousFocus)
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
        #expect(!deck.preview.isVisible)
        try await waitUntil { !panel.isVisible }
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
    let dropContainer = try #require(glass.contentView as? DeckDropContainerView)
    let host = try #require(dropContainer.subviews.compactMap { $0 as? NSHostingView<GlassDeckView> }.first)
    #expect(!host.rootView.canActivateSearch)
    host.rootView.activateSearch()
    #expect(deck.searchField.currentEditor() == nil)
    let previewWindow = try #require(window.childWindows?.first)
    previewWindow.sendEvent(space)
    #expect(!deck.preview.isVisible)
    #expect(vm.focusState == .browsing(selectedCardID: vm.cards.first?.id))
}


@Test func highlightedSuggestionSurvivesSourceAppReordering() {
    let apps = [SourceAppSummary(id: "one", name: "My Editor", count: 0),
                SourceAppSummary(id: "two", name: "My Browser", count: 0)]
    var state: PanelFocusState = .browsing(selectedCardID: nil)
    _ = PanelFocusMachine.reduce(state: &state, input: .activateSearch(initialText: "My"), cards: [], sourceApps: apps)
    _ = PanelFocusMachine.reduce(state: &state, input: .moveSuggestion(delta: 1), cards: [], sourceApps: apps)
    _ = PanelFocusMachine.reduce(state: &state, input: .moveSuggestion(delta: 1), cards: [], sourceApps: apps)
    let refreshed = [apps[1], apps[0]]
    _ = PanelFocusMachine.reduce(state: &state, input: .confirmPrimary(plainText: false, hasMarkedText: false),
                                 cards: [], sourceApps: refreshed)
    #expect(state.searchState?.tokens == [.sourceApp(id: "two", name: "My Browser")])
}

@Test func removingTokenMakesItAvailableForKeyboardCommitAgain() {
    var state: PanelFocusState = .searching(.init(tokens: [.kind(.link)], query: "li"))
    let effects = PanelFocusMachine.reduce(state: &state, input: .removeToken(.kind(.link)), cards: [], sourceApps: [])
    #expect(effects == [.reloadCards(.resetToFirst)])
    #expect(state.searchState?.tokens == [])
    #expect(state.searchState?.highlightedSuggestionID == nil)
    _ = PanelFocusMachine.reduce(state: &state, input: .moveSuggestion(delta: 1), cards: [], sourceApps: [])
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

@MainActor @Test func panelRevealAnimationRespectsReduceMotionAndCompletesCleanly() async throws {
    _ = NSApplication.shared
    let store = try TestStore()
    defer { try? store.remove() }
    let backend = PasteEngineBackend(engine: store.engine, dataDirectory: store.dir)

    // Motion enabled: show() starts deck unrevealed and commits reveal smoothly after one frame
    let animatedModel = PanelViewModel(dataSource: backend, appIcons: AppIconCache(dataDirectory: store.dir)) { _, _, _ in .pasted }
    let animatedDeck = PastePanelController(viewModel: animatedModel, frontmostPID: { 1 }, reduceMotion: { false })
    defer { animatedDeck.hide(animated: false) }
    animatedDeck.show()
    #expect(!animatedModel.isDeckRevealed)
    try await waitUntil { animatedModel.isDeckRevealed }
    #expect(animatedModel.isDeckRevealed)

    // Reduce motion enabled: show() reveals immediately without staggered delay
    let reducedModel = PanelViewModel(dataSource: backend, appIcons: AppIconCache(dataDirectory: store.dir)) { _, _, _ in .pasted }
    let reducedDeck = PastePanelController(viewModel: reducedModel, frontmostPID: { 1 }, reduceMotion: { true })
    defer { reducedDeck.hide(animated: false) }
    reducedDeck.show()
    #expect(reducedModel.isDeckRevealed)
}

@MainActor @Test func appIconCacheWritesRetinaResolutionPNG() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: dir) }
    let cache = AppIconCache(dataDirectory: dir)
    let source = SourceApplication(id: "com.example.RetinaApp", name: "RetinaApp") {
        NSImage(size: NSSize(width: 256, height: 256), flipped: false) { rect in
            NSColor.systemBlue.setFill()
            rect.fill()
            return true
        }
    }
    try cache.cache(source)
    let url = try #require(cache.url(for: "com.example.RetinaApp"))
    let rep = try #require(NSBitmapImageRep(data: try Data(contentsOf: url)))
    #expect(rep.pixelsWide == 128)
    #expect(rep.pixelsHigh == 128)
}

@MainActor @Test func modifierFlagsToggleShortcutBadgesAndShiftPlainTextActions() async throws {
    _ = NSApplication.shared
    let store = try TestStore()
    defer { try? store.remove() }
    let html = Data("<b>hello</b>".utf8)
    guard case let .inserted(card) = try store.engine.ingest(snapshot: .init(
        sourceAppId: "com.apple.Safari",
        sourceAppName: "Safari",
        text: "hello",
        rich: .init(format: .html, data: html)
    )) else {
        Issue.record("Expected inserted rich text card")
        return
    }
    let backend = PasteEngineBackend(engine: store.engine, dataDirectory: store.dir)

    // Plain-text drag strips HTML representation and keeps only plain string
    let richDrag = try await backend.dragPayload(id: card.id, plain: false).items
    #expect(richDrag.first?.data(forType: .html) == html)
    let plainDrag = try await backend.dragPayload(id: card.id, plain: true).items
    #expect(plainDrag.first?.string(forType: .string) == "hello")
    #expect(plainDrag.first?.data(forType: .html) == nil)

    var pasteCalls: [(String, Bool)] = []
    let vm = PanelViewModel(dataSource: backend, appIcons: AppIconCache(dataDirectory: store.dir)) { id, plain, dismiss in
        pasteCalls.append((id, plain))
        dismiss()
        return .pasted
    }
    let deck = PastePanelController(viewModel: vm, frontmostPID: { 1 }, reduceMotion: { true })
    deck.show()
    defer { deck.hide(animated: false) }
    try await waitUntil { vm.isCurrentPageReady && vm.cards.count == 1 }

    // Command toggles shortcut numbers; Shift toggles plain-text visual mode
    deck.handleFlagsChangedForTesting([])
    #expect(!vm.isCommandPressed && !vm.isPlainTextModifierPressed)

    deck.handleFlagsChangedForTesting([.command])
    #expect(vm.isCommandPressed && !vm.isPlainTextModifierPressed)

    deck.handleFlagsChangedForTesting([.command, .shift])
    #expect(vm.isCommandPressed && vm.isPlainTextModifierPressed)

    deck.handleFlagsChangedForTesting([.shift])
    #expect(!vm.isCommandPressed && vm.isPlainTextModifierPressed)

    let window = try #require(deck.searchField.window)
    let content = try #require(window.contentView)
    func dragSource(in node: NSView) -> CardDragSource.SourceView? {
        (node as? CardDragSource.SourceView) ?? node.subviews.lazy.compactMap { dragSource(in: $0) }.first
    }
    try await waitUntil { content.layoutSubtreeIfNeeded(); return dragSource(in: content) != nil }
    let sourceView = try #require(dragSource(in: content))
    let center = sourceView.convert(CGPoint(x: sourceView.bounds.midX, y: sourceView.bounds.midY), to: nil)
    func mouseEvent(_ type: NSEvent.EventType, _ flags: NSEvent.ModifierFlags) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(with: type, location: center, modifierFlags: flags,
                                       timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                                       context: nil, eventNumber: 0, clickCount: 2, pressure: 1))
    }
    let controlClick = try mouseEvent(.leftMouseDown, .control)
    #expect(sourceView.menu(for: controlClick) != nil)
    vm.applySettings(try store.engine.updateSettings(patch: .init(plainTextKey: .control)))
    #expect(sourceView.menu(for: controlClick) == nil)
    #expect(sourceView.menu(for: try mouseEvent(.rightMouseDown, .control)) != nil)
    window.sendEvent(controlClick)
    window.sendEvent(try mouseEvent(.leftMouseUp, .control))
    try await waitUntil { pasteCalls.count == 1 }
    #expect(pasteCalls.first?.0 == card.id)
    #expect(pasteCalls.first?.1 == true)

    // Hide clears modifier flags cleanly
    deck.hide(animated: false)
    #expect(!vm.isCommandPressed && !vm.isPlainTextModifierPressed)
}

@MainActor @Test func mouseWheelMovesCardStripOverCardsAndPadding() async throws {
    _ = NSApplication.shared
    let store = try TestStore()
    defer { try? store.remove() }
    for index in 1...20 {
        _ = try store.engine.ingest(snapshot: .init(sourceAppId: "test.wheel.\(index)", sourceAppName: "Wheel Test \(index)",
                                                   text: "Wheel sample \(index)"))
    }
    let backend = PasteEngineBackend(engine: store.engine, dataDirectory: store.dir)
    let vm = PanelViewModel(dataSource: backend, appIcons: AppIconCache(dataDirectory: store.dir)) { _, _, _ in .pasted }
    let deck = PastePanelController(viewModel: vm, frontmostPID: { 1 }, reduceMotion: { true })
    deck.show()
    defer { deck.hide(animated: false) }
    let window = try #require(deck.searchField.window)
    window.setContentSize(NSSize(width: 900, height: PanelLayoutGeometry.panelHeight))
    let content = try #require(window.contentView)
    func scrollView(in view: NSView, matching predicate: (NSScrollView) -> Bool) -> NSScrollView? {
        if let scroll = view as? NSScrollView, predicate(scroll) { return scroll }
        for child in view.subviews {
            if let scroll = scrollView(in: child, matching: predicate) { return scroll }
        }
        return nil
    }
    let isCardStrip: (NSScrollView) -> Bool = { ($0.documentView?.bounds.width ?? 0) > $0.contentView.bounds.width }
    try await waitUntil {
        content.layoutSubtreeIfNeeded()
        return scrollView(in: content, matching: isCardStrip) != nil
    }
    let scroll = try #require(scrollView(in: content, matching: isCardStrip))
    let clip = scroll.contentView
    let viewport = clip.convert(clip.bounds, to: nil)
    let primaryScreen = try #require(NSScreen.screens.first)

    func wheel(_ delta: Int32, x: CGFloat, y: CGFloat, units: CGScrollEventUnit = .line, horizontal: Int32 = 0) throws {
        let event = try #require(CGEvent(
            scrollWheelEvent2Source: nil, units: units, wheelCount: 2, wheel1: delta, wheel2: horizontal, wheel3: 0
        ))
        let point = window.convertPoint(toScreen: NSPoint(x: x, y: y))
        event.location = CGPoint(x: point.x, y: primaryScreen.frame.maxY - point.y)
        // Synthesized line events inherit held keys. Shift would turn vertical deltas into horizontal ones.
        event.flags = []
        window.sendEvent(try #require(NSEvent(cgEvent: event)))
    }

    let start = clip.bounds.minX
    try wheel(-3, x: viewport.minX + 100, y: viewport.midY)
    #expect(clip.bounds.minX > start)
    let afterCard = clip.bounds.minX
    try wheel(-3, x: viewport.minX + 5, y: viewport.minY + 4)
    #expect(clip.bounds.minX > afterCard)
    let afterPadding = clip.bounds.minX
    try wheel(3, x: viewport.minX + 100, y: viewport.midY)
    #expect(clip.bounds.minX < afterPadding)
    let afterReverse = clip.bounds.minX
    try wheel(-20, x: viewport.midX, y: viewport.midY, units: .pixel, horizontal: 1)
    #expect(clip.bounds.minX > afterReverse)

    let afterPreciseWheel = clip.bounds.minX
    try wheel(-3, x: viewport.midX, y: viewport.maxY + 20)
    #expect(clip.bounds.minX == afterPreciseWheel)
    try wheel(100, x: viewport.midX, y: viewport.midY)
    #expect(clip.bounds.minX == start)

    vm.dispatch(.activateSearch(initialText: "Wheel"))
    let isSuggestions: (NSScrollView) -> Bool = { ($0.documentView?.bounds.height ?? 0) > $0.contentView.bounds.height + 1 }
    try await waitUntil {
        content.layoutSubtreeIfNeeded()
        return !vm.currentSuggestions.isEmpty && scrollView(in: content, matching: isSuggestions) != nil
    }
    let suggestions = try #require(scrollView(in: content, matching: isSuggestions))
    let suggestionBounds = suggestions.convert(suggestions.bounds, to: nil)
    let searchScroll = try #require(scrollView(in: content, matching: isCardStrip))
    let searchStart = searchScroll.contentView.bounds.minX
    try wheel(-3, x: suggestionBounds.midX, y: suggestionBounds.midY)
    #expect(searchScroll.contentView.bounds.minX == searchStart)
    // The search capsule follows the tab bar, so its suggestions can cover the first card.
    let uncoveredX = suggestionBounds.midX < viewport.midX ? viewport.maxX - 32 : viewport.minX + 32
    #expect(!suggestionBounds.contains(NSPoint(x: uncoveredX, y: viewport.midY)))
    try wheel(-3, x: uncoveredX, y: viewport.midY)
    #expect(searchScroll.contentView.bounds.minX > searchStart)
}

@MainActor @Test func summonModifiersRemainSuppressedUntilReleasedAndSearchLineBreakPastesPlainText() throws {
    _ = NSApplication.shared
    let store = try TestStore()
    defer { try? store.remove() }
    let backend = PasteEngineBackend(engine: store.engine, dataDirectory: store.dir)
    let vm = PanelViewModel(dataSource: backend, appIcons: AppIconCache(dataDirectory: store.dir)) { _, _, _ in .pasted }
    let deck = PastePanelController(
        viewModel: vm,
        frontmostPID: { 1 },
        reduceMotion: { true },
        initialModifierFlags: { [.command, .shift] }
    )
    deck.show()
    defer { deck.hide(animated: false) }

    // Held Cmd+Shift from summon shortcut must NOT activate on entry
    #expect(!vm.isCommandPressed && !vm.isPlainTextModifierPressed)
    deck.handleFlagsChangedForTesting([.command, .shift])
    #expect(!vm.isCommandPressed && !vm.isPlainTextModifierPressed)

    // Releasing Shift allows Shift to work on next press while Cmd stays suppressed until released
    deck.handleFlagsChangedForTesting([.command])
    #expect(!vm.isCommandPressed && !vm.isPlainTextModifierPressed)
    deck.handleFlagsChangedForTesting([.command, .shift])
    #expect(!vm.isCommandPressed && vm.isPlainTextModifierPressed)

    // Releasing both clears all latches so Cmd and Shift activate cleanly afterward
    deck.handleFlagsChangedForTesting([])
    #expect(!vm.isCommandPressed && !vm.isPlainTextModifierPressed)
    deck.handleFlagsChangedForTesting([.command, .shift])
    #expect(vm.isCommandPressed && vm.isPlainTextModifierPressed)

    // Search field Shift+Enter (`insertLineBreak:`) triggers plainText = true
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 60), styleMask: [.titled], backing: .buffered, defer: false)
    let bridge = SearchFieldBridge()
    bridge.field.frame = NSRect(x: 0, y: 0, width: 240, height: 24)
    window.contentView?.addSubview(bridge.field)
    var confirmedPlain: [Bool] = []
    let fieldView = SearchTokenField(
        bridge: bridge,
        currentText: { "abc" },
        isFocused: true,
        hasHighlightedSuggestion: false,
        onTextChange: { _ in },
        onMoveSuggestion: { _ in },
        onMoveSelection: { _ in },
        onCommitSuggestion: { _ in },
        onConfirmPrimary: { modifiers, _ in confirmedPlain.append(vm.isPlainTextShortcut(modifiers)) },
        onBackspaceWhenEmpty: { _ in },
        onEscape: { _ in }
    )
    let coordinator = fieldView.makeCoordinator()
    let editor = try #require(bridge.focus(in: window))
    #expect(coordinator.control(bridge.field, textView: editor, doCommandBy: #selector(NSResponder.insertLineBreak(_:))) == true)
    #expect(confirmedPlain == [true])
}

@Test func previewPopoverAnchorsAboveCardAndWordPrefixMatchesAppNames() {
    let apps = [
        SourceAppSummary(id: "com.google.Chrome", name: "Google Chrome", count: 0),
        SourceAppSummary(id: "com.t3tools.t3code", name: "T3 Code (Nightly)", count: 0)
    ]
    let hits = SuggestionMatcher.match(query: "c", excluding: [], sourceApps: apps)
    let chrome = hits.first { $0.token == .sourceApp(id: "com.google.Chrome", name: "Google Chrome") }
    let t3 = hits.first { $0.token == .sourceApp(id: "com.t3tools.t3code", name: "T3 Code (Nightly)") }
    #expect(chrome?.matchedOffset == 7 && chrome?.matchedLength == 1)
    #expect(t3?.matchedOffset == 3 && t3?.matchedLength == 1)

    let visible = CGRect(x: 0, y: 0, width: 1728, height: 1080)
    let parent = CGRect(x: 10, y: 10, width: 1708, height: 298)

    // Center card -> bubble centers above card and arrow points at card midX
    let centerCard = CGRect(x: 750, y: 20, width: 222, height: 222)
    let centered = PreviewPopoverGeometry.placement(visibleFrame: visible, anchorRect: centerCard, parentFrame: parent)
    #expect(centered.windowFrame.height >= 430)
    #expect(abs((centered.windowFrame.minX + PreviewPopoverGeometry.shadowInsetHorizontal + centered.arrowX) - centerCard.midX) <= 1)

    // Left-edge card -> bubble clamps inside visibleFrame while arrow tracks left toward card
    let leftCard = CGRect(x: 26, y: 20, width: 222, height: 222)
    let leftPlaced = PreviewPopoverGeometry.placement(visibleFrame: visible, anchorRect: leftCard, parentFrame: parent)
    #expect(leftPlaced.windowFrame.minX + PreviewPopoverGeometry.shadowInsetHorizontal >= visible.minX + 16)
    #expect(leftPlaced.arrowX < leftPlaced.bubbleSize.width / 2)

    // On a shorter screen, shrink the reading area so the tip still touches the selected border.
    let shortScreen = CGRect(x: -1280, y: 0, width: 1280, height: 540)
    let shortCard = centerCard.offsetBy(dx: -1280, dy: 0)
    for lift: CGFloat in [0, 4] {
        let placement = PreviewPopoverGeometry.placement(
            visibleFrame: shortScreen, anchorRect: shortCard, parentFrame: parent,
            selectedCardLift: lift
        )
        #expect(placement.windowFrame.minY + PreviewPopoverGeometry.shadowInsetBottom == shortCard.maxY + lift)
        #expect(placement.windowFrame.maxY - PreviewPopoverGeometry.shadowInsetTop <= shortScreen.maxY)
    }

    // Adaptive image preview sizing: large wide banner vs compact wide snippet vs portrait vs link
    let wideBanner = PreviewPopoverGeometry.placement(
        visibleFrame: visible,
        anchorRect: centerCard,
        parentFrame: parent,
        metadata: .image(width: 1970, height: 354, format: "png"),
        backingScale: 2
    )
    let smallWide = PreviewPopoverGeometry.placement(
        visibleFrame: visible,
        anchorRect: centerCard,
        parentFrame: parent,
        metadata: .image(width: 616, height: 116, format: "png"),
        backingScale: 2
    )
    let portrait = PreviewPopoverGeometry.placement(
        visibleFrame: visible,
        anchorRect: centerCard,
        parentFrame: parent,
        metadata: .image(width: 600, height: 1400, format: "png"),
        backingScale: 2
    )
    let linkPreview = PreviewPopoverGeometry.placement(
        visibleFrame: visible,
        anchorRect: centerCard,
        parentFrame: parent,
        metadata: .link(domain: "example.com", path: "/", title: "Example", faviconBlobHash: nil),
        backingScale: 2
    )
    #expect(wideBanner.bubbleSize.width > smallWide.bubbleSize.width + 200)
    #expect(wideBanner.bubbleSize.width > wideBanner.bubbleSize.height * 2)
    #expect(portrait.bubbleSize.height > portrait.bubbleSize.width)
    #expect(linkPreview.bubbleSize.width >= 640 && linkPreview.bubbleSize.height >= 440)

    // Built-in kind suggestions use cached system-language label with no right-hand subtitle
    for kind in ItemKind.allKinds {
        let kindHits = SuggestionMatcher.match(query: kind.englishLabel, excluding: [], sourceApps: [])
        let match = kindHits.first { $0.token == .kind(kind) }
        #expect(match?.title == kind.localizedLabel)
        #expect(match?.subtitle.isEmpty == true)
    }
}

@MainActor @Test func previewClickDismissesPreviewWithoutClosingDeck() async throws {
    _ = NSApplication.shared
    let store = try TestStore()
    defer { try? store.remove() }
    _ = try store.engine.ingest(snapshot: .init(sourceAppId: "com.apple.TextEdit", sourceAppName: "TextEdit", text: "Preview click older"))
    _ = try store.engine.ingest(snapshot: .init(sourceAppId: "com.apple.TextEdit", sourceAppName: "TextEdit", text: "Preview click test"))
    let backend = PasteEngineBackend(engine: store.engine, dataDirectory: store.dir)
    let vm = PanelViewModel(dataSource: backend, appIcons: AppIconCache(dataDirectory: store.dir)) { _, _, _ in .pasted }
    let deck = PastePanelController(viewModel: vm, frontmostPID: { 1 }, reduceMotion: { true })
    deck.show()
    defer { deck.hide(animated: false) }
    try await waitUntil { vm.isCurrentPageReady && vm.cards.count == 2 }

    vm.dispatch(.requestPreview(cardID: nil))
    #expect(deck.preview.isVisible)

    // Dragging > 5pt (e.g., text selection) keeps preview open
    let previewWindow = deck.preview.panelForTesting
    let dragStart = NSPoint(x: 120, y: 120)
    let dragEnd = NSPoint(x: 180, y: 120)
    let dragDown = try #require(NSEvent.mouseEvent(
        with: .leftMouseDown, location: dragStart, modifierFlags: [],
        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: previewWindow.windowNumber,
        context: nil, eventNumber: 0, clickCount: 1, pressure: 1
    ))
    let dragUp = try #require(NSEvent.mouseEvent(
        with: .leftMouseUp, location: dragEnd, modifierFlags: [],
        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: previewWindow.windowNumber,
        context: nil, eventNumber: 0, clickCount: 1, pressure: 0
    ))
    previewWindow.sendEvent(dragDown)
    previewWindow.sendEvent(dragUp)
    #expect(deck.preview.isVisible)

    // Simple click cancels preview and keeps main deck open
    let clickPoint = NSPoint(x: 140, y: 140)
    let clickDown = try #require(NSEvent.mouseEvent(
        with: .leftMouseDown, location: clickPoint, modifierFlags: [],
        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: previewWindow.windowNumber,
        context: nil, eventNumber: 0, clickCount: 1, pressure: 1
    ))
    let clickUp = try #require(NSEvent.mouseEvent(
        with: .leftMouseUp, location: clickPoint, modifierFlags: [],
        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: previewWindow.windowNumber,
        context: nil, eventNumber: 0, clickCount: 1, pressure: 0
    ))
    previewWindow.sendEvent(clickDown)
    previewWindow.sendEvent(clickUp)
    #expect(!deck.preview.isVisible)
    #expect(deck.isVisible)
    if case .browsing = vm.focusState {
        // expected
    } else {
        Issue.record("Expected browsing state after click-dismissing preview, got \(vm.focusState)")
    }

    // Reopen preview on first card, then click second card on main panel: closes preview AND selects second card
    let firstID = vm.cards[0].id
    let secondID = vm.cards[1].id
    vm.dispatch(.selectCard(id: firstID))
    vm.dispatch(.requestPreview(cardID: firstID))
    #expect(deck.preview.isVisible)

    let mainWindow = try #require(deck.searchField.window)
    let mainContent = try #require(mainWindow.contentView)
    try await waitUntil { mainContent.layoutSubtreeIfNeeded(); return findCardSource(secondID, in: mainContent) != nil }
    let secondView = try #require(findCardSource(secondID, in: mainContent))
    let secondCenter = secondView.convert(NSPoint(x: secondView.bounds.midX, y: secondView.bounds.midY), to: nil)
    let selectSecondDown = try #require(NSEvent.mouseEvent(
        with: .leftMouseDown, location: secondCenter, modifierFlags: [],
        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: mainWindow.windowNumber,
        context: nil, eventNumber: 0, clickCount: 1, pressure: 1
    ))
    let selectSecondUp = try #require(NSEvent.mouseEvent(
        with: .leftMouseUp, location: secondCenter, modifierFlags: [],
        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: mainWindow.windowNumber,
        context: nil, eventNumber: 0, clickCount: 1, pressure: 0
    ))
    NSApp.sendEvent(selectSecondDown)
    NSApp.sendEvent(selectSecondUp)
    #expect(!deck.preview.isVisible)
    #expect(vm.focusState == .browsing(selectedCardID: secondID))
}

@Test func modalPreservesSearchAndBlocksQuickPaste() {
    var state = PanelFocusState.searching(SearchState(query: "稿"))
    let previous = state
    func send(_ input: PanelInput) -> [PanelEffect] {
        PanelFocusMachine.reduce(state: &state, input: input, cards: [], sourceApps: [])
    }
    _ = send(.openModal(.createPinboard(pinCardID: nil)))
    guard let draft = state.pinboardDraft else { Issue.record("应出现行内分组"); return }
    #expect(send(.updatePinboardDraft("新分组")).isEmpty)
    #expect(state.pinboardDraft?.name == "新分组")
    #expect(state.pinboardDraft?.color == draft.color)
    #expect(send(.quickPaste(slot: 1, plainText: false)).isEmpty)
    #expect(send(.activateSearch(initialText: nil)).isEmpty)
    #expect(send(.escape(hasMarkedText: true)).isEmpty)
    guard case .modal = state else { Issue.record("应保留输入法组合态"); return }
    _ = send(.escape(hasMarkedText: false))
    #expect(state == previous)
}

@MainActor @Test func deckShortcutsUnpinAndRecoverFromDeletedDeck() async throws {
    let store = try TestStore()
    defer { try? store.remove() }
    let engine = store.engine
    let a = try engine.createPinboard(name: "甲", color: .green)
    let b = try engine.createPinboard(name: "乙", color: .pink)
    let result = try engine.ingest(snapshot: .init(sourceAppId: "app", sourceAppName: "App", text: "内容"))
    guard case let .inserted(card) = result else { Issue.record("缺少测试记录"); return }
    _ = try engine.pinItem(pinboardId: a.id, itemId: card.id)
    let model = PanelViewModel(dataSource: PasteEngineBackend(engine: engine, dataDirectory: store.dir),
                               appIcons: AppIconCache(dataDirectory: store.dir)) { _, _, _ in .pasted }
    let panel = PastePanelController(viewModel: model)
    model.openPanel()
    try await waitUntil { model.pinboards.count == 2 && model.isCurrentPageReady }
    func key(_ code: Int, _ flags: NSEvent.ModifierFlags) throws -> Bool {
        let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags,
            timestamp: 0, windowNumber: 0, context: nil, characters: "", charactersIgnoringModifiers: "",
            isARepeat: false, keyCode: UInt16(code)))
        return panel.handlePanelKeyDownForTesting(event)
    }
    #expect(try key(kVK_ANSI_RightBracket, .command))
    try await waitUntil { model.activeDeck == .pinboard(id: a.id) && model.cards.count == 1 }
    model.dispatch(.openModal(.renameCard(cardID: card.id, currentTitle: nil)))
    #expect(try key(kVK_ANSI_1, .command))
    #expect(try key(kVK_ANSI_F, .command))
    _ = try key(kVK_Tab, .control)
    #expect(model.activeDeck == .pinboard(id: a.id))
    _ = try key(kVK_Escape, [])
    #expect(try key(kVK_Delete, []))
    try await waitUntil { model.cards.isEmpty && model.pinboards.first?.itemCount == 0 }
    #expect(try engine.queryCards(filter: .init()).items.first?.id == card.id)
    #expect(try key(kVK_Tab, [.control, .shift]))
    #expect(model.activeDeck == .history)
    #expect(try key(kVK_Tab, [.control, .shift]))
    #expect(model.activeDeck == .pinboard(id: b.id))
    #expect(try key(kVK_ANSI_LeftBracket, .command))
    try engine.deletePinboard(id: a.id)
    model.engineDidChangeHistory()
    try await waitUntil { model.activeDeck == .pinboard(id: b.id) }
    model.closePanel()
    model.openPanel()
    #expect(model.activeDeck == .history)
}

@MainActor @Test func inlinePinboardDraftValidatesBeforeWritingAndCommitsOnlyOnce() async throws {
    let store = try TestStore()
    defer { try? store.remove() }
    let model = PanelViewModel(dataSource: PasteEngineBackend(engine: store.engine, dataDirectory: store.dir),
                               appIcons: AppIconCache(dataDirectory: store.dir)) { _, _, _ in .pasted }
    model.openPanel()
    defer { model.closePanel() }
    try await waitUntil { model.isCurrentPageReady }
    model.dispatch(.openModal(.createPinboard(pinCardID: nil)))
    model.dispatch(.updatePinboardDraft(String(repeating: "组", count: 25)))
    model.submitPinboardDraft()
    #expect(model.focusState.pinboardDraft?.exceedsLimit == true)
    #expect(try store.engine.listPinboards().isEmpty)
    model.dispatch(.updatePinboardDraft("   "))
    model.submitPinboardDraft()
    model.submitPinboardDraft()
    try await waitUntil { model.pinboards.first?.name == "未命名" }
    #expect(try store.engine.listPinboards().count == 1)
}

@MainActor @Test func pinboardOverlayCreatesEditsAndCancelsInThePanel() async throws {
    let store = try TestStore()
    defer { try? store.remove() }
    let backend = PasteEngineBackend(engine: store.engine, dataDirectory: store.dir)
    let model = PanelViewModel(dataSource: backend, appIcons: AppIconCache(dataDirectory: store.dir)) { _, _, _ in .pasted }
    let panel = PastePanelController(viewModel: model)
    panel.show()
    defer { panel.hide(animated: false) }
    try await waitUntil { model.isCurrentPageReady }
    let window = try #require(panel.searchField.window)
    model.dispatch(.openModal(.createPinboard(pinCardID: nil)))
    func modalEditor() -> NSTextView? {
        guard let editor = window.firstResponder as? NSTextView,
              let field = editor.delegate as? NSTextField, field !== panel.searchField else { return nil }
        return editor
    }
    try await waitUntil { modalEditor() != nil }
    let editor = try #require(modalEditor())
    let field = try #require(editor.delegate as? NSTextField)
    #expect(editor.string == "未命名")
    #expect(editor.selectedRange() == NSRange(location: 0, length: 3))
    #expect(!field.isBordered)
    let draftColor = try #require(model.focusState.pinboardDraft?.color)
    #expect(PinboardColor.palette.contains(draftColor))
    #expect(try store.engine.listPinboards().isEmpty)
    editor.setMarkedText("xiang", selectedRange: NSRange(location: 5, length: 0), replacementRange: editor.selectedRange())
    #expect(editor.hasMarkedText())
    for command in [#selector(NSResponder.insertNewline(_:)), #selector(NSResponder.cancelOperation(_:))] {
        #expect(field.delegate?.control?(field, textView: editor, doCommandBy: command) == false)
    }
    editor.insertText("项目", replacementRange: editor.markedRange())
    editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
    try await waitUntil { model.pinboards.first?.name == "项目" && model.focusState.acceptsDeckSwitch }
    let board = try #require(model.pinboards.first)
    #expect(board.color == draftColor)
    #expect(model.activeDeck == .pinboard(id: board.id))
    model.dispatch(.openModal(.editPinboard(board)))
    try await waitUntil { modalEditor()?.string == "项目" }
    let edit = try #require(modalEditor())
    edit.setSelectedRange(NSRange(location: edit.string.utf16.count, length: 0))
    let selectAll = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
        timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "a",
        charactersIgnoringModifiers: "a", isARepeat: false, keyCode: UInt16(kVK_ANSI_A)))
    #expect(window.performKeyEquivalent(with: selectAll))
    #expect(edit.selectedRange() == NSRange(location: 0, length: edit.string.utf16.count))
    edit.insertText("新名称", replacementRange: edit.selectedRange())
    #expect(edit.string == "新名称")
    edit.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
    #expect(model.focusState.acceptsDeckSwitch)
    #expect(try store.engine.listPinboards()[0].name == "项目")
    // Send an invalid name past the editor to exercise the real Rust error
    // and rollback, without displaying the injected failure on the desktop.
    var notices = [HUDNotice]()
    model.onShowHUD = { notices.append($0) }
    model.updatePinboard(board, name: "  ", color: nil)
    try await waitUntil { model.lastHUDNotice != nil && model.pinboards.first?.name == "项目" }
    #expect(notices == [HUDNotice(message: "分组名称不能为空")])
    #expect(try store.engine.listPinboards()[0].name == "项目")
}

@MainActor @Test func panelPersistsBoardAndCardOrderAndGlobalRename() async throws {
    let store = try TestStore()
    defer { try? store.remove() }
    let engine = store.engine
    let a = try engine.createPinboard(name: "甲", color: .blue)
    let b = try engine.createPinboard(name: "乙", color: .yellow)
    for text in ["first", "second"] {
        let snap = RawClipboardSnapshot(sourceAppId: "app", sourceAppName: "App", text: text)
        guard case let .inserted(card) = try engine.ingest(snapshot: snap) else { Issue.record("缺少记录"); return }
        _ = try engine.pinItem(pinboardId: a.id, itemId: card.id)
    }
    let model = PanelViewModel(dataSource: PasteEngineBackend(engine: engine, dataDirectory: store.dir),
                               appIcons: AppIconCache(dataDirectory: store.dir)) { _, _, _ in .pasted }
    model.openPanel()
    try await waitUntil { model.pinboards.count == 2 }
    model.reorderPinboards(ids: [b.id, a.id])
    try await waitUntil { (try? engine.listPinboards().first?.id) == b.id }
    model.dispatch(.selectDeck(.pinboard(id: a.id)))
    try await waitUntil { model.isCurrentPageReady && model.cards.count == 2 }
    let id = try #require(model.cards.first?.id)
    model.moveCardInActivePinboard(cardID: id, to: 1)
    let filter = QueryFilter(scope: .pinboard(id: a.id))
    try await waitUntil { (try? engine.queryCards(filter: filter).items.last?.id) == id }
    model.renameCard(id: id, title: "第二稿")
    try await waitUntil { (try? engine.queryCards(filter: .init(query: "第二稿")).items.first?.id) == id }
    let board = try #require(model.pinboards.first { $0.id == a.id })
    model.requestDeletePinboard(id: board.id)
    try await waitUntil {
        if case .modal(.confirmDeletePinboard, _) = model.focusState { return true }
        return false
    }
    model.dispatch(.closeModal)
    model.dispatch(.deletePermanently(id: id))
    try await waitUntil { (try? engine.queryCards(filter: .init(scope: .all)).items.count) == 1 }
}

@MainActor @Test func staleEmptyBoardRequiresCurrentMembershipConfirmation() async throws {
    let store = try TestStore()
    defer { try? store.remove() }
    let engine = store.engine
    let board = try engine.createPinboard(name: "收藏", color: .blue)
    let model = PanelViewModel(dataSource: PasteEngineBackend(engine: engine, dataDirectory: store.dir),
                               appIcons: AppIconCache(dataDirectory: store.dir)) { _, _, _ in .pasted }
    model.openPanel()
    try await waitUntil { model.pinboards == [board] }
    let result = try engine.ingest(snapshot: .init(sourceAppId: "app", sourceAppName: "App", text: "保留"))
    guard case let .inserted(card) = result else { Issue.record("缺少测试记录"); return }
    _ = try engine.pinItem(pinboardId: board.id, itemId: card.id)
    try engine.deleteItem(id: card.id)
    #expect(model.pinboards.first?.itemCount == 0)
    model.requestDeletePinboard(id: board.id)
    try await waitUntil {
        if case .modal(.confirmDeletePinboard, _) = model.focusState { return true }
        return model.pinboards.isEmpty
    }
    guard case let .modal(.confirmDeletePinboard(current), _) = model.focusState else {
        Issue.record("非空分组应保留并请求确认"); return
    }
    #expect(current.id == board.id && current.itemCount == 1)
    #expect(model.pinboards == [current])
    #expect(try engine.loadItemDetail(id: card.id) == .text(text: "保留", rich: nil))
    model.dispatch(.closeModal)
    #expect(try engine.listPinboards() == [current])
}
