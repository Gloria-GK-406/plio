import AppKit
import Carbon.HIToolbox
import SQLite3
import PasteCoreBridge
import SwiftUI
import Testing
@testable import PasteMacCore

@MainActor
@Suite(.serialized)
struct EditingIntegrationTests {
    private let board = NSPasteboard.withUniqueName()
    private let store: TestStore
    private let app: AppCoordinator

    init() throws {
        _ = NSApplication.shared
        store = try TestStore()
        _ = try store.engine.updateSettings(patch: .init(linkPreviews: false, soundEnabled: false, pasteMode: .copyToClipboard))
        app = try AppCoordinator(dataDirectory: store.dir, board: board)
    }

    private func stop() {
        app.stop()
        board.releaseGlobally()
        try? store.remove()
    }

    private var model: PanelViewModel { app.panelViewModel }

    private func open(_ values: String...) async throws -> CardSummary {
        for text in values {
            _ = try app.engine.ingest(snapshot: .init(sourceAppId: "A", sourceAppName: "A", text: text))
        }
        app.togglePanel()
        try await waitUntil { model.isCurrentPageReady && model.cards.count == values.count }
        return try #require(model.cards.first)
    }

    private func edit(_ id: String, replacingWith text: String? = nil) async throws -> ContentEditor {
        model.requestEdit(cardID: id)
        let editor = try #require(app.panel?.editor)
        try await waitUntil { editor.textView.isEditable }
        if let text {
            editor.textView.selectAll(nil)
            editor.textView.insertText(text, replacementRange: editor.textView.selectedRange())
        }
        return editor
    }

    private func save(_ editor: ContentEditor) throws {
        try #require(editor.saveButton.isEnabled)
        try #require(editor.saveButton.sendAction(editor.saveButton.action, to: editor.saveButton.target))
    }

    @Test func settingsStillDismissesAnUneditedDeck() async throws {
        defer { stop() }
        _ = try await open("ordinary")
        app.onShowSettings()
        #expect(app.panel?.isVisible == false)
        #expect(!model.focusState.isVisible)
    }

    @Test func menuAndSettingsPreserveSavingAndFailedDraft() async throws {
        defer { stop() }
        let card = try await open("duplicate", "original")
        let editor = try await edit(card.id, replacingWith: "duplicate")
        let status = StatusBarController(coordinator: app)
        defer { status.remove() }
        try save(editor)
        status.menuWillOpen(NSMenu())
        #expect(app.panel?.editor === editor)
        try await waitUntil { editor.message.stringValue.contains("已有") }
        status.menuWillOpen(NSMenu())
        app.onShowSettings()
        #expect(app.panel?.editor === editor)
        #expect(editor.window.isVisible)
        #expect(editor.textView.string == "duplicate")
        #expect(editor.saveButton.isEnabled)
        #expect(try store.engine.loadItemDetail(id: card.id) == .text(text: "original", rich: nil))
    }

    @Test(arguments: ["new row", "https://new.example/path"])
    func stackRefreshesEveryPositionAndUndoWithoutRewritingCopy(_ replacement: String) async throws {
        defer { stop() }
        let original = replacement.hasPrefix("https") ? "https://old.example/" : "old row"
        let card = try await open("other", original)
        let other = try #require(model.cards.last)
        let session = app.stack.session
        app.stack.present = { false }
        session.add([card, other, card, card])
        let order = session.entries.map(\.id)
        session.remove(order[2])
        app.stack.copyHead()
        try await waitUntil { session.copied != nil }
        let version = board.changeCount
        let editor = try await edit(card.id, replacingWith: replacement)
        try save(editor)
        try await waitUntil { app.panel?.editor == nil }
        #expect(board.changeCount == version)
        #expect(board.string(forType: .string) == original)
        #expect(session.copied == nil)
        #expect(session.notice == nil)
        session.advanceManually()
        session.restore()
        #expect(session.entries.map(\.id) == order)
        #expect(session.entries.compactMap { $0.card?.previewText } == [replacement, "other", replacement, replacement])
        app.stack.copyHead()
        try await waitUntil { session.delivery == nil }
        #expect(board.string(forType: .string) == replacement)
    }

