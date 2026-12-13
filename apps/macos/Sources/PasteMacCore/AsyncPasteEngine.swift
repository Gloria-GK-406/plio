import Foundation
import PasteCoreBridge

public protocol PanelDataSource: Sendable {
    func listPinboards() async throws -> [Pinboard]
    func createPinboard(name: String, color: PinboardColor, pinCardIDs: [String]) async throws -> Pinboard
    func applyCardBatch(ids: [String], action: CardBatchAction) async throws -> Bool
    func updatePinboard(id: String, name: String?, color: PinboardColor?) async throws -> Pinboard
    func deletePinboardIfEmpty(id: String) async throws -> DeletePinboardResult
    func deletePinboard(id: String) async throws
    func reorderPinboards(ids: [String]) async throws
    func pinItem(pinboardId: String, itemId: String) async throws -> Bool
    func removeItemReference(itemId: String, pinboardId: String?, requireRetained: Bool) async throws
    func movePinboardItem(pinboardId: String, itemId: String, toIndex: UInt32) async throws
    func renameItem(id: String, title: String?) async throws -> CardSummary
    func deleteItemPermanently(id: String) async throws
    func queryCards(filter: QueryFilter) async throws -> CardPage
    func listSourceApps() async throws -> [SourceAppSummary]
    func loadItemDetail(id: String) async throws -> ItemDetail
    func isCapturePaused() async throws -> Bool
    func getSettings() async throws -> Settings
    func blobURL(for hash: String) -> URL?
}

enum ContentEdit: Sendable {
    case text(String, RichPayload?)
    case rotateImage(clockwiseQuarters: UInt8)
}

protocol ContentEditing: Sendable {
    func loadEditable(id: String) async throws -> EditableContent
    func editItem(version: ContentVersion, change: ContentEdit) async throws -> CardSummary
}

/// Offloads every synchronous Rust FFI call off `@MainActor` via `@concurrent` so
/// background ingest locks (e.g. large 5K image encoding) never stall panel presentation or typing.
public struct PasteEngineBackend: PanelDataSource, ContentEditing {
    private let engine: PasteEngine
    private let blobsDirectory: URL

    var onEdited: @MainActor @Sendable (CardSummary) -> Void = { _ in }

    public init(engine: PasteEngine, dataDirectory: URL) {
        self.engine = engine
        blobsDirectory = dataDirectory.appendingPathComponent("blobs", isDirectory: true)
    }

    @concurrent public func listPinboards() async throws -> [Pinboard] {
        try engine.listPinboards()
    }

    @concurrent public func createPinboard(name: String, color: PinboardColor, pinCardIDs: [String]) async throws -> Pinboard {
        try engine.createPinboardWithItems(name: name, color: color, itemIds: pinCardIDs)
    }

    @concurrent public func applyCardBatch(ids: [String], action: CardBatchAction) async throws -> Bool {
        try engine.applyCardBatch(itemIds: ids, action: action)
    }

    @concurrent public func updatePinboard(id: String, name: String?, color: PinboardColor?) async throws -> Pinboard {
        try engine.updatePinboard(id: id, name: name, color: color)
    }

    @concurrent public func deletePinboardIfEmpty(id: String) async throws -> DeletePinboardResult {
        try engine.deletePinboardIfEmpty(id: id)
    }

    @concurrent public func deletePinboard(id: String) async throws {
        try engine.deletePinboard(id: id)
    }

    @concurrent public func reorderPinboards(ids: [String]) async throws {
        try engine.reorderPinboards(ids: ids)
    }

    @concurrent public func pinItem(pinboardId: String, itemId: String) async throws -> Bool {
        try engine.pinItem(pinboardId: pinboardId, itemId: itemId)
    }

    @concurrent public func removeItemReference(itemId: String, pinboardId: String?, requireRetained: Bool) async throws {
        try engine.removeItemReference(itemId: itemId, pinboardId: pinboardId, requireRetained: requireRetained)
    }

    @concurrent public func movePinboardItem(pinboardId: String, itemId: String, toIndex: UInt32) async throws {
        try engine.movePinboardItem(pinboardId: pinboardId, itemId: itemId, toIndex: toIndex)
    }

    @concurrent public func renameItem(id: String, title: String?) async throws -> CardSummary {
        try engine.renameItem(id: id, title: title)
    }

    @concurrent public func deleteItemPermanently(id: String) async throws {
        try engine.deleteItemPermanently(id: id)
    }

    @concurrent
    public func queryCards(filter: QueryFilter) async throws -> CardPage {
        try Task.checkCancellation()
        return try engine.queryCards(filter: filter)
    }

    @concurrent
    public func listSourceApps() async throws -> [SourceAppSummary] {
        try Task.checkCancellation()
        return try engine.listSourceApps()
    }

    @concurrent func loadEditable(id: String) async throws -> EditableContent {
        try engine.loadEditable(id: id)
    }

    @concurrent func editItem(version: ContentVersion, change: ContentEdit) async throws -> CardSummary {
        let saved = switch change {
        case let .text(text, rich): try engine.editItem(version: version, text: text, rich: rich)
        case let .rotateImage(turns): try engine.rotateImage(version: version, clockwiseQuarters: turns)
        }
        await onEdited(saved)
        return saved
    }

    public func loadItemDetail(id: String) async throws -> ItemDetail {
        try await engine.readDetail(id: id)
    }

    public func isCapturePaused() async throws -> Bool {
        try await engine.readCapturePaused()
    }

    public func getSettings() async throws -> Settings {
        try await engine.readSettings()
    }

    @concurrent
    func indexImageTextBatch() async throws {
        let deadline = ContinuousClock.now + .milliseconds(650)
        for _ in 0..<8 {
            try Task.checkCancellation()
            guard let job = try engine.nextImageTextJob() else { return }
            var text: String?
            if let original = blobURL(for: job.blobHash) {
                text = try? await ImageTextRecognition.text(in: original)
            }
            try Task.checkCancellation()
            _ = try engine.finishImageText(job: job, text: text)
            if ContinuousClock.now >= deadline { return }
        }
    }

    public func blobURL(for hash: String) -> URL? {
        guard hash.count == 64,
              hash.utf8.allSatisfy({ ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }) else {
            return nil
        }
        let shard = String(hash.prefix(2))
        return blobsDirectory.appendingPathComponent(shard, isDirectory: true).appendingPathComponent(hash)
    }
}

extension PasteEngine {
    @concurrent func readMonitorState() async throws -> MonitorState {
        try monitorState()
    }

    @concurrent func readCapturePaused() async throws -> Bool {
        try isCapturePaused()
    }

    @concurrent func readSettings() async throws -> Settings {
        try getSettings()
    }

    @concurrent func updateImageTextSearch(_ enabled: Bool) async throws -> Settings {
        try updateSettings(patch: .init(imageTextSearch: enabled))
    }

    @concurrent func readStorageStats() async throws -> StorageStats {
        try getStorageStats()
    }

    @concurrent func clearHistoryOffMain() async throws {
        try clearHistory()
    }

    @concurrent func readDetail(id: String) async throws -> ItemDetail {
        try loadItemDetail(id: id)
    }

    @concurrent func readLiveIDs(_ ids: [String]) async throws -> Set<String> {
        try Set(liveItemIds(ids: ids))
    }

    @concurrent func recordItemsPastedOffMain(ids: [String]) async throws {
        if ids.count == 1, let id = ids.first { try recordItemPasted(id: id) }
        else { try recordItemsPasted(ids: ids) }
    }
}
