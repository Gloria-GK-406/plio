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

struct PinboardTabBarView: View {
    let model: PanelViewModel

    var body: some View {
        ViewThatFits(in: .horizontal) {
            tabs.fixedSize()
            ScrollViewReader { proxy in
                ScrollView(.horizontal) { tabs }
                    .scrollIndicators(.hidden)
                    .onChange(of: model.activeDeck) { _, deck in proxy.scrollTo(deck) }
            }
        }
        Button {
            model.dispatch(.openModal(.createPinboard(pinCardID: nil)))
        } label: {
            Image(systemName: "plus").frame(width: 26, height: 26)
        }
        .buttonStyle(.plain)
        .help("新建分组")
        .accessibilityLabel("新建分组")
        .modalAnchor(.create)
    }

    private var tabs: some View {
        HStack(spacing: 4) {
            tab(.history, name: "剪贴板历史", color: nil)
            ForEach(model.pinboards, id: \.id) { board in
                tab(.pinboard(id: board.id), name: board.name, color: board.color)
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
        }
    }

    private func tab(_ deck: DeckSelection, name: String, color: PinboardColor?) -> some View {
        Button { model.dispatch(.selectDeck(deck)) } label: {
            HStack(spacing: 6) {
                if let color { Circle().fill(color.tint).frame(width: 8, height: 8) }
                else { Image(systemName: "clock.arrow.circlepath") }
                Text(name).lineLimit(1).frame(maxWidth: 140)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .font(.system(size: 12.5, weight: .semibold))
            .padding(.horizontal, 10).frame(height: 27)
            .background(Color.primary.opacity(model.activeDeck == deck ? 0.12 : 0), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(model.activeDeck == deck ? .isSelected : [])
        .help(name)
        .id(deck)
        .modalAnchor(.deck(deck))
    }
}
