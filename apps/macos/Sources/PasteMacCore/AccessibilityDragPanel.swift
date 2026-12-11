import AppKit
import SwiftUI

@MainActor final class AccessibilityDragPanel: NSPanel {
    init(bundleURL: URL) {
        super.init(contentRect: NSRect(x: 0, y: 0, width: 320, height: 68),
                   styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        level = .floating
        hidesOnDeactivate = false
        collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        isOpaque = false
        backgroundColor = .clear
        title = "Paste 辅助功能授权"
        contentView = NSHostingView(rootView: HStack(spacing: 10) {
            HStack(spacing: 10) {
                Image(nsImage: NSWorkspace.shared.icon(forFile: bundleURL.path))
                    .resizable().frame(width: 42, height: 42)
                Text("将 Paste 拖入辅助功能列表")
                    .font(.callout.weight(.medium))
            }
            .contentShape(Rectangle())
            .onDrag { NSItemProvider(object: bundleURL as NSURL) }
            Spacer(minLength: 0)
            Button { [weak self] in self?.orderOut(nil) } label: {
                Image(systemName: "xmark").font(.caption)
            }
            .accessibilityLabel("关闭授权引导")
            .buttonStyle(.borderless)
        }
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .glassEffect(.regular, in: .rect(cornerRadius: 18)))
    }

    func position(near fallback: NSScreen?) {
        // Window bounds and owner PID are available before Accessibility is granted.
        let settingsPID = NSRunningApplication.runningApplications(
            withBundleIdentifier: "com.apple.systempreferences").first?.processIdentifier
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements],
                                                 kCGNullWindowID) as? [[String: Any]]
        let settingsWindow = windows?.first {
            ($0[kCGWindowOwnerPID as String] as? pid_t) == settingsPID &&
                ($0[kCGWindowLayer as String] as? Int) == 0
        }
        var anchor: CGRect?
        if let bounds = settingsWindow?[kCGWindowBounds as String] as? NSDictionary,
           let rect = CGRect(dictionaryRepresentation: bounds), let primary = NSScreen.screens.first {
            anchor = CGRect(x: rect.minX, y: primary.frame.maxY - rect.maxY,
                            width: rect.width, height: rect.height)
        }
        let screen = anchor.flatMap { rect in
            NSScreen.screens.first { $0.frame.contains(CGPoint(x: rect.midX, y: rect.midY)) }
        } ?? fallback ?? NSScreen.main
        guard let visible = screen?.visibleFrame else { return }
        let x = (anchor?.midX ?? visible.midX) - frame.width / 2
        let y = (anchor?.minY ?? visible.minY) - frame.height - 8
        let origin = CGPoint(x: max(visible.minX, min(x, visible.maxX - frame.width)),
                             y: max(visible.minY + 4, min(y, visible.maxY - frame.height)))
        if origin != frame.origin { setFrameOrigin(origin) }
    }
}
