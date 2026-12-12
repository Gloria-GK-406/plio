import AppKit
import PasteCoreBridge
import SwiftUI

struct GlassDeckView: View {
    let viewModel: PanelViewModel
    let fieldBridge: SearchFieldBridge

    init(viewModel: PanelViewModel, fieldBridge: SearchFieldBridge = SearchFieldBridge()) {
        self.viewModel = viewModel
        self.fieldBridge = fieldBridge
    }

    @State private var searchBarLeft: CGFloat = 0
    @State private var isMagnifierHovered = false
    @State private var isMoreHovered = false
    @State private var modalOverlaySize = CGSize(width: 290, height: 150)
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    private var isDeckRevealed: Bool {
        reduceMotion || viewModel.isDeckRevealed
    }

    var body: some View {
        VStack(spacing: 6) {
            topBar
                .padding(.horizontal, 16)
                .offset(y: isDeckRevealed ? 0 : 10)
                .opacity(isDeckRevealed ? 1 : 0)
                .animation(deckRevealAnimation, value: viewModel.isDeckRevealed)
            ZStack {
                if !viewModel.isCurrentPageReady, viewModel.lastQueryError != nil {
                    VStack(spacing: 10) {
                        Text("无法加载卡片").foregroundStyle(.secondary)
                        Button("重试") { viewModel.reloadCards(reason: .resetToFirst) }
                    }
                } else if let page = viewModel.displayedPage {
                    deckContent(page)
                        .id(page.deck)
                        // Keep the scroll view live during incremental searches.
                        // Each card validates its own page before acting.
                        .allowsHitTesting(page.deck == viewModel.activeDeck)
                        .accessibilityHidden(!viewModel.isCurrentPageReady)
                        .transition(deckContentTransition)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .animation(reduceMotion || viewModel.deckTransitionDirection == 0 ? nil : .spring(duration: 0.26, bounce: 0.08),
                       value: viewModel.displayedPage?.deck)
        }
        .padding(.top, 10)
        .padding(.bottom, 10)
        .overlay {
            RoundedRectangle(cornerRadius: PanelLayoutGeometry.panelCornerRadius, style: .continuous)
                .strokeBorder(
                    colorScheme == .dark ? Color.white.opacity(0.18) : Color.white.opacity(0.55),
                    lineWidth: 0.75
                )
                .allowsHitTesting(false)
        }
        .coordinateSpace(name: "deck")
        .overlay(alignment: .topLeading) {
            if case let .searching(search) = viewModel.focusState, !viewModel.currentSuggestions.isEmpty {
                suggestionPopover(for: search)
            }
        }
        .overlayPreferenceValue(ModalAnchors.self) { anchors in
            modalOverlay(anchors)
        }
        .animation(reduceMotion ? nil : .snappy(duration: 0.22), value: viewModel.focusState.searchState != nil)
    }

    @ViewBuilder
    private func modalOverlay(_ anchors: [ModalAnchor: Anchor<CGRect>]) -> some View {
        if case let .modal(modal, _) = viewModel.focusState {
            GeometryReader { geometry in
                let anchor = anchors[modal.anchor].map { geometry[$0] }
                let origin = ModalOverlayPlacement.origin(
                    for: modal,
                    anchor: anchor,
                    panelSize: geometry.size,
                    overlaySize: modalOverlaySize
                )
                Color.clear.contentShape(Rectangle()).onTapGesture { point in
                    guard !CGRect(origin: origin, size: modalOverlaySize).contains(point) else { return }
                    viewModel.dispatch(.closeModal)
                }
                PanelModalOverlayView(model: viewModel, modal: modal)
                    .onGeometryChange(for: CGSize.self) { $0.size } action: { modalOverlaySize = $0 }
                    .offset(x: origin.x, y: origin.y)
            }
        }
    }

    private func suggestionPopover(for search: SearchState) -> some View {
        GeometryReader { geometry in
            let width = min(268, max(0, geometry.size.width - 28))
            let left = min(max(14, searchBarLeft), geometry.size.width - width - 14)
            SuggestionPopoverView(
                suggestions: viewModel.currentSuggestions,
                highlightedID: search.highlightedSuggestionID,
                appIcons: viewModel.appIcons,
                imageCache: viewModel.imageCache,
                iconRevision: viewModel.iconRevision,
                onSelect: { viewModel.dispatch(.addToken($0.token)) }
            )
            .frame(width: width)
            .offset(x: left, y: 44)
            .transaction { $0.animation = nil }
        }
    }

    private var deckRevealAnimation: Animation? {
        guard !reduceMotion, viewModel.isDeckRevealed else { return nil }
        return .spring(duration: 0.26, bounce: 0)
    }

    private var topBar: some View {
        HStack(spacing: 8) {
            searchControl
            Spacer(minLength: 0)
            if viewModel.isCurrentPageReady, viewModel.lastQueryError != nil {
                Button("刷新失败，重试", systemImage: "arrow.clockwise") { viewModel.reloadCards() }
                    .controlSize(.small)
                    .fixedSize()
            }
            if viewModel.isPaused { pausedBanner }
            moreMenuButton
        }
        .frame(height: 32)
    }

    @ViewBuilder
    private var searchControl: some View {
        let search = viewModel.focusState.searchState
        let isExpanded = search != nil
        let isSearching = if case .searching = viewModel.focusState { true } else { false }
        let hasHighlighted = viewModel.currentSuggestions.contains { $0.id == search?.highlightedSuggestionID }

        ZStack {
            if !isExpanded {
                HStack(spacing: 8) {
                    magnifierButton
                    PinboardTabBarView(model: viewModel)
                }
                .transition(reduceMotion ? .identity : .scale(scale: 0.92).combined(with: .opacity))
            }
            persistentSearchFieldRow(
                search: search,
                isExpanded: isExpanded,
                isSearching: isSearching,
                hasHighlightedSuggestion: hasHighlighted
            )
        }
    }

    private var magnifierButton: some View {
        Button(action: activateSearch) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(.primary.opacity(isMagnifierHovered ? 0.95 : 0.74))
                .frame(width: 28, height: 28)
                .background(
                    Color.primary.opacity(isMagnifierHovered ? 0.09 : 0),
                    in: Circle()
                )
        }
        .buttonStyle(.plain)
        .scaleEffect(isMagnifierHovered && !reduceMotion ? 1.06 : 1.0)
        .animation(reduceMotion ? nil : .snappy(duration: 0.16), value: isMagnifierHovered)
        .onHover { isMagnifierHovered = $0 }
        .disabled(!canActivateSearch)
        .help("搜索\(viewModel.activeDeckScopeTitle) (⌘F 或直接打字)")
        .accessibilityLabel("搜索\(viewModel.activeDeckScopeTitle)")
    }

    private var moreMenuButton: some View {
        Menu {
            if viewModel.isPaused {
                Button("恢复记录") { viewModel.resumeCapture() }
            } else {
                Button("暂停记录") { viewModel.onPauseCapture() }
            }
            Button("设置…") { viewModel.onOpenSettings() }
            Divider()
            Button("清空历史记录", role: .destructive) { viewModel.onClearHistory() }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.primary.opacity(isMoreHovered ? 0.95 : 0.65))
                .frame(width: 28, height: 28)
                .background(
                    Color.primary.opacity(isMoreHovered ? 0.09 : 0),
                    in: Circle()
                )
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .onHover { isMoreHovered = $0 }
        .help("更多操作")
        .accessibilityLabel("更多操作")
    }

    var canActivateSearch: Bool {
        if case .browsing = viewModel.focusState { return true }
        return false
    }

    func activateSearch() {
        viewModel.dispatch(.activateSearch(initialText: nil))
        if case .searching = viewModel.focusState, let window = fieldBridge.field.window {
            fieldBridge.focus(in: window)
        }
    }

    private func persistentSearchFieldRow(
        search: SearchState?,
        isExpanded: Bool,
        isSearching: Bool,
        hasHighlightedSuggestion: Bool
    ) -> some View {
        HStack(spacing: isExpanded ? 6 : 0) {
            if let search {
                searchLeadingChrome(tokens: search.tokens)
            }
            searchFieldView(
                search: search,
                isExpanded: isExpanded,
                isSearching: isSearching,
                hasHighlightedSuggestion: hasHighlightedSuggestion
            )
            if let search {
                Menu {
                    Button(viewModel.activeDeckScopeTitle) { viewModel.dispatch(.setSearchScope(.activeDeck)) }
                    Button("全部记录") { viewModel.dispatch(.setSearchScope(.all)) }
                } label: {
                    HStack(spacing: 3) {
                        Text(scopeName(search.scope))
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(maxWidth: 112)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .font(.system(size: 11.5, weight: .medium))
                    .padding(.horizontal, 7)
                    .frame(height: 22)
                    .background(Color.primary.opacity(0.07), in: Capsule())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help(scopeName(search.scope))
            }
            if search?.hasActiveFilters == true {
                clearSearchButton
            }
        }
        .padding(.horizontal, isExpanded ? 12 : 0)
        .frame(height: isExpanded ? 32 : 1)
        .background {
            if isExpanded {
                searchFieldBackground
            }
        }
        .opacity(isExpanded ? 1 : 0)
        .allowsHitTesting(isExpanded)
        .accessibilityHidden(!isExpanded)
        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named("deck")).minX } action: { searchBarLeft = $0 }
    }

    private func scopeName(_ scope: SearchScope) -> String {
        switch scope {
        case .activeDeck: viewModel.activeDeckScopeTitle
        case .all: "全部记录"
        case let .pinboard(id): viewModel.pinboards.first { $0.id == id }?.name ?? "分组"
        }
    }

    private var searchFieldBackground: some View {
        Capsule()
            .fill(colorScheme == .dark ? Color(white: 0.20, opacity: 0.96) : Color.white.opacity(0.96))
            .overlay(
                Capsule()
                    .strokeBorder(Color.accentColor.opacity(0.82), lineWidth: 1.5)
            )
            .shadow(color: Color.black.opacity(0.08), radius: 6, y: 2)
            .transition(reduceMotion ? .opacity : .scale(scale: 0.92).combined(with: .opacity))
    }

    private func searchFieldView(
        search: SearchState?,
        isExpanded: Bool,
        isSearching: Bool,
        hasHighlightedSuggestion: Bool
    ) -> some View {
        let minW: CGFloat = isExpanded ? 120 : 1
        let maxW: CGFloat = isExpanded ? 340 : 1
        let fieldH: CGFloat = isExpanded ? 20 : 1
        return SearchTokenField(
            bridge: fieldBridge,
            text: search?.query ?? "",
            isFocused: isSearching,
            hasHighlightedSuggestion: hasHighlightedSuggestion,
            placeholder: searchPlaceholder(for: search),
            onTextChange: { viewModel.dispatch(.updateSearchQuery($0)) },
            onMoveSuggestion: { viewModel.dispatch(.moveSuggestion(delta: $0)) },
            onMoveSelection: { viewModel.dispatch(.moveSelection(delta: $0)) },
            onCommitSuggestion: { viewModel.dispatch(.commitHighlightedSuggestion(hasMarkedText: $0)) },
            onConfirmPrimary: { modifiers, marked in
                viewModel.dispatch(.confirmPrimary(plainText: viewModel.isPlainTextShortcut(modifiers), hasMarkedText: marked))
            },
            onBackspaceWhenEmpty: { viewModel.dispatch(.backspaceInSearch(hasMarkedText: $0)) },
            onEscape: handleSearchEscape
        )
        .frame(minWidth: minW, maxWidth: maxW, minHeight: fieldH, maxHeight: fieldH)
    }

    private func searchPlaceholder(for search: SearchState?) -> String {
        guard let search, !search.tokens.isEmpty else {
            return "搜索内容、类型或来源 App…"
        }
        return "继续输入关键词…"
    }

    private func handleSearchEscape(_ hasMarkedText: Bool) {
        viewModel.dispatch(.escape(hasMarkedText: hasMarkedText))
        if !hasMarkedText, case .browsing = viewModel.focusState, let window = fieldBridge.field.window {
            fieldBridge.resignFocus(in: window)
        }
    }

    private var clearSearchButton: some View {
        Button {
            viewModel.dispatch(.clearSearch)
        } label: {
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
        }
        .buttonStyle(.plain)
        .help("清空筛选")
    }

    @ViewBuilder
    private func searchLeadingChrome(tokens: [SearchToken]) -> some View {
        Image(systemName: "magnifyingglass")
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(Color.accentColor)

        ForEach(tokens) { token in
            SearchTokenPill(
                token: token,
                appIcons: viewModel.appIcons,
                imageCache: viewModel.imageCache,
                iconRevision: viewModel.iconRevision,
                onRemove: { viewModel.dispatch(.removeToken(token)) }
            )
        }
    }

    private var pausedBanner: some View {
        Button {
            viewModel.resumeCapture()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "pause.circle.fill")
                    .font(.system(size: 11.5))
                Text("已暂停记录 · 点击恢复")
                    .font(.system(size: 11.5, weight: .semibold))
            }
            .foregroundStyle(.orange)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background { PanelGlassBackground(shape: Capsule()) }
        }
        .buttonStyle(.plain)
    }

    private var deckContentTransition: AnyTransition {
        let direction = viewModel.deckTransitionDirection
        guard !reduceMotion, direction != 0 else { return .opacity }
        let sign = CGFloat(direction)
        return .asymmetric(
            insertion: .offset(x: 36 * sign).combined(with: .opacity),
            removal: .offset(x: -24 * sign).combined(with: .opacity)
        )
    }

    @ViewBuilder
    private func deckContent(_ page: DeckPage) -> some View {
        switch page.emptyState {
        case .noHistory:
            if case let .pinboard(id) = page.scope,
               let board = viewModel.pinboards.first(where: { $0.id == id }) {
                VStack(spacing: 10) {
                    Circle().fill(board.color.tint).frame(width: 12, height: 12)
                    Text("拖入卡片或右键固定到「\(board.name)」")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else { emptyHistoryView }
        case .noSearchResults:
            noSearchResultsView
        case .none:
            DeckCardStripView(viewModel: viewModel, page: page)
        }
    }

    private var emptyHistoryView: some View {
        VStack(spacing: 10) {
            Image(systemName: "clipboard")
                .font(.system(size: 26, weight: .light))
                .foregroundStyle(.secondary)
            Text("复制任何内容，这里就会自动记录")
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(.primary.opacity(0.85))
            HStack(spacing: 6) {
                Text("呼出快捷键")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                Text(viewModel.shortcutDisplay)
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Color.primary.opacity(0.08), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .offset(y: isDeckRevealed ? 0 : 14)
        .opacity(isDeckRevealed ? 1 : 0)
        .animation(
            reduceMotion ? nil : (viewModel.isDeckRevealed ? .spring(duration: 0.28, bounce: 0.0) : nil),
            value: viewModel.isDeckRevealed
        )
    }

    private var noSearchResultsView: some View {
        VStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 24, weight: .light))
                .foregroundStyle(.secondary)
            Text(viewModel.focusState.searchState.map { "在「\(scopeName($0.scope))」中未找到匹配记录" } ?? "没有找到匹配记录")
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(.primary.opacity(0.85))
            if viewModel.focusState.searchState?.scope != .all {
                Button("在全部记录中搜索") { viewModel.dispatch(.setSearchScope(.all)) }
            }
            Button("清空筛选") {
                viewModel.dispatch(.clearSearch)
            }
            .buttonStyle(.plain)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(Color.accentColor)
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .background(Color.accentColor.opacity(0.14), in: Capsule())
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct DeckCardStripView: View {
    let viewModel: PanelViewModel
    let page: DeckPage

    @State private var geometryOwner = UUID()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let displayedCards = viewModel.canReorderActivePinboard && page.deck == viewModel.activeDeck
            ? viewModel.dragCoordinator.displayedCards(page.cards, id: \.id)
            : page.cards
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 14) {
                    ForEach(Array(displayedCards.enumerated()), id: \.element.id) { index, card in
                        cardRow(card: card, index: index)
                    }
                }
                .animation(
                    reduceMotion ? nil : .spring(duration: 0.26, bounce: 0.10),
                    value: viewModel.dragCoordinator.reorderTargetIndex
                )
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 10)
            }
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .named("deck")) } action: { rect in
                viewModel.dragCoordinator.updateCardStripViewport(rect, owner: geometryOwner)
            }
            .onChange(of: viewModel.scrollTarget) { _, target in
                guard let target else { return }
                if reduceMotion {
                    proxy.scrollTo(target.cardID, anchor: .center)
                } else {
                    withAnimation(.snappy(duration: 0.2)) {
                        proxy.scrollTo(target.cardID, anchor: .center)
                    }
                }
            }
        }
        .onAppear {
            viewModel.dragCoordinator.activateCardOwner(geometryOwner)
        }
        .onDisappear {
            viewModel.dragCoordinator.clearCardOwner(geometryOwner)
        }
    }

    private func cardRow(card: CardSummary, index: Int) -> some View {
        let staggerDelay = Double(min(index, 10)) * 0.018
        return GlassCardView(
            card: card,
            pageVersion: page.version,
            model: viewModel,
            shortcutNumber: index < 9 ? index + 1 : nil,
            revealDelay: staggerDelay,
            fileStatus: card.kind == .files ? viewModel.fileStatus(for: card.id) : nil
        )
        .modalAnchor(.card(card.id))
        .onGeometryChange(for: CardSlotGeometry.self) { [index] proxy in
            CardSlotGeometry(slotIndex: index, frame: proxy.frame(in: .named("deck")))
        } action: { slot in
            viewModel.dragCoordinator.updateCardSlot(slot, for: card.id, owner: geometryOwner)
        }
        .id(card.id)
        .onAppear {
            if page.version == viewModel.displayedPage?.version {
                viewModel.loadMoreIfNeeded(nearCardID: card.id)
            }
        }
        .onDisappear {
            viewModel.dragCoordinator.updateCardSlot(nil, for: card.id, owner: geometryOwner)
        }
    }
}

