import AppKit
import OSLog
import PasteCoreBridge
import UniformTypeIdentifiers

extension NSPasteboard.PasteboardType {
    static let pasteSelfOrigin = Self("com.paste.app.self-origin")
}

@MainActor
public final class ClipboardMonitor {
    private let board: NSPasteboard
    private let engine: PasteEngine
    private let icons: AppIconCache
    private let source: @MainActor () -> SourceApplication
    private let feedback: @MainActor () -> Void
    var onItemCaptured: (@MainActor (_ card: CardSummary, _ sourceAppID: String) -> Void)?
    var onStateRead: (@MainActor (MonitorState) -> Void)?
    private(set) var lastChange: Int
    private(set) var originalGIF: (id: String, version: Int)?
    private(set) var wasPaused: Bool
    private(set) var settings: Settings
    private var policyGeneration: UInt64 = 0
    private let activations: NotificationCenter
    private var activationObserver: NSObjectProtocol?
    private var activeApp: SourceApplication?
    private var pendingSource: (version: Int, app: SourceApplication)?
    private var polling: Task<Void, Never>?
    private weak var stack: PasteStackSession?
    private var sampling: Task<Void, Never>?
    private var stackBaseline: Int?
    private var awaitingData: (version: Int, source: SourceApplication, deadline: ContinuousClock.Instant)?
    private(set) var clearGeneration: Int64
    private var captureEpoch: UInt64 = 0
    private var ingestTail: Task<IngestResult?, Error>?
    private var pendingBytes = 0
    private var pendingCount = 0
    var onActivation: (@MainActor () -> Void)?

    init(board: NSPasteboard, engine: PasteEngine, icons: AppIconCache, settings: Settings, paused: Bool = false,
         clearGeneration: Int64 = 0,
         source: @escaping @MainActor () -> SourceApplication = SourceApplication.frontmost,
         activations: NotificationCenter = NSWorkspace.shared.notificationCenter,
         feedback: @escaping @MainActor () -> Void = { SoundFeedback.copy.play() }) {
        self.board = board
        self.engine = engine
        self.icons = icons
        self.source = source
        self.feedback = feedback
        self.activations = activations
        self.settings = settings
        self.clearGeneration = clearGeneration
        wasPaused = paused
        lastChange = board.changeCount
    }

