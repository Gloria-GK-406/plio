import AppKit
import OSLog
import PasteCoreBridge

@MainActor
public final class AppCoordinator {
    public let engine: PasteEngine
    public let icons: AppIconCache
    public let executor: PasteExecutor
    public let panelViewModel: PanelViewModel
    public private(set) var panel: PastePanelController?
    private let monitor: ClipboardMonitor
    private let eventForwarder: EngineEventForwarder
    public var onShowPanel: () -> Void = {}
    public var onShowSettings: () -> Void = {}
    public var onOpenSettings: () -> Void {
        get { onShowSettings }
        set { onShowSettings = newValue }
    }
    public var onRequestPreview: (CardSummary) -> Void = { _ in }
    public var onPauseChanged: (Bool) -> Void = { _ in }
    public private(set) lazy var hotkeys = GlobalHotkeyManager { [weak self] in self?.onShowPanel() }
    private var settingsWindow: SettingsWindowController?
    private var status: StatusBarController?
    private var maintenance: Task<Void, Never>?
    private var pauseExpiry: Task<Void, Never>?

    public init(dataDirectory: URL, eventListener: (any EngineEventListener)? = nil,
                board: NSPasteboard = .general) throws {
        let forwarder = EngineEventForwarder(passthrough: eventListener)
        eventForwarder = forwarder
        engine = try PasteEngine.open(dataDir: dataDirectory.path, deviceId: DataDirectory.deviceID(in: dataDirectory),
                                      eventListener: forwarder)
        icons = AppIconCache(dataDirectory: dataDirectory)
        monitor = ClipboardMonitor(board: board, engine: engine, icons: icons)
        executor = PasteExecutor(engine: engine, board: board, monitor: monitor)
        let backend = PasteEngineBackend(engine: engine, dataDirectory: dataDirectory)
        let pasteExecutor = executor
        panelViewModel = PanelViewModel(dataSource: backend, appIcons: icons) { id, plainText, dismiss in
            try await pasteExecutor.paste(id: id, asPlainText: plainText, dismiss: dismiss)
        }
        forwarder.attach(panelViewModel)
        onShowSettings = { [weak self] in self?.showSettings() }
        onShowPanel = { [weak self] in self?.togglePanel() }
        panelViewModel.onResumeCapture = { [weak self] in self?.setPaused(until: nil) }
        panelViewModel.onCopyText = { [weak self] text in
            guard let self else { return }
            do { try executor.copyText(text) }
            catch { panelViewModel.presentHUD(.init(message: "无法写入剪贴板")) }
        }
        monitor.onItemCaptured = { [weak panelViewModel] _, bundleID in
            panelViewModel?.notifyAppIconCached(bundleID: bundleID)
        }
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
                DragImageExports.shared.removeExpired()
                do { try engine.runMaintenanceGc() }
                catch { Logger.paste.error("History maintenance failed: \(error.localizedDescription)") }
                interval = .seconds(3600)
            }
        }
    }

    public func togglePanel() {
        if panel == nil {
            panel = PastePanelController(viewModel: panelViewModel) { [weak self] card in self?.onRequestPreview(card) }
        }
        panel?.toggle()
    }

    private func showSettings() {
        panel?.hide(animated: false)
        do {
            if settingsWindow == nil {
                let model = try SettingsViewModel(engine: engine, register: hotkeys.register, login: LaunchAtLoginManager.apply)
                settingsWindow = SettingsWindowController(model: model)
            }
            settingsWindow?.show()
        } catch { NSApp.presentError(error) }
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
        panelViewModel.setPaused(paused)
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
        settingsWindow?.close()
        settingsWindow = nil
        hotkeys.stop()
        maintenance?.cancel()
        pauseExpiry?.cancel()
        panel?.hide(animated: false)
        panel = nil
        status?.remove()
        status = nil
    }
}
