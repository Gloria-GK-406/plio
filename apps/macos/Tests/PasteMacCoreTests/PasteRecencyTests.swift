import AppKit
import PasteCoreBridge
@testable import PasteMacCore
import Testing

@MainActor @Test func successfulPasteMovesExistingItemToFront() async throws {
    let store = try TestStore()
    defer { try? store.remove() }
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let engine = store.engine
    let monitor = ClipboardMonitor(
        board: board, engine: engine, icons: AppIconCache(dataDirectory: store.dir),
        settings: try engine.getSettings()
    )
    var trusted = false
    let executor = PasteExecutor(
        engine: engine, board: board, monitor: monitor, isTrusted: { trusted },
        frontmostPID: { 101 }, sendPaste: {}
    )
    let old = try engine.ingest(snapshot: .init(sourceAppId: "original", sourceAppName: "Original", text: "older"))
    let new = try engine.ingest(snapshot: .init(sourceAppId: "latest", sourceAppName: "Latest", text: "newer"))
    guard case let .inserted(older) = old, case let .inserted(newer) = new else {
        Issue.record("Expected two history entries")
        return
    }
    #expect(try engine.queryCards(filter: .init()).items.map(\.id) == [newer.id, older.id])

    #expect(try await executor.paste(id: older.id) {} == .copiedNeedsAccessibilityPermission)
    #expect(try engine.queryCards(filter: .init()).items == [newer, older])

    trusted = true
    _ = try engine.updateSettings(patch: .init(pasteMode: .copyToClipboard))
    #expect(try await executor.paste(id: older.id) {} == .copied)
    #expect(try engine.queryCards(filter: .init()).items == [newer, older])

    _ = try engine.updateSettings(patch: .init(pasteMode: .pasteToActiveApp))
    #expect(try await executor.paste(id: older.id) {} == .pasted)
    #expect(board.string(forType: .string) == "older")
    #expect(try await monitor.poll() == nil)

    let cards = try engine.queryCards(filter: .init()).items
    #expect(cards.map(\.id) == [older.id, newer.id])
    let pasted = try #require(cards.first(where: { $0.id == older.id }))
    #expect(pasted.sourceAppId == older.sourceAppId)
    #expect(pasted.createdAt == older.createdAt)
    #expect(pasted.updatedAt > older.updatedAt)
}
