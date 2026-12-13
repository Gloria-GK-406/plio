import AppKit
import PasteCoreBridge
import SwiftUI

extension PinboardColor {
    var tint: Color {
        switch self {
        case .red: .red
        case .orange: .orange
        case .yellow: .yellow
        case .green: .green
        case .teal: .teal
        case .blue: .blue
        case .purple: .purple
        case .pink: .pink
        case .gray: .gray
        }
    }

    var label: String {
        switch self {
        case .red: "红色"
        case .orange: "橙色"
        case .yellow: "黄色"
        case .green: "绿色"
        case .teal: "青色"
        case .blue: "蓝色"
        case .purple: "紫色"
        case .pink: "粉色"
        case .gray: "灰色"
        }
    }
}

struct PinboardDot: View {
    let color: PinboardColor
    var highlighted = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Circle().fill(color.tint)
            .overlay { Circle().strokeBorder(.black.opacity(0.15), lineWidth: 0.5) }
            .frame(width: 12, height: 12)
            // Only the drawing grows. Keep tab layout and drag targets fixed.
            .scaleEffect(highlighted ? 14.0 / 12 : 1)
            .background {
                Circle().fill(color.tint.opacity(0.20))
                    .frame(width: 22, height: 22)
                    .opacity(highlighted ? 1 : 0)
                    .allowsHitTesting(false)
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.16), value: highlighted)
            .accessibilityHidden(true)
    }
}

private enum TabEmphasis: Equatable {
    case normal
    case pointerHovered
    case dragging
    case dropHovered
    case dropPulsing

    var scale: CGFloat {
        switch self {
        case .dropPulsing: 1.10
        case .dropHovered: 1.08
        case .dragging: 1.04
        case .normal, .pointerHovered: 1.0
        }
    }

    var shadowRadius: CGFloat {
        switch self {
        case .dropPulsing, .dropHovered: 8
        case .dragging: 6
        case .normal, .pointerHovered: 0
        }
    }

    var isDropFeedback: Bool {
        self == .dropHovered || self == .dropPulsing
    }
}

struct PinboardTabBarView: View {
    private static let tabHeight: CGFloat = 28
    private static let tabSpacing: CGFloat = 6
    private static let controlSpacing: CGFloat = 18
    private static let edgeFadeWidth: CGFloat = 8

    let model: PanelViewModel

    @Namespace private var activePillNamespace
    @State private var geometryOwner = UUID()
    @State private var tabStripWidth: CGFloat?
    @State private var hoveredDeck: DeckSelection?
    @State private var isPlusHovered = false
    @State private var tabFramesInStrip: [String: CGRect] = [:]
    @State private var tabDragPhase: TabDragPhase = .idle
    @GestureState private var activeDragGestureID: String?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    private var dragCoordinator: DeckDragCoordinator { model.dragCoordinator }
    private var tabDrag: TabDragSnapshot? { tabDragPhase.activeDrag }

    var body: some View {
        HStack(spacing: Self.controlSpacing) {
            tabScroller
            if let draft = model.focusState.pinboardDraft {
                draftTab(draft)
                    .transition(reduceMotion ? .identity : .scale(scale: 0.9).combined(with: .opacity))
            }
            addPinboardButton
        }
        .animation(reduceMotion ? nil : .snappy(duration: 0.18), value: model.focusState.pinboardDraft != nil)
        .onAppear {
            dragCoordinator.activatePinboardOwner(geometryOwner)
        }
        .onChange(of: model.pinboards.map(\.id)) { _, ids in
            let valid = Set(ids)
            tabFramesInStrip = tabFramesInStrip.filter { valid.contains($0.key) }
            tabDragPhase.handleBoardIDsChanged(ids)
        }
        .onChange(of: activeDragGestureID) { _, gestureID in
            if gestureID == nil {
                tabDragPhase.handleGestureInactive()
            }
        }
        .onDisappear {
            tabDragPhase = .idle
            dragCoordinator.clearPinboardOwner(geometryOwner)
        }
    }

