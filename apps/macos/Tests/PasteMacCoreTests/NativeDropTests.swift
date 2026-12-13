import AppKit
import CoreGraphics
import PasteCoreBridge
import Testing
@testable import PasteMacCore

@MainActor private final class DropReceiver: NSView {
    var received: [NSPasteboardItem]?

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation { .copy }
    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        received = sender.draggingPasteboard.pasteboardItems
        return received?.isEmpty == false
    }
}

@MainActor private func dragSource(in view: NSView) -> CardDragSource.SourceView? {
    if let source = view as? CardDragSource.SourceView { return source }
    return view.subviews.lazy.compactMap { dragSource(in: $0) }.first
}

// An actual WindowServer drag owns the desktop pointer. Run this test alone on a GUI session.
@Test(.enabled(if: ProcessInfo.processInfo.environment["PASTE_NATIVE_DROP_TEST"] == "1"))
@MainActor func nativeReceiverAcceptsTextImageAndFiles() async throws {
    let session = CGSessionCopyCurrentDictionary() as? [String: Any]
    if (session?["CGSSessionScreenIsLocked"] as? Int) == 1
        || (session?["CGSSessionScreenIsLocked"] as? Bool) == true
    {
        Issue.record("Desktop session is locked (CGSSessionScreenIsLocked=1); unlock macOS screen before running PASTE_NATIVE_DROP_TEST=1")
        return
    }
    try #require(CGPreflightPostEventAccess(), "真实拖拽需要测试进程有投递指针事件的权限")
    _ = NSApplication.shared
    NSApp.setActivationPolicy(.accessory)
    NSApp.finishLaunching()
    RunLoop.main.perform { MainActor.assumeIsolated { NSApp.run() } }
    defer {
        NSApp.stop(nil)
        if let wake = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0,
                                         windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0) {
            NSApp.postEvent(wake, atStart: false)
        }
    }
    let f = try TestStore()
    defer { try? f.remove() }
    let boardVersion = NSPasteboard.general.changeCount
    let backend = PasteEngineBackend(engine: f.engine, dataDirectory: f.dir)
    let vm = PanelViewModel(dataSource: backend, appIcons: AppIconCache(dataDirectory: f.dir)) { _, _, _ in .pasted }
    let domain = UUID().uuidString
    let preferences = try #require(UserDefaults(suiteName: domain))
    defer { preferences.removePersistentDomain(forName: domain) }
    let deck = PastePanelController(viewModel: vm, frontmostPID: SourceApplication.frontmostPID, preferences: preferences)
    defer { deck.hide(animated: false) }

    let screen = try #require(NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) })
    let rect = screen.visibleFrame
    let target = NSPanel(contentRect: CGRect(x: rect.midX - 90, y: rect.midY, width: 180, height: 100),
                         styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
    let receiver = DropReceiver()
    receiver.registerForDraggedTypes([.string, .png, .fileURL])
    target.contentView = receiver
    target.level = .popUpMenu
    target.orderFrontRegardless()
    defer { target.orderOut(nil) }
    let file = f.dir.appendingPathComponent("drop.txt")
    try Data("test file".utf8).write(to: file)
    let samples: [RawClipboardSnapshot] = [
        .init(sourceAppId: "app", sourceAppName: "App", text: "投放文本"),
        .init(sourceAppId: "app", sourceAppName: "App", image: pixel),
        .init(sourceAppId: "app", sourceAppName: "App", files: [file.path])
    ]
    for snapshot in samples {
        try f.engine.clearHistory()
        _ = try f.engine.ingest(snapshot: snapshot)
        receiver.received = nil
        deck.show()
        await vm.queryTask?.value
        let window = try #require(deck.searchField.window)
        let root = try #require(window.contentView)
        try await waitUntil { root.layoutSubtreeIfNeeded(); return dragSource(in: root)?.card?.card.id == vm.cards.first?.id && !vm.cards.isEmpty }
        try await Task.sleep(for: .milliseconds(230))
        if snapshot.text != nil { try await verifyTopEdgeResize(window, model: vm) }
        let source = try #require(dragSource(in: root))
        let start = window.convertPoint(toScreen: source.convert(CGPoint(x: source.bounds.midX, y: source.bounds.midY), to: nil))
        let end = CGPoint(x: target.frame.midX, y: target.frame.midY)
        try #require(NSWindow.windowNumber(at: start, belowWindowWithWindowNumber: 0) == window.windowNumber)
        try #require(NSWindow.windowNumber(at: end, belowWindowWithWindowNumber: 0) == target.windowNumber)
        try await deliverDrag(from: start, to: end)
        try await waitUntil { receiver.received != nil && !deck.isVisible }
        let item = try #require(receiver.received?.first)
        if let text = snapshot.text {
            #expect(item.string(forType: .string) == text)
        } else if let image = snapshot.image {
            #expect(item.data(forType: .png) == image)
            let url = try #require(item.string(forType: .fileURL).flatMap(URL.init(string:)))
            try #require(url.deletingLastPathComponent().lastPathComponent == "com.paste.app.drag-exports")
            try #require(url.pathExtension == "png" && UUID(uuidString: url.deletingPathExtension().lastPathComponent) != nil)
            try #require(try Data(contentsOf: url) == image)
            try FileManager.default.removeItem(at: url)
        } else {
            #expect(item.string(forType: .fileURL) == file.absoluteString)
        }
        #expect(!vm.focusState.isVisible)
        #expect(NSPasteboard.general.changeCount == boardVersion)
    }
    // Exercise the real gesture path on an already-selected, non-focused
    // card. A mouse-down that collapses the set would deliver only "甲".
    try f.engine.clearHistory()
    for text in ["甲", "乙", "丙"] {
        _ = try f.engine.ingest(snapshot: .init(sourceAppId: "app", sourceAppName: "App", text: text))
    }
    receiver.received = nil
    deck.show()
    let container = try #require(deck.dropContainerForTesting)
    let window = try #require(container.window)
    try await waitUntil { vm.isCurrentPageReady && vm.cards.count == 3 && vm.dragCoordinator.cardFrames.count == 3 }
    try await Task.sleep(for: .milliseconds(300))
    let batchIDs = vm.cards.map(\.id)
    func point(_ index: Int) throws -> CGPoint {
        let frame = try #require(vm.dragCoordinator.cardFrames[batchIDs[index]])
        let point = NSPoint(x: frame.midX, y: container.isFlipped ? frame.midY : container.bounds.height - frame.midY)
        return window.convertPoint(toScreen: container.convert(point, to: nil))
    }
    try await clickCard(at: point(2))
    try await clickCard(at: point(0), flags: .maskShift)
    try await waitUntil { vm.selectedCardIDs == batchIDs }
    try await clickCard(at: point(1), flags: .maskCommand)
    try await waitUntil { vm.selectedCardIDs == [batchIDs[0], batchIDs[2]] }
    try await clickCard(at: point(2))
    try await clickCard(at: point(0), flags: .maskCommand)
    try await waitUntil { vm.selectedCardIDs == [batchIDs[2], batchIDs[0]] }
    try await deliverDrag(from: point(2), to: CGPoint(x: target.frame.midX, y: target.frame.midY))
    try await waitUntil { receiver.received != nil && !deck.isVisible }
    #expect(receiver.received?.count == 1)
    #expect(receiver.received?.first?.string(forType: .string) == "甲\n丙")
    #expect(NSPasteboard.general.changeCount == boardVersion)
    // Share one WindowServer session so physical pointer tests can never run in parallel.
    try await verifyPinboardDragging(store: f, deck: deck)
    #expect(NSPasteboard.general.changeCount == boardVersion)
}

