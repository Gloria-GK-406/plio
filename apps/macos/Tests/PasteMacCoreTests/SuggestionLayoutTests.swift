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
        for offset in [0, 4] {
            editor.setSelectedRange(.init(location: offset, length: 0))
            try await waitUntil {
                let caret = editor.firstRect(forCharacterRange: editor.selectedRange(), actualRange: nil)
                let local = window.convertFromScreen(caret).minX
                let actual = scroll.convert(scroll.bounds, to: nil).minX
                return abs(actual - min(max(14, local), content.bounds.width - 282)) < 2
            }
        }
        XCTAssertTrue(scroll.bounds.height <= 206 && scroll.convert(scroll.bounds, to: nil).minY >= 0)
        for _ in 1..<8 { vm.dispatch(.moveSuggestion(delta: 1)) }
        XCTAssertTrue(vm.focusState.searchState?.highlightedSuggestionID == vm.currentSuggestions.last?.id)
        try await waitUntil { scroll.contentView.bounds.minY >= (scroll.documentView?.bounds.height ?? .infinity) - scroll.contentView.bounds.height - 8 }
    }
}
