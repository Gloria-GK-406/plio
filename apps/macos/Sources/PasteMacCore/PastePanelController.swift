import AppKit
import Carbon.HIToolbox
import SwiftUI

public enum PanelLayoutGeometry {
    public static let panelHeight: CGFloat = 278
    public static let horizontalInset: CGFloat = 24
    public static let bottomMargin: CGFloat = 14
    public static let maxPanelWidth: CGFloat = 1360
    public static let hudGapAbovePanel: CGFloat = 12
    public static let hudWindowLevel = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue + 1)

    public static func screen(containing point: CGPoint, screens: [NSScreen]) -> NSScreen? {
        screens.first { $0.frame.contains(point) } ?? screens.first
    }

    public static func panelFrame(for visibleFrame: CGRect) -> CGRect {
        let availableWidth = max(320, visibleFrame.width - horizontalInset * 2)
        let width = min(availableWidth, maxPanelWidth)
        let originX = visibleFrame.midX - width / 2
        let originY = visibleFrame.minY + bottomMargin
        return CGRect(x: originX.rounded(), y: originY.rounded(), width: width.rounded(), height: panelHeight)
    }

    public static func hudFrame(
        for visibleFrame: CGRect,
        size: CGSize,
        avoidingPanelFrame panelFrame: CGRect? = nil
    ) -> CGRect {
        let centerX = panelFrame?.midX ?? visibleFrame.midX
        let minX = visibleFrame.minX + 12
        let maxX = max(minX, visibleFrame.maxX - size.width - 12)
        let originX = min(max(centerX - size.width / 2, minX), maxX)
        let originY: CGFloat
        if let panelFrame {
            originY = min(panelFrame.maxY + hudGapAbovePanel, visibleFrame.maxY - size.height - 12)
        } else {
            originY = visibleFrame.minY + 42
        }
        return CGRect(x: originX.rounded(), y: originY.rounded(), width: size.width, height: size.height)
    }
}

@MainActor
public final class PastePanelController {
    public let viewModel: PanelViewModel
    private let panel: PasteNonActivatingPanel
    private let searchFieldBridge = SearchFieldBridge()
    private let hudController = PasteHUDController()
    private var outsideClickMonitor: Any?
    private var hideAnimationGeneration: UInt64 = 0

    public init(viewModel: PanelViewModel) {
        self.viewModel = viewModel
        panel = PasteNonActivatingPanel(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: PanelLayoutGeometry.panelHeight)
        )
        let glassView = NSGlassEffectView()
        glassView.style = .regular
        glassView.cornerRadius = 26
        let hosting = NSHostingView(rootView: GlassDeckView(viewModel: viewModel, fieldBridge: searchFieldBridge))
        hosting.translatesAutoresizingMaskIntoConstraints = false
        glassView.contentView = hosting
        panel.contentView = glassView