    private func draftTab(_ draft: PinboardDraft) -> some View {
        let width = (draft.name as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 13)]).width
        return HStack(spacing: 4) {
            PinboardDot(color: draft.color)
            ModalTextField(
                text: Binding(get: { draft.name }, set: { model.dispatch(.updatePinboardDraft($0)) }),
                placeholder: "", submit: model.submitPinboardDraft,
                cancel: { model.dispatch(.closeModal) }, inline: .pinboard
            )
            .frame(width: min(144, max(44, ceil(width) + 5)), height: 18)
        }
        .padding(.horizontal, 11)
        .frame(height: Self.tabHeight)
        .background(.primary.opacity(0.06), in: Capsule())
        .overlay {
            Capsule().stroke(draft.exceedsLimit ? Color.red : Color.accentColor.opacity(0.5), lineWidth: 3)
                .padding(-1.5).allowsHitTesting(false)
        }
        .fixedSize()
        .modalAnchor(.create)
    }

    private var tabScroller: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                tabs
                    .padding(.vertical, 2)
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { tabStripWidth = $0 }
            }
            .scrollIndicators(.hidden)
            .scrollClipDisabled()
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            // 两侧各借用按钮间隔的 18 pt，最外面 8 pt 做渐隐。
            // 最宽的胶囊放大 10% 时单侧多出 9.1 pt，仍在不透明区内。
            .safeAreaPadding(.horizontal, Self.controlSpacing)
            .mask { edgeFadeMask }
            // 在测量命中区域前抵消留白，保持标签与按钮的位置不变。
            .padding(.horizontal, -Self.controlSpacing)
            .frame(maxWidth: tabStripWidth)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("deck")) } action: { rect in
                dragCoordinator.updatePinboardViewport(rect, owner: geometryOwner)
            }
            .onChange(of: model.activeDeck, initial: true) { previous, deck in
                // 搜索会暂时移除整个标签栏。重新挂载时直接还原选中项的位置。
                if previous == deck {
                    if deck != .history { proxy.scrollTo(deck) }
                } else {
                    scrollToDeck(deck, using: proxy)
                }
            }
        }
    }

    private func scrollToDeck(_ deck: DeckSelection, using proxy: ScrollViewProxy) {
        if reduceMotion {
            proxy.scrollTo(deck)
        } else {
            withAnimation(.spring(duration: 0.28, bounce: 0.12)) {
                proxy.scrollTo(deck)
            }
        }
    }

    private var edgeFadeMask: some View {
        HStack(spacing: 0) {
            LinearGradient(colors: [.clear, .black], startPoint: .leading, endPoint: .trailing)
                .frame(width: Self.edgeFadeWidth)
            Rectangle().fill(.black)
            LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                .frame(width: Self.edgeFadeWidth)
        }
        .padding(.vertical, -TabEmphasis.dropPulsing.shadowRadius)
    }

    private var addPinboardButton: some View {
        Button {
            model.dispatch(.openModal(.createPinboard(pinCardID: nil)))
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 16, weight: .regular))
                .foregroundStyle(.primary.opacity(isPlusHovered ? 1 : 0.9))
                .frame(width: 28, height: 28)
                .background(Color.primary.opacity(isPlusHovered ? 0.09 : 0), in: Circle())
        }
        .buttonStyle(.plain)
        .scaleEffect(isPlusHovered && !reduceMotion ? 1.06 : 1.0)
        .animation(reduceMotion ? nil : .snappy(duration: 0.16), value: isPlusHovered)
        .onHover { isPlusHovered = $0 }
        .fixedSize()
        .help("新建分组")
        .accessibilityLabel("新建分组")
    }

    private var tabs: some View {
        let highlighted = model.highlightedBoardIDs
        return HStack(spacing: Self.tabSpacing) {
            historyTab
            ForEach(Array(model.pinboards.enumerated()), id: \.element.id) { index, board in
                pinboardTab(board, index: index, highlighted: highlighted.contains(board.id))
            }
        }
        .coordinateSpace(name: "tabStrip")
        .animation(reduceMotion ? nil : .spring(duration: 0.28, bounce: 0.16), value: model.activeDeck)
    }

    private var historyTab: some View {
        let deck = DeckSelection.history
        let isActive = model.focusState.pinboardDraft == nil && model.activeDeck == deck
        let emphasis: TabEmphasis = (!isActive && hoveredDeck == deck) ? .pointerHovered : .normal
        return tabButton(deck: deck, name: "剪贴板历史", color: nil, isActive: isActive, emphasis: emphasis)
    }

    private func pinboardTab(_ board: Pinboard, index: Int, highlighted: Bool) -> some View {
        let deck = DeckSelection.pinboard(id: board.id)
        let isActive = model.focusState.pinboardDraft == nil && model.activeDeck == deck
        let emphasis = tabEmphasis(for: board.id, deck: deck, isActive: isActive)
        let isTabDragging = emphasis == .dragging

        return tabButton(deck: deck, name: board.name, color: board.color, isActive: isActive,
                         emphasis: emphasis, highlighted: highlighted && tabDrag == nil)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("deck")) } action: { rect in
                dragCoordinator.updatePinboardFrame(rect, for: board.id, owner: geometryOwner)
            }
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("tabStrip")) } action: { rect in
                tabFramesInStrip[board.id] = rect
            }
            .trackBoardHover(board, model: model)
            .offset(x: tabOffset(for: board.id, index: index))
            .zIndex(isTabDragging ? 10 : (emphasis.isDropFeedback ? 5 : 0))
            .animation(
                isTabDragging || reduceMotion ? nil : .spring(duration: 0.24, bounce: 0.12),
                value: tabDrag?.targetIndex
            )
            .gesture(tabReorderGesture(board: board))
            .overlay { PinboardMenuSource(model: model, board: board) }
    }

    private func tabEmphasis(for boardID: String, deck: DeckSelection, isActive: Bool) -> TabEmphasis {
        if dragCoordinator.recentlyDroppedPinboardID == boardID { return .dropPulsing }
        if dragCoordinator.hoveredPinboardID == boardID { return .dropHovered }
        if tabDrag?.boardID == boardID { return .dragging }
        if !isActive && hoveredDeck == deck { return .pointerHovered }
        return .normal
    }

    private func tabButton(
        deck: DeckSelection,
        name: String,
        color: PinboardColor?,
        isActive: Bool,
        emphasis: TabEmphasis,
        highlighted: Bool = false
    ) -> some View {
        Button {
            model.dispatch(.selectDeck(deck))
        } label: {
            tabLabel(name: name, color: color, isActive: isActive, emphasis: emphasis, highlighted: highlighted)
        }
        .buttonStyle(.plain)
        .scaleEffect(reduceMotion ? 1.0 : emphasis.scale)
        .shadow(
            color: tabShadowColor(color: color, emphasis: emphasis),
            radius: emphasis.shadowRadius,
            y: emphasis == .dragging ? 2 : 0
        )
        .animation(tabEmphasisAnimation(emphasis), value: emphasis)
        .onHover { inside in
            if inside { hoveredDeck = deck } else if hoveredDeck == deck { hoveredDeck = nil }
        }
        .accessibilityAddTraits(isActive ? .isSelected : [])
        .help(name)
        .id(deck)
        .modalAnchor(.deck(deck))
    }

    private func tabEmphasisAnimation(_ emphasis: TabEmphasis) -> Animation? {
        guard !reduceMotion else { return nil }
        switch emphasis {
        case .dropPulsing: return .spring(duration: 0.24, bounce: 0.34)
        case .dropHovered: return .spring(duration: 0.22, bounce: 0.22)
        case .dragging, .pointerHovered, .normal: return .snappy(duration: 0.16)
        }
    }

    private func tabLabel(
        name: String,
        color: PinboardColor?,
        isActive: Bool,
        emphasis: TabEmphasis,
        highlighted: Bool
    ) -> some View {
        HStack(spacing: 6) {
            if let color {
                PinboardDot(color: color, highlighted: highlighted)
            } else {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 13, weight: .regular))
            }
            Text(name)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: 140)
                .fixedSize(horizontal: true, vertical: false)
        }
        .font(.system(size: 13, weight: .regular))
        .foregroundStyle(.primary.opacity(isActive || emphasis.isDropFeedback ? 1.0 : 0.9))
        .padding(.horizontal, 12)
        .frame(height: Self.tabHeight)
        .background { tabBackground(color: color, isActive: isActive, emphasis: emphasis) }
        .contentShape(Capsule())
    }

    @ViewBuilder
    private func tabBackground(
        color: PinboardColor?,
        isActive: Bool,
        emphasis: TabEmphasis
    ) -> some View {
        ZStack {
            if isActive {
                activePill(color: color)
                    .matchedGeometryEffect(id: "activeDeckPill", in: activePillNamespace)
            } else if emphasis == .pointerHovered {
                Capsule()
                    .fill(Color.primary.opacity(colorScheme == .dark ? 0.09 : 0.06))
            }
            if let color, emphasis.isDropFeedback {
                let isPulse = emphasis == .dropPulsing
                let shape = Capsule(style: .circular)
                shape
                    .fill(color.tint.opacity(isPulse ? 0.30 : 0.22))
                    .overlay {
                        shape.strokeBorder(color.tint.opacity(isPulse ? 0.90 : 0.78), lineWidth: 1.5)
                    }
            }
        }
    }

    private func activePill(color: PinboardColor?) -> some View {
        let dark = colorScheme == .dark
        let tint = color?.tint ?? Color.primary
        let fill = color == nil ? (dark ? 0.16 : 0.11) : (dark ? 0.22 : 0.15)
        let border = color == nil ? (dark ? 0.16 : 0.09) : (dark ? 0.56 : 0.44)
        let shape = RoundedRectangle(cornerRadius: Self.tabHeight / 2, style: .circular)
        return shape.fill(tint.opacity(fill))
            .overlay { shape.strokeBorder(tint.opacity(border), lineWidth: 0.75) }
    }

    private func tabShadowColor(color: PinboardColor?, emphasis: TabEmphasis) -> Color {
        switch emphasis {
        case .dropPulsing: return color?.tint.opacity(0.44) ?? .clear
        case .dropHovered: return color?.tint.opacity(0.34) ?? .clear
        case .dragging: return Color.black.opacity(0.16)
        case .normal, .pointerHovered: return .clear
        }
    }

    private func tabOffset(for boardID: String, index: Int) -> CGFloat {
        guard let drag = tabDrag else { return 0 }
        if drag.boardID == boardID {
            return drag.translation
        }
        return PinboardTabReorderMath.neighborOffset(
            for: index,
            fromIndex: drag.fromIndex,
            targetIndex: drag.targetIndex,
            draggedWidth: drag.draggedWidth,
            spacing: Self.tabSpacing
        )
    }

    private func tabReorderGesture(board: Pinboard) -> some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .named("tabStrip"))
            .updating($activeDragGestureID) { _, state, _ in
                if state == nil { state = board.id }
            }
            .onChanged { value in
                guard !model.focusState.hasModalFocus,
                      dragCoordinator.draggingCardID == nil else { return }
                if case let .board(id) = model.membershipHover {
                    model.trackMembership(.board(id), inside: false)
                }
                tabDragPhase.handleDragChanged(
                    boardID: board.id,
                    currentIDs: model.pinboards.map(\.id),
                    framesByID: tabFramesInStrip,
                    rawTranslation: value.translation.width
                )
            }
            .onEnded { _ in
                if let reordered = tabDragPhase.handleDragEnded(currentIDs: model.pinboards.map(\.id)) {
                    model.reorderPinboards(ids: reordered)
                }
            }
    }
}

