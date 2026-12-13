import Foundation
import ImageIO
import PasteCoreBridge

/// A bounded, oriented display or recognition raster. Saving always uses the original blob.
struct ImageRaster: Sendable {
    let url: URL
    let image: CGImage
    let hasMultipleFrames: Bool

    @concurrent static func load(_ url: URL) async throws -> ImageRaster {
        try Task.checkCancellation()
        guard var source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              min(width, height) > 0 else { throw CocoaError(.fileReadCorruptFile) }
        let multiple = CGImageSourceGetCount(source) > 1
        if let png = properties[kCGImagePropertyPNGDictionary] as? [CFString: Any],
           multiple || png[kCGImagePropertyAPNGDelayTime] != nil {
            // ImageIO index zero can skip the first animation frame when a cover precedes it.
            let frame = try firstFramePng(bytes: Data(contentsOf: url, options: .mappedIfSafe))
            try Task.checkCancellation()
            guard let still = CGImageSourceCreateWithData(frame as CFData, nil) else {
                throw CocoaError(.fileReadCorruptFile)
            }
            source = still
        }
        // Keep the 4096² pixel budget, spending it along the long axis of scrolling screenshots.
        let aspect = Double(max(width, height)) / Double(min(width, height))
        let longestEdge = Int(min(16_384, 4096 * aspect.squareRoot()))
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: longestEdge,
            kCGImageSourceShouldCacheImmediately: true
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else { throw CocoaError(.fileReadCorruptFile) }
        try Task.checkCancellation()
        return ImageRaster(url: url, image: image, hasMultipleFrames: multiple)
    }
}
