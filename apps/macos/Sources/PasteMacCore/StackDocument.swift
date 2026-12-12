import AppKit
import PasteCoreBridge

@MainActor
struct StackExport {
    let id: UInt64
    let payload: PasteboardPayload?
    var reordered = false

    var canExport: Bool { payload?.items.isEmpty == false }

    func finish(_ operation: NSDragOperation, in session: PasteStackSession) {
        guard !reordered, operation.contains(.copy), canExport else { return }
        payload?.handedToReceiver()
        session.remove(id)
    }
}

/// The private drag type is only a routing hint. Internal moves require our
/// own source object and the exact occurrence that started the drag.
final class StackDocument: NSView, NSDraggingSource {
    private static let marker = NSPasteboard.PasteboardType("com.paste.app.stack-entry")
    let controller: PasteStackController
    var rows = [StackRow]()
    private var down: (row: StackRow, event: NSEvent)?
    private var preparing: Task<Void, Never>?
    private var active: StackExport?
    private let insertion = NSView()
    private let removeButton = NSButton()
    private var tracking: NSTrackingArea?
    private(set) var hoveredID: UInt64?
    override var isFlipped: Bool { true }

    init(controller: PasteStackController) {
        self.controller = controller
        super.init(frame: .zero)
        wantsLayer = true
        clipsToBounds = false
        insertion.wantsLayer = true
        insertion.layer?.backgroundColor = NSColor.controlAccentColor.cgColor
        insertion.layer?.cornerRadius = 1
        removeButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "移除")
        removeButton.symbolConfiguration = .init(pointSize: 9, weight: .semibold)
        removeButton.title = ""
        removeButton.isBordered = false
        removeButton.bezelStyle = .circular
        removeButton.imagePosition = .imageOnly
        removeButton.contentTintColor = .white
        removeButton.wantsLayer = true
        removeButton.layer?.cornerRadius = 10
        removeButton.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.67).cgColor
        removeButton.target = self
        removeButton.action = #selector(removeEntry)
        removeButton.refusesFirstResponder = true
        removeButton.toolTip = "从队列移除"
        removeButton.isHidden = true
        addSubview(removeButton)
        registerForDraggedTypes([Self.marker])
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    // One button for the entire document. Multiple copies of the same card
    // have distinct occurrence IDs, and only one can own the hover target.
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let next = NSTrackingArea(rect: .zero,
                                  options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
                                  owner: self)
        tracking = next
        addTrackingArea(next)
        refreshHover()
    }

    override func mouseEntered(with event: NSEvent) { mouseMoved(with: event) }
    override func mouseMoved(with event: NSEvent) {
        hover(at: convert(event.locationInWindow, from: nil))
    }
    override func mouseExited(with event: NSEvent) { hover(at: nil) }

    func refreshHover() {
        hover(at: window.map { convert($0.mouseLocationOutsideOfEventStream, from: nil) })
    }

    func hover(at point: CGPoint?) {
        guard let point, active == nil, controller.session.delivery == nil,
              visibleRect.contains(point), let row = rows.first(where: { $0.frame.contains(point) }), !row.isReflowing else {
            hoveredID = nil
            removeButton.isHidden = true
            return
        }
        let frame = CGRect(x: row.frame.maxX - 26, y: row.frame.minY + 6, width: 20, height: 20)
        if hoveredID == row.id, removeButton.frame == frame { return }
        hoveredID = row.id
        removeButton.frame = frame
        removeButton.isHidden = false
    }

    func addRow(_ row: StackRow) {
        addSubview(row, positioned: .below, relativeTo: removeButton)
    }

    @objc private func removeEntry() {
        guard let hoveredID else { return }
        controller.session.remove(hoveredID)
    }

    func press(_ row: StackRow, event: NSEvent) {
        releasePress()
        guard controller.session.delivery == nil else { return }
        down = (row, event)
    }

    func releasePress() {
        refreshHover()
        down = nil
        preparing?.cancel()
        preparing = nil
    }

    func drag(_ event: NSEvent) {
        guard let down, preparing == nil, active == nil else { return }
        let a = down.event.locationInWindow, b = event.locationInWindow
        guard hypot(b.x - a.x, b.y - a.y) >= 4 else { return }
        let id = down.row.id
        let card = down.row.card
        let plain = controller.session.plain
        preparing = Task { [weak self, engine = controller.engine] in
            var export: PasteboardPayload?
            if let card, let detail = try? await engine.readDetail(id: card.id) {
                export = try? await PasteExecutor.representations(of: detail, plain: plain, forDrag: true)
            }
            if let card, export != nil {
                let live = try? await engine.readLiveIDs([card.id])
                if live?.contains(card.id) != true { export = nil }
            }
            guard !Task.isCancelled, let self, let press = self.down, press.row.id == id,
                  self.window?.isVisible == true, controller.session.delivery == nil,
                  controller.session.entries.contains(where: { $0.id == id && $0.card?.id == card?.id })
            else { return }
            startDrag(row: press.row, event: press.event, export: export)
        }
    }

    private func startDrag(row: StackRow, event: NSEvent, export: PasteboardPayload?) {
        active = StackExport(id: row.id, payload: export)
        hover(at: nil)
        down = nil
        preparing = nil
        var items = export?.items ?? []
        if items.isEmpty { items = [NSPasteboardItem()] }
        items[0].setData(Data(), forType: Self.marker)
        let point = convert(event.locationInWindow, from: nil)
        let icon = NSImage(systemSymbolName: row.card?.kind.symbolName ?? "square.stack", accessibilityDescription: nil)
        let drag = items.map { writer in
            let item = NSDraggingItem(pasteboardWriter: writer)
            item.setDraggingFrame(CGRect(x: point.x - 14, y: point.y - 14, width: 28, height: 28), contents: icon)
            return item
        }
        row.alphaValue = 0.45
        beginDraggingSession(with: drag, event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession,
                         sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        if context == .withinApplication { return .move }
        return active?.canExport == true ? .copy : []
    }

    private func target(_ info: NSDraggingInfo) -> (source: Int, destination: Int)? {
        guard info.draggingSource as? StackDocument === self, controller.session.delivery == nil,
              let source = rows.firstIndex(where: { $0.id == active?.id }) else { return nil }
        let y = convert(info.draggingLocation, from: nil).y
        return (source, StackMotion.destination(at: y, frames: rows.map(\.frame), source: source))
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { draggingUpdated(sender) }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard let (source, destination) = target(sender) else { return [] }
        if let event = NSApp.currentEvent { autoscroll(with: event) }
        let frame = rows[destination].frame
        let y = destination > source ? frame.maxY + StackLayout.gap / 2 : frame.minY - StackLayout.gap / 2
        insertion.frame = CGRect(x: 6, y: min(bounds.height - 2, max(0, y - 1)), width: bounds.width - 12, height: 2)
        if insertion.superview == nil { addSubview(insertion) }
        insertion.isHidden = source == destination
        return .move
    }

    override func draggingExited(_ sender: NSDraggingInfo?) { insertion.removeFromSuperview() }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let (_, destination) = target(sender), let draggingID = active?.id else { return false }
        active?.reordered = true
        insertion.removeFromSuperview()
        controller.session.move(draggingID, to: destination)
        return true
    }

    func draggingSession(_ session: NSDraggingSession, endedAt point: NSPoint, operation: NSDragOperation) {
        insertion.removeFromSuperview()
        guard let active else { return }
        rows.first { $0.id == active.id }?.alphaValue = 1
        self.active = nil
        active.finish(operation, in: controller.session)
        refreshHover()
    }

    isolated deinit { preparing?.cancel() }
}
