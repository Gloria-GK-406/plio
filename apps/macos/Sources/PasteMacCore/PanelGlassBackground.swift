import AppKit
import Combine
import SwiftUI

private extension EnvironmentValues {
    @Entry var panelGlassFocusDifference = 0.0
}

struct PanelGlassBackground<Outline: Shape>: View {
    let shape: Outline
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.panelGlassFocusDifference) private var focusDifference

    var body: some View {
        Color.clear
            .glassEffect(.regular, in: shape)
            .brightness(focusDifference * (colorScheme == .dark ? 0.025 : 0.067))
            .background {
                shape.stroke(.black.opacity(0.22), lineWidth: 3)
                    .blur(radius: 4)
                    .offset(y: 3)
            }
            .overlay { shape.stroke(.primary.opacity(0.12), lineWidth: 0.75) }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

// Non-key windows draw regular glass dimmer. A detached toast uses the active deck's appearance.
struct PanelGlassWindowAppearance: ViewModifier {
    weak var window: NSWindow?
    weak var deck: NSWindow?
    @State private var focusDifference = 0.0

    func body(content: Content) -> some View {
        content
            .environment(\.panelGlassFocusDifference, focusDifference)
            .onAppear { updateAppearance() }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)
                .merge(with: NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification),
                       NotificationCenter.default.publisher(for: NSWindow.didChangeOcclusionStateNotification, object: deck))) { _ in
                updateAppearance()
            }
    }

    private func updateAppearance() {
        let deckIsActive = deck?.isVisible != true || deck?.isKeyWindow == true
        focusDifference = (deckIsActive ? 1 : 0) - (window?.isKeyWindow == true ? 1 : 0)
    }
}