    @Test func stackRefreshesCachedTextWhenOnlyTheTailChanges() async throws {
        defer { stop() }
        let prefix = String(repeating: "abc ", count: 135)
        let card = try await open(prefix + "end")
        let list = StackList(controller: app.stack, images: ImageMemoryCache())
        app.stack.present = { _ = list.updateRows(); return false }
        defer { app.stack.present = { false } }
        let document = try #require(list.documentView as? StackDocument)
        app.stack.session.add([card])
        let row = try #require(document.rows.first)
        let previewHeight = row.measuredHeight
        let longer = prefix + String(repeating: "\nmore", count: 50)
        let editor = try await edit(card.id, replacingWith: longer)
        try save(editor)
        try await waitUntil { app.panel?.editor == nil }
        #expect(document.rows.first === row)
        #expect(row.card?.updatedAt == card.updatedAt)
        #expect(row.card?.contentRevision == 1)
        try await waitUntil { row.measuredHeight > previewHeight + 300 }
    }

    @Test(arguments: [true, false])
    func nativeDraftWriteIsIgnoredByMonitor(link: Bool) async throws {
        defer { stop() }
        let card = try await open(link ? "https://origin.example" : "original")
        let monitor = ClipboardMonitor(board: board, engine: app.engine, icons: .init(dataDirectory: store.dir),
                                       settings: try app.engine.getSettings(),
                                       source: { .init(id: "test", name: "Test", icon: { nil }) }, feedback: {})
        let text = link ? "https://new.example/edited" : "moved chunk"
        let editor = try await edit(card.id, replacingWith: text)
        let view = editor.textView
        view.setSelectedRange(NSRange(location: 0, length: link ? text.utf16.count : 5))
        try #require(view.writeSelection(to: board, types: view.writablePasteboardTypes))
        #expect(board.data(forType: .pasteSelfOrigin) != nil)
        let receiver = NSTextView()
        try #require(receiver.readSelection(from: board))
        #expect(receiver.string == (link ? text : "moved"))
        if !link {
            view.delete(nil)
            view.selectAll(nil)
            view.insertText("chunk moved", replacementRange: view.selectedRange())
        }
        #expect(try await monitor.poll() == nil)
        await model.queryTask?.value
        try save(editor)
        try await waitUntil { app.panel?.editor == nil || !editor.message.stringValue.isEmpty }
        #expect(app.panel?.editor == nil)
        try await waitUntil { model.queryTask == nil }
        #expect(model.cards.map(\.id) == [card.id])
        #expect(model.focusState.selectedCardID == card.id)
        #expect(model.cards.first?.previewText == (link ? text : "chunk moved"))
        board.clearContents()
        board.setString("external", forType: .string)
        #expect(try await monitor.poll() != nil)
        try await waitUntil { model.cards.first?.previewText == "external" }
    }
}

extension EditingIntegrationTests {
    private func toggle(_ editor: ContentEditor, _ index: Int, range: NSRange) throws {
        editor.textView.setSelectedRange(range)
        let button = editor.toolButtons[index]
        try #require(button.sendAction(button.action, to: button.target))
    }

    @Test func multilineFormattingPreservesOriginalUnitsAcrossSuccessiveSaves() async throws {
        defer { stop() }
        let text = "start\r\n中🙂\rmiddle\u{2029}end\nline\u{2028}after"
        let card = try await open(text)
        let whole = NSRange(location: 0, length: text.utf16.count)
        let middle = (text as NSString).range(of: "中🙂\rmiddle\u{2029}end")
        let tail = (text as NSString).range(of: "after")
        let first = try await edit(card.id)
        try toggle(first, 0, range: middle)
        try toggle(first, 2, range: whole)
        try save(first)
        try await waitUntil { app.panel?.editor == nil }
        let second = try await edit(card.id)
        let value = second.textView.attributedString()
        #expect(value.string.utf16.elementsEqual(text.utf16))
        for position in [middle.location, middle.location + 4, NSMaxRange(middle) - 1] {
            let font = try #require(value.attribute(.font, at: position, effectiveRange: nil) as? NSFont)
            #expect(font.fontDescriptor.symbolicTraits.contains(.bold))
        }
        let font = try #require(value.attribute(.font, at: tail.location, effectiveRange: nil) as? NSFont)
        #expect(!font.fontDescriptor.symbolicTraits.contains(.bold))
        #expect(value.attribute(.underlineStyle, at: tail.location, effectiveRange: nil) as? Int == 1)
        #expect(!second.saveButton.isEnabled)
        try toggle(second, 3, range: tail)
        try save(second)
        try await waitUntil { app.panel?.editor == nil }
        guard case let .text(saved, payload) = try app.engine.loadItemDetail(id: card.id) else {
            Issue.record("缺少已保存的文本")
            return
        }
        #expect(saved.utf16.elementsEqual(text.utf16))
        let rich = try #require(payload)
        let decoded = TextFormat.decode(saved, rich: rich)
        #expect(decoded.attribute(.underlineStyle, at: 0, effectiveRange: nil) as? Int == 1)
        #expect(decoded.attribute(.strikethroughStyle, at: tail.location, effectiveRange: nil) as? Int == 1)
        let other = text.replacingOccurrences(of: "after", with: "other")
        let mismatched = TextFormat.decode(other, rich: rich)
        #expect(mismatched.string.utf16.elementsEqual(other.utf16))
        #expect(mismatched.attribute(.underlineStyle, at: 0, effectiveRange: nil) == nil)
    }

