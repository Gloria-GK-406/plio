import Foundation
import PasteCoreBridge
import Synchronization
import Testing

struct TestStore {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let engine: PasteEngine

    init(listener: (any EngineEventListener)? = nil) throws {
        engine = try PasteEngine.open(dataDir: dir.path, deviceId: UUID().uuidString, eventListener: listener)
    }

    func remove() throws { try FileManager.default.removeItem(at: dir) }
}

let pixel = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4b84EAANxATmj6axwAAAAAElFTkSuQmCC")!

final class EventRecorder: EngineEventListener {
    let updates = Mutex<[(String, ItemUpdateCause)]>([])
    let background = Mutex(false)
    let resets = Mutex(0)
    func onItemUpdated(card: CardSummary, cause: ItemUpdateCause) {
        updates.withLock { $0.append((card.id, cause)) }
        background.withLock { $0 = $0 || !Thread.isMainThread }
    }
    func onHistoryChanged() { resets.withLock { $0 += 1 } }
}

@Test func bridgeRoundTrip() async throws {
    let listener = EventRecorder()
    let store = try TestStore(listener: listener)
    defer { try? store.remove() }
    let engine = store.engine
    let damagedImage = RawClipboardSnapshot(sourceAppId: "image", sourceAppName: "Preview", image: Data([0]))
    #expect(try engine.ingest(snapshot: damagedImage) == .ignored(.unsupported))
    var text = RawClipboardSnapshot(sourceAppId: "editor", sourceAppName: "Editor", text: "blue note")
    let first = try await Task.detached { [text] in try engine.ingest(snapshot: text) }.value
    guard case let .inserted(card) = first else { Issue.record("expected text insertion"); return }
    #expect(listener.background.withLock { $0 })
    let samples = [
        RawClipboardSnapshot(sourceAppId: "editor", sourceAppName: "Editor", text: "https://blue.example"),
        .init(sourceAppId: "editor", sourceAppName: "Editor", text: "#3B82F6"),
        .init(sourceAppId: "files", sourceAppName: "Finder", files: [store.dir.path]),
        .init(sourceAppId: "image", sourceAppName: "Preview", image: pixel)
    ]
    for sample in samples { _ = try engine.ingest(snapshot: sample) }
    text.sourceAppId = "notes"
    text.sourceAppName = "Notes"
    guard case let .bumped(bumped) = try engine.ingest(snapshot: text) else {
        Issue.record("expected bump"); return
    }
    #expect(bumped.id == card.id)
    let page = try engine.queryCards(filter: .init())
    #expect(page.items.first?.id == card.id)
    #expect(Set(page.items.map(\.kind)) == [.text, .link, .color, .image, .files])
    #expect(page.items.count == 5)
    let filter = QueryFilter(query: "blue", kinds: [.text, .link], sourceAppIds: ["editor"])
    let filtered = try engine.queryCards(filter: filter)
    #expect(filtered.items.map(\.previewText) == ["https://blue.example"])
    #expect(try engine.listSourceApps().first { $0.id == "editor" }?.name == "Editor")
    #expect(try engine.loadItemDetail(id: card.id) == .text(text: "blue note", rich: nil))
    let link = try #require(filtered.items.first)
    try engine.updateLinkMetadata(id: link.id, title: "Blue", faviconBlobHash: nil)
    let events = listener.updates.withLock { $0 }
    #expect(events.map { $0.1 } == Array(repeating: .capture, count: 6) + [.linkMetadata])
    #expect(events.last?.0 == link.id)
    let settings = try engine.updateSettings(patch: .init(retentionPolicy: .days365, soundEnabled: true))
    #expect(settings.soundEnabled && settings.retentionPolicy == .days365)
    #expect(try engine.getSettings() == settings)
    let shortcut = try engine.updateSettings(patch: .init(shortcut: .custom(value: "cmd+opt+v"), plainTextKey: .command))
    #expect(shortcut.shortcut == "cmd+opt+v")
    #expect(shortcut.plainTextKey == .command)
    let reopened = try PasteEngine.open(dataDir: store.dir.path, deviceId: "second", eventListener: nil)
    #expect(try reopened.getSettings() == shortcut)
    #expect(try reopened.updateSettings(patch: .init(shortcut: .platformDefault)).shortcut == nil)
    try engine.setCapturePaused(untilEpochMs: Int64.max)
    #expect(try engine.isCapturePaused())
    #expect(try engine.ingest(snapshot: text) == .ignored(.paused))
    try engine.setCapturePaused(untilEpochMs: nil)
    try engine.deleteItem(id: card.id)
    #expect(throws: PasteError.self) { try engine.loadItemDetail(id: card.id) }
    try engine.runMaintenanceGc()
    try engine.clearHistory()
    #expect(try engine.queryCards(filter: .init()).items.isEmpty)
    #expect(listener.resets.withLock { $0 } >= 2)
}

@Test func customRetentionRoundTripsThroughBridge() throws {
    let store = try TestStore()
    defer { try? store.remove() }

    let settings = try store.engine.updateSettings(patch: .init(retentionPolicy: .customDays(days: 2)))
    #expect(settings.retentionPolicy == .customDays(days: 2))
    #expect(try store.engine.getSettings().retentionPolicy == .customDays(days: 2))

    let reopened = try PasteEngine.open(dataDir: store.dir.path, deviceId: "second", eventListener: nil)
    #expect(try reopened.getSettings().retentionPolicy == .customDays(days: 2))
    let year = try reopened.updateSettings(patch: .init(retentionPolicy: .customDays(days: 365)))
    #expect(year.retentionPolicy == .days365)
    let forever = try reopened.updateSettings(patch: .init(retentionPolicy: .forever))
    #expect(forever.retentionPolicy == .forever)
}

@Test func pinboardsRoundTripThroughUniFFI() throws {
    let store = try TestStore()
    defer { try? store.remove() }
    let engine = store.engine
    guard case let .inserted(card) = try engine.ingest(snapshot: .init(sourceAppId: "app", sourceAppName: "App", text: "正文")) else {
        Issue.record("缺少捕获记录"); return
    }
    let board = try engine.createPinboard(name: "草稿", color: .teal)
    #expect(try engine.pinItem(pinboardId: board.id, itemId: card.id))
    #expect(try !engine.pinItem(pinboardId: board.id, itemId: card.id))
    let renamed = try engine.renameItem(id: card.id, title: "封面")
    #expect(renamed.pinboardIds == [board.id])
    #expect(renamed.customTitle == "封面")
    #expect(renamed.inHistory)
    try engine.clearHistory()
    #expect(try engine.queryCards(filter: .init()).items.isEmpty)
    var pinnedOnly = renamed
    pinnedOnly.inHistory = false
    #expect(try engine.queryCards(filter: .init(scope: .all, query: "封")).items == [pinnedOnly])
    #expect(try engine.queryCards(filter: .init(scope: .pinboard(id: board.id))).items == [pinnedOnly])
    #expect(try engine.listPinboards().first?.itemCount == 1)
    try engine.deleteItemPermanently(id: card.id)
    #expect(try engine.listPinboards().first?.itemCount == 0)
}