        panel.onCommandKey = { [weak self] event in
            self?.handleCommandKey(event) ?? false
        }
        panel.onKeyDown = { [weak self] event in
            self?.handlePanelKeyDown(event) ?? false
        }
        viewModel.onDismissPanel = { [weak self] in
            self?.hide(animated: false)
        }
        viewModel.onShowHUD = { [weak self] notice in
            self?.showHUD(notice)
        }
    }

    public var isVisible: Bool { panel.isVisible }
    var isHUDVisible: Bool { hudController.isVisible }
    var panelWindowLevel: NSWindow.Level { panel.level }
    var hudWindowLevel: NSWindow.Level { hudController.windowLevel }
    var panelFrame: CGRect { panel.frame }
    var hudFrame: CGRect { hudController.frame }
    var searchField: FocusableSearchTextField { searchFieldBridge.field }

    public func toggle() {
        if isVisible {
            viewModel.dispatch(.close)
        } else {
            show()
        }
    }

    public func show() {
        hideAnimationGeneration &+= 1
        let activeScreen = PanelLayoutGeometry.screen(containing: NSEvent.mouseLocation, screens: NSScreen.screens)
            ?? NSScreen.main
            ?? NSScreen.screens.first
        let targetFrame = PanelLayoutGeometry.panelFrame(for: activeScreen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800))

        viewModel.openPanel()
        installOutsideClickMonitor()

        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if reduceMotion {
            panel.setFrame(targetFrame, display: true)
            panel.contentView?.layoutSubtreeIfNeeded()
            panel.alphaValue = 1
            panel.orderFrontRegardless()
            panel.makeKey()
            repositionLiveHUDIfNeeded(on: activeScreen, panelFrame: targetFrame)
            return
        }

        let startFrame = targetFrame.offsetBy(dx: 0, dy: -16)
        panel.setFrame(startFrame, display: false)
        panel.contentView?.layoutSubtreeIfNeeded()
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        panel.makeKey()
        repositionLiveHUDIfNeeded(on: activeScreen, panelFrame: targetFrame)

        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.18
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().setFrame(targetFrame, display: true)
            panel.animator().alphaValue = 1
        }
    }

    private func repositionLiveHUDIfNeeded(on screen: NSScreen?, panelFrame: CGRect) {
        guard hudController.isVisible else { return }
        hudController.reposition(on: screen, avoidingPanelFrame: panelFrame)
    }

    public func hide(animated: Bool = true) {
        removeOutsideClickMonitor()
        searchFieldBridge.resignFocus(in: panel)
        viewModel.closePanel()
        guard panel.isVisible else { return }

        hideAnimationGeneration &+= 1
        let generation = hideAnimationGeneration
        let reduceMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        guard animated, !reduceMotion else {
            panel.orderOut(nil)
            panel.alphaValue = 1
            return
        }

        let endFrame = panel.frame.offsetBy(dx: 0, dy: -12)
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.12
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().setFrame(endFrame, display: true)
            panel.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.hideAnimationGeneration == generation else { return }
                self.panel.orderOut(nil)
                self.panel.alphaValue = 1
            }
        })
    }

    public func showHUD(_ notice: HUDNotice) {
        let activeScreen = panel.isVisible
            ? (panel.screen ?? PanelLayoutGeometry.screen(containing: panel.frame.origin, screens: NSScreen.screens))
            : PanelLayoutGeometry.screen(containing: NSEvent.mouseLocation, screens: NSScreen.screens)
        let targetScreen = activeScreen ?? NSScreen.main ?? NSScreen.screens.first
        hudController.show(notice, on: targetScreen, avoidingPanelFrame: panel.isVisible ? panel.frame : nil)
    }

    func handlePanelKeyDownForTesting(_ event: NSEvent) -> Bool {
        handlePanelKeyDown(event)
    }

    private func installOutsideClickMonitor() {
        removeOutsideClickMonitor()
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.panel.isVisible else { return }
                let point = NSEvent.mouseLocation
                if !self.panel.frame.contains(point) {
                    self.hide(animated: true)
                }
            }
        }
    }

    private func removeOutsideClickMonitor() {
        if let monitor = outsideClickMonitor {
            NSEvent.removeMonitor(monitor)
            outsideClickMonitor = nil
        }
    }

    private func handleCommandKey(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard flags.contains(.command), !flags.contains(.control), !flags.contains(.option) else {
            return false
        }
        if let slot = Self.quickPasteSlot(for: event.keyCode) {
            viewModel.dispatch(.quickPaste(slot: slot, plainText: flags.contains(.shift)))
            return true
        }
        if event.keyCode == UInt16(kVK_ANSI_F), !flags.contains(.shift) {
            if case .browsing = viewModel.focusState {
                viewModel.dispatch(.activateSearch(initialText: nil))
                searchFieldBridge.focus(in: panel)
            }
            return true
        }
        return false
    }

    private func handlePanelKeyDown(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        switch viewModel.focusState {
        case .previewing:
            if event.keyCode == UInt16(kVK_Escape) || event.keyCode == UInt16(kVK_Space) {
                viewModel.dispatch(.closePreview)
                return true
            }
            return false
        case .browsing:
            return handleBrowsingKey(event, flags: flags)
        case .searching:
            if event.keyCode == UInt16(kVK_Escape) {
                viewModel.dispatch(.escape(hasMarkedText: false))
                return true
            }
            return false
        case .hidden:
            return false
        }
    }

    private func handleBrowsingKey(_ event: NSEvent, flags: NSEvent.ModifierFlags) -> Bool {
        switch event.keyCode {
        case UInt16(kVK_LeftArrow):
            viewModel.dispatch(.moveSelection(delta: -1))
            return true
        case UInt16(kVK_RightArrow):
            viewModel.dispatch(.moveSelection(delta: 1))
            return true
        case UInt16(kVK_Return), UInt16(kVK_ANSI_KeypadEnter):
            viewModel.dispatch(.confirmPrimary(plainText: flags.contains(.shift), hasMarkedText: false))
            return true
        case UInt16(kVK_Space):
            viewModel.dispatch(.requestPreview(cardID: nil))
            return true
        case UInt16(kVK_Delete), UInt16(kVK_ForwardDelete):
            viewModel.dispatch(.deleteCard(cardID: nil))
            return true
        case UInt16(kVK_Escape):
            hide(animated: true)
            return true
        default:
            if Self.printableSearchCharacter(from: event, flags: flags) != nil {
                viewModel.dispatch(.activateSearch(initialText: nil))
                return searchFieldBridge.focusAndForward(event: event, in: panel)
            }
            return false
        }
    }

    nonisolated private static let digitKeySlots: [Int: Int] = [
        kVK_ANSI_1: 1, kVK_ANSI_2: 2, kVK_ANSI_3: 3,
        kVK_ANSI_4: 4, kVK_ANSI_5: 5, kVK_ANSI_6: 6,
        kVK_ANSI_7: 7, kVK_ANSI_8: 8, kVK_ANSI_9: 9
    ]

    nonisolated static func quickPasteSlot(for keyCode: UInt16) -> Int? {
        digitKeySlots[Int(keyCode)]
    }

    static func printableSearchCharacter(from event: NSEvent, flags: NSEvent.ModifierFlags) -> String? {
        guard !flags.contains(.command), !flags.contains(.control),
              let chars = event.characters, !chars.isEmpty else { return nil }
        let scalars = chars.unicodeScalars
        guard scalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) && !CharacterSet.whitespacesAndNewlines.contains($0) }) else {
            return nil
        }
        return chars
    }

    isolated deinit {
        removeOutsideClickMonitor()
    }
}

