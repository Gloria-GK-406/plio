import Foundation

struct DragImageExports: Sendable {
    static let shared = Self(directory: FileManager.default.temporaryDirectory
        .appendingPathComponent("com.paste.app.drag-exports", isDirectory: true))
    let directory: URL

    func write(_ bytes: Data, fileExtension: String) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let url = directory.appendingPathComponent(UUID().uuidString).appendingPathExtension(fileExtension)
        try bytes.write(to: url, options: .withoutOverwriting)
        return url
    }

    func removeExpired(now: Date = .now) {
        let manager = FileManager.default
        let keys: Set<URLResourceKey> = [.creationDateKey, .isRegularFileKey, .isSymbolicLinkKey]
        guard let files = try? manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys)) else { return }
        let cutoff = now.addingTimeInterval(-7 * 24 * 3600)
        for file in files where UUID(uuidString: file.deletingPathExtension().lastPathComponent) != nil {
            guard let values = try? file.resourceValues(forKeys: keys), values.isRegularFile == true,
                  values.isSymbolicLink != true, let created = values.creationDate, created < cutoff else { continue }
            try? manager.removeItem(at: file)
        }
    }
}
