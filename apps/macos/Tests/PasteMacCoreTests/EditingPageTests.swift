import AppKit
import PasteCoreBridge
import SwiftUI
import Testing
@testable import PasteMacCore

@MainActor
@Suite(.serialized)
struct EditingPageTests {
    private let source = ControlledDataSource()
    private let card = makeTestCard(id: "old", text: "oldsearch")
    private let other = makeTestCard(id: "other", text: "oldsearch other")

    private func open(_ initial: [CardSummary]) async -> PanelViewModel {
        source.queryHandler = { _ in .init(items: initial, nextCursor: nil) }
        let model = PanelViewModel(dataSource: source, appIcons: AppIconCache(dataDirectory: .temporaryDirectory)) { _, _, _ in
            Issue.record("意外执行了粘贴")
            return .pasted
        }
        model.openPanel()
        await model.queryTask?.value
        return model
    }

    @Test func stackEditInvalidatesOnlyAffectedBatchesAndPendingDeliveries() throws {
        let session = PasteStackSession()
        session.add([card, other])
        let batch = try #require(session.beginDelivery(.copy, count: 2))
        session.finish(batch, message: "已复制", copiedForManualPaste: true)
        var changes = 0
        session.onChange = { changes += 1 }
        session.applyEdit(makeTestCard(id: "unrelated"))
        #expect(changes == 0)
        #expect(session.copied == batch.entryID)
        #expect(session.notice == "已复制")
        let edited = makeTestCard(id: other.id, text: "changed")
        session.applyEdit(edited)
        #expect(changes == 1)
        #expect(session.copied == nil)
        #expect(session.notice == nil)
        session.advanceManually()
        let pending = try #require(session.beginDelivery())
        session.applyEdit(other)
        #expect(session.delivery == pending)
        let saved = makeTestCard(id: card.id, text: "saved")
        session.applyEdit(saved)
        #expect(session.delivery == nil)
        session.sent(pending)
        #expect(session.entries.compactMap(\.card) == [saved, other])
        session.remove(pending.entryID)
        session.applyEdit(card)
        session.restore()
        #expect(session.entries.compactMap(\.card) == [card, other])
    }

    @Test func successfulSaveAllowsImmediatePasteBeforeRefresh() async throws {
        let model = PanelViewModel(dataSource: source, appIcons: AppIconCache(dataDirectory: .temporaryDirectory)) { id, _, _ in
            #expect(id == self.card.id)
            return .pasted
        }
        source.queryHandler = { _ in .init(items: [self.card], nextCursor: nil) }
        model.openPanel()
        await model.queryTask?.value
        model.dispatch(.requestPreview(cardID: card.id))
        model.requestEdit()
        var saved = makeTestCard(id: card.id, text: "changed")
        saved.contentRevision = 1
        source.queryHandler = { _ in .init(items: [saved], nextCursor: nil) }
        model.engineDidChangeHistory()
        model.finishEditing(saved: saved)
        #expect(await model.executePaste(id: saved.id) == .pasted)
        await model.queryTask?.value
    }

    @Test func savingFromPreviewRestoresSelectionWithoutScrolling() async {
        let model = await open([other, card])
        model.selectCard(card.id)
        model.dispatch(.requestPreview(cardID: card.id))
        let preview = model.focusState
        model.dispatch(.openModal(.renameCard(cardID: card.id, currentTitle: nil)))
        #expect(model.focusState == preview)
        model.requestEdit()
        var saved = makeTestCard(id: card.id, text: "updated")
        saved.contentRevision = 1
        source.queryHandler = { _ in .init(items: [self.other, saved], nextCursor: nil) }
        let previous = model.scrollTarget
        model.finishEditing(saved: saved)
        #expect(model.focusState == .browsing(selectedCardID: card.id))
        #expect(model.deckCards == [other, saved])
        await model.queryTask?.value
        #expect(model.scrollTarget == previous)

        var dismissed = false
        model.onDismissPanel = { dismissed = true }
        model.updateModifiers(command: true, plainText: false)
        model.dispatch(.close)
        #expect(dismissed)
        #expect(!model.isCommandPressed)
        #expect(!model.focusState.isVisible)
    }

