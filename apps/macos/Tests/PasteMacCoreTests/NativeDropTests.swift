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
    let deck = PastePanelController(viewModel: vm)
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
        } else {
            #expect(item.string(forType: .fileURL) == file.absoluteString)
        }
        #expect(!vm.focusState.isVisible)
        #expect(NSPasteboard.general.changeCount == boardVersion)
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
