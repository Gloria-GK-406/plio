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
    private var lastChange: Int
    private var wasPaused: Bool
    private(set) var settings: Settings
    private var policyGeneration: UInt64 = 0
    private let activations: NotificationCenter
    private var activationObserver: NSObjectProtocol?
    private var activeApp: SourceApplication?
    private var pendingSource: (version: Int, app: SourceApplication)?
    private var polling: Task<Void, Never>?

    init(board: NSPasteboard, engine: PasteEngine, icons: AppIconCache, settings: Settings, paused: Bool = false,
         source: @escaping @MainActor () -> SourceApplication = SourceApplication.frontmost,
         activations: NotificationCenter = NSWorkspace.shared.notificationCenter,
         feedback: @escaping @MainActor () -> Void = SoundFeedback.play) {
        self.board = board
        self.engine = engine
        self.icons = icons
        self.source = source
        self.feedback = feedback
        self.activations = activations
        self.settings = settings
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
        guard Self.privateApps.isDisjoint(with: ids),
              !settings.ignoredApps.contains(where: { ids.contains($0.lowercased()) }) else {
            lastChange = version
            pendingSource = nil
            return
        }
        if pendingSource?.version != version { pendingSource = (version, previous) }
    }

    // macOS bundle IDs from the core capture policy, used before a source is unambiguous.
    private static let privateApps: Set<String> = [
        "com.apple.passwords", "com.apple.keychainaccess", "com.1password.1password",
        "com.agilebits.onepassword", "com.agilebits.onepassword7", "com.agilebits.onepassword4",
        "com.agilebits.onepassword-osx", "com.bitwarden.desktop", "com.bitwarden.desktop.mas",
        "org.keepassxc.keepassxc"
    ]

    func recordInternalWrite(_ changeCount: Int) { lastChange = changeCount }
    func updateSettings(_ settings: Settings) {
        policyGeneration &+= 1
        if self.settings.ignoredApps != settings.ignoredApps, let pending = pendingSource {
            if pending.version == board.changeCount { lastChange = pending.version }
            pendingSource = nil
        }
        self.settings = settings
    }

    func observePause(_ paused: Bool) {
        policyGeneration &+= 1
        if paused != wasPaused { lastChange = board.changeCount }
        wasPaused = paused
    }

    @discardableResult
    func poll() async throws -> IngestResult? {
        policyGeneration &+= 1
        let generation = policyGeneration
        let paused = try await engine.readCapturePaused()
        let latest = try await engine.readSettings()
        guard !Task.isCancelled, generation == policyGeneration else { return nil }
        updateSettings(latest)
        observePause(paused)
        return try await captureCurrentChange()
    }

    private func captureCurrentChange() async throws -> IngestResult? {
        let version = board.changeCount
        guard version != lastChange else { return nil }
        if wasPaused {
            lastChange = version
            return .ignored(.paused)
        }
        let app = source()
        if activeApp != nil { recordActivation(app, at: version) }
        guard version != lastChange else { return nil }
        lastChange = version
        let owner = pendingSource.flatMap { $0.version == version ? $0.app : nil } ?? app
        pendingSource = nil
        guard let snapshot = stableSnapshot(from: owner, frontmost: app, version: version) else { return nil }
        let result = try await Self.ingest(snapshot, with: engine)
        notifyCaptured(result, from: owner)
        return result
    }

    private func stableSnapshot(from owner: SourceApplication, frontmost: SourceApplication, version: Int) -> RawClipboardSnapshot? {
        let value = board.changeCount == version ? snapshot(from: owner) : nil
        let after = source()
        let finalVersion = board.changeCount
        guard finalVersion == version, after.id == frontmost.id, after.pid == frontmost.pid else {
            // Consume the ambiguous version even if its activation notification arrives after this poll.
            lastChange = finalVersion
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
        value.concealed = !types.isDisjoint(with: Self.concealedTypes) || app.id.lowercased() == "com.agilebits.onepassword"
        value.transient = types.contains(.init("org.nspasteboard.TransientType"))
        value.autoGenerated = types.contains(.init("org.nspasteboard.AutoGeneratedType"))
        if value.concealed || value.transient || value.autoGenerated { return value }
        value.files = items.compactMap(Self.filePath)
        if value.files.isEmpty { readContent(types: types, into: &value) }
        return value
    }

    private static func filePath(_ item: NSPasteboardItem) -> String? {
        guard let string = item.string(forType: .fileURL), let url = URL(string: string), url.isFileURL else { return nil }
        return url.path
    }

    private static let concealedTypes: Set<NSPasteboard.PasteboardType> = [
        .init("org.nspasteboard.ConcealedType"), .init("com.agilebits.onepassword"), .init("com.agilebits.onepassword7")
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
        let imageTypes: [NSPasteboard.PasteboardType] = [.png, .tiff, .init(UTType.jpeg.identifier),
                                                         .init(UTType.gif.identifier), .init(UTType.webP.identifier)]
        if let type = board.availableType(from: imageTypes) { value.image = board.data(forType: type) }
        value.text = text.flatMap { $0.isEmpty ? nil : $0 } ?? board.string(forType: .URL)
    }
}