    @Test func invalidRichTextKeepsTheUntruncatedDraft() async throws {
        defer { stop() }
        let card = try await open("original")
        let text = "before\u{0}after"
        let editor = try await edit(card.id, replacingWith: text)
        try toggle(editor, 2, range: NSRange(location: 0, length: 6))
        try save(editor)
        try await waitUntil { app.panel?.editor == nil || editor.textView.isEditable }
        #expect(app.panel?.editor === editor)
        #expect(editor.message.stringValue.contains("无损"))
        #expect(editor.textView.string.utf16.elementsEqual(text.utf16))
        #expect(try app.engine.loadItemDetail(id: card.id) == .text(text: "original", rich: nil))
    }

    @Test func savingFromPreviewRestoresSearchWhenTheHitDisappears() async throws {
        defer { stop() }
        let card = try await open("oldsearch other", "oldsearch")
        model.dispatch(.activateSearch(initialText: "oldsearch"))
        await model.queryTask?.value
        model.dispatch(.requestPreview(cardID: card.id))
        try await waitUntil { app.panel?.preview.detail != nil }
        let editor = try await edit(card.id, replacingWith: "newsearch")
        try save(editor)
        try await waitUntil { app.panel?.editor == nil && model.cards.count == 1 && model.queryTask == nil }
        #expect(app.panel?.preview.isVisible == false)
        #expect(app.panel?.searchField.currentEditor() != nil)
        #expect(model.focusState.searchState?.query == "oldsearch")
        #expect(model.focusState.selectedCardID == nil)
        #expect(model.deckCards.map(\.previewText) == ["oldsearch other"])
    }
}

