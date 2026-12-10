import AppKit
import PasteMacCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var coordinator: AppCoordinator?

    func applicationDidFinishLaunching(_ notification: Notification) {
        do {
            let directory = try DataDirectory.resolve(arguments: CommandLine.arguments, environment: ProcessInfo.processInfo.environment)
            let app = try AppCoordinator(dataDirectory: directory)
            try app.start()
            coordinator = app
        } catch {
            FileHandle.standardError.write(Data("Paste 启动失败：\(error)\n".utf8))
            NSApp.terminate(nil)
        }
    }

    func applicationWillTerminate(_ notification: Notification) { coordinator?.stop() }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.setActivationPolicy(.accessory)
app.delegate = delegate
app.run()