@MainActor
final class PasteNonActivatingPanel: NSPanel {
    var onCommandKey: ((NSEvent) -> Bool)?
    var onKeyDown: ((NSEvent) -> Bool)?

    init(contentRect: NSRect) {
        super.init(
            contentRect: contentRect,
            styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        level = .popUpMenu
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .transient]
        hidesOnDeactivate = false
        isFloatingPanel = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        isMovable = false
        animationBehavior = .none
    }

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if onCommandKey?(event) == true { return true }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if onKeyDown?(event) == true { return }
        super.keyDown(with: event)
    }
}

@MainActor
private final class PasteHUDController {
    private let panel: NSPanel
    private var dismissTask: Task<Void, Never>?

    init() {
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 340, height: 42),
            styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.level = PanelLayoutGeometry.hudWindowLevel
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .transient]
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
    }

    var isVisible: Bool { panel.isVisible }
    var windowLevel: NSWindow.Level { panel.level }
    var frame: CGRect { panel.frame }

    func reposition(on screen: NSScreen?, avoidingPanelFrame panelFrame: CGRect?) {
        guard panel.isVisible else { return }
        let visibleFrame = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        panel.setFrame(
            PanelLayoutGeometry.hudFrame(for: visibleFrame, size: panel.frame.size, avoidingPanelFrame: panelFrame),
            display: true
        )
        panel.orderFrontRegardless()
    }

    func show(_ notice: HUDNotice, on screen: NSScreen?, avoidingPanelFrame panelFrame: CGRect? = nil) {
        dismissTask?.cancel()
        let content = HUDToastView(notice: notice) { [weak self] in
            if let url = notice.actionURL {
                NSWorkspace.shared.open(url)
            }
            self?.dismiss()
        }
        let hosting = NSHostingView(rootView: content)
        let fittingSize = hosting.fittingSize
        let width = max(220, min(520, fittingSize.width + 8))
        let height = max(38, fittingSize.height)

        let glass = NSGlassEffectView()
        glass.style = .regular
        glass.cornerRadius = height / 2
        glass.contentView = hosting
        panel.contentView = glass

        let visibleFrame = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        panel.setFrame(
            PanelLayoutGeometry.hudFrame(for: visibleFrame, size: CGSize(width: width, height: height), avoidingPanelFrame: panelFrame),
            display: true
        )
        panel.orderFrontRegardless()

        dismissTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(4.5)) } catch { return }
            self?.dismiss()
        }
    }

    func dismiss() {
        dismissTask?.cancel()
        dismissTask = nil
        panel.orderOut(nil)
    }
}

private struct HUDToastView: View {
    let notice: HUDNotice
    let onAction: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: notice.actionURL != nil ? "hand.raised.circle.fill" : "exclamationmark.triangle.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(notice.actionURL != nil ? Color.accentColor : .orange)

            Text(notice.message)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.primary)
                .lineLimit(1)

            if let actionTitle = notice.actionTitle {
                Button(actionTitle, action: onAction)
                    .buttonStyle(.plain)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 3)
                    .background(Color.accentColor.opacity(0.16), in: Capsule())
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .contentShape(Capsule())
        .onTapGesture {
            if notice.actionURL != nil { onAction() }
        }
    }
}
