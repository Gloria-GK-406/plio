import PasteCoreBridge
import SwiftUI

extension PinboardColor {
    static let palette: [Self] = [.red, .orange, .yellow, .green, .teal, .blue, .purple, .pink]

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
        }
    }

    static func next(in boards: [Pinboard]) -> Self {
        palette.first { color in !boards.contains { $0.color == color } } ?? palette[boards.count % palette.count]
    }
}

private struct TabBarScrollMetrics: Equatable {
    static let empty = Self(contentWidth: 0, containerWidth: 0, offsetX: 0)
    let contentWidth: CGFloat
    let containerWidth: CGFloat
    let offsetX: CGFloat

    var canScrollLeading: Bool { offsetX > 1 }
    var canScrollTrailing: Bool { contentWidth - containerWidth - offsetX > 1 }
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
    private static let tabHeight: CGFloat = 27
    private static let tabSpacing: CGFloat = 4
    private static let edgeFadeWidth: CGFloat = 18

    let model: PanelViewModel

    @Namespace private var activePillNamespace
    @State private var geometryOwner = UUID()
    @State private var scrollMetrics = TabBarScrollMetrics.empty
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
        HStack(spacing: 4) {
            tabScroller
            addPinboardButton
        }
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

    private var tabScroller: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                tabs
                    .padding(.vertical, 2)
            }
            .scrollIndicators(.hidden)
            .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
            .onScrollGeometryChange(for: TabBarScrollMetrics.self) { geo in
                TabBarScrollMetrics(
                    contentWidth: geo.contentSize.width,
                    containerWidth: geo.containerSize.width,
                    offsetX: geo.contentOffset.x + geo.contentInsets.leading
                )
            } action: { _, metrics in
                scrollMetrics = metrics
            }
            .frame(maxWidth: scrollMetrics.contentWidth > 0 ? scrollMetrics.contentWidth : nil)
            .mask { edgeFadeMask }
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
            if scrollMetrics.canScrollLeading {
                LinearGradient(colors: [.clear, .black], startPoint: .leading, endPoint: .trailing)
                    .frame(width: Self.edgeFadeWidth)
            }
            Rectangle().fill(.black)
            if scrollMetrics.canScrollTrailing {
                LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                    .frame(width: Self.edgeFadeWidth)
            }
        }
    }

    private var addPinboardButton: some View {
        Button {
            model.dispatch(.openModal(.createPinboard(pinCardID: nil)))
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.primary.opacity(isPlusHovered ? 0.95 : 0.72))
                .frame(width: 26, height: 26)
                .background(Color.primary.opacity(isPlusHovered ? 0.09 : 0), in: Circle())
        }
        .buttonStyle(.plain)
        .scaleEffect(isPlusHovered && !reduceMotion ? 1.06 : 1.0)
        .animation(reduceMotion ? nil : .snappy(duration: 0.16), value: isPlusHovered)
        .onHover { isPlusHovered = $0 }
        .fixedSize()
        .help("新建分组")
        .accessibilityLabel("新建分组")
        .modalAnchor(.create)
    }

    private var tabs: some View {
        HStack(spacing: Self.tabSpacing) {
            historyTab
            ForEach(Array(model.pinboards.enumerated()), id: \.element.id) { index, board in
                pinboardTab(board, index: index)
            }
        }
        .coordinateSpace(name: "tabStrip")
        .animation(reduceMotion ? nil : .spring(duration: 0.28, bounce: 0.16), value: model.activeDeck)
    }

    private var historyTab: some View {
        let deck = DeckSelection.history
        let isActive = model.activeDeck == deck
        let emphasis: TabEmphasis = (!isActive && hoveredDeck == deck) ? .pointerHovered : .normal
        return tabButton(deck: deck, name: "剪贴板历史", color: nil, isActive: isActive, emphasis: emphasis)
    }

    private func pinboardTab(_ board: Pinboard, index: Int) -> some View {
        let deck = DeckSelection.pinboard(id: board.id)
        let isActive = model.activeDeck == deck
        let emphasis = tabEmphasis(for: board.id, deck: deck, isActive: isActive)
        let isTabDragging = emphasis == .dragging

        return tabButton(deck: deck, name: board.name, color: board.color, isActive: isActive, emphasis: emphasis)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("deck")) } action: { rect in
                dragCoordinator.updatePinboardFrame(rect, for: board.id, owner: geometryOwner)
            }
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("tabStrip")) } action: { rect in
                tabFramesInStrip[board.id] = rect
            }
            .offset(x: tabOffset(for: board.id, index: index))
            .zIndex(isTabDragging ? 10 : (emphasis.isDropFeedback ? 5 : 0))
            .animation(
                isTabDragging || reduceMotion ? nil : .spring(duration: 0.24, bounce: 0.12),
                value: tabDrag?.targetIndex
            )
            .gesture(tabReorderGesture(board: board))
            .contextMenu {
                Button("编辑…") { model.dispatch(.openModal(.editPinboard(board))) }
                Menu("更改颜色") {
                    ForEach(PinboardColor.palette, id: \.self) { color in
                        Button(color.label) { model.updatePinboard(board, name: nil, color: color) }
                    }
                }
                Button("删除分组", role: .destructive) { model.requestDeletePinboard(id: board.id) }
            }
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
        emphasis: TabEmphasis
    ) -> some View {
        Button {
            model.dispatch(.selectDeck(deck))
        } label: {
            tabLabel(name: name, color: color, isActive: isActive, emphasis: emphasis)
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
        emphasis: TabEmphasis
    ) -> some View {
        HStack(spacing: 6) {
            if let color {
                Circle().fill(color.tint).frame(width: 8, height: 8)
            } else {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 11.5, weight: .semibold))
            }
            Text(name)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: 140)
                .fixedSize(horizontal: true, vertical: false)
        }
        .font(.system(size: 12.5, weight: .semibold))
        .foregroundStyle(.primary.opacity(isActive || emphasis.isDropFeedback ? 1.0 : 0.76))
        .padding(.horizontal, 10)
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
                Capsule()
                    .fill(color.tint.opacity(isPulse ? 0.30 : 0.22))
                    .overlay {
                        Capsule()
                            .strokeBorder(color.tint.opacity(isPulse ? 0.90 : 0.78), lineWidth: 1.5)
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
