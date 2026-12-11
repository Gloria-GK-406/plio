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

    @State private var fieldLeft: CGFloat = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 8) {
            topBar
            deckContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(.horizontal, 14)
        .padding(.top, 10)
        .padding(.bottom, 12)
        .coordinateSpace(name: "deck")
        .overlay(alignment: .topLeading) {
            if case let .searching(search) = viewModel.focusState, !viewModel.currentSuggestions.isEmpty {
                GeometryReader { geometry in
                    let width = min(268, max(0, geometry.size.width - 28))
                    let left = min(max(14, fieldLeft + fieldBridge.caretOffset), geometry.size.width - width - 14)
                    SuggestionPopoverView(
                        suggestions: viewModel.currentSuggestions,
                        highlightedID: search.highlightedSuggestionID,
                        appIcons: viewModel.appIcons,
                        imageCache: viewModel.imageCache,
                        iconRevision: viewModel.iconRevision,
                        onSelect: { viewModel.dispatch(.addToken($0.token)) }
                    )
                    .frame(width: width)
                    .offset(x: left, y: 48)
                }
            }
        }
        .animation(reduceMotion ? nil : .snappy(duration: 0.22), value: viewModel.focusState)
    }

    private var topBar: some View {
        ZStack {
            GlassEffectContainer(spacing: 12) {
                searchControl
            }
            if viewModel.isPaused {
                HStack {
                    Spacer()
                    pausedBanner
                }
            }
        }
        .frame(height: 34)
    }

    @ViewBuilder
    private var searchControl: some View {
        let search = viewModel.focusState.searchState
        let isExpanded = search != nil
        let isSearching = if case .searching = viewModel.focusState { true } else { false }
        let hasHighlighted = viewModel.currentSuggestions.contains { $0.id == search?.highlightedSuggestionID }

        ZStack {
            if !isExpanded {
                magnifierButton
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
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(.primary.opacity(0.82))
                .frame(width: 32, height: 32)
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.interactive(), in: .circle)
        .disabled(!canActivateSearch)
        .help("搜索剪贴板历史 (⌘F 或直接打字)")
        .accessibilityLabel("搜索剪贴板历史")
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
            if search?.hasActiveFilters == true {
                clearSearchButton
            }
        }
        .padding(.horizontal, isExpanded ? 12 : 0)
        .frame(height: isExpanded ? 32 : 1)
        .background {
            if isExpanded {
                Capsule()
                    .fill(.clear)
                    .glassEffect(.regular, in: .capsule)
                    .overlay(
                        Capsule()
                            .strokeBorder(Color.accentColor.opacity(0.75), lineWidth: 1.5)
                    )
                    .shadow(color: Color.accentColor.opacity(0.18), radius: 10, y: 2)
            }
        }
        .opacity(isExpanded ? 1 : 0)
        .allowsHitTesting(isExpanded)
        .accessibilityHidden(!isExpanded)
    }

    private func searchFieldView(
        search: SearchState?,
        isExpanded: Bool,
        isSearching: Bool,
        hasHighlightedSuggestion: Bool
    ) -> some View {
        let minW: CGFloat = isExpanded ? 110 : 1
        let maxW: CGFloat = isExpanded ? 260 : 1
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
            onConfirmPrimary: { plain, marked in
                viewModel.dispatch(.confirmPrimary(plainText: plain, hasMarkedText: marked))
            },
            onBackspaceWhenEmpty: { viewModel.dispatch(.backspaceInSearch(hasMarkedText: $0)) },
            onEscape: handleSearchEscape
        )
        .frame(minWidth: minW, maxWidth: maxW, minHeight: fieldH, maxHeight: fieldH)
        .onGeometryChange(for: CGFloat.self) { $0.frame(in: .named("deck")).minX } action: { fieldLeft = $0 }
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
            .background(.orange.opacity(0.16), in: Capsule())
            .overlay(Capsule().strokeBorder(.orange.opacity(0.35), lineWidth: 0.75))
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var deckContent: some View {
        switch viewModel.emptyState {
        case .noHistory:
            emptyHistoryView
        case .noSearchResults:
            noSearchResultsView
        case .none:
            cardStrip
        }
    }

    private var cardStrip: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 12) {
                    ForEach(Array(viewModel.cards.enumerated()), id: \.element.id) { index, card in
                        GlassCardView(
                            card: card,
                            shortcutNumber: index < 9 ? index + 1 : nil,
                            isSelected: viewModel.focusState.selectedCardID == card.id,
                            dataSource: viewModel.dataSource,
                            appIcons: viewModel.appIcons,
                            imageCache: viewModel.imageCache,
                            iconRevision: viewModel.iconRevision,
                            onSelect: { viewModel.dispatch(.selectCard(id: card.id)) },
                            onPaste: { plain in viewModel.pasteCard(id: card.id, plainText: plain) },
                            onPreview: { viewModel.dispatch(.requestPreview(cardID: card.id)) },
                            onOpenLink: { viewModel.openLink(cardID: card.id) },
                            onRevealInFinder: { viewModel.revealInFinder(cardID: card.id) },
                            onDelete: { viewModel.dispatch(.deleteCard(cardID: card.id)) },
                            visible: viewModel.focusState.isVisible,
                            onDragOutside: viewModel.onDragOutside,
                            onMissing: { viewModel.presentHUD(HUDNotice(message: card.kind == .files ? "文件已失效" : "无法读取该条记录")) },
                            fileStatus: card.kind == .files ? viewModel.fileStatus(for: card.id) : nil
                        )
                        .id(card.id)
                        .onAppear {
                            viewModel.loadMoreIfNeeded(nearCardID: card.id)
                        }
                    }
                }
                .padding(.horizontal, 4)
                .padding(.top, 6)
                .padding(.bottom, 4)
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
    }

    private var noSearchResultsView: some View {
        VStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 24, weight: .light))
                .foregroundStyle(.secondary)
            Text("没有找到匹配记录")
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(.primary.opacity(0.85))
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

