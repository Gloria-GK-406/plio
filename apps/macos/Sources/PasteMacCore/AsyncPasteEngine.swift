import Foundation
import PasteCoreBridge

public protocol PanelDataSource: Sendable {
    func queryCards(filter: QueryFilter) async throws -> CardPage
    func listSourceApps() async throws -> [SourceAppSummary]
    func deleteItem(id: String) async throws
    func loadItemDetail(id: String) async throws -> ItemDetail
    func isCapturePaused() async throws -> Bool
    func getSettings() async throws -> Settings
    func blobURL(for hash: String) -> URL?
}

/// Offloads every synchronous Rust FFI call off `@MainActor` via `@concurrent` so
/// background ingest locks (e.g. large 5K image encoding) never stall panel presentation or typing.
public struct PasteEngineBackend: PanelDataSource {
    private let engine: PasteEngine
    private let blobsDirectory: URL

    public init(engine: PasteEngine, dataDirectory: URL) {
        self.engine = engine
        blobsDirectory = dataDirectory.appendingPathComponent("blobs", isDirectory: true)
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

    @concurrent
    public func deleteItem(id: String) async throws {
        try engine.deleteItem(id: id)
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

    @concurrent func recordItemPastedOffMain(id: String) async throws {
        try recordItemPasted(id: id)
    }
}
