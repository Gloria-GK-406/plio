import AppKit
import OSLog
import PasteCoreBridge

@MainActor
public final class AppCoordinator {
    public let engine: PasteEngine
    public let icons: AppIconCache
    public let executor: PasteExecutor
    private let monitor: ClipboardMonitor
    public var onShowPanel: () -> Void = {}
    public var onShowSettings: () -> Void = {}
    public var onPauseChanged: (Bool) -> Void = { _ in }
    public private(set) lazy var hotkeys = GlobalHotkeyManager { [weak self] in self?.onShowPanel() }
    private var status: StatusBarController?
    private var maintenance: Task<Void, Never>?
    private var pauseExpiry: Task<Void, Never>?

    public init(dataDirectory: URL, eventListener: (any EngineEventListener)? = nil,
                board: NSPasteboard = .general) throws {
        engine = try PasteEngine.open(dataDir: dataDirectory.path, deviceId: DataDirectory.deviceID(in: dataDirectory),
                                      eventListener: eventListener)
        icons = AppIconCache(dataDirectory: dataDirectory)
        monitor = ClipboardMonitor(board: board, engine: engine, icons: icons)
        executor = PasteExecutor(engine: engine, board: board, monitor: monitor)
    }

    public func start() throws {
        guard status == nil else { return }
        let settings = try engine.getSettings()
        let paused = try engine.isCapturePaused()
        NSApp.setActivationPolicy(.accessory)
        status = StatusBarController(coordinator: self)
        reflectPause(paused)
        do { try hotkeys.register(settings.shortcut) }
        catch { Logger.paste.error("Global shortcut unavailable: \(error.localizedDescription)") }
        do { try LaunchAtLoginManager.apply(enabled: settings.launchAtLogin) }
        catch { Logger.paste.error("Login item unavailable: \(error.localizedDescription)") }
        monitor.start()
        maintenance = Task.detached(priority: .background) { [engine] in
            var interval = Duration.seconds(5)
            while !Task.isCancelled {
                do { try await Task.sleep(for: interval) } catch { return }
                do { try engine.runMaintenanceGc() }
                catch { Logger.paste.error("History maintenance failed: \(error.localizedDescription)") }
                interval = .seconds(3600)
            }
        }
    }

    func clearHistory() {
        do { try engine.clearHistory() }
        catch { NSApp.presentError(error) }
    }

    public func setPaused(until: Int64?) {
        do {
            monitor.discardCurrentChange()
            try engine.setCapturePaused(untilEpochMs: until)
            reflectPause(try engine.isCapturePaused())
        } catch { NSApp.presentError(error) }
    }

    private func reflectPause(_ paused: Bool) {
        status?.update(paused: paused)
        onPauseChanged(paused)
        pauseExpiry?.cancel()
        guard paused else { return }
        // The database owns the deadline, including pauses restored after a restart.
        pauseExpiry = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1), tolerance: .milliseconds(200)) } catch { return }
                guard let self else { return }
                if (try? engine.isCapturePaused()) == false { reflectPause(false); return }
            }
        }
    }

    public func stop() {
        monitor.stop()
        hotkeys.stop()
        maintenance?.cancel()
        pauseExpiry?.cancel()
        status?.remove()
        status = nil
    }
}