private struct SearchTokenPill: View {
    let token: SearchToken
    let appIcons: AppIconCache
    let imageCache: ImageMemoryCache
    let iconRevision: UInt64
    let onRemove: () -> Void

    @State private var appIcon: NSImage?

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
                appIcon = await imageCache.loadAppIcon(bundleID: id, diskCache: appIcons)
            }
        }
    }

    @ViewBuilder
    private var tokenIcon: some View {
        switch token {
        case let .kind(kind):
            Image(systemName: kind.symbolName)
                .font(.system(size: 10.5, weight: .semibold))
        case .sourceApp:
            if let appIcon {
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
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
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
                .padding(6)
            }
            .onChange(of: highlightedID, initial: true) { _, id in
                if let id { proxy.scrollTo(id) }
            }
            .onChange(of: suggestions.map(\.id)) {
                if let highlightedID { proxy.scrollTo(highlightedID) }
            }
        }
        .frame(height: min(206, CGFloat(suggestions.count * 34 + 10)))
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(.white.opacity(0.26), lineWidth: 0.75)
        )
        .shadow(color: .black.opacity(0.22), radius: 18, y: 8)
    }
}

private struct SuggestionRowView: View {
    let suggestion: SearchSuggestion
    let isHighlighted: Bool
    let appIcons: AppIconCache
    let imageCache: ImageMemoryCache
    let iconRevision: UInt64
    let onSelect: () -> Void

    @State private var appIcon: NSImage?
    @State private var isHovered = false

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 9) {
                rowIcon
                highlightedTitle
                Spacer(minLength: 6)
                Text(suggestion.subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(isHighlighted ? .white.opacity(0.84) : .secondary)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(rowBackground, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .task(id: "\(suggestion.id)-\(iconRevision)") {
            if case let .sourceApp(id, _) = suggestion.token {
                appIcon = await imageCache.loadAppIcon(bundleID: id, diskCache: appIcons)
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
        case let .kind(kind):
            Image(systemName: kind.symbolName)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(isHighlighted ? .white : Color.accentColor)
                .frame(width: 20, height: 20)
                .background(
                    (isHighlighted ? Color.white.opacity(0.2) : Color.accentColor.opacity(0.14)),
                    in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                )
        case .sourceApp:
            if let appIcon {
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
    }

    private var highlightedTitle: some View {
        let prefixCount = min(suggestion.matchedPrefixLength, suggestion.title.count)
        let prefix = String(suggestion.title.prefix(prefixCount))
        let rest = String(suggestion.title.dropFirst(prefixCount))
        var attributed = AttributedString(prefix)
        attributed.font = .system(size: 12.5, weight: .bold)
        attributed.foregroundColor = isHighlighted ? .white : Color.accentColor
        var suffix = AttributedString(rest)
        suffix.font = .system(size: 12.5, weight: .medium)
        suffix.foregroundColor = isHighlighted ? .white : .primary
        attributed.append(suffix)
        return Text(attributed).lineLimit(1)
    }
}
