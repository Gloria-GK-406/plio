import AppKit
import PasteCoreBridge
import Synchronization
@testable import PasteMacCore
import Testing
import Vision

private actor InterruptedImageTextBatch {
    private var interrupted = false

    func run(_ engine: PasteEngine) throws {
        while let job = try engine.nextImageTextJob() {
            _ = try engine.finishImageText(job: job, text: "processed")
            if !interrupted {
                interrupted = true
                throw PasteError.Storage(message: "database is locked")
            }
        }
    }
}

@MainActor @Test(arguments: [true, false])
func imageTextWorkerCancelsInFlightBatchWhenPausedOrDisabled(pause: Bool) async throws {
    let store = try TestStore()
    defer { try? store.remove() }
    var state = try store.engine.monitorState()
    state.settings.imageTextSearch = true
    let started = Mutex(0)
    let cancelled = Mutex(false)
    let worker = ImageTextWorker(initialRevision: state.imageTextRevision, indexBatch: {
        started.withLock { $0 += 1 }
        do { try await Task.sleep(for: .seconds(10)) }
        catch { cancelled.withLock { $0 = Task.isCancelled } }
    }, onIndexChanged: { Issue.record("Unchanged index should not trigger a refresh") })
    defer { worker.cancel() }
    worker.poll(state)
    try await waitUntil { started.withLock { $0 == 1 } }
    worker.poll(state)
    state.paused = pause
    state.settings.imageTextSearch = pause
    worker.poll(state)
    try await waitUntil { cancelled.withLock { $0 } }
    #expect(started.withLock { $0 } == 1)
}

@MainActor @Test func imageTextBatchContinuesAfterMissingOriginalsAndYieldsAfterEight() async throws {
    let store = try TestStore()
    defer { try? store.remove() }
    let engine = store.engine
    _ = try engine.updateSettings(patch: .init(imageTextSearch: true))
    for width in 50...58 {
        _ = try engine.ingest(snapshot: .init(sourceAppId: "camera", sourceAppName: "Camera",
                                             image: screenshot(width: width, height: 50)))
    }
    // A missing blob directory exercises the fast failure path without depending on Vision timing.
    let backend = PasteEngineBackend(engine: engine, dataDirectory: store.dir.appendingPathComponent("missing"))
    try await backend.indexImageTextBatch()
    let last = try #require(try engine.nextImageTextJob())
    #expect(!last.retry)
    let oldest = try engine.queryCards(filter: .init()).items.last
    #expect(last.id == oldest?.id)
}

@MainActor @Test func imageTextBackfillResumesAfterStorageErrorAndPublishesPartialResults() async throws {
    let store = try TestStore()
    defer { try? store.remove() }
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let engine = store.engine
    let settings = try engine.updateSettings(patch: .init(imageTextSearch: true))
    for width in [800, 840] {
        _ = try engine.ingest(snapshot: .init(sourceAppId: "camera", sourceAppName: "Camera", image: screenshot(width: width)))
    }
    let batch = InterruptedImageTextBatch()
    var published = 0
    let worker = ImageTextWorker(initialRevision: 0, indexBatch: { try await batch.run(engine) }) { published += 1 }
    let monitor = ClipboardMonitor(board: board, engine: engine, icons: AppIconCache(dataDirectory: store.dir), settings: settings)
    monitor.onStateRead = worker.poll
    monitor.start()
    defer { monitor.stop(); worker.cancel() }
    try await waitUntil(timeout: .seconds(10)) { published == 2 }
    #expect(try engine.queryCards(filter: .init(query: "processed")).items.count == 2)
}

