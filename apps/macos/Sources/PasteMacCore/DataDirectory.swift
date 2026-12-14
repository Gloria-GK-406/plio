import Foundation

public enum DataDirectory {
    public enum Failure: Error { case missingPath, invalidDeviceID }

    public static func resolve(arguments: [String], environment: [String: String]) throws -> URL {
        let path: String
        if let index = arguments.firstIndex(of: "--data-dir") {
            guard let value = arguments.dropFirst(index + 1).first, !value.isEmpty,
                  !value.hasPrefix("--") else { throw Failure.missingPath }
            path = value
        } else if let value = environment["PLIO_DATA_DIR"], !value.isEmpty {
            path = value
        } else if let value = environment["PASTE_DATA_DIR"], !value.isEmpty {
            path = value
        } else {
            return defaultDirectory(in: .applicationSupportDirectory)
        }
        return URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true).standardizedFileURL
    }

    // Reuse pre-rename profiles in place so the WAL, blobs and device ID stay together.
    static func defaultDirectory(in root: URL) -> URL {
        let current = root.appendingPathComponent("Plio", isDirectory: true)
        let legacy = root.appendingPathComponent("Paste", isDirectory: true)
        let files = FileManager.default
        if !files.fileExists(atPath: current.path),
           files.fileExists(atPath: legacy.appendingPathComponent("device_id").path),
           files.fileExists(atPath: legacy.appendingPathComponent("paste.sqlite3").path) {
            return legacy
        }
        return current
    }

    public static func deviceID(in directory: URL) throws -> String {
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])
        let destination = directory.appendingPathComponent("device_id")
        if !manager.fileExists(atPath: destination.path) {
            // Publish a complete UUID without replacing an ID created by a concurrent launch.
            let id = UUID().uuidString
            let temporary = directory.appendingPathComponent(".device_id-" + id)
            try Data(id.utf8).write(to: temporary, options: .withoutOverwriting)
            defer { try? manager.removeItem(at: temporary) }
            do { try manager.linkItem(at: temporary, to: destination) }
            catch CocoaError.fileWriteFileExists { /* another process published first */ }
        }
        let id = try String(contentsOf: destination, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        guard UUID(uuidString: id) != nil else { throw Failure.invalidDeviceID }
        return id
    }
}
