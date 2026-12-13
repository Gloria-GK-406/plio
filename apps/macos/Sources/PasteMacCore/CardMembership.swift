import PasteCoreBridge
import SwiftUI

enum MembershipTarget: Equatable {
    case card(String)
    case board(String)
}

extension View {
    func trackBoardHover(_ board: Pinboard, model: PanelViewModel) -> some View {
        onHover { model.trackMembership(.board(board.id), inside: $0) }
            .onDisappear { model.trackMembership(.board(board.id), inside: false) }
    }
}

struct CardMembershipFooter: View {
    let boards: [Pinboard]
    let expanded: Bool
    let summary: String
    let badgeWidth: CGFloat
    let surface: Color
    var leadingSummary = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var showsNames: Bool { expanded && !boards.isEmpty }
    private var names: String { boards.map(\.name).joined(separator: "、") }
    private var inset: CGFloat {
        let leading: CGFloat = switch boards.count {
        case 0: 0
        case 1...3: 16 + CGFloat(boards.count - 1) * 7
        default: 50
        }
        return max(leading, badgeWidth)
    }
    private var motion: Animation? { reduceMotion ? nil : .snappy(duration: 0.18) }

    var body: some View {
        ZStack {
            if showsNames {
                // Show as many whole names as fit. Only the last resort truncates a name.
                ViewThatFits(in: .horizontal) {
                    labels(limit: 3).fixedSize()
                    if boards.count > 2 { labels(limit: 2).fixedSize() }
                    labels(limit: 1)
                }
                .padding(.trailing, badgeWidth)
                .transition(.opacity)
            } else {
                ZStack(alignment: .leading) {
                    ViewThatFits(in: .horizontal) {
                        if !leadingSummary { Text(summary).fixedSize().padding(.horizontal, inset) }
                        HStack(spacing: 0) {
                            if !boards.isEmpty { dots.hidden() }
                            Text(verbatim: summary).lineLimit(1)
                                .frame(maxWidth: .infinity, alignment: leadingSummary ? .leading : .center)
                                .padding(.trailing, badgeWidth)
                        }
                    }
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    if !boards.isEmpty { dots }
                }
            }
        }
        .frame(maxWidth: .infinity)
        .animation(motion, value: showsNames)
        .animation(motion, value: boards.map(\.id))
        .accessibilityRepresentation {
            Text(summary).accessibilityHint(boards.isEmpty ? "" : "分组：\(names)")
        }
        .help(boards.isEmpty ? "" : names)
    }

    private var dots: some View {
        HStack(spacing: 4) {
            HStack(spacing: -3) {
                ForEach(boards.prefix(3), id: \.id) { board in
                    dot(board).overlay { Circle().stroke(surface, lineWidth: 1.25) }
                }
            }
            overflow(after: 3)
        }
        .fixedSize()
        .padding(.trailing, 6)
    }

    private func labels(limit: Int) -> some View {
        HStack(spacing: 8) {
            ForEach(boards.prefix(limit), id: \.id) { board in
                HStack(spacing: 4) {
                    dot(board)
                    Text(board.name).lineLimit(1)
                }
            }
            overflow(after: limit)
        }
        .font(.system(size: 12, weight: .medium))
    }

    private func dot(_ board: Pinboard) -> some View {
        Circle().fill(board.color.tint)
            .overlay { Circle().strokeBorder(.black.opacity(0.12), lineWidth: 0.5) }
            .frame(width: 10, height: 10)
            .transition(reduceMotion ? .identity : .scale(scale: 0.5).combined(with: .opacity))
    }

    @ViewBuilder private func overflow(after limit: Int) -> some View {
        if boards.count > limit {
            Text("+\(boards.count - limit)").font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary).fixedSize()
        }
    }
}
