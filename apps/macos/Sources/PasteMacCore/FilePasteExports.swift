import Foundation
import PasteCoreBridge
import UniformTypeIdentifiers

/// Read access to a file in another app's container doesn't necessarily let
/// the pasteboard grant the receiving app access to the same URL.
struct FilePasteExports: Sendable {
    static let shared = Self(
        library: .libraryDirectory,
        directory: FileManager.default.temporaryDirectory.appendingPathComponent("com.paste.app.file-exports", isDirectory: true)
    )
    let library: URL
    let directory: URL

    struct Representation: Sendable {
        let url: URL
        let image: (data: Data, type: UTType)?
        let isStaticPreview: Bool
    }

    @concurrent
    func prepare(_ files: [FileReference], forDrag: Bool = false) async throws -> (items: [Representation], directories: [URL]) {
        let manager = FileManager.default
        let roots = ["Containers", "Group Containers"].map { library.appendingPathComponent($0, isDirectory: true).path + "/" }
        var directories = [URL]()
        do {
            let items = try files.enumerated().map { index, reference -> Representation in
                try Task.checkCancellation()
                let file = URL(fileURLWithPath: reference.displayPath(at: index))
                let ext = file.pathExtension.lowercased()
                let image = reference.image.flatMap { try? $0.readImage(for: ext) }
                // A receiver may prefer inline pixels over the URL. Do not offer
                // a still preview alongside an available animated original.
                let preview = ext == "gif" && image?.type != .gif
                let container = reference.path != nil && roots.contains { file.standardizedFileURL.path.hasPrefix($0) }
                let readable = reference.exists && manager.isReadableFile(atPath: file.path)
                if readable && (!container || forDrag) {
                    return Representation(url: file, image: preview ? nil : image, isStaticPreview: false)
                }
                if !readable && image == nil {
                    throw PasteExecutor.Failure.fileAccessDenied
                }
                // Separate directories preserve names even for duplicates in a batch.
                let folder = directory.appendingPathComponent(UUID().uuidString, isDirectory: true)
                try manager.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                directories.append(folder)
                let copy = folder.appendingPathComponent(file.lastPathComponent, isDirectory: false)
                if readable {
                    do {
                        guard try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                            throw PasteExecutor.Failure.fileAccessDenied
                        }
                        try manager.copyItem(at: file, to: copy)
                        return Representation(url: copy, image: preview ? nil : image, isStaticPreview: false)
                    } catch {
                        if image == nil { throw error }
                    }
                }
                guard let image else { throw PasteExecutor.Failure.fileAccessDenied }
                if preview {
                    let png = image.type == .png ? image.data : try firstFramePng(bytes: image.data)
                    let destination = copy.deletingPathExtension().appendingPathExtension("png")
                    try png.write(to: destination, options: .atomic)
                    return Representation(url: destination, image: (png, .png), isStaticPreview: true)
                }
                var destination = copy
                if UTType(filenameExtension: ext) != image.type, let format = image.type.preferredFilenameExtension {
                    destination = copy.deletingPathExtension().appendingPathExtension(format)
                }
                try image.data.write(to: destination, options: .atomic)
                return Representation(url: destination, image: image, isStaticPreview: false)
            }
            return (items, directories)
        } catch {
            for folder in directories { try? manager.removeItem(at: folder) }
            if error is CancellationError { throw error }
            throw PasteExecutor.Failure.fileAccessDenied
        }
    }

    func removeExpired(now: Date = .now) {
        let manager = FileManager.default
        let keys: Set<URLResourceKey> = [.creationDateKey, .isDirectoryKey, .isSymbolicLinkKey]
        guard let folders = try? manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys)) else { return }
        let cutoff = now.addingTimeInterval(-24 * 3600)
        for folder in folders where UUID(uuidString: folder.lastPathComponent) != nil {
            guard let values = try? folder.resourceValues(forKeys: keys), values.isDirectory == true,
                  values.isSymbolicLink != true, let created = values.creationDate, created < cutoff else { continue }
            try? manager.removeItem(at: folder)
        }
    }
}

private extension FileImage {
    func readImage(for fileExtension: String) throws -> (data: Data, type: UTType) {
        let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: blobPath))
        defer { try? handle.close() }
        try handle.seek(toOffset: offset)
        guard let data = try handle.read(upToCount: Int(length)), data.count == length,
              let type = UTType(filenameExtension: format, conformingTo: .image) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        // WeCom supplies TIFF pixels for PNG file URLs. Keep the exported
        // file and the inline clipboard representation in the same encoding.
        if fileExtension == "png", type == .tiff {
            return (try firstFramePng(bytes: data), .png)
        }
        return (data, type)
    }
}

extension FileReference {
    func displayPath(at index: Int) -> String {
        path ?? "Image-\(index + 1).\(image?.format ?? "png")"
    }
}
