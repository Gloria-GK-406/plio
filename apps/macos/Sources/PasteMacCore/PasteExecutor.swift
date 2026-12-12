import AppKit
import ApplicationServices
import Carbon.HIToolbox
import OSLog
import PasteCoreBridge
import UniformTypeIdentifiers

public enum PasteOutcome: Equatable, Sendable {
    case pasted, copied, copiedTargetChanged, copiedNeedsAccessibilityPermission, missingFiles, noPlainText
}

/// The only disposable URL is the one created by this image export. File
/// cards also carry file URLs, but those always belong to the user.
@MainActor
final class PasteboardPayload {
    let items: [NSPasteboardItem]
    private var imageExport: URL?

    fileprivate init(_ items: [NSPasteboardItem], imageExport: URL? = nil) {
        self.items = items
        self.imageExport = imageExport
    }

    func handedToReceiver() { imageExport = nil }

    deinit {
        guard let imageExport else { return }
        Task.detached(priority: .utility) {
            try? FileManager.default.removeItem(at: imageExport)
        }
    }
}

@MainActor
public final class PasteExecutor {
    enum Failure: Error { case writeFailed, eventUnavailable, clipboardChanged }
    private let engine: PasteEngine
    private let board: NSPasteboard
    private let monitor: ClipboardMonitor
    private let readDetail: (String) async throws -> ItemDetail
    private let frontmostPID: @MainActor () -> pid_t?
    private var isPasting = false
    private let isTrusted: () -> Bool
    private let sendPaste: @MainActor () throws -> Void

    init(engine: PasteEngine, board: NSPasteboard, monitor: ClipboardMonitor,
         isTrusted: @escaping () -> Bool = AXIsProcessTrusted,
         frontmostPID: @escaping @MainActor () -> pid_t? = SourceApplication.frontmostPID,
         readDetail: ((String) async throws -> ItemDetail)? = nil,
         sendPaste: @escaping @MainActor () throws -> Void = PasteExecutor.sendCommandV) {
        self.engine = engine
        self.board = board
        self.monitor = monitor
        self.frontmostPID = frontmostPID
        self.readDetail = readDetail ?? engine.readDetail
        self.isTrusted = isTrusted
        self.sendPaste = sendPaste
    }

    public func paste(id: String, asPlainText: Bool = false, dismiss: () -> Void) async throws -> PasteOutcome {
        try await paste(id: id, asPlainText: asPlainText, target: frontmostPID(), isCurrent: { true }, dismiss: dismiss)
    }

    func paste(id: String, asPlainText: Bool, target: pid_t?, isCurrent: () -> Bool,
               dismiss: () -> Void) async throws -> PasteOutcome {
        guard !isPasting else { throw CancellationError() }
        isPasting = true
        defer { isPasting = false }
        let settings = try await engine.readSettings()
        let effectivePlain = asPlainText || settings.alwaysPastePlainText
        let detail = try await readDetail(id)
        let items = try await Self.representations(of: detail, plain: effectivePlain).items
        try Task.checkCancellation()
        guard isCurrent() else { throw CancellationError() }
        guard !items.isEmpty else {
            if case .files = detail { return .missingFiles }
            return .noPlainText
        }
        let version = try write(items)
        dismiss()
        if settings.pasteMode == .copyToClipboard {
            if settings.soundEnabled { SoundFeedback.copy.play() }
            return .copied
        }
        return try await pasteIfTargetUnchanged(
            id: id, version: version, target: target, isCurrent: isCurrent, soundEnabled: settings.soundEnabled
        )
    }

    private func pasteIfTargetUnchanged(
        id: String, version: Int, target: pid_t?, isCurrent: () -> Bool, soundEnabled: Bool
    ) async throws -> PasteOutcome {
        guard isTrusted() else { return .copiedNeedsAccessibilityPermission }
        try await Task.sleep(for: .milliseconds(30))
        guard board.changeCount == version else { throw Failure.clipboardChanged }
        guard isCurrent(), let target, frontmostPID() == target else { return .copiedTargetChanged }
        try sendPaste()
        if soundEnabled { SoundFeedback.paste.play() }
        do { try await engine.recordItemPastedOffMain(id: id) }
        catch { Logger.paste.error("Could not update pasted item recency: \(error.localizedDescription)") }
        return .pasted
    }

    func copyText(_ text: String) throws {
        _ = try write([Self.textItem(text, rich: nil)])
    }

    private func write(_ items: [NSPasteboardItem]) throws -> Int {
        for item in items {
            guard item.setData(Data(), forType: .pasteSelfOrigin) else { throw Failure.writeFailed }
        }
        board.clearContents()
        guard board.writeObjects(items) else { throw Failure.writeFailed }
        let version = board.changeCount
        monitor.recordInternalWrite(version)
        return version
    }

    static func representations(of detail: ItemDetail, plain: Bool, forDrag: Bool = false) async throws -> PasteboardPayload {
        let item = NSPasteboardItem()
        switch detail {
        case let .text(text, rich):
            return PasteboardPayload([textItem(text, rich: plain ? nil : rich)])
        case let .link(url, _, _, _, _):
            item.setString(url, forType: .string)
            if !plain { item.setString(url, forType: .URL) }
        case let .color(text, _):
            item.setString(text, forType: .string)
        case let .image(path, _, _, format):
            return try await imageItem(path: path, format: format, includeURL: forDrag)
        case let .files(files):
            return PasteboardPayload(fileItems(files, plain: plain))
        }
        return PasteboardPayload([item])
    }

    private static func textItem(_ text: String, rich: RichPayload?) -> NSPasteboardItem {
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        if let rich { item.setData(rich.data, forType: rich.format == .rtf ? .rtf : .html) }
        return item
    }

    private static func imageItem(path: String, format: String, includeURL: Bool) async throws -> PasteboardPayload {
        guard let type = UTType(filenameExtension: format, conformingTo: .image) else { throw Failure.writeFailed }
        let item = NSPasteboardItem()
        let (bytes, export) = try await imageData(at: URL(fileURLWithPath: path), exportExtension: includeURL ? format : nil)
        item.setData(bytes, forType: .init(type.identifier))
        if let export { item.setString(export.absoluteString, forType: .fileURL) }
        return PasteboardPayload([item], imageExport: export)
    }

    @concurrent
    private static func imageData(at url: URL, exportExtension: String?) async throws -> (Data, URL?) {
        let bytes = try Data(contentsOf: url)
        try Task.checkCancellation()
        let export = try exportExtension.map { try DragImageExports.shared.write(bytes, fileExtension: $0) }
        return (bytes, export)
    }

    private static func fileItems(_ files: [FileReference], plain: Bool) -> [NSPasteboardItem] {
        guard files.allSatisfy(\.exists) else { return [] }
        let paths = files.map(\.path)
        guard !paths.isEmpty else { return [] }
        if plain {
            let item = NSPasteboardItem()
            item.setString(paths.joined(separator: "\n"), forType: .string)
            return [item]
        }
        return paths.map { path in
            let item = NSPasteboardItem()
            item.setString(URL(fileURLWithPath: path).absoluteString, forType: .fileURL)
            return item
        }
    }

    private static func sendCommandV() throws {
        for event in try commandVEvents() { event.post(tap: .cghidEventTap) }
    }

    static func commandVEvents() throws -> [CGEvent] {
        guard let source = CGEventSource(stateID: .privateState),
              let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false)
        else { throw Failure.eventUnavailable }
        down.flags = .maskCommand
        up.flags = .maskCommand
        return [down, up]
    }
}