@MainActor private func verifyTopEdgeResize(_ window: NSWindow, model: PanelViewModel) async throws {
    let original = window.frame
    let id = try #require(model.cards.first?.id)
    for height: CGFloat in [236, 364, 298] {
        let start = CGPoint(x: original.minX + 120, y: window.frame.maxY - 5)
        try #require(NSWindow.windowNumber(at: start, belowWindowWithWindowNumber: 0) == window.windowNumber)
        try await deliverDrag(from: start, to: CGPoint(x: start.x, y: original.minY + height - 5))
        let expected = PanelLayoutGeometry.clampedHeight(height, screenHeight: try #require(window.screen).frame.height)
        #expect(window.frame.origin == original.origin)
        #expect(window.frame.width == original.width)
        try #require(window.frame.height == expected)
        let side = expected - 76
        try await waitUntil { model.dragCoordinator.cardFrames[id]?.size == CGSize(width: side, height: side) }
    }
}

@MainActor private func verifyPinboardDragging(store: TestStore, deck: PastePanelController) async throws {
    let model = deck.viewModel
    let engine = store.engine
    try engine.clearHistory()
    let a = try engine.createPinboard(name: "工作", color: .blue)
    let b = try engine.createPinboard(name: "稍后处理", color: .orange)
    _ = try engine.ingest(snapshot: .init(sourceAppId: "test", sourceAppName: "NativeDrop", text: "第一张"))
    _ = try engine.ingest(snapshot: .init(sourceAppId: "test", sourceAppName: "NativeDrop", image: pixel))
    func exportNames() throws -> Set<String> {
        let directory = DragImageExports.shared.directory
        return Set(try FileManager.default.contentsOfDirectory(atPath: directory.path))
    }
    let before = try exportNames()
    deck.show()
    defer { deck.hide(animated: false) }
    let container = try #require(deck.dropContainerForTesting)
    let window = try #require(container.window)
    let coordinator = model.dragCoordinator
    func screenPoint(_ frame: CGRect?) throws -> CGPoint {
        let frame = try #require(frame)
        let point = NSPoint(x: frame.midX, y: container.isFlipped ? frame.midY : container.bounds.height - frame.midY)
        let screen = window.convertPoint(toScreen: container.convert(point, to: nil))
        try #require(NSWindow.windowNumber(at: screen, belowWindowWithWindowNumber: 0) == window.windowNumber)
        return screen
    }
    func boardOrder() throws -> [String] {
        try engine.queryCards(filter: .init(scope: .pinboard(id: a.id))).items.map(\.id)
    }
    try await waitUntil {
        model.isCurrentPageReady && model.cards.count == 2 &&
            coordinator.pinboardFrames.count == 2 && coordinator.cardSlots.count == 2
    }
    try await Task.sleep(for: .milliseconds(350))
    let ids = model.cards.map(\.id)
    try #require(model.cards.first?.kind == .image)
    for id in [ids[0], ids[0], ids[1]] {
        try await deliverDrag(from: screenPoint(coordinator.cardFrames[id]), to: screenPoint(coordinator.pinboardFrames[a.id]))
        try await waitUntil { (try? boardOrder().first) == id && coordinator.draggingCardID == nil }
        #expect(deck.isVisible && model.activeDeck == .history)
    }
    #expect(model.lastHUDNotice == .alreadyInPinboard)
    try #require(try boardOrder() == [ids[1], ids[0]])
    model.selectAllCards()
    try await deliverDrag(from: screenPoint(coordinator.cardFrames[ids[0]]), to: screenPoint(coordinator.pinboardFrames[b.id]))
    try await waitUntil {
        let second = try? engine.queryCards(filter: .init(scope: .pinboard(id: b.id)))
        return second?.items.map(\.id) == ids && coordinator.draggingCardID == nil
    }
    #expect(model.selectedCardIDs == ids)
    model.dispatch(.selectDeck(.pinboard(id: a.id)))
    try await waitUntil { model.canReorderActivePinboard && coordinator.cardSlots[ids[1]]?.slotIndex == 0 }
    try await Task.sleep(for: .milliseconds(350))
    try await deliverDrag(from: screenPoint(coordinator.cardFrames[ids[1]]), to: screenPoint(coordinator.cardFrames[ids[0]]))
    try await waitUntil { (try? boardOrder()) == ids && coordinator.draggingCardID == nil }
    #expect(deck.isVisible && model.cards.map(\.id) == ids)
    try await waitUntil { coordinator.cardSlots[ids[1]]?.slotIndex == 1 }
    try await Task.sleep(for: .milliseconds(350))
    // Start on the text near the top left, then drag the second card back over the first.
    let from = try screenPoint(coordinator.cardFrames[ids[1]])
    let to = try screenPoint(coordinator.cardFrames[ids[0]])
    try await deliverDrag(from: CGPoint(x: from.x - 40, y: from.y + 48),
                          to: CGPoint(x: to.x - 40, y: to.y + 48))
    try await waitUntil { (try? boardOrder()) == [ids[1], ids[0]] && coordinator.draggingCardID == nil }
    #expect(deck.isVisible && model.cards.map(\.id) == [ids[1], ids[0]])

    try await deliverDrag(from: screenPoint(coordinator.pinboardFrames[a.id]), to: screenPoint(coordinator.pinboardFrames[b.id]))
    try await waitUntil { (try? engine.listPinboards().map(\.id)) == [b.id, a.id] }
    #expect(deck.isVisible && model.activeDeck == .pinboard(id: a.id))
    try await waitUntil { (try? exportNames().subtracting(before).isEmpty) == true }
}

@MainActor private func clickCard(at start: CGPoint, flags: CGEventFlags = []) async throws {
    let top = try #require(NSScreen.screens.first?.frame.maxY)
    let point = CGPoint(x: start.x, y: top - start.y)
    let previous = CGEvent(source: nil)?.location
    defer { if let previous { CGWarpMouseCursorPosition(previous) } }
    for type in [CGEventType.mouseMoved, .leftMouseDown, .leftMouseUp] {
        let event = try #require(CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: .left))
        event.flags = flags
        event.setIntegerValueField(.mouseEventClickState, value: 1)
        event.post(tap: .cghidEventTap)
        try await Task.sleep(for: .milliseconds(50))
    }
}

@MainActor private func deliverDrag(from start: CGPoint, to end: CGPoint) async throws {
    let top = try #require(NSScreen.screens.first?.frame.maxY)
    try await postMouseDrag(from: CGPoint(x: start.x, y: top - start.y),
                            to: CGPoint(x: end.x, y: top - end.y))
}

private func postMouseDrag(from start: CGPoint, to end: CGPoint) async throws {
    func post(_ type: CGEventType, at point: CGPoint) throws {
        let event = try #require(CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: .left))
        event.flags = []
        event.setIntegerValueField(.mouseEventClickState, value: 1)
        event.post(tap: .cghidEventTap)
    }
    let previous = CGEvent(source: nil)?.location
    defer { if let previous { CGWarpMouseCursorPosition(previous) } }
    try post(.mouseMoved, at: start)
    try await Task.sleep(for: .milliseconds(60))
    try post(.leftMouseDown, at: start)
    try await Task.sleep(for: .milliseconds(90))
    for step in 1...36 {
        let fraction = CGFloat(step) / 36
        let point = CGPoint(x: start.x + (end.x - start.x) * fraction, y: start.y + (end.y - start.y) * fraction)
        try post(.leftMouseDragged, at: point)
        try await Task.sleep(for: .milliseconds(20))
    }
    try post(.leftMouseUp, at: end)
    try await Task.sleep(for: .milliseconds(100))
}
