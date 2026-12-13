import CoreGraphics
import Foundation
import ImageIO
import PasteCoreBridge
import Testing
@testable import PasteMacCore

struct RotationColorTests {
    private func sample(_ space: CGColorSpace, format: String, alpha: CGFloat) throws -> Data {
        let context = try #require(CGContext(data: nil, width: 600, height: 300, bitsPerComponent: 8,
            bytesPerRow: 2400, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(try #require(CGColor(colorSpace: space, components: [0.34, 0.80, 0.27, alpha])))
        context.fill(CGRect(x: 0, y: 0, width: 600, height: 300))
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, format as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try #require(context.makeImage()), nil)
        try #require(CGImageDestinationFinalize(destination))
        return data as Data
    }

    // Compare displayed colors in a common space, including the effect of alpha.
    private func pixel(_ path: String) async throws -> [Int] {
        try pixel(await ImageRaster.load(URL(fileURLWithPath: path)).image)
    }

    private func pixel(_ image: CGImage) throws -> [Int] {
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: space,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let bytes = try #require(context.data).assumingMemoryBound(to: UInt8.self)
        return (0..<4).map { Int(bytes[$0]) }
    }

    // ImageIO reads the input directly so a color loss shared by preview and save cannot mask a failure.
    private func checkRotation(_ data: Data, in store: TestStore) async throws {
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let before = try pixel(image)
        guard case let .inserted(card) = try store.engine.ingest(snapshot:
            .init(sourceAppId: "test", sourceAppName: "Test", image: data)) else {
            Issue.record("源图未入库")
            return
        }
        let draft = try store.engine.loadEditable(id: card.id)
        guard case let .image(original, _, _, _) = draft.detail else { Issue.record("缺少原图"); return }
        let saved = try store.engine.rotateImage(version: draft.version, clockwiseQuarters: 1)
        guard case let .image(rotated, width, height, _) = try store.engine.loadItemDetail(id: card.id)
        else { Issue.record("缺少旋转结果"); return }
        #expect(Int(width) == image.height && Int(height) == image.width)
        for path in [original, try #require(card.thumbnailPath), rotated, try #require(saved.thumbnailPath)] {
            let after = try await pixel(path)
            let difference = zip(before, after).map { abs($0 - $1) }
            #expect(difference.allSatisfy { $0 <= 2 }, "\(path) \(before) → \(after)")
        }
    }

    @Test(arguments: ["public.png", "public.tiff", "public.jpeg"])
    func rotationRetainsDisplayedColorAndAlpha(_ format: String) async throws {
        let store = try TestStore()
        defer { try? store.remove() }
        for alpha: CGFloat in (format == "public.jpeg" ? [1] : [1, 0.5]) {
            for name in [CGColorSpace.sRGB, CGColorSpace.displayP3] {
                let data = try sample(try #require(CGColorSpace(name: name)), format: format, alpha: alpha)
                try await checkRotation(data, in: store)
            }
        }
    }

    // Same numeric RGBA samples. Keep P3 and sRGB together to exercise duplicate detection.
    @Test(arguments: [
        [
            // cICP Display P3
            """
            iVBORw0KGgoAAAANSUhEUgAAACAAAAAQCAYAAAB3AH1ZAAAABGNJQ1AMDQABbgPj7wAAACRJREFUeJxj
            CD/j+n8gMcOoA0YdMOqAUQeMOmDUAaMOGGgHAAApks49MaONqgAAAABJRU5ErkJggg==
            """,
            // cICP sRGB
            """
            iVBORw0KGgoAAAANSUhEUgAAACAAAAAQCAYAAAB3AH1ZAAAABGNJQ1ABDQABnGk7MgAAACRJREFUeJxj
            CD/j+n8gMcOoA0YdMOqAUQeMOmDUAaMOGGgHAAApks49MaONqgAAAABJRU5ErkJggg==
            """,
        ], [
            // gAMA, linear
            """
            iVBORw0KGgoAAAANSUhEUgAAACAAAAAQCAYAAAB3AH1ZAAAABGdBTUEAAYagMeiWXwAAACRJREFUeJxj
            CD/j+n8gMcOoA0YdMOqAUQeMOmDUAaMOGGgHAAApks49MaONqgAAAABJRU5ErkJggg==
            """,
            // gAMA + cHRM
            """
            iVBORw0KGgoAAAANSUhEUgAAACAAAAAQCAYAAAB3AH1ZAAAABGdBTUEAALGPC/xhBQAAACBjSFJNAAB6
            JgAAgIQAAQmgAAB9AAAAZ4QAAQ2IAAA6mAAAF3Dx+MpXAAAAJElEQVR4nGMIP+P6fyAxw6gDRh0w6oBR
            B4w6YNQBow4YaAcAACmSzj0xo42qAAAAAElFTkSuQmCC
            """,
            // cICP Display P3, shared IDAT, then blue
            """
            iVBORw0KGgoAAAANSUhEUgAAACAAAAAQCAYAAAB3AH1ZAAAABGNJQ1AMDQABbgPj7wAAAAhhY1RMAAAA
            AgAAAADzjZNwAAAAGmZjVEwAAAAAAAAAIAAAABAAAAAAAAAAAAAKAGQAAGMZVQAAAAAkSURBVHicYwg/
            4/p/IDHDqANGHTDqgFEHjDpg1AGjDhhoBwAAKZLOPTGjjaoAAAAaZmNUTAAAAAEAAAAgAAAAEAAAAAAA
            AAAAAAoAZAAA+Gq/1AAAACZmZEFUAAAAAnic7c4hAQAAAAIg/5/WGRYCnSTtl4CAgICAgMA5MNzE/C4p
            wR3PAAAAAElFTkSuQmCC
            """,
        ]
    ])
    func pngColorDescriptionsSurvivePreviewAndRotation(_ inputs: [String]) async throws {
        let store = try TestStore()
        defer { try? store.remove() }
        for encoded in inputs {
            let data = try #require(Data(base64Encoded: encoded, options: .ignoreUnknownCharacters))
            try await checkRotation(data, in: store)
        }
    }

    @Test func previewAndRotationUseTheFirstAnimationFrame() async throws {
        // 4 × 2 APNG with a red default image, then green and blue animation frames.
        let bytes = try #require(Data(base64Encoded: """
            iVBORw0KGgoAAAANSUhEUgAAAAQAAAACCAYAAAB/qH1jAAAACGFjVEwAAAACAAAAAPONk3AAAAASSURB
            VHicY/nPwABECMDEgAYAP40CBeIXWzMAAAAaZmNUTAAAAAAAAAAEAAAAAgAAAAAAAAAAAAEAHgAAbqfc
            vwAAABZmZEFUAAAAAXicY2H4D4RIgIkBDQAAPo4CBRg+Z9sAAAAaZmNUTAAAAAIAAAAEAAAAAgAAAAAA
            AAAAAAEAHgAAgzEPVgAAABdmZEFUAAAAA3icY2Fg+P+fAQkwMaABAD2PAgVF1JpUAAAAAElFTkSuQmCC
            """, options: .ignoreUnknownCharacters))
        let store = try TestStore()
        defer { try? store.remove() }
        guard case let .inserted(card) = try store.engine.ingest(snapshot:
            .init(sourceAppId: "test", sourceAppName: "Test", image: bytes)) else {
            Issue.record("APNG 未入库")
            return
        }
        let draft = try store.engine.loadEditable(id: card.id)
        guard case let .image(original, _, _, _) = draft.detail else { Issue.record("缺少原图"); return }
        #expect(try await ImageRaster.load(URL(fileURLWithPath: original)).hasMultipleFrames)
        let saved = try store.engine.rotateImage(version: draft.version, clockwiseQuarters: 3)
        guard case let .image(rotated, _, _, _) = try store.engine.loadItemDetail(id: card.id)
        else { Issue.record("缺少旋转结果"); return }
        for path in [original, try #require(card.thumbnailPath), rotated, try #require(saved.thumbnailPath)] {
            let displayed = try await pixel(path)
            #expect(displayed == [0, 255, 0, 255])
        }
    }
}