extension EditingIntegrationTests {
    private func cancel(_ editor: ContentEditor) throws {
        editor.window.sendEvent(try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: editor.window.windowNumber,
            context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false,
            keyCode: UInt16(kVK_Escape))))
    }

    @Test(arguments: [true, false], [true, false])
    func clearWhileEditingPreviewRespectsHistoryAndPinnedSearch(search: Bool, pinned: Bool) async throws {
        defer { stop() }
        let target = try await open("entry B", "entry A")
        if pinned {
            _ = try app.engine.createPinboardWithItem(name: "Keep", color: .blue, itemId: target.id)
        }
        if search { model.dispatch(.activateSearch(initialText: "entry")) }
        try await waitUntil { model.queryTask == nil && model.isCurrentPageReady && model.cards.count == 2 }
        let present = model.onRequestPreview
        var opens: [String] = []
        model.onRequestPreview = { opens.append($0.id); present($0) }
        model.dispatch(.requestPreview(cardID: target.id))
        try await waitUntil { app.panel?.preview.detail != nil }
        let editor = try await edit(target.id, replacingWith: "draft")
        let status = StatusBarController(coordinator: app)
        defer { status.remove() }
        status.menuWillOpen(NSMenu())
        app.clearHistory.run()
        let retained = search && pinned
        let expected = retained ? [target.id] : []
        try await waitUntil {
            !app.clearHistory.isRunning && model.queryTask == nil && model.cards.map(\.id) == expected
        }
        #expect(try app.engine.liveItemIds(ids: [target.id]).isEmpty == !pinned)
        #expect(model.deckCards.map(\.id) == expected)
        #expect(model.emptyState == (retained ? .none : search ? .noSearchResults : .noHistory))
        #expect(model.focusState.selectedCardID == expected.first)
        #expect(app.panel?.editor === editor)
        #expect(editor.window.isVisible)
        #expect(editor.textView.string == "draft")
        try save(editor)
        try await waitUntil { editor.textView.isEditable || app.panel?.editor == nil }
        #expect(editor.message.stringValue.contains("更改或删除"))
        #expect(editor.textView.string == "draft")
        try cancel(editor)
        await model.queryTask?.value
        #expect(app.panel?.editor == nil)
        #expect(opens == [target.id])
        #expect(app.panel?.preview.isVisible == false)
        #expect(model.deckCards.map(\.id) == expected)
    }

    @Test func expiredNeighbourIsRemovedBeforeTheDraftCloses() async throws {
        defer { stop() }
        let target = try await open("expiring", "retained")
        // Age only the synthetic neighbour in this test's private store.
        var db: OpaquePointer?
        let path = store.dir.appendingPathComponent("paste.sqlite3").path
        try #require(sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK)
        defer { sqlite3_close(db) }
        let sql = "UPDATE items SET updated_at=1 WHERE preview_text='expiring'"
        try #require(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
        try #require(sqlite3_changes(db) == 1)
        model.dispatch(.requestPreview(cardID: target.id))
        let editor = try await edit(target.id, replacingWith: "draft")
        try app.engine.runMaintenanceGc()
        try await waitUntil { model.queryTask == nil && model.cards.count == 1 }
        #expect(model.deckCards.map(\.id) == [target.id])
        #expect(app.panel?.editor === editor)
        #expect(editor.textView.string == "draft")
        try cancel(editor)
        #expect(app.panel?.preview.isVisible == false)
        #expect(model.focusState == .browsing(selectedCardID: target.id))
        #expect(model.deckCards.map(\.id) == [target.id])
    }
}

extension EditingIntegrationTests {
    @Test(arguments: [true, false], [true, false])
    func externalDeletionDoesNotReopenPreview(beforeLoad: Bool, cancelEarly: Bool) async throws {
        defer { stop() }
        for text in ["neighbour", "target"] {
            _ = try app.engine.ingest(snapshot: .init(sourceAppId: "A", sourceAppName: "A", text: text))
        }
        let gate = GateableBackendDataSource(underlying: .init(engine: app.engine, dataDirectory: store.dir))
        let panel = PanelViewModel(dataSource: gate, appIcons: .init(dataDirectory: store.dir)) { id, _, _ in
            Issue.record("核验期间意外粘贴 \(id)")
            return .pasted
        }
        var opens: [String] = []
        let deck = PastePanelController(viewModel: panel, frontmostPID: { nil }, reduceMotion: { true },
                                        previewOpened: { opens.append($0.id) })
        defer { gate.releaseHeldFirstPage(); deck.hide(animated: false) }
        deck.show()
        try await waitUntil { panel.isCurrentPageReady && panel.cards.count == 2 }
        let target = panel.cards[0]
        let neighbour = panel.cards[1]
        panel.dispatch(.requestPreview(cardID: target.id))
        try await waitUntil { deck.preview.detail != nil }
        gate.holdNextFirstPage()
        if beforeLoad { try store.engine.deleteItemPermanently(id: target.id) }
        panel.requestEdit()
        let editor = try #require(deck.editor)
        if !beforeLoad {
            try await waitUntil { editor.textView.isEditable }
            editor.textView.selectAll(nil)
            editor.textView.insertText("unsaved", replacementRange: editor.textView.selectedRange())
            try store.engine.deleteItemPermanently(id: target.id)
            try save(editor)
        }
        let error = beforeLoad ? "无法读取" : "更改或删除"
        try await waitUntil { editor.message.stringValue.contains(error) }
        #expect(panel.queryTask != nil)
        if cancelEarly { try cancel(editor) }
        if panel.queryTask != nil { try await waitUntil { gate.isHoldingFirstPage } }
        #expect(opens == [target.id])
        #expect(!deck.preview.isVisible)
        panel.dispatch(.confirmPrimary(plainText: false, hasMarkedText: false))
        panel.dispatch(.quickPaste(slot: 2, plainText: false))
        #expect(await panel.executePaste(id: neighbour.id) == nil)
        gate.releaseHeldFirstPage()
        await panel.queryTask?.value
        #expect(panel.cards == [neighbour])
        #expect(panel.deckCards == [neighbour])
        #expect(panel.focusState.selectedCardID == nil)
        if !cancelEarly {
            #expect(deck.editor === editor)
            #expect(editor.message.stringValue.contains(error))
            if !beforeLoad {
                #expect(editor.textView.string == "unsaved")
                #expect(editor.textView.isEditable)
                #expect(editor.window.firstResponder === editor.textView)
            }
            try cancel(editor)
        }
        #expect(deck.editor == nil)
        #expect(opens == [target.id])
        #expect(!deck.preview.isVisible)
        #expect(panel.focusState == .browsing(selectedCardID: nil))
        #expect(try app.engine.liveItemIds(ids: [target.id, neighbour.id]) == [neighbour.id])
    }

