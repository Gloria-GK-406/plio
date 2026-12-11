import AppKit
import PasteCoreBridge
import XCTest
import Testing
@testable import PasteMacCore

final class SuggestionLayoutTests: XCTestCase {
    @MainActor func testSuggestionsFollowCaretAndScrollToLastMatch() async throws {
        _ = NSApplication.shared
        let store = try TestStore()
        defer { try? store.remove() }
        _ = try store.engine.updateSettings(patch: .init(linkPreviews: false))
        for index in 1...8 {
            _ = try store.engine.ingest(snapshot: .init(sourceAppId: "app.\(index)", sourceAppName: "Messages \(index)",
                                                       text: "https://example.org/\(index)"))
        }
        let vm = PanelViewModel(dataSource: PasteEngineBackend(engine: store.engine, dataDirectory: store.dir),
                                appIcons: AppIconCache(dataDirectory: store.dir)) { _, _, _ in .pasted }
        let deck = PastePanelController(viewModel: vm)
        deck.show()
        defer { deck.hide(animated: false) }
        try await waitUntil { vm.sourceApps.count == 8 }
        vm.dispatch(.addToken(.kind(.link)))
        vm.dispatch(.updateSearchQuery("Mess"))
        let window = try XCTUnwrap(deck.searchField.window)
        let content = try XCTUnwrap(window.contentView)
        func popover(in view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView, abs(scroll.bounds.width - 268) < 2 { return scroll }
            return view.subviews.lazy.compactMap { popover(in: $0) }.first
        }
        try await waitUntil { content.layoutSubtreeIfNeeded(); return popover(in: content) != nil }
        let scroll = try XCTUnwrap(popover(in: content))
        let editor = try XCTUnwrap(deck.searchField.currentEditor() as? NSTextView)
        var initialLeft: CGFloat?
        for offset in [0, 4] {
            editor.setSelectedRange(.init(location: offset, length: 0))
            try await waitUntil {
                content.layoutSubtreeIfNeeded()
                let fieldLeft = deck.searchField.convert(deck.searchField.bounds, to: nil).minX
                let actual = scroll.convert(scroll.bounds, to: nil).minX
                // Popover stays left-aligned with the search capsule (to the left of the text field,
                // because leading magnifier + token sit before the text field) and does not drift with caret.
                return actual >= 14 && actual <= fieldLeft && actual + 268 <= content.bounds.width - 14
            }
            let actual = scroll.convert(scroll.bounds, to: nil).minX
            if let initialLeft {
                XCTAssertEqual(actual, initialLeft, accuracy: 1.5)
            } else {
                initialLeft = actual
            }
        }
        XCTAssertTrue(scroll.bounds.height <= 206 && scroll.convert(scroll.bounds, to: nil).minY >= 0)
        for _ in 0..<8 { vm.dispatch(.moveSuggestion(delta: 1)) }
        XCTAssertTrue(vm.focusState.searchState?.highlightedSuggestionID == vm.currentSuggestions.last?.id)
        try await waitUntil { scroll.contentView.bounds.minY >= (scroll.documentView?.bounds.height ?? .infinity) - scroll.contentView.bounds.height - 8 }
    }
}

@Test func choosingBoardSuggestionChangesOnlySearchScope() {
    let board = Pinboard(id: "draft", name: "产品草稿", color: .teal, position: 0, itemCount: 0)
    var state = PanelFocusState.searching(SearchState(tokens: [.kind(.text)], query: "草"))
    func send(_ input: PanelInput) {
        _ = PanelFocusMachine.reduce(state: &state, input: input, cards: [], sourceApps: [], pinboards: [board])
    }
    send(.moveSuggestion(delta: 1))
    #expect(state.searchState?.highlightedSuggestionID == SearchToken.pinboard(id: board.id, name: board.name).id)
    send(.commitHighlightedSuggestion(hasMarkedText: false))
    #expect(state.searchState?.queryFilter() == QueryFilter(scope: .pinboard(id: board.id), kinds: [.text], limit: 40))
    send(.setSearchScope(.all))
    #expect(state.searchState?.queryFilter().scope == .all)
}