    func start() {
        guard polling == nil else { return }
        lastChange = board.changeCount
        policyGeneration &+= 1
        activeApp = source()
        activationObserver = activations.addObserver(forName: NSWorkspace.didActivateApplicationNotification,
                                                      object: nil, queue: .main) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            MainActor.assumeIsolated {
                guard let self else { return }
                self.recordActivation(app.map(SourceApplication.init(running:)) ?? self.source(), at: self.board.changeCount)
                self.onActivation?()
            }
        }
        polling = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(200), tolerance: .milliseconds(20)) }
                catch { return }
                guard let self else { return }
                do { _ = try await poll() }
                catch { Logger.paste.error("Clipboard capture failed: \(error.localizedDescription)") }
            }
        }
    }

    func stop() {
        policyGeneration &+= 1
        captureEpoch &+= 1
        collect(for: nil)
        polling?.cancel()
        polling = nil
        if let activationObserver { activations.removeObserver(activationObserver) }
        activationObserver = nil
        activeApp = nil
        pendingSource = nil
    }

    isolated deinit { stop() }

    private func recordActivation(_ next: SourceApplication, at version: Int) {
        defer { activeApp = next }
        guard let previous = activeApp, previous.id != next.id else { return }
        guard version != lastChange else { return }
        // A write already present at activation can belong to either application.
        let ids: Set = [previous.id.lowercased(), next.id.lowercased()]
        guard !settings.ignoredApps.contains(where: { ids.contains($0.lowercased()) }) else {
            discardAmbiguousVersion(version)
            return
        }
        if pendingSource?.version != version { pendingSource = (version, previous) }
    }

    private func discardAmbiguousVersion(_ version: Int) {
        lastChange = version
        pendingSource = nil
        awaitingData = nil
        stack?.pause("已忽略此次复制，队列已暂停")
    }

    func recordInternalWrite(_ changeCount: Int) {
        lastChange = changeCount
        awaitingData = nil
    }

    var canReplaceCurrentCopy: Bool { lastChange == board.changeCount && pendingCount == 0 }

    // A paused queue and the last undo still need deletion and clear notifications.
    func collect(for active: PasteStackSession?) {
        let shouldSample = active?.phase == .running
        if stack === active, (sampling != nil) == shouldSample { return }
        sampling?.cancel()
        sampling = nil
        stackBaseline = nil
        awaitingData = nil
        stack = active
        guard shouldSample else { return }
        stackBaseline = board.changeCount
        sampling = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(20), tolerance: .milliseconds(3)) }
                catch { return }
                self?.sampleStack()
            }
        }
    }

    func sampleStack() {
        guard sampling != nil, !wasPaused, board.changeCount != lastChange else { return }
        _ = captureCurrentChange()
    }

    func invalidatePendingCaptures() {
        captureEpoch &+= 1
        policyGeneration &+= 1
        pendingSource = nil
        awaitingData = nil
        lastChange = board.changeCount
    }

    func updateSettings(_ settings: Settings) {
        policyGeneration &+= 1
        let policyChanged = self.settings.ignoredApps != settings.ignoredApps
            || self.settings.ignoreConcealed != settings.ignoreConcealed
            || self.settings.ignoreTransient != settings.ignoreTransient
            || self.settings.maxItemBytes != settings.maxItemBytes
        self.settings = settings
        guard policyChanged else { return }
        let version = board.changeCount
        if pendingSource?.version == version || awaitingData?.version == version {
            discardAmbiguousVersion(version)
        }
    }

    func observePause(_ paused: Bool) {
        policyGeneration &+= 1
        if paused != wasPaused {
            invalidatePendingCaptures()
            if paused { stack?.pause("记录已暂停") }
        }
        wasPaused = paused
    }

    @discardableResult
    func poll() async throws -> IngestResult? {
        policyGeneration &+= 1
        let generation = policyGeneration
        let state = try await engine.readMonitorState()
        guard !Task.isCancelled, generation == policyGeneration else { return nil }
        updateSettings(state.settings)
        observePause(state.paused)
        if clearGeneration != state.clearGeneration {
            clearGeneration = state.clearGeneration
            invalidatePendingCaptures()
            stack?.end()
        }
        onStateRead?(state)
        if wasPaused {
            guard board.changeCount != lastChange else { return nil }
            lastChange = board.changeCount
            return .ignored(.paused)
        }
        return try await captureCurrentChange()?.value
    }

    private func captureCurrentChange() -> Task<IngestResult?, Error>? {
        let version = board.changeCount
        guard version != lastChange else { return nil }
        let app = source()
        if activeApp != nil { recordActivation(app, at: version) }
        guard version != lastChange else { return nil }
        guard canReadVersion(version, source: app) else { return nil }
        let owner = pendingSource.flatMap { $0.version == version ? $0.app : nil } ?? app
        lastChange = version
        pendingSource = nil
        guard var snapshot = stableSnapshot(from: owner, frontmost: app, version: version) else { return nil }
        snapshot.expectedClearGeneration = clearGeneration
        return enqueue(snapshot, owner: owner, version: version)
    }

    // A producer can clear and populate a single version on different run loop turns.
    private func canReadVersion(_ version: Int, source: SourceApplication) -> Bool {
        if let waiting = awaitingData, waiting.version == version, !waiting.source.sameProcess(as: source) {
            discardAmbiguousVersion(version)
            return false
        }
        if sampling != nil, board.types?.isEmpty != false {
            if awaitingData?.version != version { awaitingData = (version, source, .now + .milliseconds(100)) }
            if let pending = awaitingData, ContinuousClock.now < pending.deadline { return false }
        }
        awaitingData = nil
        return true
    }

    private func enqueue(_ snapshot: RawClipboardSnapshot, owner: SourceApplication,
                         version: Int) -> Task<IngestResult?, Error>? {
        let size = snapshot.bufferedBytes
        guard pendingCount < 32, pendingCount == 0 || pendingBytes + size <= 64 * 1024 * 1024 else {
            stack?.pause("请检查队列，可能有内容未加入")
            return nil
        }
        let position = stack?.trackCapture(collecting: sampling != nil && stackBaseline != version)
        let previous = ingestTail
        let epoch = captureEpoch
        pendingCount += 1
        pendingBytes += size
        let task = Task<IngestResult?, Error> { [weak self] in
            _ = await previous?.result
            guard let self else { return nil }
            defer {
                pendingCount -= 1
                pendingBytes -= size
                if pendingCount == 0 { ingestTail = nil }
            }
            let result = try await commit(snapshot, from: owner, epoch: epoch, position: position)
            if snapshot.files.count == 1, let path = snapshot.files[0], (path as NSString).pathExtension.lowercased() == "gif" {
                switch result {
                case .inserted(let card), .bumped(let card): originalGIF = (card.id, version)
                case .ignored, nil: break
                }
            }
            return result
        }
        ingestTail = task
        return task
    }

    private func commit(_ snapshot: RawClipboardSnapshot, from owner: SourceApplication,
                        epoch: UInt64, position: UInt64?) async throws -> IngestResult? {
        guard epoch == captureEpoch else { return nil }
        do {
            let result = try await Self.ingest(snapshot, with: engine)
            guard epoch == captureEpoch else { return nil }
            if let position { stack?.resolve(position, result: result) }
            notifyCaptured(result, from: owner)
            return result
        } catch {
            if let position { stack?.resolve(position, result: nil) }
            throw error
        }
    }

    private func stableSnapshot(from owner: SourceApplication, frontmost: SourceApplication, version: Int) -> RawClipboardSnapshot? {
        let value = board.changeCount == version ? snapshot(from: owner) : nil
        let after = source()
        let finalVersion = board.changeCount
        guard finalVersion == version, after.sameProcess(as: frontmost) else {
            // Consume the ambiguous version even if its activation notification arrives after this poll.
            discardAmbiguousVersion(finalVersion)
            return nil
        }
        return value
    }

    private func notifyCaptured(_ result: IngestResult, from app: SourceApplication) {
        switch result {
        case let .inserted(card), let .bumped(card):
            if settings.soundEnabled { feedback() }
            do { try icons.cache(app) }
            catch { Logger.paste.error("Could not cache application icon: \(error.localizedDescription)") }
            onItemCaptured?(card, app.id)
        case .ignored:
            break
        }
    }

    @concurrent
    private static func ingest(_ snapshot: RawClipboardSnapshot, with engine: PasteEngine) async throws -> IngestResult {
        try engine.ingest(snapshot: snapshot)
    }

    private func snapshot(from app: SourceApplication) -> RawClipboardSnapshot? {
        let items = board.pasteboardItems ?? []
        let types = Set(items.flatMap(\.types)).union(board.types ?? [])
        guard !types.contains(.pasteSelfOrigin) else { return nil }
        var value = RawClipboardSnapshot(sourceAppId: app.id, sourceAppName: app.name)
        guard !settings.ignoredApps.contains(where: { $0.caseInsensitiveCompare(app.id) == .orderedSame }) else {
            return value
        }
        value.concealed = !types.isDisjoint(with: Self.concealedTypes)
        value.transient = types.contains(.init("org.nspasteboard.TransientType"))
        value.autoGenerated = types.contains(.init("org.nspasteboard.AutoGeneratedType"))
        let willIgnoreConcealed = value.concealed && settings.ignoreConcealed
        let willIgnoreTransient = (value.transient || value.autoGenerated) && settings.ignoreTransient
        if willIgnoreConcealed || willIgnoreTransient { return value }
        let paths = items.map { Self.filePath($0) }
        let multiImage = items.count > 1 && items.allSatisfy { item in item.types.contains { Self.imageTypes.contains($0) } }
        if paths.contains(where: { $0 != nil }) || multiImage {
            // macOS can remove the URL from just one item. Keep its image in
            // place rather than attaching the board's preferred image to a sibling.
            value.files = paths
            var remaining = Int(clamping: settings.maxItemBytes) - value.bufferedBytes
            value.fileImages = zip(paths, items).map { path, item in
                let ext = ((path ?? "") as NSString).pathExtension
                guard remaining > 0, ext.isEmpty || UTType(filenameExtension: ext)?.conforms(to: .image) == true else { return nil }
                for type in Self.imageTypes where item.types.contains(type) {
                    guard let bytes = item.data(forType: type), !bytes.isEmpty, bytes.count <= remaining else { continue }
                    remaining -= bytes.count
                    return bytes
                }
                return nil
            }
        } else {
            readContent(types: types, into: &value)
        }
        return value
    }

    private static func filePath(_ item: NSPasteboardItem) -> String? {
        guard let string = item.string(forType: .fileURL), let url = URL(string: string), url.isFileURL else { return nil }
        return url.path
    }

    private static let concealedTypes: Set<NSPasteboard.PasteboardType> = [
        .init("org.nspasteboard.ConcealedType"), .init("com.agilebits.onepassword"), .init("com.agilebits.onepassword7")
    ]

    private static let imageTypes: [NSPasteboard.PasteboardType] = [
        .init(UTType.gif.identifier), .png, .init(UTType.jpeg.identifier), .init(UTType.webP.identifier), .tiff
    ]

    private func readContent(types: Set<NSPasteboard.PasteboardType>, into value: inout RawClipboardSnapshot) {
        let text = board.string(forType: .string)
        let imageSource = ["com.apple.Preview", "com.apple.Photos", "com.apple.screencaptureui"].contains(value.sourceAppId)
        if let text, !text.isEmpty, !imageSource || !types.isDisjoint(with: [.rtf, .html]) {
            value.text = text
            if let rtf = board.data(forType: .rtf) { value.rich = .init(format: .rtf, data: rtf) }
            else if let html = board.data(forType: .html) { value.rich = .init(format: .html, data: html) }
            return
        }
        if let type = board.availableType(from: Self.imageTypes) { value.image = board.data(forType: type) }
        value.text = text.flatMap { $0.isEmpty ? nil : $0 } ?? board.string(forType: .URL)
    }
}

private extension SourceApplication {
    func sameProcess(as other: SourceApplication) -> Bool {
        id == other.id && pid == other.pid
    }
}

private extension RawClipboardSnapshot {
    var bufferedBytes: Int {
        let textBytes = (text?.utf8.count ?? 0) + (rich?.data.count ?? 0)
        let imageBytes = fileImages.reduce(image?.count ?? 0) { $0 + ($1?.count ?? 0) }
        return files.reduce(textBytes + imageBytes) { $0 + ($1?.utf8.count ?? 0) }
    }
}