private extension SearchToken {
    @MainActor func appIcon(loaded: NSImage?, cache: ImageMemoryCache) -> NSImage? {
        guard case let .sourceApp(id, _) = self else { return nil }
        return loaded ?? cache.cachedOrLiveAppIcon(bundleID: id)
    }
}

private struct SearchTokenPill: View {
    let token: SearchToken
    let appIcons: AppIconCache
    let imageCache: ImageMemoryCache
    let iconRevision: UInt64
    let onRemove: () -> Void

    @State private var loadedAppIcon: NSImage?

    var body: some View {
        HStack(spacing: 4) {
            tokenIcon
            Text(token.displayTitle)
                .font(.system(size: 11.5, weight: .semibold))
                .lineLimit(1)
            Button(action: onRemove) {
                Image(systemName: "xmark")
                    .font(.system(size: 8.5, weight: .bold))
                    .frame(width: 14, height: 14)
            }
            .buttonStyle(.plain)
            .opacity(0.75)
        }
        .foregroundStyle(Color.accentColor)
        .padding(.leading, 7)
        .padding(.trailing, 4)
        .frame(height: 22)
        .background(Color.accentColor.opacity(0.14), in: Capsule())
        .task(id: "\(token.id)-\(iconRevision)") {
            if case let .sourceApp(id, _) = token {
                if let immediate = imageCache.cachedOrLiveAppIcon(bundleID: id) {
                    loadedAppIcon = immediate
                } else {
                    loadedAppIcon = await imageCache.loadAppIcon(bundleID: id, diskCache: appIcons)
                }
            }
        }
    }

