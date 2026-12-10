import AppKit
import OSLog
import ServiceManagement

extension Logger {
    static let paste = Logger(subsystem: "com.paste.app", category: "daemon")
}

@MainActor
enum SoundFeedback {
    static func play() {
        let sound = NSSound(named: "Pop")
        sound?.volume = 0.2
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
