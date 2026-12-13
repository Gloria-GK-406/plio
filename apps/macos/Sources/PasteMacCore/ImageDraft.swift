import SwiftUI

@MainActor @Observable
final class ImageDraft {
    var raster: ImageRaster?
    private(set) var clockwiseQuarters: UInt8 = 0

    init(raster: ImageRaster?) {
        self.raster = raster
    }

    func rotate(right: Bool) {
        clockwiseQuarters = (clockwiseQuarters + (right ? 1 : 3)) % 4
    }
}

struct ImageDraftView: View {
    let draft: ImageDraft
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        CheckerboardBackground(isDark: colorScheme == .dark, translucent: true)
            .overlay {
                if let raster = draft.raster {
                    GeometryReader { area in
                        let quarters = draft.clockwiseQuarters
                        let swap = !quarters.isMultiple(of: 2)
                        Image(decorative: raster.image, scale: 1)
                            .resizable()
                            .interpolation(.high)
                            .scaledToFit()
                            .frame(width: swap ? area.size.height : area.size.width,
                                   height: swap ? area.size.width : area.size.height)
                            .rotationEffect(.degrees(Double(quarters) * 90))
                            .position(x: area.size.width / 2, y: area.size.height / 2)
                    }
                    .padding(PreviewPopoverGeometry.imagePadding)
                }
            }
            .overlay(alignment: .bottom) {
                if draft.raster?.hasMultipleFrames == true {
                    Text("保存后仅保留当前帧，格式为 PNG")
                        .font(.caption)
                        .padding(6)
                        .background(.regularMaterial, in: .capsule)
                        .padding(.bottom, 6)
                }
            }
            .clipShape(.rect(cornerRadius: 9))
    }
}