@MainActor @Test func imageTextRefreshReactivatesPaginationWithoutChangingTailCard() async throws {
    let store = try TestStore()
    defer { try? store.remove() }
    let engine = store.engine
    let backend = PasteEngineBackend(engine: engine, dataDirectory: store.dir)
    let panel = PanelViewModel(dataSource: backend, appIcons: AppIconCache(dataDirectory: store.dir)) { _, _, _ in .pasted }
    let image = try screenshot()
    _ = try engine.ingest(snapshot: .init(sourceAppId: "camera", sourceAppName: "Camera", image: image))
    for number in 1...40 {
        _ = try engine.ingest(snapshot: .init(sourceAppId: "notes", sourceAppName: "Notes", text: "Quarterly agenda \(number)"))
    }
    panel.openPanel()
    panel.dispatch(.activateSearch(initialText: "quarterly"))
    await panel.queryTask?.value
    try #require(panel.isCurrentPageReady && panel.cards.count == 40)
    let tail = try #require(panel.cards.last?.id)
    #expect(panel.nextCursor == nil)
    panel.loadMoreIfNeeded(nearCardID: tail)

    _ = try engine.updateSettings(patch: .init(imageTextSearch: true))
    let pendingJob = try engine.nextImageTextJob()
    let job = try #require(pendingJob)
    #expect(try engine.finishImageText(job: job, text: "quarterly"))
    panel.imageTextIndexChanged()
    // The refresh schedules pagination before it returns. Await both operations
    // so unrelated main-actor tests cannot consume a polling deadline.
    await panel.queryTask?.value
    await panel.loadMoreTask?.value
    try #require(panel.cards.count == 41)
    #expect(panel.cards.last?.kind == .image)
    #expect(panel.cards[39].id == tail)
}

@MainActor @Test func imageTextRefreshSkipsHiddenAndUnrelatedSearches() async throws {
    let store = try TestStore()
    defer { try? store.remove() }
    let source = PasteEngineBackend(engine: store.engine, dataDirectory: store.dir)
    let panel = PanelViewModel(dataSource: source, appIcons: AppIconCache(dataDirectory: store.dir)) { _, _, _ in .pasted }
    panel.openPanel()
    await panel.queryTask?.value
    let browsing = panel.queryTask
    panel.imageTextIndexChanged()
    #expect(panel.queryTask == browsing)
    panel.dispatch(.activateSearch(initialText: "agenda"))
    panel.dispatch(.addToken(.kind(.text)))
    panel.dispatch(.updateSearchQuery("agenda"))
    await panel.queryTask?.value
    let textOnly = panel.queryTask
    panel.imageTextIndexChanged()
    #expect(panel.queryTask == textOnly)
    panel.dispatch(.addToken(.kind(.image)))
    panel.dispatch(.updateSearchQuery("agenda"))
    await panel.queryTask?.value
    let images = panel.queryTask
    panel.imageTextIndexChanged()
    #expect(panel.queryTask != images)
    panel.closePanel()
    let hidden = panel.queryTask
    panel.imageTextIndexChanged()
    #expect(panel.queryTask == hidden)
}

@MainActor @Test func imageTextRefreshResumesInterruptedPageWithoutAnotherAppearance() async throws {
    let store = try TestStore()
    defer { try? store.remove() }
    for number in 1...90 {
        _ = try store.engine.ingest(snapshot: .init(sourceAppId: "notes", sourceAppName: "Notes", text: "Quarterly \(number)"))
    }
    let backend = PasteEngineBackend(engine: store.engine, dataDirectory: store.dir)
    let panel = PanelViewModel(dataSource: backend, appIcons: AppIconCache(dataDirectory: store.dir)) { _, _, _ in .pasted }
    panel.openPanel()
    panel.dispatch(.activateSearch(initialText: "quarterly"))
    try await waitUntil { panel.isCurrentPageReady && panel.cards.count == 40 }
    // Removing a visible selection must not cause an extra fetch for a displaced card.
    let first = try #require(panel.cards.first?.id)
    panel.dispatch(.selectCard(id: first))
    try store.engine.deleteItem(id: first)
    panel.imageTextIndexChanged()
    await panel.queryTask?.value
    try #require(panel.cards.count == 40)
    #expect(!panel.cards.contains { $0.id == first })
    let tail = try #require(panel.cards.last?.id)
    panel.imageTextIndexChanged()
    panel.loadMoreIfNeeded(nearCardID: tail)
    panel.cardDisappeared(id: tail)
    await panel.queryTask?.value
    #expect(panel.loadMoreTask == nil)
    #expect(panel.cards.count == 40)
    panel.loadMoreIfNeeded(nearCardID: tail)
    panel.imageTextIndexChanged()
    try await waitUntil { panel.cards.count == 80 }
    #expect(panel.nextCursor != nil)
    #expect(Set(panel.cards.map(\.id)).count == 80)
}