    enum ConflictAction: CaseIterable { case delete, deleteAll, permanent, stack }

    @Test(arguments: ConflictAction.allCases)
    func cancellingConflictBlocksStaleActionsUntilReload(_ action: ConflictAction) async throws {
        defer { stop() }
        for text in ["neighbour", "original"] {
            _ = try app.engine.ingest(snapshot: .init(sourceAppId: "A", sourceAppName: "A", text: text))
        }
        let gate = GateableBackendDataSource(underlying: .init(engine: app.engine, dataDirectory: store.dir))
        let panel = PanelViewModel(dataSource: gate, appIcons: .init(dataDirectory: store.dir)) { _, _, _ in .pasted }
        defer { gate.releaseHeldFirstPage(); panel.closePanel() }
        let queue = PasteStackSession()
        panel.onAddToStack = { queue.add($0); return true }
        panel.openPanel()
        await panel.queryTask?.value
        let original = try #require(panel.cards.first)
        let neighbour = try #require(panel.cards.last)
        panel.dispatch(.requestPreview(cardID: original.id))
        panel.requestEdit()
        let draft = try app.engine.loadEditable(id: original.id)
        let changed = try store.engine.editItem(version: draft.version, text: "new version", rich: nil)
        gate.holdNextFirstPage()
        do {
            _ = try app.engine.editItem(version: draft.version, text: "my draft", rich: nil)
            Issue.record("过期草稿意外覆盖了新版本")
        } catch PasteError.EditConflict {
            panel.editorDidInvalidateTarget()
        }
        try await waitUntil { gate.isHoldingFirstPage }
        panel.finishEditing(saved: nil)

        func act() {
            switch action {
            case .delete: panel.dispatch(.deleteCard(cardID: nil))
            case .permanent: panel.dispatch(.deletePermanently(id: original.id))
            case .deleteAll:
                panel.selectAllCards()
                panel.dispatch(.deleteCard(cardID: nil))
            case .stack: panel.addToStack()
            }
        }
        act()
        #expect(panel.focusState == .browsing(selectedCardID: original.id))
        #expect(panel.cards == [original, neighbour])
        #expect(queue.entries.isEmpty)
        gate.releaseHeldFirstPage()
        await panel.queryTask?.value
        try #require(panel.cards == [changed, neighbour])
        #expect(try app.engine.loadEditable(id: original.id).detail == .text(text: "new version", rich: nil))
        act()
        if action == .stack {
            #expect(queue.entries.compactMap(\.card) == [changed])
        } else {
            let expected = action == .deleteAll ? [] : [neighbour.id]
            try await waitUntil { (try? self.app.engine.liveItemIds(ids: [original.id, neighbour.id])) == expected }
        }
    }

