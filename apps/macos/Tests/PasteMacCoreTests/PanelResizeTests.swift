import AppKit
import PasteCoreBridge
@testable import PasteMacCore
import SwiftUI
import Testing

@MainActor
private func resizePanel(_ window: NSWindow, by delta: CGFloat, clicks: Int = 1, inset: CGFloat = 5) throws {
    window.contentView?.layoutSubtreeIfNeeded()
    let start = CGPoint(x: 120, y: window.frame.height - inset)
    let content = try #require(window.contentView)
    let handle = try #require(content.hitTest(start))
    func event(_ type: NSEvent.EventType, offset: CGFloat) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(with: type, location: CGPoint(x: start.x, y: start.y + offset),
                                        modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                        windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                        clickCount: clicks, pressure: 1))
    }
    handle.mouseDown(with: try event(.leftMouseDown, offset: 0))
    if delta != 0 { handle.mouseDragged(with: try event(.leftMouseDragged, offset: delta)) }
    handle.mouseUp(with: try event(.leftMouseUp, offset: delta))
}

@MainActor @Test func topEdgeResizesAndResetsWithoutChangingSearch() throws {
    _ = NSApplication.shared
    let store = try TestStore()
    defer { try? store.remove() }
    let backend = PasteEngineBackend(engine: store.engine, dataDirectory: store.dir)
    let model = PanelViewModel(dataSource: backend, appIcons: AppIconCache(dataDirectory: store.dir)) { _, _, _ in .pasted }
    let domain = UUID().uuidString
    let preferences = try #require(UserDefaults(suiteName: domain))
    defer { preferences.removePersistentDomain(forName: domain) }
    let panel = PastePanelController(viewModel: model, frontmostPID: { nil }, preferences: preferences, reduceMotion: { true })
    panel.show()
    defer { panel.hide(animated: false) }
    model.dispatch(.activateSearch(initialText: "mountains"))
    let original = panel.panelFrame
    let state = model.focusState
    let window = try #require(panel.searchField.window)
    let screen = try #require(window.screen)
    let limit = floor(screen.frame.height * 0.6)
    try resizePanel(window, by: 54, inset: 9)
    #expect(panel.panelFrame.height == max(236, min(limit, 352)))
    #expect(panel.panelFrame.origin == original.origin)
    #expect(panel.panelFrame.width == original.width)
    try resizePanel(window, by: -500, inset: 1)
    #expect(panel.panelFrame.height == 236)
    try resizePanel(window, by: 500)
    #expect(panel.panelFrame.height == max(236, min(limit, 396)))
    try resizePanel(window, by: 0, clicks: 2)
    #expect(panel.panelFrame == original)
    #expect(model.focusState == state)
    let content = try #require(window.contentView)
    let start = CGPoint(x: original.width / 2, y: original.height - 1)
    #expect(content.hitTest(start) is PanelResizeHandle)
    #expect(!(content.hitTest(CGPoint(x: start.x, y: original.height - 12)) is PanelResizeHandle))
    try resizePanel(window, by: -37)
    let savedHeight = max(236, original.height - 37)
    panel.hide(animated: false)
    let reopened = PastePanelController(viewModel: model, frontmostPID: { nil }, preferences: preferences, reduceMotion: { true })
    reopened.show()
    defer { reopened.hide(animated: false) }
    #expect(reopened.panelFrame.height == savedHeight)
    reopened.applySettings(try store.engine.updateSettings(patch: .init(showDuringScreenSharing: true)))
    #expect(reopened.panelFrame.height == savedHeight)
    #expect(reopened.panelSharingType == .readOnly)
    try resizePanel(try #require(reopened.searchField.window), by: 0, clicks: 2)
    reopened.hide(animated: false)
    reopened.show()
    #expect(reopened.panelFrame.height == original.height)
}

@MainActor @Test func squareCardsTrackThePanelAndKeepSelectionVisible() async throws {
    let source = GatedQueryDataSource()
    let kinds: [ItemKind] = [.text, .image, .link, .files, .color]
    let cards = (0..<20).map { makeCard(id: "item-\($0)", kind: kinds[$0 % 5]) }
    source.enqueue(CardPage(items: cards, nextCursor: nil))
    let model = PanelViewModel(dataSource: source, appIcons: AppIconCache(dataDirectory: .temporaryDirectory)) { _, _, _ in .pasted }
    model.openPanel()
    await model.queryTask?.value
    let mounted = try MountedStrip(model)
    defer { mounted.window.orderOut(nil); model.closePanel() }
    let id = cards[12].id
    mounted.scroll(to: 11 * 236)
    model.dispatch(.selectCard(id: id))
    try await mounted.settle()
    try #require((0..<800).contains(try mounted.screenX(of: id)))
    for side in [160, 207, 208, 247, 248, 287, 288, 320, 222] {
        let size = CGFloat(side)
        mounted.window.setContentSize(CGSize(width: 800, height: size + 76))
        // Resizing and re-centering land in separate scroll view layout passes.
        try await waitUntil {
            mounted.window.contentView?.layoutSubtreeIfNeeded()
            guard let frame = model.dragCoordinator.cardFrames[id] else { return false }
            return frame.width == size && abs(frame.midX - 400) < 2
        }
        let frame = try #require(model.dragCoordinator.cardFrames[id])
        #expect(frame.size == CGSize(width: size, height: size))
        #expect(abs(frame.midX - 400) < 2)
        #expect(model.focusState.selectedCardID == id)
    }
}

@Test func cardLayoutChangesAtEachReferenceBoundary() {
    for (side, header, icon, font): (CGFloat, CGFloat, CGFloat, CGFloat) in [
        (160, 40, 24, 12.5), (207, 40, 24, 12.5), (208, 48, 48, 13), (222, 48, 48, 13),
        (247, 48, 48, 13), (248, 54, 54, 14), (287, 54, 54, 14), (288, 60, 60, 15), (320, 60, 60, 15)
    ] {
        let layout = DeckCardLayout(side: side)
        #expect(layout.headerHeight == header)
        #expect(layout.iconSide == icon)
        #expect(layout.bodySize == font)
        #expect(layout.fileNameSize == font - 0.5)
        #expect(layout.colorValueSize == font + 3)
        #expect(layout.detailSize == font - 2.5)
    }
    let small = DeckCardLayout(side: 160)
    let normal = DeckCardLayout(side: 222)
    #expect(small.header(for: .text) == .inline)
    #expect(small.header(for: .image).overlaysImage)
    #expect(!normal.header(for: .image).overlaysImage)
    #expect(!small.header(for: .text).overlaysImage)
    #expect(small.header(for: .text).foreground == Color.primary)
    #expect(small.header(for: .image).foreground == Color.white)
    #expect(small.header(for: .text).timeOpacity == 0.62)
    #expect(normal.header(for: .text).timeOpacity == 0.86)
    #expect(small.iconOffset == 0 && normal.iconOffset == 4)
    #expect(small.symbolSize == 13 && normal.symbolSize == 17)
    #expect(small.imageMode == .fill && normal.imageMode == .fit)
    #expect(small.colorAlignment == .center && normal.colorAlignment == .topLeading)
    #expect(small.linkIconSide == 29 && normal.linkIconSide == 40)
    #expect(normal.bodyInsets(for: .link) == EdgeInsets())
    #expect(small.bodyInsets(for: .link).leading == 0 && small.bodyInsets(for: .link).trailing == 0)
    #expect(small.bodyInsets(for: .image) == EdgeInsets())
    for kind: ItemKind in [.text, .color, .files, .link] {
        #expect(small.bodyInsets(for: kind).bottom >= 22)
        #expect(normal.header(for: kind) == .band)
        #expect(normal.bodyInsets(for: kind).bottom < 22)
    }
    #expect(normal.bodyInsets(for: .image).top == 12)
}

@Test func panelHeightClampsOnSmallDisplays() {
    let screen = CGRect(x: -960, y: 700, width: 960, height: 600)
    let frame = PanelLayoutGeometry.panelFrame(for: screen, height: 396)
    #expect(frame == CGRect(x: -950, y: 710, width: 940, height: 360))
    #expect(PanelLayoutGeometry.panelFrame(for: screen, height: 200).height == 236)
}

@MainActor @Test func topEdgeResizesCursorCoversTheEntireHitArea() {
    final class CursorProbe: PanelResizeHandle {
        var region: NSRect?
        var cursor: NSCursor?
        override func addCursorRect(_ rect: NSRect, cursor: NSCursor) {
            region = rect
            self.cursor = cursor
        }
    }
    let probe = CursorProbe(frame: NSRect(x: 24, y: 288, width: 1152, height: 10))
    probe.resetCursorRects()
    #expect(probe.region == NSRect(x: 0, y: 0, width: 1152, height: 10))
    #expect(probe.cursor == NSCursor.frameResize(position: .top, directions: .all))
}

@MainActor @Test func resizeSessionCannotContinueInAReplacementWindow() throws {
    _ = NSApplication.shared
    func makeWindow() -> NSWindow {
        NSWindow(contentRect: CGRect(x: 0, y: 0, width: 800, height: 298),
                 styleMask: .borderless, backing: .buffered, defer: false)
    }
    let original = makeWindow()
    let replacement = makeWindow()
    let handle = PanelResizeHandle()
    var heights: [CGFloat] = []
    handle.onResize = { height, _ in heights.append(height) }
    func event(_ window: NSWindow, _ type: NSEvent.EventType, y: CGFloat) throws -> NSEvent {
        try #require(NSEvent.mouseEvent(with: type, location: CGPoint(x: 40, y: y), modifierFlags: [],
                                        timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                        eventNumber: 0, clickCount: 1, pressure: 1))
    }
    original.contentView = handle
    handle.mouseDown(with: try event(original, .leftMouseDown, y: 295))
    handle.mouseUp(with: try event(original, .leftMouseUp, y: 295))
    #expect(heights.isEmpty)
    handle.mouseDown(with: try event(original, .leftMouseDown, y: 295))
    handle.mouseDragged(with: try event(original, .leftMouseDragged, y: 305))
    #expect(heights == [308])
    original.contentView = nil
    replacement.contentView = handle
    handle.mouseDragged(with: try event(replacement, .leftMouseDragged, y: 360))
    handle.mouseUp(with: try event(replacement, .leftMouseUp, y: 360))
    #expect(heights == [308])
}

@MainActor @Test func resizeAfterBrowsingKeepsTheVisibleCards() async throws {
    let source = GatedQueryDataSource()
    let cards = (0..<40).map { makeCard(id: "browse-\($0)") }
    source.enqueue(CardPage(items: cards, nextCursor: nil))
    let model = PanelViewModel(dataSource: source, appIcons: AppIconCache(dataDirectory: .temporaryDirectory)) { _, _, _ in .pasted }
    model.openPanel()
    await model.queryTask?.value
    let mounted = try MountedStrip(model)
    defer { mounted.window.orderOut(nil); model.closePanel() }
    try await mounted.settle()
    mounted.scroll(to: 15 * 236)
    try await mounted.settle()
    let id = cards[16].id
    let x = try mounted.screenX(of: id)
    #expect(model.focusState.selectedCardID == cards.first?.id)
    for side in [223, 320, 160, 222] {
        mounted.window.setContentSize(CGSize(width: 800, height: CGFloat(side) + 76))
        try await mounted.settle()
        let current = try mounted.screenX(of: id)
        #expect(abs(current - x) < 130)
        #expect(model.focusState.selectedCardID == cards.first?.id)
    }
}