@MainActor @Test(arguments: [false, true], [false, true])
func refreshingSearchPreservesSelectionMadeInFlightOrUnderPreview(preview: Bool, grouped: Bool) async throws {
    let store = try TestStore()
    defer { try? store.remove() }
    let engine = store.engine
    let backend = PasteEngineBackend(engine: engine, dataDirectory: store.dir)
    var pasted: String?
    let panel = PanelViewModel(dataSource: backend, appIcons: AppIconCache(dataDirectory: store.dir)) { id, _, _ in
        pasted = id
        return .pasted
    }
    let board = grouped ? try engine.createPinboard(name: "Work", color: .blue) : nil
    for number in 1...(grouped ? 81 : 40) {
        let result = try engine.ingest(snapshot: .init(sourceAppId: "notes", sourceAppName: "Notes", text: "Agenda \(number)"))
        if let board, case let .inserted(card) = result {
            _ = try engine.pinItem(pinboardId: board.id, itemId: card.id)
        }
    }
    panel.openPanel()
    if let board {
        try await waitUntil { panel.pinboards.count == 1 }
        panel.dispatch(.selectDeck(.pinboard(id: board.id)))
    }
    panel.dispatch(.activateSearch(initialText: "agenda"))
    #expect(panel.currentQueryFilter.scope == .all)
    if let board { panel.dispatch(.toggleFilter(.pinboard(id: board.id, name: board.name))) }
    await panel.queryTask?.value
    try #require(panel.cards.count == 40)
    let tail = panel.cards[39].id
    _ = try engine.updateSettings(patch: .init(imageTextSearch: true))
    _ = try engine.ingest(snapshot: .init(sourceAppId: "camera", sourceAppName: "Camera", image: screenshot()))
    let job = try #require(try engine.nextImageTextJob())
    if let board { _ = try engine.pinItem(pinboardId: board.id, itemId: job.id) }
    _ = try engine.finishImageText(job: job, text: "agenda")
    if preview {
        panel.dispatch(.selectCard(id: tail))
        panel.dispatch(.requestPreview(cardID: panel.cards[2].id))
        // An ordinary refresh may observe the new match before the next OCR notification.
        panel.engineDidChangeHistory()
    } else {
        panel.dispatch(.selectCard(id: panel.cards[38].id))
        panel.imageTextIndexChanged()
        panel.dispatch(.moveSelection(delta: 1))
    }
    await panel.queryTask?.value
    if preview { panel.dispatch(.closePreview) }
    #expect(panel.cards.first?.id == job.id)
    #expect(panel.cards.dropFirst(40).first?.id == tail)
    if grouped {
        guard case .pinboard = panel.nextCursor else { Issue.record("Lost pinboard cursor"); return }
    } else {
        #expect(panel.cards.last?.id == tail)
    }
    #expect(panel.focusState.selectedCardID == tail)
    panel.dispatch(.confirmPrimary(plainText: false, hasMarkedText: false))
    try await waitUntil { pasted != nil }
    #expect(pasted == tail)
}

@MainActor
private func screenshot(width: Int = 1600, height: Int = 500, fontSize: CGFloat = 68, x: Int = 100) throws -> Data {
    let bitmap = try #require(NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
        bytesPerRow: 0, bitsPerPixel: 0))
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
    NSColor.white.setFill()
    NSBezierPath(rect: NSRect(x: 0, y: 0, width: width, height: height)).fill()
    let style: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: fontSize), .foregroundColor: NSColor.black]
    ("图片搜索会议记录" as NSString).draw(at: NSPoint(x: x, y: height - 210), withAttributes: style)
    ("Quarterly report" as NSString).draw(at: NSPoint(x: x, y: 140), withAttributes: style)
    return try #require(bitmap.representation(using: .png, properties: [:]))
}