    @Test(arguments: [true, false])
    func editedSearchMissLeavesTheDeckRegardlessOfQueryOrder(queryFinished: Bool) async throws {
        let model = await open([card, other])
        model.dispatch(.activateSearch(initialText: "oldsearch"))
        await model.queryTask?.value
        var opened: [CardSummary] = []
        model.onRequestPreview = { opened.append($0) }
        model.dispatch(.requestPreview(cardID: card.id))
        model.requestEdit()
        var saved = makeTestCard(id: card.id, text: "changed")
        saved.contentRevision = 1
        source.queryHandler = { _ in .init(items: [other], nextCursor: nil) }
        source.onDetail = { _ in .text(text: "changed", rich: nil) }
        model.engineDidChangeHistory()
        if queryFinished { await model.queryTask?.value }
        model.finishEditing(saved: saved)
        await model.queryTask?.value
        #expect(opened == [card])
        #expect(!model.focusState.hasModalFocus)
        #expect(model.focusState.searchState?.query == "oldsearch")
        #expect(model.cards == [other])
        #expect(model.focusState.searchState?.selectedCardID == nil)
        #expect(model.deckCards == [other])
        model.dispatch(.confirmPrimary(plainText: false, hasMarkedText: false))
    }

    @Test(arguments: [true, false])
    func cancelledPreviewChecksLivenessAfterSourceChange(deleted: Bool) async throws {
        let model = await open([card])
        model.dispatch(.addToken(.sourceApp(id: "app", name: "App")))
        await model.queryTask?.value
        var opens: [String] = []
        model.onRequestPreview = { opens.append($0.id) }
        model.dispatch(.requestPreview(cardID: card.id))
        model.requestEdit()
        source.queryHandler = { _ in .init(items: [], nextCursor: nil) }
        var moved = card
        moved.sourceAppId = "B"
        moved.updatedAt += 1
        model.engineDidUpdateItem(moved, cause: .capture)
        await model.queryTask?.value
        if deleted {
            source.onDetail = { _ in throw PasteError.NotFound(message: "deleted") }
        }
        model.engineDidChangeHistory()
        await model.queryTask?.value
        #expect(model.deckCards == (deleted ? [] : [card]))
        model.finishEditing(saved: nil)
        await model.queryTask?.value
        #expect(opens == [card.id])
        #expect(model.deckCards.isEmpty)
        #expect(!model.focusState.hasModalFocus)
        #expect(model.focusState.selectedCardID == nil)
        #expect(model.currentQueryFilter.sourceAppIds == ["app"])
    }

    @Test(arguments: [true, false])
    func editingPreservesTheMountedStripOffset(preview: Bool) async throws {
        var page = (0..<26).map { makeTestCard(id: "row-\($0)", updatedAt: Int64(50 - $0)) }
        let model = await open(page)
        let strip = try MountedStrip(model)
        defer { strip.window.orderOut(nil) }
        strip.scroll(to: 2740)
        try #require(strip.offset > 2000)
        let offset = strip.offset
        var saved = page[13]
        saved.previewText = "updated"
        saved.contentRevision = 1
        model.selectCard(saved.id)
        let previous = model.scrollTarget
        if preview { model.dispatch(.requestPreview(cardID: saved.id)) }
        model.requestEdit()
        page[13] = saved
        source.queryHandler = { _ in .init(items: page, nextCursor: nil) }
        model.finishEditing(saved: saved)
        await model.queryTask?.value
        #expect(model.focusState == .browsing(selectedCardID: saved.id))
        #expect(model.deckCards == page)
        #expect(model.scrollTarget == previous)
        try await Task.sleep(for: .milliseconds(350))
        #expect(abs(strip.offset - offset) < 1)
    }
}