/// Let SwiftUI own ordinary clicks and drags. AppKit provides native palette
/// tracking, selection rings and keyboard navigation for the context menu.
struct PinboardMenuSource: NSViewRepresentable {
    let model: PanelViewModel
    let board: Pinboard

    func makeNSView(context: Context) -> MenuView { MenuView() }

    func updateNSView(_ view: MenuView, context: Context) {
        view.makeMenu = makeMenu
    }

    final class MenuView: NSView {
        var makeMenu: (() -> NSMenu?)?

        override func hitTest(_ point: NSPoint) -> NSView? {
            guard let event = NSApp.currentEvent,
                  event.type == .rightMouseDown ||
                    (event.type == .leftMouseDown && event.modifierFlags.contains(.control)) else { return nil }
            return super.hitTest(point)
        }

        override func menu(for event: NSEvent) -> NSMenu? { makeMenu?() }
    }

    func makeMenu() -> NSMenu? {
        guard model.focusState.acceptsDeckSwitch else { return nil }
        let menu = NSMenu()
        menu.addItem(CardMenuItem("重命名") {
            model.dispatch(.openModal(.editPinboard(board)))
        })
        menu.addItem(CardMenuItem("删除分组") { model.requestDeletePinboard(id: board.id) })
        menu.addItem(.separator())
        let colors = PinboardColor.palette
        let palette = NSMenu.palette(colors: colors.map { NSColor($0.tint) }, titles: colors.map(\.label)) { palette in
            guard let selected = palette.selectedItems.first,
                  let index = palette.items.firstIndex(of: selected),
                  colors[index] != board.color else { return }
            model.updatePinboard(board, name: nil, color: colors[index])
        }
        palette.selectionMode = .selectOne
        if let index = colors.firstIndex(of: board.color) {
            palette.selectedItems = [palette.items[index]]
        }
        let row = NSMenuItem()
        row.submenu = palette
        menu.addItem(row)
        return menu
    }
}