    @Test(arguments: [true, false])
    func liveConflictReturnsToCurrentSearchResults(filtered: Bool) async throws {
        defer { stop() }
        let target = try await open("match B", "match A")
        let neighbour = try #require(model.cards.last)
        if filtered {
            model.dispatch(.activateSearch(initialText: "match"))
            try await waitUntil { model.isCurrentPageReady && model.queryTask == nil }
        }
        model.dispatch(.requestPreview(cardID: target.id))
        try await waitUntil { app.panel?.preview.detail != nil }
        let editor = try await edit(target.id, replacingWith: "my draft")
        let external = try store.engine.loadEditable(id: target.id)
        let updated = try store.engine.editItem(version: external.version, text: "updated elsewhere", rich: nil)
        try save(editor)
        try await waitUntil { editor.message.stringValue.contains("更改或删除") }
        await model.queryTask?.value
        #expect(app.panel?.editor === editor)
        #expect(editor.textView.string == "my draft")
        #expect(model.cards == (filtered ? [neighbour] : [updated, neighbour]))
        #expect(model.deckCards.map(\.id) == [target.id, neighbour.id])
        try cancel(editor)
        #expect(app.panel?.preview.isVisible == false)
        #expect(model.focusState.selectedCardID == (filtered ? nil : target.id))
        #expect(model.deckCards == (filtered ? [neighbour] : [updated, neighbour]))
    }
}