extension EditingPageTests {
    @Test func mountedRichCardUsesTheCurrentTypeSize() async throws {
        _ = NSApplication.shared
        let sample = "WWWWWWWW"
        var rich = makeTestCard(id: "same", text: sample)
        rich.metadata = .text(characters: 8, lines: 1, richFormat: .rtf)
        let payload = try TextFormat.payload(NSAttributedString(string: sample, attributes: TextFormat.attributes([.bold])))
        var reads = 0
        source.onDetail = { _ in
            reads += 1
            return .text(text: sample, rich: payload)
        }
        let model = await open([rich])
        func cardView(side: CGFloat) -> some View {
            GlassCardView(layout: DeckCardLayout(side: side), card: rich, pageVersion: 0, model: model,
                          arrival: nil, shortcutNumber: nil, revealDelay: 0, fileStatus: nil)
                .frame(width: 320, height: 320, alignment: .topLeading)
                .environment(\.colorScheme, .light)
        }
        let view = NSHostingView(rootView: cardView(side: 222))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 320, height: 320),
                              styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = view
        window.orderBack(nil)
        defer { window.orderOut(nil) }
        try await waitUntil { view.layoutSubtreeIfNeeded(); return reads > 0 }
        func ink(_ side: CGFloat) async throws -> (width: Int, coverage: CGFloat) {
            view.rootView = cardView(side: side)
            try await Task.sleep(for: .milliseconds(90))
            view.layoutSubtreeIfNeeded()
            let pixels = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
            view.cacheDisplay(in: view.bounds, to: pixels)
            let scale = CGFloat(pixels.pixelsWide) / view.bounds.width
            let y = Int((DeckCardLayout(side: side).headerHeight + 12) * scale)
            let columns = Int(10 * scale)..<Int(180 * scale)
            var coverage: CGFloat = 0
            var width = 0
            for x in columns {
                var darkest: CGFloat = 1
                for row in y..<(y + Int(24 * scale)) {
                    let red = pixels.colorAt(x: x, y: row)?.usingColorSpace(.sRGB)?.redComponent ?? 1
                    coverage += 1 - red
                    darkest = min(darkest, red)
                }
                if darkest < 0.5 { width += 1 }
            }
            return (width, coverage)
        }
        let initial = try await ink(222)
        let before = reads
        let adjacent = try await ink(223)
        #expect(reads == before)
        let large = try await ink(300)
        let restored = try await ink(222)
        #expect(initial.width > 50)
        #expect(initial.width == adjacent.width)
        #expect(large.width > initial.width + 5)
        #expect(restored.width == initial.width)
        // A formatting-only edit can change neither the body nor its sort key.
        let previousReads = reads
        rich.contentRevision += 1
        source.onDetail = { _ in
            reads += 1
            return .text(text: sample, rich: nil)
        }
        let plain = try await ink(222)
        #expect(reads > previousReads)
        // At 1x the regular and bold glyphs can occupy the same pixel columns.
        #expect(plain.coverage < initial.coverage)
    }

    @Test(arguments: [true, false])
    func realCaptureWhileEditingStillTakesPriority(preview: Bool) async {
        let model = await open([other, card])
        model.selectCard(card.id)
        if preview { model.dispatch(.requestPreview(cardID: card.id)) }
        model.requestEdit()
        let newest = makeTestCard(id: "capture", updatedAt: 110)
        source.queryHandler = { _ in .init(items: [newest, other, card], nextCursor: nil) }
        model.engineDidUpdateItem(newest, cause: .capture)
        await model.queryTask?.value
        var saved = makeTestCard(id: card.id, text: "changed")
        saved.contentRevision = 1
        source.queryHandler = { _ in .init(items: [newest, other, saved], nextCursor: nil) }
        model.finishEditing(saved: saved)
        await model.queryTask?.value
        #expect(!model.focusState.hasModalFocus)
        #expect(model.focusState.selectedCardID == newest.id)
        #expect(model.scrollTarget?.cardID == newest.id)
    }

    @Test(arguments: [true, false])
    func fullPageRetainsOnlyTheFrozenTailDuringACapture(preview: Bool) async {
        let page = (0..<40).map { makeTestCard(id: "row-\($0)", updatedAt: Int64(50 - $0)) }
        let model = await open(page)
        let selected = page[23]
        model.selectCard(selected.id)
        if preview { model.dispatch(.requestPreview(cardID: selected.id)) }
        model.requestEdit()
        let arrival = makeTestCard(id: "new", updatedAt: 100)
        source.queryHandler = { request in
            let newPage = ([arrival] + page).prefix(Int(request.limit))
            return .init(items: Array(newPage), nextCursor: nil)
        }
        model.engineDidUpdateItem(arrival, cause: .capture)
        await model.queryTask?.value
        #expect(model.cards.first?.id == arrival.id)
        #expect(model.cards.last?.id == (preview ? page[39].id : page[38].id))
        model.finishEditing(saved: nil)
        await model.queryTask?.value
        #expect(!model.focusState.hasModalFocus)
        #expect(model.focusState.selectedCardID == arrival.id)
    }

    @Test func pinboardEditPreservesManualOrderWithoutRequestingAScroll() async {
        source.boards = [.init(id: "board", name: "Board", color: .green, position: 0, itemCount: 2)]
        let model = await open([other, card])
        model.dispatch(.selectDeck(.pinboard(id: "board")))
        await model.queryTask?.value
        model.selectCard(card.id)
        let previous = model.scrollTarget
        model.requestEdit()
        var saved = makeTestCard(id: card.id, text: "changed")
        saved.contentRevision = 1
        source.queryHandler = { _ in .init(items: [other, saved], nextCursor: nil) }
        model.finishEditing(saved: saved)
        await model.queryTask?.value
        #expect(model.cards == [other, saved])
        #expect(model.focusState.selectedCardID == saved.id)
        #expect(model.scrollTarget == previous)
    }
}

