import PasteCoreBridge
import SwiftUI

/// The card follows the strip continuously. Only the typography and chrome change in steps.
struct DeckCardLayout {
    static let sides: ClosedRange<CGFloat> = 160...320
    static let defaultSide: CGFloat = 222
    let side: CGFloat
    let compact: Bool
    let headerHeight: CGFloat
    let iconSide: CGFloat
    let bodySize: CGFloat

    init(side: CGFloat) {
        self.side = side
        switch side {
        case ..<208: (compact, headerHeight, iconSide, bodySize) = (true, 40, 24, 12.5)
        case ..<248: (compact, headerHeight, iconSide, bodySize) = (false, 48, 48, 13)
        case ..<288: (compact, headerHeight, iconSide, bodySize) = (false, 54, 54, 14)
        default: (compact, headerHeight, iconSide, bodySize) = (false, 60, 60, 15)
        }
    }

    enum Header {
        case inline, overImage, band

        var overlaysImage: Bool { self == .overImage }
        var foreground: Color { self == .inline ? .primary : .white }
        var timeOpacity: Double { self == .inline ? 0.62 : 0.86 }
    }

    var symbolSize: CGFloat { compact ? 13 : 17 }
    var iconOffset: CGFloat { compact ? 0 : 4 }

    func header(for kind: ItemKind) -> Header {
        guard compact else { return .band }
        return kind == .image ? .overImage : .inline
    }

    var fileNameSize: CGFloat { bodySize - 0.5 }
    var colorValueSize: CGFloat { bodySize + 3 }
    var detailSize: CGFloat { bodySize - 2.5 }
    var linkIconSide: CGFloat { round(side * 0.18) }
    var imageMode: ContentMode { compact ? .fill : .fit }
    var colorAlignment: Alignment { compact ? .center : .topLeading }

    // Keep the bottom row clear for board membership and keyboard hints.
    func bodyInsets(for kind: ItemKind) -> EdgeInsets {
        if kind == .link {
            return EdgeInsets(top: 0, leading: 0, bottom: compact ? 23 : 0, trailing: 0)
        }
        if compact {
            switch kind {
            case .image: return EdgeInsets()
            case .color: return EdgeInsets(top: 0, leading: 9, bottom: 23, trailing: 9)
            default: return EdgeInsets(top: 0, leading: 13, bottom: 23, trailing: 13)
            }
        }
        switch kind {
        case .image: return EdgeInsets(top: 12, leading: 11, bottom: 4, trailing: 11)
        case .color: return EdgeInsets(top: 7, leading: 9, bottom: 7, trailing: 9)
        case .text: return EdgeInsets(top: 12, leading: 14, bottom: 4, trailing: 14)
        default: return EdgeInsets(top: 12, leading: 13, bottom: 4, trailing: 13)
        }
    }
}
