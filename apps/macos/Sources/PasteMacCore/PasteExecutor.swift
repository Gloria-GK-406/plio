import AppKit
import ApplicationServices
import Carbon.HIToolbox
import PasteCoreBridge
import UniformTypeIdentifiers

public enum PasteOutcome: Equatable, Sendable {
    case pasted, copiedNeedsAccessibilityPermission, missingFiles, noPlainText
}

@MainActor
public final class PasteExecutor {
    enum Failure: Error { case writeFailed, eventUnavailable, clipboardChanged }
    private let engine: PasteEngine
    private let board: NSPasteboard
    private let monitor: ClipboardMonitor
    private let isTrusted: () -> Bool
    private let sendPaste: @MainActor () throws -> Void

    init(engine: PasteEngine, board: NSPasteboard, monitor: ClipboardMonitor,
         isTrusted: @escaping () -> Bool = AXIsProcessTrusted,
         sendPaste: @escaping @MainActor () throws -> Void = PasteExecutor.sendCommandV) {
        self.engine = engine
        self.board = board
        self.monitor = monitor
        self.isTrusted = isTrusted
        self.sendPaste = sendPaste
    }

    public func paste(id: String, asPlainText: Bool = false, dismiss: () -> Void) async throws -> PasteOutcome {
        let detail = try engine.loadItemDetail(id: id)
        let items = try representations(of: detail, plain: asPlainText)
        guard !items.isEmpty else {
            if case .files = detail { return .missingFiles }
            return .noPlainText
        }
        let version = try write(items)
        let authorized = isTrusted()
        dismiss()
        guard authorized else { return .copiedNeedsAccessibilityPermission }
        try await Task.sleep(for: .milliseconds(30))
        guard board.changeCount == version else { throw Failure.clipboardChanged }
        try sendPaste()
        if try engine.getSettings().soundEnabled { SoundFeedback.play() }
        return .pasted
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

    private func representations(of detail: ItemDetail, plain: Bool) throws -> [NSPasteboardItem] {
        let item = NSPasteboardItem()
        switch detail {
        case let .text(text, rich):
            return [textItem(text, rich: plain ? nil : rich)]
        case let .link(url, _, _, _, _):
            item.setString(url, forType: .string)
            if !plain { item.setString(url, forType: .URL) }
        case let .color(text, _):
            item.setString(text, forType: .string)
        case let .image(path, _, _, format):
            return try plain ? [] : [imageItem(path: path, format: format)]
        case let .files(files):
            return fileItems(files, plain: plain)
        }
        return [item]
    }

    private func textItem(_ text: String, rich: RichPayload?) -> NSPasteboardItem {
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        if let rich { item.setData(rich.data, forType: rich.format == .rtf ? .rtf : .html) }
        return item
    }

    private func imageItem(path: String, format: String) throws -> NSPasteboardItem {
        guard let type = UTType(filenameExtension: format, conformingTo: .image) else { throw Failure.writeFailed }
        let item = NSPasteboardItem()
        item.setData(try Data(contentsOf: URL(fileURLWithPath: path)), forType: .init(type.identifier))
        return item
    }

    private func fileItems(_ files: [FileReference], plain: Bool) -> [NSPasteboardItem] {
        let paths = files.filter(\.exists).map(\.path)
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