extension EditingPageTests {
    @Test func conflictWhileAnotherWriteDrainsNeverReopensPreview() async throws {
        let model = await open([other, card])
        var opens: [String] = []
        model.onRequestPreview = { opens.append($0.id) }
        model.renameCard(id: other.id, title: "New title")
        model.dispatch(.requestPreview(cardID: card.id))
        model.requestEdit()
        var renamed = other
        renamed.customTitle = "New title"
        source.queryHandler = { _ in .init(items: [renamed], nextCursor: nil) }
        // The editor reports a conflict and the user cancels before the queued write finishes.
        model.engineDidChangeHistory()
        model.finishEditing(saved: nil)
        #expect(opens == [card.id])
        try await waitUntil { model.deckCards == [renamed] }
        #expect(opens == [card.id])
        #expect(model.focusState == .browsing(selectedCardID: other.id))
    }

    @Test(arguments: [true, false], [true, false])
    func invalidatedTargetCannotReopenAfterCapture(queryFinished: Bool, capture: Bool) async {
        let model = await open([other, card])
        var opens: [String] = []
        model.onRequestPreview = { opens.append($0.id) }
        model.dispatch(.requestPreview(cardID: card.id))
        model.requestEdit()
        // The return selection is deliberately different from the preview target.
        #expect(model.focusState.selectedCardID == other.id)
        let newest = makeTestCard(id: "new", updatedAt: 150)
        if capture {
            source.queryHandler = { _ in .init(items: [newest, other, card], nextCursor: nil) }
            model.engineDidUpdateItem(newest, cause: .capture)
            await model.queryTask?.value
            #expect(model.deckCards == [other, card])
        }
        let remaining = capture ? [newest, other] : [other]
        source.queryHandler = { _ in .init(items: remaining, nextCursor: nil) }
        model.engineDidChangeHistory()
        if queryFinished {
            await model.queryTask?.value
            #expect(model.deckCards == remaining)
            #expect(model.focusState.selectedCardID == remaining.first?.id)
            if case .modal(.editContent, _) = model.focusState {} else { Issue.record("草稿被关闭") }
        }
        model.finishEditing(saved: nil)
        #expect(opens == [card.id])
        await model.queryTask?.value
        #expect(opens == [card.id])
        #expect(model.deckCards == remaining)
        #expect(model.focusState == .browsing(selectedCardID: remaining.first?.id))
        if capture { #expect(model.scrollTarget?.cardID == newest.id) }
    }

    @Test(arguments: [true, false], [true, false])
    func filteredBoardKeepsOnlyAnActivePreviewOfAMember(member: Bool, editing: Bool) async {
        let model = await open([card, other])
        source.boards = [.init(id: "board", name: "Board", color: .green, position: 0, itemCount: 2)]
        model.dispatch(.addToken(.pinboard(id: "board", name: "Board")))
        model.dispatch(.updateSearchQuery("oldsearch"))
        await model.queryTask?.value
        #expect(model.currentQueryFilter.scope == .pinboard(id: "board"))
        var opens: [String] = []
        model.onRequestPreview = { opens.append($0.id) }
        model.dispatch(.requestPreview(cardID: card.id))
        if editing { model.requestEdit() }
        let cursor = CardCursor.pinboard(position: 1, addedAt: 42, id: "first")
        source.queryHandler = { query in
            #expect(query.scope == .pinboard(id: "board"))
            if query.query != nil { return .init(items: [], nextCursor: nil) }
            if query.cursor == nil { return .init(items: [makeTestCard(id: "first")], nextCursor: cursor) }
            #expect(query.cursor == cursor)
            return .init(items: member ? [self.card] : [], nextCursor: nil)
        }
        source.onDetail = { _ in .text(text: "still exists globally", rich: nil) }
        model.engineDidChangeHistory()
        await model.queryTask?.value
        #expect(model.deckCards == (member ? [card] : []))
        if editing { model.finishEditing(saved: nil) }
        await model.queryTask?.value
        #expect(opens == [card.id])
        #expect(model.focusState.hasModalFocus == (!editing && member))
        #expect(model.deckCards == (!editing && member ? [card] : []))
    }
}

extension EditingPageTests {
    @Test func endingDraftDuringClearDoesNotReviveAnInvalidTarget() async {
        let model = await open([card])
        var opens: [String] = []
        model.onRequestPreview = { opens.append($0.id) }
        model.dispatch(.requestPreview(cardID: card.id))
        model.requestEdit()
        _ = model.beginHistoryClear()
        model.finishEditing(saved: nil)
        await model.queryTask?.value
        #expect(opens == [card.id])
        source.queryHandler = { _ in .init(items: [], nextCursor: nil) }
        model.endHistoryClear()
        await model.queryTask?.value
        #expect(opens == [card.id])
        #expect(model.deckCards.isEmpty)
        #expect(model.emptyState == .noHistory)
    }

