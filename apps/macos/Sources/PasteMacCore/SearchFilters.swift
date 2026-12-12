import AppKit
import PasteCoreBridge
import SwiftUI

@MainActor extension SearchToken {
    func board(in model: PanelViewModel) -> Pinboard? {
        guard let boardID else { return nil }
        return model.pinboards.first { $0.id == boardID }
    }
}

struct SearchFilterIcon: View {
    let token: SearchToken
    let model: PanelViewModel
    @State private var appIcon: NSImage?

    var body: some View {
        switch token {
        case .pinboard:
            if let board = token.board(in: model) { PinboardDot(color: board.color) }
        case let .kind(kind):
            Image(systemName: kind.symbolName)
        case let .sourceApp(id, _):
            Group {
                if let icon = appIcon ?? model.imageCache.cachedOrLiveAppIcon(bundleID: id) {
                    Image(nsImage: icon).resizable().scaledToFit()
                } else {
                    Image(systemName: "app")
                }
            }
            .task(id: "\(id)-\(model.iconRevision)") {
                appIcon = await model.imageCache.loadAppIcon(bundleID: id, diskCache: model.appIcons)
            }
        }
    }
}

// A regular SwiftUI popover activates Paste on the first click, invalidating
// the original paste target. Keep the field editor in the nonactivating deck.
struct FilterPanelAnchor: NSViewRepresentable {
    let model: PanelViewModel
    @Binding var isPresented: Bool

    func makeNSView(context: Context) -> Anchor { Anchor() }

    func updateNSView(_ anchor: Anchor, context: Context) {
        if isPresented {
            anchor.show(model: model) { isPresented = false }
        } else {
            anchor.dismiss()
        }
    }

    static func dismantleNSView(_ anchor: Anchor, coordinator: ()) { anchor.dismiss() }

    final class Anchor: NSView {
        private(set) var panel: NSPanel?
        private var clicks: Any?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            if newWindow !== window { dismiss() }
            super.viewWillMove(toWindow: newWindow)
        }

        func show(model: PanelViewModel, onClickOutside: @escaping @MainActor () -> Void) {
            guard let deck = window, panel == nil else { return }
            let child = NSPanel(contentRect: .zero, styleMask: [.nonactivatingPanel, .borderless],
                                backing: .buffered, defer: false)
            child.level = deck.level
            child.sharingType = deck.sharingType
            child.hidesOnDeactivate = false
            child.isOpaque = false
            child.backgroundColor = .clear
            child.hasShadow = true
            child.isMovable = false
            child.animationBehavior = .utilityWindow
            panel = child
            let host = NSHostingView(rootView: SearchFilterPicker(model: model)
                .padding(.bottom, 10)
                .glassEffect(.regular, in: FilterBubble())
                .onGeometryChange(for: CGSize.self) { $0.size } action: { [weak self] size in
                    self?.position(size)
                })
            host.sizingOptions = []
            child.contentView = host
            position(host.fittingSize)
            deck.addChildWindow(child, ordered: .above)
            child.orderFrontRegardless()
            clicks = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
                MainActor.assumeIsolated {
                    guard let self, event.window === self.window else { return }
                    if !self.bounds.contains(self.convert(event.locationInWindow, from: nil)) { onClickOutside() }
                }
                return event
            }
        }

        private func position(_ size: CGSize) {
            guard let deck = window, let panel, size.width > 0, size.height > 0 else { return }
            let button = deck.convertToScreen(convert(bounds, to: nil))
            let x = min(max(deck.frame.minX, button.midX - size.width / 2), deck.frame.maxX - size.width)
            panel.setFrame(CGRect(x: x, y: button.maxY + 5, width: size.width, height: size.height), display: true)
        }

        func dismiss() {
            if let clicks { NSEvent.removeMonitor(clicks) }
            clicks = nil
            guard let panel else { return }
            panel.parent?.removeChildWindow(panel)
            panel.orderOut(nil)
            self.panel = nil
        }
    }
}

private struct FilterBubble: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path(roundedRect: rect.insetBy(dx: 0, dy: 5).offsetBy(dx: 0, dy: -5), cornerRadius: 22)
        let y = rect.maxY - 10
        path.move(to: CGPoint(x: rect.midX - 12, y: y))
        path.addLine(to: CGPoint(x: rect.midX - 2, y: y + 9))
        path.addQuadCurve(to: CGPoint(x: rect.midX + 2, y: y + 9), control: CGPoint(x: rect.midX, y: y + 11))
        path.addLine(to: CGPoint(x: rect.midX + 12, y: y))
        path.closeSubpath()
        return path
    }
}