@Test func recognitionSelectsOnlySupportedLanguagesAndPreservesFullLines() {
    let simplified = Locale.Language(identifier: "zh-Hans")
    let english = Locale.Language(identifier: "en-US")
    let others = [Locale.Language(identifier: "zh-Hant"), Locale.Language(identifier: "fr-FR")]
    #expect(ImageTextRecognition.languages(from: others).isEmpty)
    #expect(ImageTextRecognition.languages(from: others + [english, simplified]) == [simplified, english])
    #expect(ImageTextRecognition.languages(from: [english]) == [english])
    #expect(ImageTextRecognition.sliceCount(width: 4096, height: 4096) == 1)
    #expect(ImageTextRecognition.sliceCount(width: 5120, height: 2880) == 2)
    #expect(ImageTextRecognition.sliceCount(width: 800, height: 10_000) == 5)
}

// Some hosted macOS VMs cannot execute even a standalone Vision request.
// Probe the system API, independently of Plio's recognition and indexing code.
private let requiresVision = ConditionTrait.enabled("Hosted runner cannot run Vision OCR") {
    guard ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true" else { return true }
    let sample = try await screenshot()
    var request = RecognizeTextRequest()
    request.recognitionLevel = .accurate
    request.recognitionLanguages = [Locale.Language(identifier: "zh-Hans"), Locale.Language(identifier: "en-US")]
    do {
        _ = try await request.perform(on: sample)
        return true
    } catch {
        print("Standalone Vision OCR unavailable: \(error)")
        return false
    }
}

@MainActor @Test(requiresVision) func visionKeepsFullTitlesAcrossWideScreenshot() async throws {
    let store = try TestStore()
    defer { try? store.remove() }
    let url = store.dir.appendingPathComponent("wide.png")
    try screenshot(width: 5120, height: 2880, x: 1460).write(to: url)
    let recognized = try await ImageTextRecognition.text(in: url)
    #expect(recognized.contains("图片搜索会议记录"))
    #expect(recognized.localizedCaseInsensitiveContains("quarterly report"))
}

@MainActor @Test(requiresVision) func visionReadsSmallBodyTextAtBothEndsOfScrollingScreenshot() async throws {
    let store = try TestStore()
    defer { try? store.remove() }
    let url = store.dir.appendingPathComponent("scrolling.png")
    try screenshot(width: 800, height: 10_000, fontSize: 26).write(to: url)
    let recognized = try await ImageTextRecognition.text(in: url)
    #expect(recognized.contains("会议"))
    #expect(recognized.localizedCaseInsensitiveContains("quarterly"))
}

@MainActor @Test(requiresVision) func residentAppObservesExternalImageTextSettingsWithoutAnotherClipboardWrite() async throws {
    _ = NSApplication.shared
    let store = try TestStore()
    defer { try? store.remove() }
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    _ = try store.engine.updateSettings(patch: .init(shortcut: .custom(value: "ctrl+cmd+option+shift+0")))
    let coordinator = try AppCoordinator(dataDirectory: store.dir, board: board)
    try coordinator.start()
    defer { coordinator.stop() }
    let original = try screenshot()
    _ = try store.engine.ingest(snapshot: .init(sourceAppId: "camera", sourceAppName: "Camera", image: original))
    let panel = coordinator.panelViewModel
    panel.openPanel()
    panel.dispatch(.activateSearch(initialText: "会议"))
    try await waitUntil { panel.isCurrentPageReady && panel.cards.isEmpty }
    _ = try store.engine.updateSettings(patch: .init(imageTextSearch: true))
    try await waitUntil(timeout: .seconds(8)) { panel.cards.first?.kind == .image }
    _ = try store.engine.updateSettings(patch: .init(imageTextSearch: false))
    try await waitUntil { panel.isCurrentPageReady && panel.cards.isEmpty }
    #expect(try store.engine.queryCards(filter: .init()).items.count == 1)
}