    @Test(arguments: [true, false])
    func disappearingBoardRetiresOnlyThePreview(search: Bool) async throws {
        source.boards = [.init(id: "board", name: "Board", color: .green, position: 0, itemCount: 1)]
        let model = await open([card])
        try await waitUntil { model.pinboards.count == 1 }
        if search { model.dispatch(.addToken(.pinboard(id: "board", name: "Board"))) }
        else { model.dispatch(.selectDeck(.pinboard(id: "board"))) }
        await model.queryTask?.value
        var opens: [String] = []
        model.onRequestPreview = { opens.append($0.id) }
        model.dispatch(.requestPreview(cardID: card.id))
        model.requestEdit()
        source.boards = []
        model.engineDidChangeHistory()
        try await waitUntil { model.pinboards.isEmpty && model.queryTask == nil }
        #expect(model.currentQueryFilter.scope == (search ? .all : .history))
        if case .modal(.editContent, _) = model.focusState {} else { Issue.record("分组变化关闭了草稿") }
        model.finishEditing(saved: nil)
        await model.queryTask?.value
        #expect(opens == [card.id])
        #expect(!model.focusState.hasModalFocus)
    }
}

extension EditingPageTests {
    @Test func switchingPreviewDuringRefreshVerifiesTheCurrentTarget() async {
        let model = await open([other, card])
        model.dispatch(.activateSearch(initialText: "oldsearch"))
        await model.queryTask?.value
        var opens: [String] = []
        model.onRequestPreview = { opens.append($0.id) }
        model.dispatch(.requestPreview(cardID: other.id))
        source.queryHandler = { _ in .init(items: [], nextCursor: nil) }
        source.onDetail = { id in
            guard id == self.card.id else { throw PasteError.NotFound(message: "gone") }
            return .text(text: "outside search", rich: nil)
        }
        model.engineDidChangeHistory()
        model.dispatch(.closePreview)
        model.dispatch(.requestPreview(cardID: card.id))
        await model.queryTask?.value
        #expect(model.deckCards == [card])
        #expect(opens == [other.id, card.id])
        #expect(model.focusState.selectedCardID == card.id)
        model.dispatch(.closePreview)
        #expect(model.emptyState == .noSearchResults)
    }
}

extension EditingPageTests {
    @Test(arguments: [true, false])
    func displacedPreviewTargetSurvivesThePageBoundary(targetAtTail: Bool) async {
        let page = (0..<40).map { makeTestCard(id: "old-\($0)", updatedAt: Int64(50 - $0)) }
        let model = await open(page)
        let target = page[targetAtTail ? 39 : 20]
        model.dispatch(.requestPreview(cardID: target.id))
        model.requestEdit()
        let rows = [makeTestCard(id: "new", updatedAt: 60)] + page
        source.queryHandler = { request in
            let visible = Array(rows.prefix(Int(request.limit)))
            let last = rows[39]
            let cursor = CardCursor.recent(updatedAt: last.updatedAt, id: last.id)
            return .init(items: visible, nextCursor: visible.count == rows.count ? nil : cursor)
        }
        model.engineDidChangeHistory()
        await model.queryTask?.value
        #expect(model.cards.count == (targetAtTail ? 41 : 40))
        #expect(model.deckCards.contains(target))
        model.finishEditing(saved: nil)
        #expect(model.focusState == .browsing(selectedCardID: page.first?.id))
    }
}

extension EditingPageTests {
    @Test(arguments: [true, false])
    func stackLinkEditOrdersMetadataAndPendingCopies(metadataFirst: Bool) throws {
        let session = PasteStackSession()
        var old = makeCard(id: "link", kind: .link, preview: "https://example.com/old", updatedAt: 1)
        old.metadata = .link(domain: "example.com", path: "/old", title: "Old", faviconBlobHash: "old")
        old.thumbnailPath = "/old.png"
        var edited = makeCard(id: old.id, kind: .link, preview: "https://example.com/new", updatedAt: old.updatedAt)
        edited.contentRevision = 1
        edited.metadata = .link(domain: "example.com", path: "/new", title: nil, faviconBlobHash: nil)
        var enriched = edited
        enriched.metadata = .link(domain: "example.com", path: "/new", title: "New", faviconBlobHash: "new")
        enriched.thumbnailPath = "/new.png"
        session.add([old, old, old])
        session.remove(session.entries[1].id)
        let pending = try #require(session.reserve())
        session.updateLink(old)
        if metadataFirst { session.updateLink(enriched) }
        session.applyEdit(edited)
        if !metadataFirst {
            #expect(session.entries.compactMap(\.card) == [edited, edited])
            session.updateLink(enriched)
        }
        session.updateLink(old)
        session.resolve(pending, result: .bumped(old))
        session.restore()
        #expect(session.entries.compactMap(\.card) == Array(repeating: enriched, count: 4))
    }
}