    @ViewBuilder
    private var tokenIcon: some View {
        switch token {
        case .pinboard: Image(systemName: "pin.fill")
        case let .kind(kind):
            Image(systemName: kind.symbolName)
                .font(.system(size: 10.5, weight: .semibold))
        case .sourceApp:
            if let appIcon = token.appIcon(loaded: loadedAppIcon, cache: imageCache) {
                Image(nsImage: appIcon)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 13, height: 13)
                    .clipShape(RoundedRectangle(cornerRadius: 3, style: .continuous))
            } else {
                Image(systemName: "app.fill")
                    .font(.system(size: 10.5))
            }
        }
    }
}

private struct SuggestionPopoverView: View {
    let suggestions: [SearchSuggestion]
    let highlightedID: String?
    let appIcons: AppIconCache
    let imageCache: ImageMemoryCache
    let iconRevision: UInt64
    let onSelect: (SearchSuggestion) -> Void

    var body: some View {
        let rowHeight: CGFloat = 32
        let rowSpacing: CGFloat = 2
        let verticalPadding: CGFloat = 6
        let contentHeight = CGFloat(suggestions.count) * rowHeight
            + CGFloat(max(0, suggestions.count - 1)) * rowSpacing
            + verticalPadding * 2

        ScrollViewReader { proxy in
            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: rowSpacing) {
                    ForEach(suggestions) { item in
                        SuggestionRowView(
                            suggestion: item,
                            isHighlighted: highlightedID == item.id,
                            appIcons: appIcons,
                            imageCache: imageCache,
                            iconRevision: iconRevision,
                            onSelect: { onSelect(item) }
                        )
                        .id(item.id)
                    }
                }
                .padding(verticalPadding)
            }
            .scrollIndicators(.hidden)
            .onChange(of: highlightedID, initial: true) { _, id in
                if let id { proxy.scrollTo(id) }
            }
            .onChange(of: suggestions.map(\.id)) {
                if let highlightedID { proxy.scrollTo(highlightedID) }
            }
        }
        .frame(height: min(206, contentHeight))
        .background { PanelGlassBackground(shape: RoundedRectangle(cornerRadius: 14, style: .continuous)) }
        .transaction { $0.animation = nil }
    }
}

