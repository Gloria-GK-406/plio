import AppKit

@MainActor
struct SourceApplication {
    let id: String
    let pid: pid_t?
    let name: String
    let icon: () -> NSImage?

    init(id: String, name: String, pid: pid_t? = nil, icon: @escaping () -> NSImage?) {
        self.id = id
        self.pid = pid
        self.name = name
        self.icon = icon
    }

    init(running app: NSRunningApplication) {
        self.init(id: app.bundleIdentifier ?? "", name: app.localizedName ?? "", pid: app.processIdentifier, icon: { app.icon })
    }

    static func frontmostPID() -> pid_t? { NSWorkspace.shared.frontmostApplication?.processIdentifier }

    static func frontmost() -> Self {
        let app = NSWorkspace.shared.frontmostApplication
        return app.map(Self.init(running:)) ?? .init(id: "", name: "", icon: { nil })
    }
}

@MainActor
public struct AppIconCache {
    private let directory: URL
    public init(dataDirectory: URL) { directory = dataDirectory.appendingPathComponent("app-icons") }

    private func destination(for id: String) -> URL? {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: ".-_"))
        guard !id.isEmpty, id.unicodeScalars.allSatisfy(allowed.contains) else { return nil }
        return directory.appendingPathComponent(id + ".png")
    }

    public func url(for bundleID: String) -> URL? {
        guard let url = destination(for: bundleID), FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }

    func cache(_ source: SourceApplication) throws {
        guard let url = destination(for: source.id), !FileManager.default.fileExists(atPath: url.path),
              let icon = source.icon() else { return }
        let pixelSize = 128
        let pointSize = NSSize(width: 64, height: 64)
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixelSize,
            pixelsHigh: pixelSize,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else { return }
        rep.size = pointSize
        NSGraphicsContext.saveGraphicsState()
        if let ctx = NSGraphicsContext(bitmapImageRep: rep) {
            NSGraphicsContext.current = ctx
            ctx.imageInterpolation = .high
            icon.draw(in: NSRect(origin: .zero, size: pointSize), from: .zero, operation: .copy, fraction: 1)
        }
        NSGraphicsContext.restoreGraphicsState()
        guard let png = rep.representation(using: .png, properties: [:]) else { return }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try png.write(to: url, options: .atomic)
    }
}