struct SearchFilterPicker: View {
    let model: PanelViewModel
    @State private var showAllApps = false
    private let columns = Array(repeating: GridItem(.flexible(), spacing: 6), count: 3)

    var body: some View {
        let apps = model.sourceApps.filter { !$0.id.isEmpty && !$0.name.isEmpty }
        let boards = model.pinboards
        let showMore = !showAllApps && apps.count > 8
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                section("类型", tokens: ItemKind.allKinds.map(SearchToken.kind))
                if !apps.isEmpty {
                    section("应用", tokens: apps.prefix(showMore ? 8 : apps.count).map {
                        .sourceApp(id: $0.id, name: $0.name)
                    }, showMore: showMore)
                }
                if !boards.isEmpty {
                    section("分组", tokens: boards.map { .pinboard(id: $0.id, name: $0.name) })
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(width: 440)
        .frame(maxHeight: 404)
        .fixedSize(horizontal: false, vertical: true)
    }

    private func section(_ title: String, tokens: [SearchToken], showMore: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(title).font(.system(size: 11.5, weight: .semibold)).foregroundStyle(.secondary)
            LazyVGrid(columns: columns, spacing: 8) {
                ForEach(tokens) { token in
                    let selected = model.focusState.searchState?.tokens.contains { $0.id == token.id } == true
                    Button {
                        model.dispatch(.toggleFilter(token))
                    } label: {
                        HStack(spacing: 6) {
                            SearchFilterIcon(token: token, model: model).frame(width: 14, height: 14)
                            Text(token.displayTitle).lineLimit(1)
                        }
                    }
                    .buttonStyle(FilterButtonStyle(selected: selected))
                    .accessibilityLabel("\(title) \(token.displayTitle)")
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .help(token.displayTitle)
                }
                if showMore {
                    Button("更多", systemImage: "chevron.down.circle") { showAllApps = true }
                        .buttonStyle(FilterButtonStyle(selected: false))
                }
            }
        }
    }
}

private struct FilterButtonStyle: ButtonStyle {
    let selected: Bool
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .regular))
            .foregroundStyle(selected ? .white : Color.primary.opacity(0.85))
            .padding(.horizontal, 11)
            .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
            .background(selected ? Color.accentColor : Color.primary.opacity(hovered ? 0.11 : 0.055), in: Capsule())
            .opacity(configuration.isPressed ? 0.75 : 1)
            .contentShape(Capsule())
            .onHover { hovered = $0 }
    }
}

struct SearchShortcuts: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let model: PanelViewModel
    let onReturn: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onReturn) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 14))
                    .frame(width: 28, height: 28).contentShape(Circle())
            }
            .accessibilityLabel("返回剪贴板历史")
            .help("返回剪贴板历史")

            if !model.pinboards.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    let highlighted = model.highlightedBoardIDs
                    HStack(spacing: 8) {
                        ForEach(model.pinboards, id: \.id) { board in
                            shortcut(board, highlighted: highlighted.contains(board.id))
                                .trackBoardHover(board, model: model)
                        }
                    }
                }
                .frame(maxWidth: min(172, CGFloat(model.pinboards.count) * 36 - 8))
                .frame(height: 28)
            }
        }
        .buttonStyle(.plain)
    }

    private func shortcut(_ board: Pinboard, highlighted: Bool) -> some View {
        let selected = model.focusState.searchState?.boardToken?.boardID == board.id
        return Button {
            model.dispatch(.toggleFilter(.pinboard(id: board.id, name: board.name)))
        } label: {
            PinboardDot(color: board.color, highlighted: highlighted && !selected)
                .frame(width: 18, height: 18)
                .overlay { if selected { Circle().strokeBorder(board.color.tint, lineWidth: 1.5) } }
                .frame(width: 28, height: 28).contentShape(Circle())
        }
        .scaleEffect(model.dragCoordinator.recentlyDroppedPinboardID == board.id && !reduceMotion ? 1.12 : 1)
        .animation(reduceMotion ? nil : .spring(duration: 0.22, bounce: 0.2), value: model.dragCoordinator.recentlyDroppedPinboardID)
        .accessibilityLabel("筛选分组 \(board.name)")
        .accessibilityAddTraits(selected ? .isSelected : [])
        .help(board.name)
    }
}