private struct SuggestionRowView: View {
    let suggestion: SearchSuggestion
    let isHighlighted: Bool
    let appIcons: AppIconCache
    let imageCache: ImageMemoryCache
    let iconRevision: UInt64
    let onSelect: () -> Void

    @State private var loadedAppIcon: NSImage?
    @State private var isHovered = false

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 9) {
                rowIcon
                highlightedTitle
                Spacer(minLength: 6)
                if !suggestion.subtitle.isEmpty {
                    Text(suggestion.subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(isHighlighted ? .white.opacity(0.84) : .secondary)
                }
            }
            .padding(.horizontal, 9)
            .frame(maxWidth: .infinity, minHeight: 32, maxHeight: 32, alignment: .leading)
            .selectableRowBackground(rowBackground)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .task(id: "\(suggestion.id)-\(iconRevision)") {
            if case let .sourceApp(id, _) = suggestion.token {
                if let immediate = imageCache.cachedOrLiveAppIcon(bundleID: id) {
                    loadedAppIcon = immediate
                } else {
                    loadedAppIcon = await imageCache.loadAppIcon(bundleID: id, diskCache: appIcons)
                }
            }
        }
    }

    private var rowBackground: Color {
        if isHighlighted { return Color.accentColor }
        if isHovered { return Color.primary.opacity(0.08) }
        return .clear
    }

    @ViewBuilder
    private var rowIcon: some View {
        switch suggestion.token {
        case .pinboard: Image(systemName: "pin.fill").frame(width: 20, height: 20)
        case let .kind(kind): kindIcon(kind)
        case .sourceApp:
            sourceAppIcon
        }
    }

    private func kindIcon(_ kind: ItemKind) -> some View {
        let tint = isHighlighted ? Color.white : Color.accentColor
        return Image(systemName: kind.symbolName)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(tint)
            .frame(width: 20, height: 20)
            .background(
                tint.opacity(0.16),
                in: RoundedRectangle(cornerRadius: 5, style: .continuous)
            )
    }

    @ViewBuilder
    private var sourceAppIcon: some View {
        if let appIcon = suggestion.token.appIcon(loaded: loadedAppIcon, cache: imageCache) {
            Image(nsImage: appIcon)
                .resizable()
                .interpolation(.high)
                .scaledToFit()
                .frame(width: 20, height: 20)
                .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        } else {
            Image(systemName: "app.fill")
                .font(.system(size: 12))
                .foregroundStyle(isHighlighted ? .white : .secondary)
                .frame(width: 20, height: 20)
        }
    }

    private var highlightedTitle: some View {
        let chars = Array(suggestion.title)
        let start = min(max(0, suggestion.matchedOffset), chars.count)
        let end = min(start + max(0, suggestion.matchedLength), chars.count)
        let before = String(chars[0..<start])
        let matched = String(chars[start..<end])
        let after = String(chars[end..<chars.count])

        var result = AttributedString()
        let baseColor: Color = isHighlighted ? .white : (matched.isEmpty ? .primary : .secondary)
        let matchColor: Color = isHighlighted ? .white : .primary

        if !before.isEmpty {
            var part = AttributedString(before)
            part.font = .system(size: 13, weight: .regular)
            part.foregroundColor = baseColor
            result.append(part)
        }
        if !matched.isEmpty {
            var part = AttributedString(matched)
            part.font = .system(size: 13, weight: .semibold)
            part.foregroundColor = matchColor
            result.append(part)
        }
        if !after.isEmpty {
            var part = AttributedString(after)
            part.font = .system(size: 13, weight: .regular)
            part.foregroundColor = baseColor
            result.append(part)
        }
        return Text(result).lineLimit(1)
    }
}
