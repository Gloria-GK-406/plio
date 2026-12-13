import AppKit

/// The bottom of the panel stays fixed, so window coordinates remain stable throughout a drag.
@MainActor
class PanelResizeHandle: NSView {
    var onResize: ((CGFloat, Bool) -> Void)?
    private var topInset: CGFloat?
    private var dragged = false

    override func viewDidMoveToWindow() { cancel() }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .frameResize(position: .top, directions: .all))
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        dragged = false
        if event.clickCount == 2 {
            cancel()
            onResize?(PanelLayoutGeometry.panelHeight, true)
        } else {
            topInset = window.frame.height - event.locationInWindow.y
        }
    }

    override func mouseDragged(with event: NSEvent) {
        guard let topInset else { return }
        dragged = true
        onResize?(event.locationInWindow.y + topInset, false)
    }

    override func mouseUp(with event: NSEvent) {
        guard let topInset else { return }
        cancel()
        if dragged { onResize?(event.locationInWindow.y + topInset, true) }
    }

    func cancel() { topInset = nil }
}
