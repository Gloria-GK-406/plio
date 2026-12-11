import AppKit
import PasteCoreBridge
import ScreenCaptureKit
import Testing
@testable import PasteMacCore

// Run alone on an unlocked desktop. The capture includes only this process's fixture windows.
@Test(.enabled(if: ProcessInfo.processInfo.environment["PASTE_NATIVE_GLASS_TEST"] == "1"))
@MainActor func previewAndNoticesMatchDeckGlassOnTheSameBackdrop() async throws {
    _ = NSApplication.shared
    let originalAppearance = NSApp.appearance
    defer { NSApp.appearance = originalAppearance }
    let store = try TestStore()
    defer { try? store.remove() }
    _ = try store.engine.ingest(snapshot: .init(sourceAppId: "test.fixture", sourceAppName: "Notes", text: "Glass sample"))
    let source = PasteEngineBackend(engine: store.engine, dataDirectory: store.dir)
    let model = PanelViewModel(dataSource: source, appIcons: AppIconCache(dataDirectory: store.dir)) { _, _, _ in .pasted }
    let deck = PastePanelController(viewModel: model)
    deck.show()
    defer { deck.hide(animated: false) }
    try await waitUntil { model.isCurrentPageReady && model.cards.count == 1 }
    let panel = try #require(deck.searchField.window)
    let screen = try #require(panel.screen)

    let backdrop = NSPanel(contentRect: screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
    backdrop.level = .init(rawValue: panel.level.rawValue - 1)
    backdrop.hasShadow = false
    backdrop.orderFrontRegardless()
    defer { backdrop.orderOut(nil) }
    model.dispatch(.requestPreview(cardID: nil))
    let preview = deck.preview.panelForTesting
    #expect(panel.isKeyWindow && !preview.isKeyWindow)

    var activeWhite: [CGFloat] = []
    let fixtures: [(NSAppearance.Name, NSColor, NSWindow?, HUDNotice)] = [
        (.aqua, .white, panel, .accessibilityFallback),
        (.aqua, .white, preview, .missingFiles),
        (.aqua, NSColor(srgbRed: 0.40, green: 0.64, blue: 0.80, alpha: 1), panel, .accessibilityFallback),
        (.darkAqua, NSColor(white: 0.12, alpha: 1), panel, .noPlainText),
        (.aqua, .white, nil, .accessibilityFallback)
    ]
    for (appearance, background, keyWindow, notice) in fixtures {
        NSApp.appearance = NSAppearance(named: appearance)
        backdrop.backgroundColor = background
        if let keyWindow { keyWindow.makeKey() } else { deck.hide(animated: false) }
        deck.showHUD(notice)
        let hud = try #require(NSApp.windows.first { $0.isVisible && $0.frame == deck.hudFrame })
        #expect(!hud.isKeyWindow)
        try await Task.sleep(for: .milliseconds(500))
        let content = try await SCShareableContent.currentProcess
        let displayID = try #require(screen.deviceDescription[.init("NSScreenNumber")] as? NSNumber)
        let display = try #require(content.displays.first { $0.displayID == displayID.uint32Value })
        let ids = [panel, preview, backdrop, hud].filter(\.isVisible).map(\.windowNumber)
        let windows = content.windows.filter { ids.contains(Int($0.windowID)) }
        try #require(windows.count == ids.count)
        let filter = SCContentFilter(display: display, including: windows)
        let config = SCStreamConfiguration()
        config.width = Int(screen.frame.width)
        config.height = Int(screen.frame.height)
        config.showsCursor = false
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        let pixels = NSBitmapImageRep(cgImage: image)
        func sample(_ x: CGFloat, _ y: CGFloat) throws -> [CGFloat] {
            let pixel = pixels.colorAt(x: Int(x - screen.frame.minX), y: Int(screen.frame.maxY - y))
            let color = try #require(pixel?.usingColorSpace(.sRGB))
            return [color.redComponent, color.greenComponent, color.blueComponent]
        }
        // Empty deck space to the right of the single card and empty space in the preview header.
        let referenceRGB: [CGFloat]
        if panel.isVisible {
            referenceRGB = try sample(panel.frame.maxX - 80, panel.frame.minY + 100)
            if activeWhite.isEmpty { activeWhite = referenceRGB }
            let previewRGB = try sample(preview.frame.midX, preview.frame.maxY - PreviewPopoverGeometry.shadowInsetTop - PreviewPopoverGeometry.headerHeight / 2)
            for (a, b) in zip(referenceRGB, previewRGB) { #expect(abs(a - b) <= 5.0 / 255.0) }
        } else {
            try #require(activeWhite.count == 3)
            referenceRGB = activeWhite
        }
        let hudRGB = try sample(hud.frame.midX, hud.frame.maxY - 12)
        for (a, b) in zip(referenceRGB, hudRGB) { #expect(abs(a - b) <= 5.0 / 255.0) }
    }
}