extension EditingIntegrationTests {
    private func openImage() async throws -> CardSummary {
        let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 720, pixelsHigh: 360,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
            bytesPerRow: 0, bitsPerPixel: 0))
        var red = [255, 0, 0, 255]
        for x in 0..<120 {
            for y in 0..<120 { bitmap.setPixel(&red, atX: x, y: y) }
        }
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        _ = try app.engine.ingest(snapshot: .init(sourceAppId: "A", sourceAppName: "A", image: png))
        _ = try app.engine.ingest(snapshot: .init(sourceAppId: "B", sourceAppName: "B", text: "newer"))
        app.togglePanel()
        try await waitUntil { model.isCurrentPageReady && model.cards.count == 2 }
        let card = try #require(model.cards.last)
        model.selectCard(card.id)
        return card
    }

    private func rotate(_ editor: ContentEditor, right: Bool) async throws {
        let title = right ? "向右旋转 90°" : "向左旋转 90°"
        let button = try #require(editor.toolButtons.first { $0.toolTip == title })
        try await waitUntil { button.isEnabled }
        #expect(button.frame.midY == editor.saveButton.frame.midY)
        #expect(button.frame.maxX < editor.saveButton.frame.minX)
        try #require(button.sendAction(button.action, to: button.target))
    }

    @Test func imageMenuShortcutPreviewAndCancelLeaveTheOriginalIntact() async throws {
        defer { stop() }
        let card = try await openImage()
        let original = try app.engine.loadEditable(id: card.id)
        let deck = try #require(app.panel)
        let window = try #require(deck.searchField.window)
        let root = try #require(window.contentView)
        try await waitUntil { root.layoutSubtreeIfNeeded(); return findCardSource(card.id, in: root) != nil }
        let click = try #require(NSEvent.mouseEvent(with: .rightMouseDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        let menu = try #require(findCardSource(card.id, in: root)?.menu(for: click))
        let item = try #require(menu.item(withTitle: "编辑"))
        menu.performActionForItem(at: menu.index(of: item))
        try await waitUntil { deck.editor != nil }
        let direct = try #require(deck.editor)
        #expect(direct.window.title == "编辑图片")
        #expect(!direct.saveButton.isEnabled)
        try await rotate(direct, right: false)
        #expect(direct.saveButton.isEnabled)
        try await rotate(direct, right: true)
        #expect(!direct.saveButton.isEnabled)
        for _ in 0..<4 { try await rotate(direct, right: true) }
        #expect(!direct.saveButton.isEnabled)
        try await rotate(direct, right: true)
        try cancel(direct)
        #expect(try app.engine.loadEditable(id: card.id) == original)

        model.dispatch(.requestPreview(cardID: card.id))
        try await waitUntil { deck.preview.detail != nil }
        let frame = deck.preview.windowFrame
        let shortcut = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
            timestamp: 0, windowNumber: window.windowNumber, context: nil, characters: "e",
            charactersIgnoringModifiers: "e", isARepeat: false, keyCode: UInt16(kVK_ANSI_E)))
        #expect(deck.handlePanelKeyDownForTesting(shortcut))
        let editor = try #require(deck.editor)
        #expect(!deck.preview.isVisible)
        #expect(editor.window.frame.minX == frame.minX + PreviewPopoverGeometry.shadowInsetHorizontal)
        #expect(editor.window.frame.maxY == frame.maxY - PreviewPopoverGeometry.shadowInsetTop)
        try await rotate(editor, right: false)
        try cancel(editor)
        #expect(model.focusState == .browsing(selectedCardID: card.id))
        #expect(!deck.preview.isVisible)
        #expect(try app.engine.loadEditable(id: card.id) == original)
    }

    @Test(arguments: [true, false])
    func rotatedImageReachesStackClipboardAndIndependentDragExport(right: Bool) async throws {
        defer { stop() }
        let card = try await openImage()
        let order = model.cards.map(\.id)
        let session = app.stack.session
        app.stack.present = { false }
        session.add([card, card])
        session.remove(session.entries[1].id)
        let changeCount = board.changeCount
        model.requestEdit()
        let editor = try #require(app.panel?.editor)
        try await rotate(editor, right: right)
        try await rotate(editor, right: !right)
        try await rotate(editor, right: right)
        // The red top-left patch should already be in the corresponding corner of the draft.
        let canvas = try #require(editor.saveButton.superview?.subviews.first { $0 is NSHostingView<ImageDraftView> })
        try await waitUntil {
            canvas.layoutSubtreeIfNeeded()
            guard let pixels = canvas.bitmapImageRepForCachingDisplay(in: canvas.bounds) else { return false }
            canvas.cacheDisplay(in: canvas.bounds, to: pixels)
            let x = Int(Double(pixels.pixelsWide) * (right ? 0.59 : 0.41))
            let y = Int(Double(pixels.pixelsHigh) * (right ? 0.10 : 0.90))
            guard let color = pixels.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return false }
            return color.redComponent - max(color.greenComponent, color.blueComponent) > 0.4
        }
        try save(editor)
        try await waitUntil { app.panel?.editor == nil && model.queryTask == nil }
        #expect(model.cards.map(\.id) == order)
        let saved = try #require(model.cards.last)
        #expect(saved.metadata == .image(width: 360, height: 720, format: "png"))
        #expect(saved.thumbnailPath != card.thumbnailPath)
        #expect(saved.updatedAt == card.updatedAt)
        #expect(board.changeCount == changeCount)
        session.restore()
        #expect(session.entries.compactMap(\.card) == [saved, saved])
        let detail = try app.engine.loadItemDetail(id: card.id)
        guard case let .image(path, _, _, _) = detail else { Issue.record("缺少图片"); return }
        let bytes = try Data(contentsOf: URL(fileURLWithPath: path))
        let rotated = try #require(NSBitmapImageRep(data: bytes))
        #expect(rotated.pixelsWide == 360 && rotated.pixelsHigh == 720)
        let red = rotated.colorAt(x: right ? 359 : 0, y: right ? 0 : 719)?.usingColorSpace(.sRGB)
        #expect((red?.redComponent ?? 0) > 0.95)
        #expect(rotated.colorAt(x: 1, y: 1)?.alphaComponent == 0)
        let drag = try await PasteExecutor.representations(of: detail, plain: false, forDrag: true)
        let item = try #require(drag.items.first)
        let export = try #require(item.string(forType: .fileURL).flatMap(URL.init(string:)))
        #expect(export.pathExtension == "png")
        #expect(!export.path.hasPrefix(store.dir.path))
        #expect(try Data(contentsOf: export) == bytes)
        #expect(item.data(forType: .png) == bytes)
        withExtendedLifetime(drag) {}
        app.stack.copyHead()
        try await waitUntil { session.copied != nil }
        #expect(board.data(forType: .png) == bytes)
        #expect(board.string(forType: .fileURL) == nil)
    }

    @Test func imageDraftRemainsRotatedAfterSizeFailureAndConflict() async throws {
        defer { stop() }
        let card = try await openImage()
        model.requestEdit()
        let editor = try #require(app.panel?.editor)
        try await rotate(editor, right: false)
        _ = try app.engine.updateSettings(patch: .init(maxItemBytes: 1))
        try save(editor)
        try await waitUntil { editor.message.stringValue.contains("大小限制") }
        #expect(editor.saveButton.isEnabled)
        try await rotate(editor, right: true)
        #expect(!editor.saveButton.isEnabled)
        try await rotate(editor, right: true)
        try store.engine.deleteItemPermanently(id: card.id)
        try save(editor)
        try await waitUntil { editor.message.stringValue.contains("更改或删除") }
        #expect(app.panel?.editor === editor)
        #expect(editor.saveButton.isEnabled)
        try cancel(editor)
        try await waitUntil { !model.cards.contains { $0.id == card.id } }
    }
}
