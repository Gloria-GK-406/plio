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
        let thumbnail = NSImage(size: NSSize(width: 48, height: 48), flipped: false) { rect in
            icon.draw(in: rect)
            return true
        }
        guard let tiff = thumbnail.tiffRepresentation,
              let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { return }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try png.write(to: url, options: .atomic)
    }
}
