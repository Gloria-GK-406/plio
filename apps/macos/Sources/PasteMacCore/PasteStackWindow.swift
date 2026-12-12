import AppKit
import OSLog
import SwiftUI

private final class StackPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init(shared: Bool) {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        title = "Paste Stack"
        setAccessibilityLabel(title)
        backgroundColor = .clear
        isOpaque = false
        animationBehavior = .none
        acceptsMouseMovedEvents = true
        isReleasedWhenClosed = false
        hasShadow = true
        level = .floating
        isFloatingPanel = true
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        sharingType = shared ? .readOnly : .none
    }
}

private final class StackHostingView: NSHostingView<PasteStackView> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

struct StackWindowPosition: Codable {
    let displayID: CGDirectDisplayID?
    let left: CGFloat
    let top: CGFloat

    init(frame: CGRect, in bounds: CGRect, displayID: CGDirectDisplayID?) {
        self.displayID = displayID
        left = frame.minX - bounds.minX
        top = bounds.maxY - frame.maxY
    }
}

@MainActor
final class PasteStackWindow {
    private let controller: PasteStackController
    private let list: StackList
    private let glass = NSGlassEffectView()
    private var panel: StackPanel?
    private let positionURL: URL
    private var position: StackWindowPosition?
    private var lastLayoutFrame: CGRect?
    private var positionChanged = false
    private var resize: Task<Void, Never>?
    private var resizeTarget: CGRect?

    init(controller: PasteStackController, images: ImageMemoryCache, positionURL: URL) {
        self.controller = controller
        self.positionURL = positionURL
        if let data = try? Data(contentsOf: positionURL) {
            position = try? JSONDecoder().decode(StackWindowPosition.self, from: data)
        }
        glass.style = .regular
        glass.cornerRadius = StackLayout.radius
        list = StackList(controller: controller, images: images)
        let hosting = StackHostingView(rootView: PasteStackView(controller: controller, list: list))
        hosting.sizingOptions = []
        glass.contentView = hosting
    }

