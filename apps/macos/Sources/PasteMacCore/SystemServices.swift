import AppKit
import OSLog
import ServiceManagement

extension Logger {
    static let paste = Logger(subsystem: "io.github.mangatal.plio", category: "daemon")
}

@MainActor
struct SoundFeedback {
    static let copy = SoundFeedback("Copy")
    static let paste = SoundFeedback("Paste")
    private let sound: NSSound?

    private init(_ name: String) {
        let url = Bundle.main.url(forResource: name, withExtension: "aiff")
            ?? Bundle.module.url(forResource: name, withExtension: "aiff")
        sound = url.flatMap { NSSound(contentsOf: $0, byReference: false) }
    }

    func play() {
        if sound?.isPlaying == true { sound?.stop() }
        sound?.play()
    }
}

@MainActor
public enum LaunchAtLoginManager {
    public static func apply(enabled: Bool) throws {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        let service = SMAppService.mainApp
        try reconcile(enabled: enabled, status: service.status, register: service.register, unregister: service.unregister)
    }

    static func reconcile(enabled: Bool, status: SMAppService.Status,
                          register: () throws -> Void, unregister: () throws -> Void) rethrows {
        switch (enabled, status) {
        case (true, .notRegistered), (true, .notFound): try register()
        case (false, .enabled), (false, .requiresApproval): try unregister()
        default: break
        }
    }
}
