import AppKit

@MainActor
final class StatusBarController: NSObject, NSMenuItemValidation {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private unowned let coordinator: AppCoordinator

    init(coordinator: AppCoordinator) {
        self.coordinator = coordinator
        super.init()
    }

    func update(paused: Bool) {
        let description = paused ? "Paste · 已暂停记录" : "Paste · 正在记录"
        item.button?.image = NSImage(systemSymbolName: paused ? "pause.circle" : "list.clipboard",
                                     accessibilityDescription: description)
        item.button?.toolTip = description
        let menu = NSMenu()
        if let previous = item.menu {
            NotificationCenter.default.removeObserver(self, name: NSMenu.didBeginTrackingNotification, object: previous)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(menuDidBeginTracking),
                                               name: NSMenu.didBeginTrackingNotification, object: menu)
        add("呼出面板", #selector(showPanel), to: menu)
        if paused {
            add("恢复记录", #selector(resume), to: menu)
        } else {
            let pause = NSMenuItem(title: "暂停记录", action: nil, keyEquivalent: "")
            let durations = NSMenu()
            for (name, minutes) in [("15 分钟", 15), ("1 小时", 60), ("直到手动恢复", 0)] {
                add(name, #selector(pauseCapture(_:)), to: durations).tag = minutes
            }
            pause.submenu = durations
            menu.addItem(pause)
        }
        menu.addItem(.separator())
        add("清空全部历史…", #selector(confirmClear), to: menu)
        add("打开设置…", #selector(showSettings), to: menu)
        menu.addItem(.separator())
        add("退出 Paste", #selector(quit), to: menu)
        item.menu = menu
    }

    @discardableResult
    private func add(_ title: String, _ action: Selector, to menu: NSMenu) -> NSMenuItem {
        let entry = menu.addItem(withTitle: title, action: action, keyEquivalent: "")
        entry.target = self
        return entry
    }

    @objc func menuDidBeginTracking(_ notification: Notification) {
        if let panel = coordinator.panel, panel.isVisible { panel.hide(animated: false) }
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        menuItem.action != #selector(confirmClear) || !coordinator.clearHistory.isRunning
    }

    func remove() { NSStatusBar.system.removeStatusItem(item) }
    @objc private func showPanel() { coordinator.onShowPanel() }
    @objc private func showSettings() { coordinator.onShowSettings() }
    @objc private func resume() { coordinator.setPaused(until: nil) }
    @objc private func pauseCapture(_ sender: NSMenuItem) {
        let now = Int64(Date.now.timeIntervalSince1970 * 1000)
        coordinator.setPaused(until: sender.tag == 0 ? .max : now + Int64(sender.tag) * 60_000)
    }
    @objc private func quit() { NSApp.terminate(nil) }

    @objc private func confirmClear() {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "清空全部剪贴板历史？"
        alert.informativeText = "此操作会删除所有历史记录，无法撤销。"
        alert.addButton(withTitle: "取消")
        alert.addButton(withTitle: "清空全部历史").hasDestructiveAction = true
        NSApp.activate()
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        coordinator.clearHistory.run()
    }
}