    func show(shared: Bool) -> Bool {
        captureMove()
        let size = StackLayout.size(controller, rows: list.updateRows())
        let frame = positioned(size: size)
        // Re-enabling screen sharing after .none requires a new window.
        if panel?.sharingType != (shared ? NSWindow.SharingType.readOnly : NSWindow.SharingType.none) {
            hide()
            let next = StackPanel(shared: shared)
            next.contentView = glass
            panel = next
        }
        guard let panel else { return false }
        adjust(panel, to: frame)
        if !panel.isVisible {
            let animate = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            panel.alphaValue = animate ? 0 : 1
            panel.orderFrontRegardless()
            if animate {
                StackMotion.animate(glass, key: "transform.translation.y", from: -5, to: 0, duration: 0.2)
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.16
                    context.timingFunction = .init(name: .easeOut)
                    panel.animator().alphaValue = 1
                }
            }
        }
        lastLayoutFrame = panel.frame
        return panel.isVisible
    }

    // Keep the title under the pointer while the list grows or contracts.
    // Retarget from the current frame on a burst of copies, and yield to a drag.
    private func adjust(_ panel: NSPanel, to frame: CGRect) {
        if resizeTarget == frame { return }
        cancelResize()
        let start = panel.frame
        guard start != frame else { return }
        guard panel.isVisible, start.maxY == frame.maxY, start.minX == frame.minX,
              !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            panel.setFrame(frame, display: true)
            return
        }
        resizeTarget = frame
        let closingGap = list.closingGap && frame.height < start.height
        let delay = closingGap ? StackMotion.reflowDelay : 0
        let duration = closingGap ? StackMotion.reflowDuration : 0.19
        let began = CACurrentMediaTime() + delay
        resize = Task { [weak self, weak panel] in
            while !Task.isCancelled {
                guard let self, let panel, self.resizeTarget == frame else { return }
                if panel.frame != self.lastLayoutFrame {
                    self.cancelResize()
                    return
                }
                let t = min(1, max(0, (CACurrentMediaTime() - began) / duration))
                let height = frame.height + (start.height - frame.height) * pow(1 - t, 3)
                let next = CGRect(x: frame.minX, y: frame.maxY - height.rounded(),
                                  width: frame.width, height: height.rounded())
                if panel.frame != next { panel.setFrame(next, display: true) }
                self.lastLayoutFrame = panel.frame
                if t == 1 {
                    self.resizeTarget = nil
                    self.resize = nil
                    return
                }
                do { try await Task.sleep(for: .milliseconds(12)) } catch { return }
            }
        }
    }

    private func cancelResize() {
        resize?.cancel()
        resize = nil
        resizeTarget = nil
    }

    // A growing queue can push the panel up. Only a move outside layout changes the saved anchor.
    private func captureMove() {
        guard let panel, let lastLayoutFrame, panel.frame != lastLayoutFrame,
              let screen = panel.screen else { return }
        cancelResize()
        position = StackWindowPosition(frame: panel.frame, in: screen.visibleFrame, displayID: screen.cgDirectDisplayID)
        positionChanged = true
    }

    func hide(animated: Bool = false) {
        cancelResize()
        captureMove()
        if positionChanged, let position {
            do {
                try JSONEncoder().encode(position).write(to: positionURL, options: .atomic)
                positionChanged = false
            } catch {
                Logger.paste.error("Could not save Stack position: \(error.localizedDescription)")
            }
        }
        lastLayoutFrame = nil
        guard let closing = panel else { return }
        panel = nil
        guard animated, closing.isVisible, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            closing.orderOut(nil)
            closing.contentView = nil
            return
        }
        closing.ignoresMouseEvents = true
        StackMotion.animate(glass, key: "transform.translation.y", from: 0, to: -4, duration: 0.12)
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.12
            context.timingFunction = .init(name: .easeIn)
            closing.animator().alphaValue = 0
        } completionHandler: {
            MainActor.assumeIsolated {
                closing.orderOut(nil)
                closing.contentView = nil
            }
        }
    }

    private func positioned(size: CGSize) -> CGRect {
        let screens = NSScreen.screens
        let screen = panel?.screen
            ?? position?.displayID.flatMap { id in screens.first { $0.cgDirectDisplayID == id } }
            ?? PanelLayoutGeometry.screen(containing: NSEvent.mouseLocation, screens: screens)
        let bounds = screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1280, height: 800)
        return StackLayout.frame(size: size, in: bounds, position: position)
    }

    isolated deinit { hide() }
}

enum StackLayout {
    static let radius: CGFloat = 26
    static let header: CGFloat = 52
    static let width: CGFloat = 316
    static let minRowHeight: CGFloat = 42
    static let maxRowsHeight: CGFloat = 353
    static let notice: CGFloat = 27
    static let controls: CGFloat = 36
    static let inset: CGFloat = 10
    static let gap: CGFloat = 7

    static var listWidth: CGFloat { width - 2 * inset }

    static func frame(size: CGSize, in bounds: CGRect, position: StackWindowPosition?) -> CGRect {
        let x = bounds.minX + (position?.left ?? bounds.width - size.width - 20)
        let top = bounds.maxY - (position?.top ?? 20)
        return CGRect(x: max(bounds.minX, min(x, bounds.maxX - size.width)),
                      y: max(bounds.minY, min(top, bounds.maxY) - size.height), width: size.width, height: size.height)
    }

    @MainActor static func size(_ controller: PasteStackController, rows: CGFloat) -> CGSize {
        let session = controller.session
        var height = inset + header + max(minRowHeight, min(maxRowsHeight, rows))
        if session.entries.isEmpty { return CGSize(width: width, height: height) }
        if session.notice != nil { height += notice }
        if controller.manualReason != nil { height += controls }
        return CGSize(width: width, height: height)
    }
}

/// Only the title is a window drag surface. List drags belong to the scroll view.
struct StackTitleDragArea: NSViewRepresentable {
    final class TitleView: NSView {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) { window?.performDrag(with: event) }
    }

    func makeNSView(context: Context) -> TitleView { TitleView() }
    func updateNSView(_ nsView: TitleView, context: Context) {}
}
