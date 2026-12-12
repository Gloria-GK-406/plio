import Foundation
import PasteCoreBridge
@testable import PasteMacCore

func makeTestCard(id: String, text: String = "sample", updatedAt: Int64 = 100) -> CardSummary {
    CardSummary(
        id: id,
        kind: .text,
        previewText: text,
        metadata: .text(characters: UInt64(text.count), lines: 1, richFormat: nil),
        thumbnailPath: nil,
        sourceAppId: "app",
        sourceAppName: "App",
        byteSize: UInt64(text.utf8.count),
        createdAt: updatedAt,
        updatedAt: updatedAt
    )
}

@MainActor
final class ControlledDataSource: PanelDataSource {
    var boards: [Pinboard] = []
    var queryHandler: (@MainActor (QueryFilter) async throws -> CardPage)?
    var listPinboardsHandler: (@MainActor () async throws -> [Pinboard])?
    var onBatch: (([String], CardBatchAction) async throws -> Bool)?
    var onCreate: (() async -> Void)?
    var onPin: ((String, String) async throws -> Bool)?
    var onUnpin: ((String, String) async throws -> Void)?
    var onRemoval: ((String, String?, Bool) async throws -> Void)?
    var onMove: (() async throws -> Void)?
    var onRename: ((String, String?) async throws -> CardSummary)?
    var onDetail: ((String) async throws -> ItemDetail)?
    var moveCalls: [(boardID: String, cardID: String, toIndex: UInt32)] = []
    var reorderCalls: [[String]] = []

    func listPinboards() async throws -> [Pinboard] {
        if let listPinboardsHandler { return try await listPinboardsHandler() }
        return boards
    }
    func createPinboard(name: String, color: PinboardColor, pinCardIDs: [String]) async throws -> Pinboard {
        await onCreate?()
        let board = Pinboard(id: UUID().uuidString, name: name, color: color,
                             position: Int64(boards.count), itemCount: UInt64(pinCardIDs.count))
        boards.append(board)
        return board
    }
    func applyCardBatch(ids: [String], action: CardBatchAction) async throws -> Bool {
        try await onBatch?(ids, action) ?? true
    }
    func updatePinboard(id: String, name: String?, color: PinboardColor?) async throws -> Pinboard {
        boards.first { $0.id == id } ?? Pinboard(id: id, name: name ?? "", color: color ?? .blue, position: 0, itemCount: 0)
    }
    func deletePinboardIfEmpty(id: String) async throws -> DeletePinboardResult { .deleted }
    func deletePinboard(id: String) async throws {}
    func reorderPinboards(ids: [String]) async throws {
        reorderCalls.append(ids)
        boards = ids.compactMap { id in boards.first { $0.id == id } }
    }
    func pinItem(pinboardId: String, itemId: String) async throws -> Bool {
        try await onPin?(pinboardId, itemId) ?? true
    }
    func removeItemReference(itemId: String, pinboardId: String?, requireRetained: Bool) async throws {
        if let onRemoval { try await onRemoval(itemId, pinboardId, requireRetained) }
        else if let pinboardId { try await onUnpin?(pinboardId, itemId) }
    }
    func movePinboardItem(pinboardId: String, itemId: String, toIndex: UInt32) async throws {
        moveCalls.append((pinboardId, itemId, toIndex))
        try await onMove?()
    }
    func renameItem(id: String, title: String?) async throws -> CardSummary {
        if let onRename { return try await onRename(id, title) }
        var card = makeTestCard(id: id)
        card.customTitle = title
        return card
    }
    func deleteItemPermanently(id: String) async throws {}
    func queryCards(filter: QueryFilter) async throws -> CardPage {
        if let queryHandler { return try await queryHandler(filter) }
        return CardPage(items: [], nextCursor: nil)
    }
    var apps: [SourceAppSummary] = []
    func listSourceApps() async throws -> [SourceAppSummary] { apps }
    func loadItemDetail(id: String) async throws -> ItemDetail {
        try await onDetail?(id) ?? .text(text: "", rich: nil)
    }
    var paused = false
    func isCapturePaused() async throws -> Bool { paused }
    func getSettings() async throws -> PasteCoreBridge.Settings {
        PasteCoreBridge.Settings(
            retentionPolicy: .days30,
            maxItemBytes: 10 * 1024 * 1024,
            ignoredApps: [],
            linkPreviews: false,
            soundEnabled: false,
            launchAtLogin: false,
            shortcut: nil,
            pasteMode: .pasteToActiveApp,
            alwaysPastePlainText: false,
            quickPasteModifier: .command,
            plainTextKey: .shift,
            ignoreConcealed: true,
            ignoreTransient: true,
            showDuringScreenSharing: false,
            ignoredAppsInitialized: false
        )
    }
    nonisolated func blobURL(for hash: String) -> URL? { nil }
}