@MainActor @Test(requiresVision) func visionBackfillsBilingualScreenshotAndRefreshesCurrentSearch() async throws {
    _ = NSApplication.shared
    let store = try TestStore()
    defer { try? store.remove() }
    let engine = store.engine
    let backend = PasteEngineBackend(engine: engine, dataDirectory: store.dir)
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    let icons = AppIconCache(dataDirectory: store.dir)
    let monitor = ClipboardMonitor(board: board, engine: engine, icons: icons, settings: try engine.getSettings(),
                                   source: { .init(id: "camera", name: "Camera", icon: { nil }) })
    let receiver = NSTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 160))
    receiver.importsGraphics = true
    let executor = PasteExecutor(engine: engine, board: board, monitor: monitor,
                                 isTrusted: { true }, frontmostPID: { 7 }, sendPaste: {
        try #require(receiver.readSelection(from: board))
    })
    let panel = PanelViewModel(dataSource: backend, appIcons: icons) { id, plain, dismiss in
        try await executor.paste(id: id, asPlainText: plain, dismiss: dismiss)
    }
    let worker = ImageTextWorker(initialRevision: 0, indexBatch: backend.indexImageTextBatch,
                                 onIndexChanged: panel.imageTextIndexChanged)
    monitor.onStateRead = { [weak worker] state in worker?.poll(state) }
    defer { monitor.stop(); worker.cancel() }
    for number in 1...40 {
        _ = try engine.ingest(snapshot: .init(sourceAppId: "notes", sourceAppName: "Notes", text: "Quarterly agenda \(number)"))
    }
    let original = try screenshot()
    board.clearContents()
    try #require(board.setData(original, forType: .png))
    guard case let .inserted(image) = try await monitor.poll() else { Issue.record("图片未入库"); return }
    panel.openPanel()
    panel.dispatch(.activateSearch(initialText: "quarterly"))
    try await waitUntil { panel.isCurrentPageReady && panel.cards.count == 40 && panel.cards.first?.kind == .text }
    let selected = try #require(panel.cards.last?.id)
    panel.dispatch(.selectCard(id: selected))

    _ = try engine.updateSettings(patch: .init(imageTextSearch: true))
    monitor.start()
    try await waitUntil(timeout: .seconds(30)) { panel.cards.first?.id == image.id }
    #expect(panel.focusState.selectedCardID == selected)
    for term in ["会", "会议", "quarterly"] {
        #expect(try engine.queryCards(filter: .init(query: term, kinds: [.image], sourceAppIds: ["camera"])).items == [image])
    }
    guard case let .image(path, _, _, _) = try engine.loadItemDetail(id: image.id) else {
        Issue.record("期望原图"); return
    }
    #expect(try Data(contentsOf: URL(fileURLWithPath: path)) == original)
    _ = try engine.updateSettings(patch: .init(imageTextSearch: false))
    try await waitUntil { panel.cards.count == 40 && panel.cards.last?.id == selected }
    _ = try engine.updateSettings(patch: .init(imageTextSearch: true))
    try await waitUntil(timeout: .seconds(10)) { panel.cards.first?.id == image.id }
    let denied = PasteExecutor(engine: engine, board: board, monitor: monitor, isTrusted: { false },
                               frontmostPID: { 7 }, sendPaste: { Issue.record("未授权时不能发送粘贴快捷键") })
    let previousVersion = board.changeCount
    #expect(try await denied.paste(id: image.id) {} == .copiedNeedsAccessibilityPermission)
    #expect(board.changeCount > previousVersion)
    #expect(board.data(forType: .png) == original)
    #expect(board.data(forType: .pasteSelfOrigin) != nil)
    #expect(board.string(forType: .string) == nil)
    #expect(try await monitor.poll() == nil)
    #expect(await panel.executePaste(id: image.id) == .pasted)
    try #require(receiver.textStorage?.length == 1)
    #expect(receiver.textStorage?.attribute(.attachment, at: 0, effectiveRange: nil) is NSTextAttachment)
    #expect(board.data(forType: .png) == original)
    #expect(board.string(forType: .string) == nil)
    #expect(try await monitor.poll() == nil)
}
