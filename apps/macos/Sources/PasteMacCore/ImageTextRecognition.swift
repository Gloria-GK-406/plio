import Foundation
import Vision

enum ImageTextRecognition {
    private static let request: RecognizeTextRequest = {
        var request = RecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = languages(from: request.supportedRecognitionLanguages)
        request.minimumTextHeightFraction = 0
        return request
    }()

    static func languages(from supported: [Locale.Language]) -> [Locale.Language] {
        [
            supported.first { $0.languageCode == "zh" && $0.script == "Hans" },
            supported.first { $0.languageCode == "en" }
        ].compactMap { $0 }
    }

    // Keep full lines together on wide monitors as well as on scrolling screenshots.
    static func sliceCount(width: Int, height: Int) -> Int {
        max(width, height) > 4096 ? (height + 2047) / 2048 : 1
    }

    static func text(in url: URL) async throws -> String {
        try Task.checkCancellation()
        guard !request.recognitionLanguages.isEmpty else { throw CocoaError(.featureUnsupported) }
        let image = try await ImageRaster.load(url).image
        let length = image.height
        let count = sliceCount(width: image.width, height: length)
        var lines: [String] = []
        var seen = Set<String>()
        for index in 0..<count {
            try Task.checkCancellation()
            // Share pixels with the neighboring slice so a line on the seam remains legible.
            let start = max(0, index * length / count - 64)
            let end = min(length, (index + 1) * length / count + 64)
            let rect = CGRect(x: 0, y: start, width: image.width, height: end - start)
            guard let slice = image.cropping(to: rect) else { throw CocoaError(.fileReadCorruptFile) }
            let observations = try await request.perform(on: slice, orientation: .up)
            for line in observations.compactMap({ $0.topCandidates(1).first?.string }) where seen.insert(line).inserted {
                lines.append(line)
            }
        }
        return lines.joined(separator: "\n")
    }
}
